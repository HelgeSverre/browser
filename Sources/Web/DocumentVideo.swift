import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript
import Networking
import Synchronization

/// A retained paint list only needs the most recent picture and the native clock.
/// It never holds a node, JS wrapper, or the document executor.
private final class VideoSurface: Sendable {
    private struct State {
        var image: CGImage?
        var frame: VideoPlaybackFrame?
        var acceptsPausedFrame = false
    }

    private let state = Mutex(State())
    private let copyFrame: @Sendable () -> VideoPlaybackFrame?
    private let playbackState: @Sendable () -> Bool
    private let didPresent: @Sendable (Double) -> Void

    init(
        _ player: any VideoPlayback,
        didPresent: @escaping @Sendable (Double, VideoFrameCounts?) -> Void
    ) {
        copyFrame = player.frameSource
        playbackState = player.playbackStateSource
        let counts = player.frameCountsSource
        self.didPresent = { presentationTime in didPresent(presentationTime, counts()) }
    }

    /// A seek establishes a new paused picture. Before that first seek or
    /// native playback, retain the poster rather than exposing decoder preroll.
    func allowPausedFrame() { state.withLock { $0.acceptsPausedFrame = true } }

    /// Polling records the true native presentation timestamp without forcing a
    /// Core Image conversion. A retained paint pass resolves the bitmap only
    /// when the video is actually visible.
    func poll() {
        let playing = playbackState()
        let presentationTime = state.withLock { state -> Double? in
            guard playing || state.acceptsPausedFrame, let frame = copyFrame() else {
                return nil
            }
            state.frame = frame
            return frame.presentationTime
        }
        if let presentationTime { didPresent(presentationTime) }
    }

    func sample() -> (CGImage?, Bool) {
        poll()
        let playing = playbackState()
        return state.withLock { state in
            if let frame = state.frame {
                state.frame = nil
                if let image = frame.renderedImage() { state.image = image }
            }
            return (state.image, playing)
        }
    }

    /// Whether a decoded picture is ready to show, without converting it to a bitmap.
    var hasPicture: Bool {
        poll()
        return state.withLock { $0.image != nil || $0.frame != nil }
    }

    static let placeholder: CGImage? = {
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
        return context?.makeImage()
    }()
}

/// HTML media tasks run on the document executor. Every native callback is
/// tagged with the load that created it, including callbacks racing a new src.
final class DocumentVideo {
    typealias OutputFactory = (
        URL, BrowserSession, ResourceRequestPolicy, @escaping @Sendable (VideoOutputEvent) -> Void
    ) throws -> any VideoPlayback

    var makeOutput: OutputFactory = { url, session, policy, notify in
        let resource = try VideoResource(url: url, session: session, policy: policy)
        return VideoOutput(resource: resource, notify: notify)
    }

    private final class Track {
        let element: VideoElement
        var key: VideoElement.SourceKey?
        var candidates = ArraySlice<(url: URL, source: JSObject?, blob: BlobURLStore.Blob?)>()
        weak var mediaSources: ScriptMediaSource?
        var source: JSObject?
        var generation = 0
        var promises: [JSHostPromise] = []
        var surface: VideoSurface?
        var framePoll: ContinuousClock.Instant?
        var timeUpdate: ContinuousClock.Instant?
        var connected = false
        var hasAudio = false
        var started = false
        var canAutoplay = true
        var showingPoster = true
        /// Shell-only Core Audio route retained across a source replacement.
        var outputRoutingID: String?

        init(_ node: Node) { element = VideoElement(node) }

        func stop() {
            framePoll = nil
            timeUpdate = nil
            started = false
            surface = nil
            if let source { mediaSources?.detach(source) }
            source = nil
            element.player?.stop()
            element.player = nil
        }
    }

    private enum Task: Sendable {
        case select
        case dispatch(String)
        case output(VideoOutputEvent)
        case presented(mediaTime: Double, counts: VideoFrameCounts?, frames: UInt64)
    }

    private typealias Message = (id: ObjectIdentifier, generation: Int, task: Task)
    private let inbox = DocumentInbox<Message>()
    private var tracks = [ObjectIdentifier: Track]()
    /// Whether an element has the document's focus. The page supplies it, so the
    /// bar's own focus ends when focus leaves the element.
    var controlsFocus: ((Node) -> Bool)?
    /// Whether the viewer asked for less motion: the bar then neither fades nor turns its ring.
    var controlsReduceMotion: (() -> Bool)?
    var isEmpty: Bool { tracks.isEmpty }
    private var generation = 0

