import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// A native clock and render queue for compressed samples supplied by one or
/// more MediaSource buffers. It owns no network or parsing state. SourceBuffer
/// serializes calls to `append`, so audio and video samples may arrive in any
/// order and each renderer retains its own presentation queue.
final class SegmentPlayback: NSObject, VideoPlayback, @unchecked Sendable {
    enum Stream: Sendable { case audio, video }

    enum Failure: Error {
        case ended
        case unsupportedFormat
        case rendererFailed
    }

    private struct State: @unchecked Sendable {
        var stopped = false
        var ended = false
        var lastReady: MediaMetadata?
        var notifiedEnded = false
        var requestedPlay = false
        var playing = false
        var rate = 1.0
        var duration: Double?
        var naturalSize = CGSize.zero
        var hasAudio = false
        var hasVideo = false
        var audioFinished = false
        var videoFinished = false
        var audioDemandPending = false
        var videoDemandPending = false
        var audioPending: [CMSampleBuffer] = []
        var videoPending: [CMSampleBuffer] = []
        var videoDecodePending: [CMSampleBuffer] = []
        var audioSamples: [CMSampleBuffer] = []
        var videoSamples: [CMSampleBuffer] = []
        var decoder: VTDecompressionSession?
        var decoded: [DecodedFrame] = []
        var deliveredPresentation: Double?
    }

    private struct DecodedFrame: @unchecked Sendable {
        let presentation: Double
        let pixelBuffer: CVPixelBuffer
    }

    private struct MediaMetadata: Equatable, Sendable {
        let duration: Double?
        let naturalSize: CGSize
        let hasAudio: Bool
    }

    private let notify: @Sendable (VideoOutputEvent) -> Void
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let videoRenderer = AVSampleBufferVideoRenderer()
    private let feedQueue = DispatchQueue(label: "browser.segment-playback.feed")
    private let rendererLock = NSLock()
    private let state = Mutex(State())
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var periodicObserver: Any?

