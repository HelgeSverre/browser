import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import QuartzCore
import Synchronization

/// State changes produced by the native media clock. The document layer maps
/// these to HTML media events on its own executor.
enum VideoOutputEvent: Sendable {
    case ready(duration: Double?, naturalSize: CGSize, hasAudio: Bool)
    case playing
    case waiting
    case paused
    case ended
    case seeked
    case failed
}

/// Running counts of pictures that did not reach the compositor. Only
/// pictures that missed a display opportunity count as dropped.
struct VideoFrameCounts: Sendable {
    var dropped: UInt64 = 0
    var coalesced: UInt64 = 0
}

/// A decoded picture together with the media timestamp selected by the native
/// output for presentation. Native polling can account for a picture before
/// the retained paint list needs its bitmap, so conversion stays on demand.
struct VideoPlaybackFrame: @unchecked Sendable {
    /// The fallback document poll and the sample-buffer feed share this clock.
    static let pollRate: Int32 = 60

    let presentationTime: Double
    private enum Source {
        case image(CGImage)
        case buffer(CVPixelBuffer, CIContext)
    }

    private let source: Source

    init(image: CGImage, presentationTime: Double) {
        self.presentationTime = presentationTime
        source = .image(image)
    }

    init(buffer: CVPixelBuffer, imageContext: CIContext, presentationTime: Double) {
        self.presentationTime = presentationTime
        source = .buffer(buffer, imageContext)
    }

    func renderedImage() -> CGImage? {
        switch source {
        case .image(let image):
            return image
        case .buffer(let buffer, let imageContext):
            let image = CIImage(cvPixelBuffer: buffer)
            let extent = image.extent.integral
            guard !extent.isEmpty else { return nil }
            return imageContext.createCGImage(image, from: extent)
        }
    }
}

/// The subset of native playback consumed by the document media state.
protocol VideoPlayback: AnyObject {
    var duration: Double? { get }
    var currentTime: Double { get }
    var muted: Bool { get set }
    var volume: Double { get set }
    var playbackRate: Double { get set }
    var buffered: [ClosedRange<Double>] { get }
    var playing: Bool { get }
    var playbackStateSource: @Sendable () -> Bool { get }
    var frameSource: @Sendable () -> VideoPlaybackFrame? { get }
    /// Nil means the native pipeline does not expose a reliable drop counter.
    var frameCountsSource: @Sendable () -> VideoFrameCounts? { get }

    /// A nil route asks macOS to use the current default output device.
    func setOutputDevice(_ routingID: String?) throws
    @discardableResult
    func play() -> Bool
    func pause()
    func stop()
    func seek(to seconds: Double)
    /// Returns a decoded picture only when the item has reached a newer frame.
    func copyFrame() -> VideoPlaybackFrame?
}