    private func track(for element: VideoElement) -> Track {
        tracks[ObjectIdentifier(element.node)]!
    }

    func element(for node: Node) -> VideoElement {
        let id = ObjectIdentifier(node)
        if let track = tracks[id] { return track.element }
        let track = Track(node)
        tracks[id] = track
        return track.element
    }

    func image(for node: Node, poster: DecodedImage?) -> DecodedImage? {
        guard let track = tracks[ObjectIdentifier(node)], let surface = track.surface,
            track.element.naturalSize.width > 0, track.element.naturalSize.height > 0,
            let placeholder = VideoSurface.placeholder
        else { return poster }
        if track.showingPoster, track.element.paused, let poster { return poster }
        var image = DecodedImage(
            bitmap: poster?.bitmap ?? placeholder,
            naturalSize: track.element.naturalSize
        )
        image.videoFrame = { _ in surface.sample() }
        return image
    }

    /// The surface of a video that shows a decoded picture instead of its poster or nothing.
    private func pictureSurface(for node: Node) -> VideoSurface? {
        guard let track = tracks[ObjectIdentifier(node)], let surface = track.surface,
            track.element.naturalSize.width > 0, track.element.naturalSize.height > 0,
            !(track.showingPoster && track.element.paused)
        else { return nil }
        return surface
    }

    /// Names what decodes a video's pictures now. A new source has another.
    func decoderID(for node: Node) -> ObjectIdentifier? {
        tracks[ObjectIdentifier(node)]?.surface.map(ObjectIdentifier.init)
    }

    func hasFrame(for node: Node) -> Bool { pictureSurface(for: node)?.hasPicture == true }

