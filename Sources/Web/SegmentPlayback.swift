import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// Compressed media is retained until SourceBuffer removal so seeks can restart
/// from a sync sample. The serial feed queue owns both read cursors and the
/// native clock. Decoder callbacks share only the pictures awaiting display.
final class SegmentPlayback: VideoPlayback, @unchecked Sendable {
    enum Stream: Sendable, Hashable { case audio, video }
    enum Failure: Error { case ended, unsupportedFormat }

    private struct Track {
        var samples: [CMSampleBuffer] = []
        var ranges: [ClosedRange<Double>] = []
        var next = 0
        private var rangesNeedUpdate = false

        var firstPending: CMSampleBuffer? {
            samples.indices.contains(next) ? samples[next] : nil
        }

        mutating func append(_ sample: CMSampleBuffer) {
            let stamp = decodeTime(of: sample)
            let insertion: Int
            if let last = samples.last, decodeTime(of: last) < stamp {
                insertion = samples.endIndex
                samples.append(sample)
            } else {
                var lower = samples.startIndex
                var upper = samples.endIndex
                while lower < upper {
                    let middle = lower + (upper - lower) / 2
                    if decodeTime(of: samples[middle]) <= stamp {
                        lower = middle + 1
                    } else {
                        upper = middle
                    }
                }
                // A repeated media segment replaces the coded frames at those
                // timestamps. Feeding both copies can break interframe decoding.
                var index = lower
                while index > 0, decodeTime(of: samples[index - 1]) == stamp {
                    index -= 1
                    let old = samples[index]
                    if old.presentationTimeStamp == sample.presentationTimeStamp {
                        samples[index] = sample
                        if old.duration != sample.duration { rangesNeedUpdate = true }
                        return
                    }
                }
                insertion = lower
                samples.insert(sample, at: insertion)
            }
            // A late historical append must remain available for a future
            // seek, but must not be fed into a renderer past that point.
            if insertion < next { next += 1 }
            if !rangesNeedUpdate { insertRange(for: sample) }
        }

        // Recompute once per append if replacement changed the covered times.
        mutating func updateRangesIfNeeded() {
            guard rangesNeedUpdate else { return }
            rangesNeedUpdate = false
            ranges.removeAll(keepingCapacity: true)
            for sample in samples { insertRange(for: sample) }
        }

        private func decodeTime(of sample: CMSampleBuffer) -> CMTime {
            let time = sample.decodeTimeStamp
            return time.isNumeric ? time : sample.presentationTimeStamp
        }

        /// Insert in presentation order. B-frames can arrive out of order,
        /// but adjacent ranges usually coalesce at the tail in constant time.
        private mutating func insertRange(for sample: CMSampleBuffer) {
            let start = sample.presentationTimeStamp.seconds
            let end = (sample.presentationTimeStamp + sample.duration).seconds
            guard start.isFinite, end.isFinite, end > start else { return }
            var lower = start
            var upper = end
            var last = ranges.count
            while last > 0, ranges[last - 1].lowerBound > upper { last -= 1 }
            // Representations with different frame rates need not place the
            // first picture of a segment exactly at the previous end. Keep
            // displaying the previous picture until this one is due when
            // the gap is shorter than one incoming frame. Audio stays exact.
            if last > 0, ranges[last - 1].upperBound < start,
                let format = sample.formatDescription,
                CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video,
                ranges[last - 1].upperBound > (sample.presentationTimeStamp - sample.duration).seconds
            {
                lower = ranges[last - 1].upperBound
            }
            var first = last
            while first > 0, ranges[first - 1].upperBound >= lower {
                first -= 1
                lower = min(lower, ranges[first].lowerBound)
                upper = max(upper, ranges[first].upperBound)
            }
            ranges.replaceSubrange(first..<last, with: [lower...upper])
        }

        mutating func seek(to time: Double, video: Bool) {
            if video {
                next =
                    samples.lastIndex {
                        $0.presentationTimeStamp.seconds <= time && SegmentPlayback.isSync($0)
                    } ?? 0
            } else {
                next =
                    samples.firstIndex {
                        ($0.presentationTimeStamp + $0.duration).seconds > time
                    } ?? samples.endIndex
            }
        }