/// A native player for a resource whose loader has already applied the
/// document's URL and response policy.
///
/// AVPlayer supplies a common media clock for audio and video. A video-output
/// pixel buffer is only converted after its presentation time changes. The
/// mutex serializes sampling, teardown and AVFoundation callbacks, so a paint
/// caller never races a navigation that disposes its media element.
final class VideoOutput: NSObject, VideoPlayback, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var stopped = false
        var requestedPlay = false
        var playbackRate = 1.0
        var lastFrameTime = CMTime.invalid
        var observations: [NSKeyValueObservation] = []
        var notificationTokens: [NSObjectProtocol] = []
    }

    /// Kept alive for the lifetime of the item because it owns its resource
    /// loader delegate and therefore the policy-enforced stream.
    private let resource: VideoResource
    private let notify: @Sendable (VideoOutputEvent) -> Void
    private let item: AVPlayerItem
    private let frameOutput: AVPlayerItemVideoOutput
    private let player: AVPlayer
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private let state = Mutex(State())

    init(resource: VideoResource, notify: @escaping @Sendable (VideoOutputEvent) -> Void) {
        self.resource = resource
        self.notify = notify
        frameOutput = AVPlayerItemVideoOutput(
            pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
        )
        item = AVPlayerItem(asset: resource.asset)
        item.add(frameOutput)
        player = AVPlayer(playerItem: item)
        super.init()
        installObservers()
    }

    deinit { stop() }

    var duration: Double? {
        guard !isStopped else { return nil }
        return usableSeconds(item.duration)
    }

    var currentTime: Double {
        guard !isStopped else { return 0 }
        return usableSeconds(item.currentTime()) ?? 0
    }

    var muted: Bool {
        get { isStopped ? true : player.isMuted }
        set {
            guard !isStopped else { return }
            player.isMuted = newValue
        }
    }

    var volume: Double {
        get { isStopped ? 0 : Double(player.volume) }
        set {
            guard !isStopped else { return }
            player.volume = Float(newValue.clamped(to: 0...1))
        }
    }

    var playbackRate: Double {
        get { state.withLock { $0.playbackRate } }
        set {
            let rate = state.withLock { state -> Double? in
                guard !state.stopped else { return nil }
                guard Float(newValue).isFinite, newValue >= 0 else { return nil }
                state.playbackRate = newValue
                return state.requestedPlay ? state.playbackRate : nil
            }
            guard let rate else { return }
            player.rate = Float(rate)
        }
    }

    var buffered: [ClosedRange<Double>] {
        guard !isStopped else { return [] }
        return item.loadedTimeRanges.compactMap { rangeValue in
            let range = rangeValue.timeRangeValue
            guard let lower = usableSeconds(range.start), let duration = usableSeconds(range.duration) else {
                return nil
            }
            return lower...(lower + duration)
        }
    }

    var playing: Bool { !isStopped && player.timeControlStatus == .playing }

    var playbackStateSource: @Sendable () -> Bool { { [weak self] in self?.playing ?? false } }

    var frameSource: @Sendable () -> VideoPlaybackFrame? {
        { [weak self] in self?.copyFrame() }
    }

    var frameCountsSource: @Sendable () -> VideoFrameCounts? {
        { [weak self] in
            guard let self, !self.isStopped,
                let count = self.item.accessLog()?.events.reversed().first(where: {
                    $0.numberOfDroppedVideoFrames >= 0
                })?.numberOfDroppedVideoFrames
            else { return nil }
            return VideoFrameCounts(dropped: UInt64(count))
        }
    }

    func setOutputDevice(_ routingID: String?) throws {
        player.audioOutputDeviceUniqueID = routingID
        guard routingID == nil || player.audioOutputDeviceUniqueID == routingID else {
            throw ScriptAudioOutputError.notReadable
        }
    }

    @discardableResult
    func play() -> Bool {
        let rate = state.withLock { state -> Double? in
            guard !state.stopped else { return nil }
            state.requestedPlay = true
            return state.playbackRate
        }
        guard let rate, item.status != .failed else { return false }
        player.playImmediately(atRate: Float(rate))
        return true
    }

    func pause() {
        state.withLock { $0.requestedPlay = false }
        guard !isStopped else { return }
        player.pause()
    }

    func seek(to seconds: Double) {
        let shouldSeek = state.withLock { state in
            guard !state.stopped else { return false }
            state.lastFrameTime = .invalid
            return true
        }
        guard shouldSeek else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 60_000)
        item.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished, let self, !self.isStopped else { return }
            self.notify(.seeked)
        }
    }

    /// A caller may reuse its prior image when this returns nil. This keeps
    /// repainting an unchanged frame from allocating another CGImage.
    func copyFrame() -> VideoPlaybackFrame? {
        state.withLock { state in
            guard !state.stopped else { return nil }
            // Item time is mapped from the compositor's host clock, rather
            // than sampled from the player's last state update. This avoids a
            // frame of drift when rendering happens between player callbacks.
            let time = frameOutput.itemTime(forHostTime: CACurrentMediaTime())
            guard time.isValid, frameOutput.hasNewPixelBuffer(forItemTime: time) else { return nil }
            var displayTime = CMTime.invalid
            guard
                let buffer = frameOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime),
                CMTimeCompare(displayTime, state.lastFrameTime) != 0
            else { return nil }
            guard let presentationTime = usableSeconds(displayTime) else { return nil }
            state.lastFrameTime = displayTime
            return VideoPlaybackFrame(
                buffer: buffer,
                imageContext: imageContext,
                presentationTime: presentationTime
            )
        }
    }

    func stop() {
        let retained = state.withLock {
            state -> (observations: [NSKeyValueObservation], tokens: [NSObjectProtocol])? in
            guard !state.stopped else { return nil }
            state.stopped = true
            let retained = (state.observations, state.notificationTokens)
            state.observations.removeAll()
            state.notificationTokens.removeAll()
            return retained
        }
        guard let retained else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        for token in retained.tokens { NotificationCenter.default.removeObserver(token) }
        _ = retained.observations
    }

    private var isStopped: Bool { state.withLock { $0.stopped } }

    private func installObservers() {
        let status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard let self, !self.isStopped else { return }
            switch item.status {
            case .readyToPlay:
                Task { [weak self] in
                    guard let self else { return }
                    let tracks = try? await resource.asset.loadTracks(withMediaType: .audio)
                    guard !isStopped else { return }
                    notify(
                        .ready(
                            duration: duration,
                            naturalSize: self.item.presentationSize,
                            hasAudio: tracks?.isEmpty == false
                        )
                    )
                }
            case .failed:
                self.notify(.failed)
            case .unknown:
                break
            @unknown default:
                self.notify(.failed)
            }
        }
        let timeControl = player.observe(\.timeControlStatus, options: [.initial, .new]) {
            [weak self] player, _ in
            guard let self, !self.isStopped else { return }
            switch player.timeControlStatus {
            case .playing: self.notify(.playing)
            case .waitingToPlayAtSpecifiedRate: self.notify(.waiting)
            case .paused: self.notify(.paused)
            @unknown default: self.notify(.failed)
            }
        }
        let center = NotificationCenter.default
        let ended = center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: nil
        ) { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.notify(.ended)
        }
        let failed = center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: nil
        ) { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.notify(.failed)
        }
        state.withLock {
            guard !$0.stopped else { return }
            $0.observations = [status, timeControl]
            $0.notificationTokens = [ended, failed]
        }
    }

    private func usableSeconds(_ time: CMTime) -> Double? {
        let seconds = time.seconds
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }
}

extension Double {
    fileprivate func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