    /// The decoded picture a video shows now.
    func frame(for node: Node) -> CGImage? { pictureSurface(for: node)?.sample().0 }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation) -> Bool {
        inbox.observe { wake.yield() }
        return tracks.values.contains {
            $0.element.networkState == 2 || !$0.element.paused || $0.element.seeking
        }
    }

    var nextDeadline: ContinuousClock.Instant? {
        var deadline = inbox.nextDeadline
        for track in tracks.values {
            if let time = track.framePoll { deadline = min(deadline ?? time, time) }
            if let time = track.timeUpdate { deadline = min(deadline ?? time, time) }
            if let time = track.element.controls.wake { deadline = min(deadline ?? time, time) }
        }
        return deadline
    }

    func visitActiveNodes(_ visit: (Node) -> Void) {
        for track in tracks.values
        where !track.element.paused || !track.promises.isEmpty
            || track.element.networkState == 2 || track.element.seeking
        {
            visit(track.element.node)
        }
    }

    func forget(_ node: Node, in bridge: ScriptBridge) {
        guard node.root(composed: true) !== bridge.document else { return }
        discard(node)
    }

    func discard(_ node: Node) {
        tracks.removeValue(forKey: ObjectIdentifier(node))?.stop()
    }

    func close() {
        for track in tracks.values { track.stop() }
        tracks.removeAll()
        inbox.removeAll { _ in true }
    }

    var hasAudibleTrack: Bool {
        tracks.values.contains {
            $0.started && $0.hasAudio && !$0.element.muted && $0.element.volume > 0
        }
    }

    func setTabMuted(_ muted: Bool) {
        for track in tracks.values {
            track.element.player?.muted = muted || track.element.muted
        }
    }

    /// Routes a URL-backed media element. The caller has already validated
    /// the opaque web ID against the document's output grants.
    func setOutputRoutingID(_ routingID: String?, for element: VideoElement) throws {
        let track = track(for: element)
        try element.player?.setOutputDevice(routingID)
        track.outputRoutingID = routingID
    }

    private func post(_ task: Task, for track: Track, in bridge: ScriptBridge) {
        let message = (ObjectIdentifier(track.element.node), track.generation, task)
        inbox.post(message, at: bridge.timers.now())
    }

    func applyVolume(_ element: VideoElement, in bridge: ScriptBridge) throws {
        if bridge.mediaPresentation.isBound(to: element.node) {
            try bridge.mediaPresentation.applyVolume(element, in: bridge)
        } else if !element.paused, !allowsPlayback(of: element, in: bridge) {
            try pause(element, in: bridge)
        }
        element.player?.muted = bridge.audio.muted || element.muted
        element.player?.volume = element.volume
        bridge.audio.updatePlaying()
        post(.dispatch("volumechange"), for: track(for: element), in: bridge)
    }

    func applyRate(_ element: VideoElement, in bridge: ScriptBridge) {
        element.player?.playbackRate = element.playbackRate
        post(.dispatch("ratechange"), for: track(for: element), in: bridge)
    }

    /// The same user-activation policy applies to URL-backed and live
    /// `MediaStream` playback. Keeping it here prevents the two sources from
    /// drifting in their treatment of muted autoplay and embedding policy.
    func allowsPlayback(of element: VideoElement, in bridge: ScriptBridge) -> Bool {
        element.muted || element.volume == 0 || hasPlaybackActivation(in: bridge)
    }

    /// Whether user activation lets this document start audible output.
    func hasPlaybackActivation(in bridge: ScriptBridge) -> Bool {
        if hasOwnActivation(in: bridge) { return true }
        // Activation belongs to the embedding document when the click itself
        // creates a player frame. Cross-origin delegation must be explicit.
        // The window knows its embedder before the frame's page is committed,
        // so this also holds for scripts that run while the frame loads.
        guard bridge.windowDocument.window.embedder?.activation.hasBeenActive == true else { return false }
        return bridge.policy.network?.clientHints.policy?.allowsFeature("autoplay") == true
    }

    private func hasOwnActivation(in bridge: ScriptBridge) -> Bool {
        bridge.audio.activated || bridge.windowDocument.activation.hasBeenActive
    }

    /// A stream with no audio is not subject to the audible-autoplay gate, but
    /// an embedded document still needs its own activation or explicit
    /// autoplay delegation.
    func allowsSilentAutoplay(in bridge: ScriptBridge) -> Bool {
        if bridge.windowDocument.window.embedder == nil || hasOwnActivation(in: bridge) { return true }
        return bridge.policy.network?.clientHints.policy?.allowsFeature("autoplay") == true
    }

    func reconcile(in bridge: ScriptBridge) throws {
        for track in tracks.values {
            let element = track.element
            guard !bridge.mediaPresentation.isBound(to: element.node) else { continue }
            let connected = element.node.root(composed: true) === bridge.document
            if track.connected && !connected { try pause(element, in: bridge) }
            track.connected = connected
            if track.key != element.sourceKey {
                try load(element, in: bridge)
            }
            if track.canAutoplay && connected && element.node["autoplay"] != nil
                && allowsPlayback(of: element, in: bridge)
            {
                try start(track, in: bridge)
            }
        }
    }

    private func reject(_ track: Track, in context: JSContext, unsupported: Bool = false) throws {
        let pending = track.promises
        track.promises.removeAll()
        for promise in pending {
            let error =
                unsupported
                ? JSHostException("NotSupportedError", "No playable media source")
                : JSHostException("AbortError", "Playback interrupted")
            try context.reject(promise, because: error)
        }
    }

    func load(_ element: VideoElement, in bridge: ScriptBridge) throws {
        let track = track(for: element)
        let previous = element.networkState
        track.stop()
        track.candidates = []
        try reject(track, in: bridge.context)
        generation &+= 1
        track.generation = generation
        track.key = element.sourceKey
        track.canAutoplay = true
        track.showingPoster = true
        track.hasAudio = false
        element.ended = false
        element.paused = true
        element.seeking = false
        element.stalled = false
        element.pendingSeek = nil
        element.errorCode = nil
        element.currentSrc = ""
        element.readyState = 0
        element.networkState = 0
        element.duration = .nan
        element.naturalSize = .zero
        element.totalVideoFrames = 0
        element.presentedVideoFrames = 0
        element.droppedVideoFrames = 0
        element.corruptedVideoFrames = 0
        bridge.audio.updatePlaying()
        if previous != 0 {
            if previous == 2 { post(.dispatch("abort"), for: track, in: bridge) }
            post(.dispatch("emptied"), for: track, in: bridge)
            bridge.needsLayout = true
        }
        if bridge.mediaPresentation.isBound(to: element.node) {
            element.networkState = 1
            element.duration = .infinity
            return
        }
        guard element.node["src"] != nil || element.node.children.contains(where: { $0.tag == "source" })
        else { return }
        let base = bridge.documentBaseURL.flatMap { URL(string: $0.href) } ?? bridge.location.url
        track.candidates =
            element.sources(relativeTo: base).map {
                let blob = $0.scheme == "blob" ? bridge.policy.blobURLs.resolve($0.absoluteString) : nil
                return ($0, bridge.mediaSources.source(for: $0), blob)
            }[...]
        if element.node["preload"]?.lowercased() == "none" && element.node["autoplay"] == nil {
            element.networkState = 1
            return
        }
        select(track, in: bridge)
    }

    private func select(_ track: Track, in bridge: ScriptBridge) {
        track.element.networkState = 2
        post(.dispatch("loadstart"), for: track, in: bridge)
        post(.select, for: track, in: bridge)
    }

    func play(_ element: VideoElement, in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        let track = track(for: element)
        if track.key != element.sourceKey { try load(element, in: bridge) }
        if !allowsPlayback(of: element, in: bridge) {
            try bridge.context.reject(
                promise,
                because: JSHostException("NotAllowedError", "User input required")
            )
        } else if element.errorCode != nil {
            try bridge.context.reject(
                promise,
                because: JSHostException("NotSupportedError", "Media unavailable")
            )
        } else if track.started {
            try bridge.context.resolve(promise, with: .undefined)
        } else {
            track.promises.append(promise)
            try start(track, in: bridge)
        }
        return promise.value
    }

    private func start(_ track: Track, in bridge: ScriptBridge) throws {
        let element = track.element
        track.canAutoplay = false
        guard element.paused else { return }
        if element.networkState == 1 && element.player == nil { select(track, in: bridge) }
        if element.ended { try seek(element, to: 0, in: bridge) }
        element.paused = false
        element.ended = false
        if track.showingPoster {
            bridge.needsLayout = true
        } else {
            bridge.needsPaint = true
        }
        post(.dispatch("play"), for: track, in: bridge)
        if element.readyState < 3 { post(.dispatch("waiting"), for: track, in: bridge) }
        if element.readyState > 0, let player = element.player, !player.play() {
            post(.output(.failed), for: track, in: bridge)
        }
    }

    func pause(_ element: VideoElement, in bridge: ScriptBridge) throws {
        let track = track(for: element)
        track.canAutoplay = false
        guard !element.paused else { return }
        element.paused = true
        element.player?.pause()
        setPlaying(false, track, in: bridge)
        try reject(track, in: bridge.context)
        post(.dispatch("timeupdate"), for: track, in: bridge)
        post(.dispatch("pause"), for: track, in: bridge)
    }

    func seek(_ element: VideoElement, to time: Double, in bridge: ScriptBridge) throws {
        let track = track(for: element)
        if track.key != element.sourceKey { try load(element, in: bridge) }
        element.pendingSeek = max(0, element.duration.isFinite ? min(time, element.duration) : time)
        guard let player = element.player, element.readyState >= 1 else { return }
        element.ended = false
        element.seeking = true
        if track.showingPoster { bridge.needsLayout = true }
        track.showingPoster = false
        track.surface?.allowPausedFrame()
        post(.dispatch("seeking"), for: track, in: bridge)
        player.seek(to: element.pendingSeek ?? 0)
    }

    private func openNext(_ track: Track, in bridge: ScriptBridge, session: BrowserSession) throws {
        let element = track.element
        track.stop()
        while let (url, source, blob) = track.candidates.popFirst() {
            element.currentSrc = url.absoluteString
            let id = ObjectIdentifier(element.node)
            let now = bridge.timers.now
            let load = track.generation
            let notify: @Sendable (VideoOutputEvent) -> Void = { [inbox] event in
                inbox.post((id, load, .output(event)), at: now())
            }
            let didPresent: @Sendable (Double, VideoFrameCounts?) -> Void = { [inbox] mediaTime, counts in
                // The compositor keeps presenting while script is busy. Report the
                // latest picture and count every presentation since the previous turn.
                let frame = Task.presented(mediaTime: mediaTime, counts: counts, frames: 1)
                inbox.post((id, load, frame), at: now()) { last in
                    guard last.id == id, last.generation == load,
                        case .presented(_, _, let frames) = last.task
                    else { return nil }
                    return (id, load, .presented(mediaTime: mediaTime, counts: counts, frames: frames &+ 1))
                }
            }
            do {
                let player: any VideoPlayback
                if let blob {
                    guard bridge.policy.allowsMediaSource(url) else { continue }
                    let resource = try VideoResource(
                        url: url,
                        session: session,
                        policy: bridge.policy.videoPolicy,
                        blob: blob
                    )
                    player = VideoOutput(resource: resource, notify: notify)
                } else if url.scheme == "blob" {
                    guard bridge.policy.allowsMediaSource(url), let source,
                        let attached = bridge.mediaSources.attach(source, notify: notify)
                    else { continue }
                    track.mediaSources = bridge.mediaSources
                    track.source = source
                    player = attached
                } else {
                    player = try makeOutput(url, session, bridge.policy.videoPolicy, notify)
                }
                element.player = player
                try player.setOutputDevice(track.outputRoutingID)
                track.surface = VideoSurface(player, didPresent: didPresent)
                player.muted = bridge.audio.muted || element.muted
                player.volume = element.volume
                player.playbackRate = element.playbackRate
                return
            } catch {
                continue
            }
        }
        try fail(track, in: bridge)
    }

    private func fail(_ track: Track, in bridge: ScriptBridge) throws {
        let element = track.element
        track.stop()
        element.networkState = 3
        element.errorCode = element.readyState == 0 ? 4 : 3
        element.errorMessage = element.errorCode == 4 ? "Video source not supported" : "Video decode error"
        element.paused = true
        element.seeking = false
        element.pendingSeek = nil
        track.canAutoplay = false
        bridge.audio.updatePlaying()
        bridge.needsLayout = true
        try reject(track, in: bridge.context, unsupported: true)
        try element.node.dispatchEvent(DOMEvent(type: "error"))
    }

    private func setPlaying(_ value: Bool, _ track: Track, in bridge: ScriptBridge) {
        track.started = value
        track.framePoll = value ? bridge.timers.now() : nil
        track.timeUpdate = value ? bridge.timers.now() + .milliseconds(250) : nil
        bridge.audio.updatePlaying()
        bridge.needsPaint = true
    }

    func deliver(in bridge: ScriptBridge, session: BrowserSession) throws {
        let now = bridge.timers.now()
        // Honor the deadline advertised to the document scheduler. A fresh
        // compositor frame must not keep an overdue media timer at the head
        // of the queue while later source-buffer updates wait behind it.
        guard let deadline = nextDeadline, deadline <= now else { return }
        if let entry = inbox.take(before: deadline) {
            let (id, load, task) = entry.message
            guard let track = tracks[id], track.generation == load else { return }
            switch task {
            case .select:
                try openNext(track, in: bridge, session: session)
            case .dispatch(let name):
                if track.element.node["controls"] != nil { bridge.needsPaint = true }
                try track.element.node.dispatchEvent(DOMEvent(type: name))
            case .output(let event):
                try handle(event, for: track, in: bridge, session: session)
            case .presented(let mediaTime, let counts, let frames):
                guard track.element.readyState >= 2 else { return }
                track.element.recordPresentedFrames(frames, counts: counts)
                bridge.needsPaint = true
                bridge.videoFrames.notifyFrame(
                    for: track.element.node,
                    mediaTime: mediaTime,
                    width: Int(track.element.naturalSize.width.rounded(.towardZero)),
                    height: Int(track.element.naturalSize.height.rounded(.towardZero)),
                    presentedFrames: track.element.presentedVideoFrames,
                    in: bridge
                )
            }
            return
        }
        for track in tracks.values {
            guard let due = track.timeUpdate, due <= deadline else { continue }
            // HTML's lower-frequency timeupdate event and controls need a
            // separate script turn from native frame presentation.
            track.timeUpdate = now + .milliseconds(250)
            if track.element.node["controls"] != nil { bridge.needsPaint = true }
            try bridge.textTracks.updateActiveCues(
                for: track.element.node,
                currentTime: track.element.currentTime,
                in: bridge
            )
            try track.element.node.dispatchEvent(DOMEvent(type: "timeupdate"))
            return
        }
        for track in tracks.values {
            // The bar's fades, delays and waiting ring change with time alone. The paint
            // that follows decides when the bar next changes.
            guard let due = track.element.controls.wake, due <= deadline else { continue }
            track.element.controls.wake = nil
            bridge.needsPaint = true
            return
        }
        for track in tracks.values {
            guard let due = track.framePoll, due <= deadline else { continue }
            // The document executor samples at compositor cadence even when
            // no visible paint pulls this retained surface. The native output
            // supplies the actual media timestamp and returns nil unless a
            // newer decoded picture is available.
            // Keep the original phase across late wakes, without scheduling
            // catch-up polls for opportunities that have already passed.
            let interval = Duration.seconds(1.0 / Double(VideoPlaybackFrame.pollRate))
            let elapsed = Int(due.duration(to: now) / interval)
            track.framePoll = track.started ? due + interval * (elapsed + 1) : nil
            track.surface?.poll()
            return
        }
    }

    private func handle(
        _ event: VideoOutputEvent,
        for track: Track,
        in bridge: ScriptBridge,
        session: BrowserSession
    ) throws {
        let element = track.element
        guard let player = element.player else { return }
        switch event {
        case .ready(let duration, let size, let hasAudio):
            let initial = element.readyState == 0
            track.candidates = []
            track.hasAudio = hasAudio
            element.networkState = 1
            if let duration, element.duration != duration {
                element.duration = duration
                post(.dispatch("durationchange"), for: track, in: bridge)
            }
            if size.width > 0, size.height > 0, size != element.naturalSize {
                element.naturalSize = size
                bridge.needsLayout = true
                post(.dispatch("resize"), for: track, in: bridge)
            }
            element.readyState = 4
            element.stalled = false
            if initial {
                for type in ["loadedmetadata", "loadeddata", "canplay", "canplaythrough"] {
                    post(.dispatch(type), for: track, in: bridge)
                }
                if let position = element.pendingSeek { try seek(element, to: position, in: bridge) }
                if !element.paused && !player.play() {
                    post(.output(.failed), for: track, in: bridge)
                }
            }
            bridge.audio.updatePlaying()
            if !element.paused && player.playing && !track.started {
                post(.output(.playing), for: track, in: bridge)
            }
        case .playing:
            guard !element.paused, !track.started, element.readyState > 0 else { return }
            if track.showingPoster {
                track.showingPoster = false
                bridge.needsLayout = true
            }
            element.readyState = 4
            element.stalled = false
            setPlaying(true, track, in: bridge)
            let promises = track.promises
            track.promises.removeAll()
            try element.node.dispatchEvent(DOMEvent(type: "playing"))
            for promise in promises { try bridge.context.resolve(promise, with: .undefined) }
        case .waiting:
            if track.started {
                setPlaying(false, track, in: bridge)
                element.readyState = 2
                try element.node.dispatchEvent(DOMEvent(type: "waiting"))
            }
        case .paused:
            if track.started { setPlaying(false, track, in: bridge) }
        case .seeked:
            guard element.seeking else { return }
            element.seeking = false
            element.pendingSeek = nil
            // Painting pulls the paused picture on demand. Only force a
            // headless sample when script is waiting for that presentation.
            if track.started || bridge.videoFrames.hasPending(for: element.node) {
                track.framePoll = bridge.timers.now()
            }
            bridge.needsPaint = true
            try bridge.textTracks.updateActiveCues(
                for: element.node,
                currentTime: element.currentTime,
                in: bridge
            )
            post(.dispatch("timeupdate"), for: track, in: bridge)
            post(.dispatch("seeked"), for: track, in: bridge)
        case .ended:
            guard !element.paused else { return }
            if element.node["loop"] != nil {
                try seek(element, to: 0, in: bridge)
                player.play()
            } else {
                element.ended = true
                try pause(element, in: bridge)
                post(.dispatch("ended"), for: track, in: bridge)
            }
        case .failed:
            if element.readyState == 0 && !track.candidates.isEmpty {
                generation &+= 1
                track.generation = generation
                try openNext(track, in: bridge, session: session)
            } else {
                try fail(track, in: bridge)
            }
        }
    }
}