        mutating func remove(_ range: Range<Double>, at time: Double, video: Bool) {
            samples.removeAll {
                $0.presentationTimeStamp.seconds < range.upperBound
                    && ($0.presentationTimeStamp + $0.duration).seconds > range.lowerBound
            }
            rangesNeedUpdate = true
            updateRangesIfNeeded()
            seek(to: time, video: video)
        }
    }

    private struct Metadata: Equatable {
        let duration: Double?
        let size: CGSize
        let hasAudio: Bool
    }

    struct Frame: @unchecked Sendable {
        let time: Double
        let buffer: CVPixelBuffer
        /// Seeking begins decoding from a preceding sync picture. Pictures
        /// before the requested time are decoder preroll, not lost display
        /// opportunities.
        let countsAsDrop: Bool
    }

    /// The feed prunes old buffers independently of compositor polling. Keep
    /// the presentation window across pruning calls until a picture is taken.
    struct DecodedFrames: @unchecked Sendable {
        var pending: [Frame] = []
        var counts = VideoFrameCounts()
        var generation: UInt64 = 0
        var interval = 1.0 / Double(VideoPlaybackFrame.pollRate)
        private var waitingSince: Double?

        mutating func reset() {
            pending.removeAll()
            waitingSince = nil
            generation &+= 1
        }

        mutating func latestDue(at time: Double, consume: Bool) -> Frame? {
            guard let index = pending.lastIndex(where: { $0.time <= time }) else { return nil }
            let latest = pending[index]
            for i in 0..<index where pending[i].countsAsDrop {
                let start = pending[i].time
                let end = pending[i + 1].time
                let deadline = (waitingSince ?? start) + interval
                // One missed opportunity per complete display interval, at
                // most one per replaced picture. Allow for rounding a PTS sum.
                if interval > 0, deadline <= end.nextUp {
                    if counts.dropped < .max { counts.dropped += 1 }
                    waitingSince = start + interval <= end.nextUp ? nil : deadline
                } else {
                    if counts.coalesced < .max { counts.coalesced += 1 }
                    if waitingSince == nil { waitingSince = start }
                }
            }
            if consume { waitingSince = nil }
            pending.removeFirst(consume ? index + 1 : index)
            return latest
        }
    }

    private let notify: @Sendable (VideoOutputEvent) -> Void
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var audioRenderer = AVSampleBufferAudioRenderer()
    private let feed = DispatchQueue(label: "browser.media-source.feed")
    private let feedKey = DispatchSpecificKey<Bool>()
    private let frames = Mutex(DecodedFrames())
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var observer: Any?
    private var decoder: VTDecompressionSession?
    private var audio = Track()
    private var video = Track()
    private var activeStreams = Set<Stream>()
    private var metadata: Metadata?
    private var end: Double?
    private var size = CGSize.zero
    private var stopped = false
    private var ended = false
    private var wantsPlay = false
    private var running = false
    /// The end of the current continuous range, or the exact position held
    /// while waiting for more samples. Only the feed queue consults it.
    private var bufferBoundary: Double?
    private var rate = 1.0
    /// The requested seek position. Decoder output before this point is
    /// required preroll from the preceding sync sample and has never been
    /// eligible for display.
    private var dropCountingStart: Double?