    init(notify: @escaping @Sendable (VideoOutputEvent) -> Void) {
        self.notify = notify
        super.init()
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.addRenderer(audioRenderer)
        synchronizer.addRenderer(videoRenderer)
        periodicObserver = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 60),
            queue: feedQueue
        ) { [weak self] _ in self?.serviceClock() }
    }

    deinit { stop() }

    var duration: Double? { state.withLock { $0.duration } }

    var currentTime: Double {
        guard !isStopped else { return 0 }
        return Self.seconds(synchronizer.currentTime()) ?? 0
    }

    var muted: Bool {
        get {
            rendererLock.lock()
            defer { rendererLock.unlock() }
            return audioRenderer.isMuted
        }
        set {
            guard !isStopped else { return }
            rendererLock.lock()
            audioRenderer.isMuted = newValue
            rendererLock.unlock()
        }
    }

    var volume: Double {
        get {
            rendererLock.lock()
            defer { rendererLock.unlock() }
            return Double(audioRenderer.volume)
        }
        set {
            guard !isStopped else { return }
            rendererLock.lock()
            audioRenderer.volume = Float(min(1, max(0, newValue)))
            rendererLock.unlock()
        }
    }

    var playbackRate: Double {
        get { state.withLock { $0.rate } }
        set {
            let rate = state.withLock { state -> Double? in
                guard !state.stopped else { return nil }
                state.rate = newValue.isFinite ? max(0, newValue) : 1
                return state.playing ? state.rate : nil
            }
            guard let rate else { return }
            rendererLock.lock()
            synchronizer.rate = Float(rate)
            rendererLock.unlock()
        }
    }

    var buffered: [ClosedRange<Double>] {
        let ranges = state.withLock { state in
            (state.audioSamples + state.videoSamples).compactMap(Self.range(for:))
        }
        return Self.merged(ranges)
    }

    func buffered(for stream: Stream) -> [ClosedRange<Double>] {
        let ranges = state.withLock { state in
            switch stream {
            case .audio: state.audioSamples.compactMap(Self.range(for:))
            case .video: state.videoSamples.compactMap(Self.range(for:))
            }
        }
        return Self.merged(ranges)
    }

    var playing: Bool { state.withLock { !$0.stopped && $0.playing } }

    var frameSource: @Sendable () -> CGImage? {
        { [weak self] in self?.copyFrame() }
    }

    /// Enqueue samples from either SourceBuffer. The native renderers preserve
    /// the common media timeline established by their CMSampleBuffer PTS values.
    func append(_ samples: [CMSampleBuffer]) throws {
        guard !samples.isEmpty else { return }
        var ready: VideoOutputEvent?
        try state.withLock { state in
            guard !state.stopped else { throw CancellationError() }
            guard !state.ended else { throw Failure.ended }
            for sample in samples {
                guard let format = CMSampleBufferGetFormatDescription(sample) else {
                    throw Failure.unsupportedFormat
                }
                switch CMFormatDescriptionGetMediaType(format) {
                case kCMMediaType_Audio:
                    state.hasAudio = true
                    state.audioSamples.append(sample)
                    state.audioPending.append(sample)
                case kCMMediaType_Video:
                    state.hasVideo = true
                    state.videoSamples.append(sample)
                    state.videoPending.append(sample)
                    state.videoDecodePending.append(sample)
                    if state.naturalSize == .zero {
                        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                        state.naturalSize = CGSize(
                            width: CGFloat(dimensions.width),
                            height: CGFloat(dimensions.height)
                        )
                    }
                default:
                    throw Failure.unsupportedFormat
                }
                if let end = Self.range(for: sample)?.upperBound {
                    state.duration = max(state.duration ?? 0, end)
                }
            }
            let metadata = MediaMetadata(
                duration: state.duration,
                naturalSize: state.naturalSize,
                hasAudio: state.hasAudio
            )
            if state.lastReady != metadata {
                state.lastReady = metadata
                ready = .ready(
                    duration: metadata.duration,
                    naturalSize: metadata.naturalSize,
                    hasAudio: metadata.hasAudio
                )
            }
        }
        if let ready { notify(ready) }
        decodeDueFrames(at: currentTime)
        pump()
        updatePlaybackState()
    }

    func setDuration(_ duration: Double) {
        guard duration.isFinite, duration >= 0 else { return }
        state.withLock { state in
            guard !state.stopped else { return }
            state.duration = duration
        }
        announceMetadataIfChanged()
    }

    func endOfStream() {
        state.withLock { state in
            guard !state.stopped else { return }
            state.ended = true
        }
        pump()
        updatePlaybackState()
        finishIfNeeded()
    }

    /// A MediaSource append after `endOfStream()` reopens the source while
    /// retaining decoded media already buffered before the new append.
    func resetEndOfStream() {
        state.withLock { state in
            guard !state.stopped else { return }
            state.ended = false
            state.notifiedEnded = false
            state.audioFinished = false
            state.videoFinished = false
        }
    }

    /// Removes retained and not-yet-rendered source-buffer data. Renderers
    /// cannot remove arbitrary already-decoded samples, so this flushes their
    /// queues and lets a subsequent append establish a decodable keyframe.
    func remove(_ range: Range<Double>) {
        guard range.lowerBound.isFinite, range.upperBound.isFinite, !range.isEmpty else { return }
        let resumeAt = currentTime
        state.withLock { state in
            guard !state.stopped else { return }
            state.audioSamples.removeAll { Self.overlaps($0, range) }
            state.videoSamples.removeAll { Self.overlaps($0, range) }
            state.audioPending.removeAll { Self.overlaps($0, range) }
            state.videoPending.removeAll { Self.overlaps($0, range) }
            state.videoDecodePending.removeAll { Self.overlaps($0, range) }
            state.audioFinished = false
            state.videoFinished = false
        }
        flush(at: resumeAt)
        pump()
        updatePlaybackState()
    }

    func remove(_ range: Range<Double>, stream: Stream) {
        guard range.lowerBound.isFinite, range.upperBound.isFinite, !range.isEmpty else { return }
        let resumeAt = currentTime
        let needsVideoReset = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            switch stream {
            case .audio:
                state.audioSamples.removeAll { Self.overlaps($0, range) }
                state.audioPending = state.audioSamples.filter { Self.ends(atOrAfter: $0, resumeAt) }
                state.audioFinished = false
                return false
            case .video:
                state.videoSamples.removeAll { Self.overlaps($0, range) }
                state.videoPending = Self.videoSamples(forSeek: state.videoSamples, at: resumeAt)
                state.videoDecodePending = state.videoPending
                state.videoFinished = false
                return true
            }
        }
        rendererLock.lock()
        switch stream {
        case .audio: audioRenderer.flush()
        case .video: videoRenderer.flush()
        }
        rendererLock.unlock()
        if needsVideoReset { resetDecoder() }
        pump()
        updatePlaybackState()
    }

    @discardableResult
    func play() -> Bool {
        let hasMedia = state.withLock { state -> Bool in
            guard !state.stopped, state.hasAudio || state.hasVideo else { return false }
            state.requestedPlay = true
            state.notifiedEnded = false
            return true
        }
        guard hasMedia else { return false }
        pump()
        updatePlaybackState()
        return true
    }

    func pause() {
        let changed = state.withLock { state -> Bool in
            guard !state.stopped, state.playing || state.requestedPlay else { return false }
            state.requestedPlay = false
            state.playing = false
            return true
        }
        guard changed else { return }
        rendererLock.lock()
        synchronizer.rate = 0
        rendererLock.unlock()
        notify(.paused)
    }

    /// A SourceBuffer seeking path flushes stale decoder input and supplies a
    /// sync sample at the new position. Retaining media ranges allows an
    /// already-buffered seek to resume when that sync sample is available.
    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        _ = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.audioPending = state.audioSamples.filter { Self.ends(atOrAfter: $0, target) }
            state.videoPending = Self.videoSamples(forSeek: state.videoSamples, at: target)
            state.videoDecodePending = state.videoPending
            state.audioFinished = false
            state.videoFinished = false
            state.playing = false
            return true
        }
        rendererLock.lock()
        audioRenderer.flush()
        videoRenderer.flush()
        synchronizer.setRate(0, time: CMTime(seconds: target, preferredTimescale: 60_000))
        rendererLock.unlock()
        pump()
        updatePlaybackState()
        notify(.seeked)
    }

    /// A VideoToolbox decode tap follows the same compressed H.264 samples as
    /// the native renderer. It keeps timestamped decoded buffers until the
    /// compositor crosses their presentation time, so a buffer decoded early
    /// never appears before the synchronizer's media clock reaches it.
    func copyFrame() -> CGImage? {
        let time = currentTime
        let pixel = state.withLock { state -> CVPixelBuffer? in
            guard !state.stopped else { return nil }
            let ready = state.decoded.enumerated().filter { $0.element.presentation <= time }
            guard let selection = ready.max(by: { $0.element.presentation < $1.element.presentation }) else {
                return nil
            }
            let frame = selection.element
            guard state.deliveredPresentation != frame.presentation else { return nil }
            state.decoded.removeAll { $0.presentation <= frame.presentation }
            state.deliveredPresentation = frame.presentation
            return frame.pixelBuffer
        }
        guard let pixel else { return nil }
        let image = CIImage(cvPixelBuffer: pixel)
        return imageContext.createCGImage(image, from: image.extent.integral)
    }

    func stop() {
        let release = state.withLock { state -> (observer: Any?, decoder: VTDecompressionSession?)? in
            guard !state.stopped else { return nil }
            state.stopped = true
            state.requestedPlay = false
            state.playing = false
            state.audioPending.removeAll()
            state.videoPending.removeAll()
            state.videoDecodePending.removeAll()
            state.audioSamples.removeAll()
            state.videoSamples.removeAll()
            let decoder = state.decoder
            state.decoder = nil
            state.decoded.removeAll()
            let observer = periodicObserver
            periodicObserver = nil
            return (observer, decoder)
        }
        guard let release else { return }
        if let decoder = release.decoder { VTDecompressionSessionInvalidate(decoder) }
        rendererLock.lock()
        synchronizer.rate = 0
        audioRenderer.stopRequestingMediaData()
        videoRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        videoRenderer.flush()
        synchronizer.removeRenderer(audioRenderer, at: .invalid, completionHandler: nil)
        synchronizer.removeRenderer(videoRenderer, at: .invalid, completionHandler: nil)
        rendererLock.unlock()
        if let observer = release.observer { synchronizer.removeTimeObserver(observer) }
    }

    private var isStopped: Bool { state.withLock { $0.stopped } }

    private func pump() {
        guard !isStopped else { return }
        rendererLock.lock()
        while audioRenderer.isReadyForMoreMediaData,
            let sample = state.withLock({ state -> CMSampleBuffer? in
                guard !state.stopped, !state.audioPending.isEmpty else { return nil }
                return state.audioPending.removeFirst()
            })
        {
            audioRenderer.enqueue(sample)
        }
        while videoRenderer.isReadyForMoreMediaData,
            let sample = state.withLock({ state -> CMSampleBuffer? in
                guard !state.stopped, !state.videoPending.isEmpty else { return nil }
                return state.videoPending.removeFirst()
            })
        {
            videoRenderer.enqueue(sample)
        }
        _ = markFinishedIfDrained()
        let demand = state.withLock { state -> (audio: Bool, video: Bool) in
            guard !state.stopped else { return (false, false) }
            let audio =
                !state.audioPending.isEmpty && !audioRenderer.isReadyForMoreMediaData
                && !state.audioDemandPending
            let video =
                !state.videoPending.isEmpty && !videoRenderer.isReadyForMoreMediaData
                && !state.videoDemandPending
            if audio { state.audioDemandPending = true }
            if video { state.videoDemandPending = true }
            return (audio, video)
        }
        rendererLock.unlock()
        if demand.audio { requestAudioDemand() }
        if demand.video { requestVideoDemand() }
    }

    @discardableResult
    private func markFinishedIfDrained() -> Bool {
        let finished = state.withLock { state -> (audio: Bool, video: Bool) in
            guard state.ended else { return (false, false) }
            let audio = state.hasAudio && state.audioPending.isEmpty && !state.audioFinished
            let video = state.hasVideo && state.videoPending.isEmpty && !state.videoFinished
            if audio { state.audioFinished = true }
            if video { state.videoFinished = true }
            return (audio, video)
        }
        return finished.video
    }

    private func requestAudioDemand() {
        audioRenderer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
            self?.state.withLock { $0.audioDemandPending = false }
            self?.pump()
            self?.updatePlaybackState()
        }
    }

    private func requestVideoDemand() {
        videoRenderer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
            self?.state.withLock { $0.videoDemandPending = false }
            self?.pump()
            self?.updatePlaybackState()
        }
    }

    private func serviceClock() {
        decodeDueFrames(at: currentTime)
        pump()
        updatePlaybackState()
        finishIfNeeded()
    }

    private func decodeDueFrames(at time: Double) {
        while let sample = state.withLock({ state -> CMSampleBuffer? in
            guard !state.stopped, let first = state.videoDecodePending.first,
                let range = Self.range(for: first)
            else { return nil }
            // One intrinsic frame duration keeps the decoder ahead without
            // turning an arbitrary source-buffer append into decoded frames.
            let lead = max(0, range.upperBound - range.lowerBound)
            guard range.lowerBound <= time + lead else { return nil }
            return state.videoDecodePending.removeFirst()
        }) {
            decode(sample)
        }
    }

    private func updatePlaybackState() {
        let time = currentTime
        enum Change {
            case none
            case playing(Double)
            case waiting
        }
        let change = state.withLock { state -> Change in
            guard !state.stopped, state.requestedPlay else { return .none }
            let samples = state.audioSamples + state.videoSamples
            let hasCurrentData = samples.contains { Self.range(for: $0)?.contains(time) == true }
            if hasCurrentData, !state.playing {
                state.playing = true
                return .playing(state.rate)
            }
            if !hasCurrentData, state.playing {
                state.playing = false
                return .waiting
            }
            return .none
        }
        switch change {
        case .none:
            break
        case .playing(let rate):
            rendererLock.lock()
            synchronizer.rate = Float(rate)
            rendererLock.unlock()
            notify(.playing)
        case .waiting:
            rendererLock.lock()
            synchronizer.rate = 0
            rendererLock.unlock()
            notify(.waiting)
        }
    }

    private func announceMetadataIfChanged() {
        let event = state.withLock { state -> VideoOutputEvent? in
            guard !state.stopped, state.hasAudio || state.hasVideo else { return nil }
            let metadata = MediaMetadata(
                duration: state.duration,
                naturalSize: state.naturalSize,
                hasAudio: state.hasAudio
            )
            guard state.lastReady != metadata else { return nil }
            state.lastReady = metadata
            return .ready(
                duration: metadata.duration,
                naturalSize: metadata.naturalSize,
                hasAudio: metadata.hasAudio
            )
        }
        if let event { notify(event) }
    }

    private func finishIfNeeded() {
        let shouldNotify = state.withLock { state -> Bool in
            guard state.ended, !state.notifiedEnded,
                let duration = state.duration,
                state.audioFinished || !state.hasAudio, state.videoFinished || !state.hasVideo,
                (Self.seconds(synchronizer.currentTime()) ?? 0) >= duration
            else { return false }
            state.notifiedEnded = true
            state.playing = false
            return true
        }
        guard shouldNotify else { return }
        rendererLock.lock()
        synchronizer.rate = 0
        rendererLock.unlock()
        notify(.ended)
    }

    private func flush(at time: Double) {
        resetDecoder()
        rendererLock.lock()
        audioRenderer.flush()
        videoRenderer.flush()
        synchronizer.setRate(0, time: CMTime(seconds: time, preferredTimescale: 60_000))
        rendererLock.unlock()
    }

    private func resetDecoder() {
        let decoder = state.withLock { state -> VTDecompressionSession? in
            let decoder = state.decoder
            state.decoder = nil
            state.decoded.removeAll()
            state.deliveredPresentation = nil
            return decoder
        }
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
    }

    private static func range(for sample: CMSampleBuffer) -> ClosedRange<Double>? {
        guard let start = seconds(CMSampleBufferGetOutputPresentationTimeStamp(sample)) else { return nil }
        let duration = seconds(CMSampleBufferGetOutputDuration(sample)) ?? 0
        return start...max(start, start + duration)
    }

    private static func overlaps(_ sample: CMSampleBuffer, _ target: Range<Double>) -> Bool {
        guard let range = range(for: sample) else { return false }
        return range.lowerBound < target.upperBound && range.upperBound > target.lowerBound
    }

    private static func ends(atOrAfter sample: CMSampleBuffer, _ time: Double) -> Bool {
        guard let range = range(for: sample) else { return false }
        return range.upperBound >= time
    }

    private static func videoSamples(forSeek samples: [CMSampleBuffer], at time: Double) -> [CMSampleBuffer] {
        let start =
            samples.lastIndex {
                guard let presentation = seconds(CMSampleBufferGetOutputPresentationTimeStamp($0)) else {
                    return false
                }
                return presentation <= time && isSync($0)
            } ?? samples.firstIndex { ends(atOrAfter: $0, time) } ?? samples.endIndex
        return Array(samples[start...])
    }

    private static func isSync(_ sample: CMSampleBuffer) -> Bool {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [NSDictionary],
            let attachment = attachments.first
        else { return true }
        return (attachment[kCMSampleAttachmentKey_NotSync] as? NSNumber)?.boolValue != true
    }

    private static func merged(_ ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        return sorted.reduce(into: []) { result, next in
            guard let last = result.last, next.lowerBound > last.upperBound else {
                if let last = result.last {
                    result[result.count - 1] = last.lowerBound...max(last.upperBound, next.upperBound)
                } else {
                    result.append(next)
                }
                return
            }
            result.append(next)
        }
    }

    private static func seconds(_ time: CMTime) -> Double? {
        let value = time.seconds
        return value.isFinite && value >= 0 ? value : nil
    }

    private func decode(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
            CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video
        else { return }
        let decoder = state.withLock { state -> VTDecompressionSession? in
            guard !state.stopped else { return nil }
            if let decoder = state.decoder { return decoder }
            var session: VTDecompressionSession?
            let attributes: CFDictionary =
                [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferMetalCompatibilityKey: true,
                ] as CFDictionary
            var callback = VTDecompressionOutputCallbackRecord(
                decompressionOutputCallback: Self.didDecode,
                decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            guard
                VTDecompressionSessionCreate(
                    allocator: nil,
                    formatDescription: format,
                    decoderSpecification: nil,
                    imageBufferAttributes: attributes,
                    outputCallback: &callback,
                    decompressionSessionOut: &session
                ) == noErr
            else { return nil }
            state.decoder = session
            return session
        }
        guard let decoder else { return }
        var flags = VTDecodeInfoFlags()
        if VTDecompressionSessionDecodeFrame(
            decoder,
            sampleBuffer: sample,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: &flags
        ) != noErr {
            notify(.failed)
        }
    }

    private func finishDecoder() {
        let decoder = state.withLock { $0.decoder }
        guard let decoder else { return }
        let status = VTDecompressionSessionFinishDelayedFrames(decoder)
        if status != noErr { notify(.failed) }
    }

    private static let didDecode: VTDecompressionOutputCallback = {
        refcon,
        _,
        status,
        _,
        image,
        presentation,
        _ in
        guard let refcon else { return }
        let playback = Unmanaged<SegmentPlayback>.fromOpaque(refcon).takeUnretainedValue()
        guard status == noErr, let image, let presentation = SegmentPlayback.seconds(presentation) else {
            playback.notify(.failed)
            return
        }
        playback.didDecode(image, presentation: presentation)
    }

    private func didDecode(_ image: CVImageBuffer, presentation: Double) {
        let pixelBuffer: CVPixelBuffer = image
        state.withLock { state in
            guard !state.stopped else { return }
            state.decoded.append(DecodedFrame(presentation: presentation, pixelBuffer: pixelBuffer))
            state.decoded.sort { $0.presentation < $1.presentation }
        }
    }
}