    init(notify: @escaping @Sendable (VideoOutputEvent) -> Void) {
        self.notify = notify
        feed.setSpecific(key: feedKey, value: true)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.addRenderer(audioRenderer)
        observer = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: VideoPlaybackFrame.pollRate),
            queue: feed
        ) { [weak self] _ in self?.service() }
    }

    deinit { stop() }

    // A weak periodic observer may release the final reference on the feed queue.
    private func serialized<T>(_ operation: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: feedKey) != nil { return try operation() }
        return try feed.sync(execute: operation)
    }

    var duration: Double? { serialized { end } }
    var currentTime: Double {
        let time = synchronizer.currentTime().seconds
        return time.isFinite ? max(0, time) : 0
    }

    var muted: Bool {
        get { serialized { audioRenderer.isMuted } }
        set { serialized { audioRenderer.isMuted = newValue } }
    }

    var volume: Double {
        get { serialized { Double(audioRenderer.volume) } }
        set { serialized { audioRenderer.volume = Float(min(1, max(0, newValue))) } }
    }

    var playbackRate: Double {
        get { serialized { rate } }
        set {
            serialized {
                guard !stopped, newValue >= 0, Float(newValue).isFinite else { return }
                rate = newValue
                frames.withLock { $0.interval = newValue / Double(VideoPlaybackFrame.pollRate) }
                if running { synchronizer.rate = Float(rate) }
            }
        }
    }

    var playing: Bool { serialized { running } }
    var playbackStateSource: @Sendable () -> Bool { { [weak self] in self?.playing ?? false } }
    var frameSource: @Sendable () -> VideoPlaybackFrame? { { [weak self] in self?.copyFrame() } }

    var frameCountsSource: @Sendable () -> VideoFrameCounts? {
        { [weak self] in self?.frames.withLock { $0.counts } }
    }

    var buffered: [ClosedRange<Double>] { serialized { playableRanges() } }

    func setOutputDevice(_ routingID: String?) throws {
        try serialized {
            guard !stopped, audioRenderer.audioOutputDeviceUniqueID != routingID else { return }
            guard let routingID else {
                resetAudioRenderer()
                return
            }
            audioRenderer.audioOutputDeviceUniqueID = routingID
            guard audioRenderer.audioOutputDeviceUniqueID == routingID else {
                throw ScriptAudioOutputError.notReadable
            }
        }
    }

    /// A renderer uses the default output until it is given a device. Its
    /// setter raises for nil, so only a new renderer can return to the default.
    private func resetAudioRenderer() {
        let previous = audioRenderer
        audioRenderer = AVSampleBufferAudioRenderer()
        audioRenderer.isMuted = previous.isMuted
        audioRenderer.volume = previous.volume
        previous.flush()
        synchronizer.removeRenderer(previous, at: .invalid, completionHandler: nil)
        synchronizer.addRenderer(audioRenderer)
        // The new renderer needs the samples that the old one had queued.
        audio.seek(to: currentTime, video: false)
        service()
    }

    func buffered(for stream: Stream) -> [ClosedRange<Double>] {
        serialized { stream == .audio ? audio.ranges : video.ranges }
    }

    func setActiveStreams(_ streams: Set<Stream>) {
        serialized {
            activeStreams = streams
            announceMetadata()
            service()
        }
    }

    // An empty SourceBuffer contributes an empty range to the intersection.
    // Otherwise the faster track can run seconds ahead of the first picture
    // or sound while its counterpart is still in flight.
    private var missingTrack: Bool {
        (activeStreams.contains(.audio) && audio.ranges.isEmpty)
            || (activeStreams.contains(.video) && video.ranges.isEmpty)
    }

    /// Audio and video can have different leading offsets and their final
    /// samples can end a fraction of a frame apart.
    private func playableRanges() -> [ClosedRange<Double>] {
        guard !missingTrack else { return [] }
        guard !video.ranges.isEmpty else { return audio.ranges }
        guard !audio.ranges.isEmpty else { return video.ranges }
        var result: [ClosedRange<Double>] = []
        var i = 0
        var j = 0
        while i < audio.ranges.count && j < video.ranges.count {
            let a = audio.ranges[i]
            let v = video.ranges[j]
            let start = max(a.lowerBound, v.lowerBound)
            var finish = min(a.upperBound, v.upperBound)
            if ended && i == audio.ranges.count - 1 && j == video.ranges.count - 1 {
                finish = max(a.upperBound, v.upperBound)
            }
            if start <= finish { result.append(start...finish) }
            if a.upperBound <= v.upperBound { i += 1 } else { j += 1 }
        }
        return result
    }

    func append(_ samples: [CMSampleBuffer]) throws {
        guard !samples.isEmpty else { return }
        try serialized {
            guard !stopped else { throw CancellationError() }
            guard !ended else { throw Failure.ended }
            for sample in samples {
                guard let format = sample.formatDescription else { throw Failure.unsupportedFormat }
                switch CMFormatDescriptionGetMediaType(format) {
                case kCMMediaType_Audio: audio.append(sample)
                case kCMMediaType_Video:
                    video.append(sample)
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                    size = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
                default: throw Failure.unsupportedFormat
                }
            }
            audio.updateRangesIfNeeded()
            video.updateRangesIfNeeded()
            end = max(end ?? 0, lastSampleEnd)
            announceMetadata()
            service()
        }
    }

    private var lastSampleEnd: Double {
        max(audio.ranges.last?.upperBound ?? 0, video.ranges.last?.upperBound ?? 0)
    }

    private func announceMetadata() {
        guard !missingTrack, !audio.samples.isEmpty || !video.samples.isEmpty else { return }
        let current = Metadata(duration: end, size: size, hasAudio: !audio.samples.isEmpty)
        guard current != metadata else { return }
        metadata = current
        notify(.ready(duration: end, naturalSize: size, hasAudio: current.hasAudio))
    }

    func setDuration(_ duration: Double) {
        guard duration >= 0 else { return }
        serialized {
            end = duration
            announceMetadata()
        }
    }

    func endOfStream() {
        serialized {
            ended = true
            if lastSampleEnd > 0 { end = lastSampleEnd }
            announceMetadata()
            service()
        }
    }

    func resetEndOfStream() { serialized { ended = false } }

    func remove(_ range: Range<Double>, stream: Stream) {
        serialized {
            guard !stopped, !range.isEmpty else { return }
            switch stream {
            case .audio:
                audioRenderer.flush()
                audio.remove(range, at: currentTime, video: false)
            case .video:
                // Rebuild from the preceding keyframe when the remaining
                // SourceBuffer data starts before the current position.
                // Those decoded prerequisite pictures are preroll, not drops.
                dropCountingStart = currentTime
                resetDecoder()
                video.remove(range, at: currentTime, video: true)
            }
            service()
        }
    }

    @discardableResult
    func play() -> Bool {
        serialized {
            guard !stopped, metadata != nil else { return false }
            wantsPlay = true
            service()
            return true
        }
    }

    func pause() {
        serialized {
            guard !stopped, wantsPlay else { return }
            wantsPlay = false
            if running { bufferBoundary = nil }
            running = false
            synchronizer.rate = 0
            notify(.paused)
        }
    }

    func seek(to seconds: Double) {
        serialized {
            guard !stopped, seconds.isFinite else { return }
            let target = max(0, seconds)
            dropCountingStart = target
            running = false
            // Test the requested sample time before the native clock rounds it.
            bufferBoundary = target
            holdClock(at: target)
            audioRenderer.flush()
            resetDecoder()
            audio.seek(to: target, video: false)
            video.seek(to: target, video: true)
            service()
            notify(.seeked)
        }
    }

    private func holdClock(at seconds: Double) {
        // A sample can start between clock ticks. Rounding down puts the
        // first clock reading outside the range we just started playing.
        var time = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
        if time.seconds < seconds {
            time = time + CMTime(value: 1, timescale: time.timescale)
        }
        synchronizer.setRate(0, time: time)
    }

    func stop() {
        serialized {
            guard !stopped else { return }
            stopped = true
            running = false
            wantsPlay = false
            if let observer { synchronizer.removeTimeObserver(observer) }
            observer = nil
            synchronizer.rate = 0
            audioRenderer.flush()
            synchronizer.removeRenderer(audioRenderer, at: .invalid, completionHandler: nil)
            resetDecoder()
            audio = Track()
            video = Track()
        }
    }

    private func service() {
        guard !stopped else { return }
        var time = currentTime
        // A delayed periodic callback must not skip over a gap. While stalled,
        // compare against the original sample time even if the clock rounded it.
        if let bufferBoundary {
            time = running ? min(time, bufferBoundary) : bufferBoundary
        }
        let ranges = playableRanges()
        if wantsPlay, time == 0, let start = ranges.first?.lowerBound, start > 0 {
            holdClock(at: start)
            time = start
        }

        while wantsPlay, let sample = audio.firstPending, audioRenderer.isReadyForMoreMediaData {
            audioRenderer.enqueue(sample)
            audio.next += 1
        }
        while let sample = video.firstPending {
            // A reordered picture may be needed before its presentation time.
            let decodeTime =
                sample.decodeTimeStamp.isNumeric ? sample.decodeTimeStamp : sample.presentationTimeStamp
            // Short samples can span less than one feed callback interval.
            // Have the next interval decoded before the compositor polls it.
            let lead = max(sample.duration.seconds, 1.0 / Double(VideoPlaybackFrame.pollRate))
            guard decodeTime.seconds <= time + lead else { break }
            video.next += 1
            decode(sample)
        }
        if let decoder, ended, video.firstPending == nil {
            VTDecompressionSessionFinishDelayedFrames(decoder)
        }
        // Keep only the newest due picture while occluded, plus pictures
        // waiting for their presentation time. A hidden tab cannot accumulate
        // an entire movie's worth of decoded buffers.
        frames.withLock { _ = $0.latestDue(at: time, consume: false) }
        guard wantsPlay else { return }
        if ended, let end, time >= end {
            running = false
            bufferBoundary = nil
            wantsPlay = false
            holdClock(at: end)
            notify(.ended)
            return
        }
        if let available = ranges.first(where: { $0.lowerBound <= time && time < $0.upperBound }) {
            bufferBoundary = available.upperBound
            guard !running else { return }
            running = true
            synchronizer.rate = Float(rate)
            notify(.playing)
        } else if running {
            running = false
            bufferBoundary = time
            holdClock(at: time)
            notify(.waiting)
        }
    }

    func copyFrame() -> VideoPlaybackFrame? {
        let time = currentTime
        let frame = frames.withLock { $0.latestDue(at: time, consume: true) }
        guard let frame else { return nil }
        return VideoPlaybackFrame(
            buffer: frame.buffer,
            imageContext: imageContext,
            presentationTime: frame.time
        )
    }

    private func resetDecoder() {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        frames.withLock { $0.reset() }
    }

    private static func isSync(_ sample: CMSampleBuffer) -> Bool {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [NSDictionary],
            let attachment = attachments.first
        else { return true }
        return (attachment[kCMSampleAttachmentKey_NotSync] as? NSNumber)?.boolValue != true
    }

    private func decode(_ sample: CMSampleBuffer) {
        guard let format = sample.formatDescription else { return }
        if let decoder, !VTDecompressionSessionCanAcceptFormatDescription(decoder, formatDescription: format)
        {
            resetDecoder()
        }
        if decoder == nil {
            let attributes =
                [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferMetalCompatibilityKey: true,
                ] as CFDictionary
            guard
                VTDecompressionSessionCreate(
                    allocator: nil,
                    formatDescription: format,
                    decoderSpecification: nil,
                    imageBufferAttributes: attributes,
                    outputCallback: nil,
                    decompressionSessionOut: &decoder
                ) == noErr
            else {
                notify(.failed)
                return
            }
        }
        guard let decoder else { return }
        let dropCountingStart = dropCountingStart
        let generation = frames.withLock { $0.generation }
        let status = VTDecompressionSessionDecodeFrame(
            decoder,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: nil
        ) { [weak self] status, _, image, presentation, _ in
            guard let self else { return }
            guard status == noErr, let image else {
                notify(.failed)
                return
            }
            frames.withLock { frames in
                guard frames.generation == generation else { return }
                let time = presentation.seconds
                let index = frames.pending.firstIndex { $0.time > time } ?? frames.pending.endIndex
                let countsAsDrop = dropCountingStart.map { time >= $0 } ?? true
                frames.pending.insert(
                    Frame(time: time, buffer: image, countsAsDrop: countsAsDrop),
                    at: index
                )
            }
        }
        if status != noErr { notify(.failed) }
    }
}
