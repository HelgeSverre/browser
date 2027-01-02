import CoreImage
import CoreVideo
import DOM
import Foundation
import Graphics
import JavaScript
import WebRTC

/// Stores the latest decoded frame for a media element. Codec queues publish
/// pixels here; only the document executor reads them for layout and paint.
private final class ScriptVideoPresentationSurface: @unchecked Sendable {
    private let lock = NSLock()
    private let imageContext = CIContext(options: nil)
    private var paused = true
    private var image: CGImage?
    private var pendingPresentation = false
    private var lastPresentedSize: CGSize?
    private let notify: @Sendable () -> Void

    init(notify: @escaping @Sendable () -> Void) {
        self.notify = notify
    }

    func receive(_ frame: RTCTrackRawFrame) {
        guard case .video(let video) = frame,
            lock.withLock({ !paused || image == nil }),
            let image = makeImage(from: video.pixelBuffer)
        else { return }

        let shouldNotify = lock.withLock {
            guard !paused || self.image == nil else { return false }
            self.image = image
            guard !pendingPresentation else { return false }
            pendingPresentation = true
            return true
        }
        if shouldNotify { notify() }
    }

    func takePresentation() -> Bool {
        lock.withLock {
            pendingPresentation = false
            let size = image.map { CGSize(width: $0.width, height: $0.height) }
            defer { lastPresentedSize = size }
            return size != lastPresentedSize
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock { paused = value }
    }

    func decodedImage() -> DecodedImage? {
        guard let bitmap = lock.withLock({ image }) else { return nil }
        var decoded = DecodedImage(bitmap)
        // A new frame already wakes the document. Retained display lists
        // must sample its current pixels without polling between frames.
        decoded.videoFrame = { [weak self] _ in
            guard let self else { return (nil, false) }
            return (self.lock.withLock { self.image }, false)
        }
        return decoded
    }

    func close() {
        lock.withLock {
            image = nil
            pendingPresentation = false
            lastPresentedSize = nil
        }
    }

    private func makeImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return imageContext.createCGImage(image, from: image.extent)
    }
}

/// Codec queues can feed PCM without reading DOM playback state. Each
/// element independently controls its playback, gain and output device.
private final class StreamAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private var gain: Float = 0
    private var received = false
    private let notify: @Sendable () -> Void
    let output: any DocumentWebAudioOutput

    init(output: any DocumentWebAudioOutput, notify: @escaping @Sendable () -> Void) {
        self.output = output
        self.notify = notify
    }

    func updateGain(_ value: Float) {
        let finish = lock.withLock {
            defer { gain = value }
            return value == 0 && gain != 0
        }
        if finish { output.finish() }
    }

    func receive(_ pcm: RTCPCMFrame) {
        let (first, volume) = lock.withLock {
            defer { received = true }
            return (!received, gain)
        }
        if first { notify() }
        guard volume > 0 else { return }
        output.enqueue(
            samples: pcm.samples.map { Float($0) / 32768 * volume },
            sampleRate: Double(pcm.sampleRate),
            channelCount: pcm.channelCount
        )
    }
}

/// Keeps `HTMLMediaElement.srcObject` bindings and presents decoded remote and
/// locally-produced video without allowing a media callback to access
/// JavaScript or the DOM.
final class ScriptMediaPresentation: @unchecked Sendable {
    private final class Binding {
        let node: Node
        private weak var stream: ScriptMediaStream?
        private var trackRevision: Int?
        private(set) var tracks: [ScriptMediaTrack] = []
        var hasAudio: Bool { audioSink != nil }
        private(set) var audioSink: StreamAudioSink?
        private let audio: DocumentAudio
        private let notifyAudio: @Sendable () -> Void
        let surface: ScriptVideoPresentationSurface
        var metadataLoaded = false
        var playbackStartedAt: ContinuousClock.Instant?
        var elapsedPlaybackTime = 0.0
        var timeUpdate: ContinuousClock.Instant?
        var canAutoplay = true
        var playPromises: [JSHostPromise] = []

        init(
            node: Node,
            stream: ScriptMediaStream,
            surface: ScriptVideoPresentationSurface,
            audio: DocumentAudio,
            notifyAudio: @escaping @Sendable () -> Void
        ) {
            self.audio = audio
            self.notifyAudio = notifyAudio
            self.node = node
            self.stream = stream
            self.surface = surface
            reconcileTracks()
        }

        // A bound stream can gain or lose tracks without a new srcObject.
        func reconcileTracks() {
            guard let stream, trackRevision != stream.trackRevision || tracks.contains(where: \.ended) else {
                return
            }
            trackRevision = stream.trackRevision
            let allTracks = stream.tracks.compactMap { $0.hostState as? ScriptMediaTrack }
            let selected = allTracks.filter { !$0.ended && ($0.kind == .audio || node.tag == "video") }
            let needsAudio = selected.contains { $0.kind == .audio }
            if needsAudio && audioSink == nil {
                audioSink = StreamAudioSink(output: audio.makeWebAudioLiveOutput(), notify: notifyAudio)
            } else if !needsAudio {
                detachAudio()
            }
            for track in tracks where !selected.contains(where: { $0 === track }) {
                track.removePresentationFrameHandler(for: self)
            }
            for track in selected where !tracks.contains(where: { $0 === track }) {
                if track.kind == .audio {
                    track.addPresentationFrameHandler(for: self) { [weak audioSink] frame in
                        if case .audio(let pcm, _) = frame { audioSink?.receive(pcm) }
                    }
                } else {
                    track.addPresentationFrameHandler(for: self) { [weak surface] frame in
                        surface?.receive(frame)
                    }
                }
            }
            tracks = selected
        }

        func updateAudio(_ element: VideoElement) {
            audioSink?.updateGain(element.paused || element.muted ? 0 : Float(element.volume))
        }

        private func detachAudio() {
            if let audioSink { audio.detachLiveOutput(audioSink.output) }
            audioSink = nil
        }

        func close() {
            for track in tracks { track.removePresentationFrameHandler(for: self) }
            detachAudio()
            surface.close()
        }
    }

    private enum Notification: Sendable {
        case audio(ObjectIdentifier)
        case frame(ObjectIdentifier)
        case event(ObjectIdentifier, String)
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sourceObjectSlot = JSHostSlot("media srcObject")
    private var inbox = DocumentInbox<Notification>()
    private var bindings: [ObjectIdentifier: Binding] = [:]

    private let audio: DocumentAudio
    private let boundNodes = NSHashTable<Node>.weakObjects()
    var hasBoundStreams: Bool { boundNodes.anyObject != nil }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant, audio: DocumentAudio) {
        self.audio = audio
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? {
        var deadline = inbox.nextDeadline
        for binding in bindings.values {
            if let timeUpdate = binding.timeUpdate {
                deadline = min(deadline ?? timeUpdate, timeUpdate)
            }
        }
        return deadline
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        inbox.observe(wake)
    }

    fileprivate func bind(node: Node, element: JSObject, to streamValue: JSValue, in context: JSContext?)
        throws
    {
        guard case .object(let streamObject) = streamValue,
            let stream = streamObject.hostState as? ScriptMediaStream
        else {
            throw JSError.type("HTMLMediaElement.srcObject must be a MediaStream or null")
        }

        if let context { try interruptPlayback(for: node, in: context) }
        detach(node: node)
        let nodeID = ObjectIdentifier(node)
        let surface = ScriptVideoPresentationSurface { [weak self] in
            guard let self else { return }
            self.inbox.post(.frame(nodeID), at: self.now())
        }
        bindings[nodeID] = Binding(node: node, stream: stream, surface: surface, audio: audio) {
            [weak self] in
            guard let self else { return }
            self.inbox.post(.audio(nodeID), at: self.now())
        }
        boundNodes.add(node)
        sourceObjectSlot[element] = .object(streamObject)
    }

    /// A disconnected element retains its `srcObject`, but its presentation
    /// resources are released. Reconnect them when the node re-enters a tree.
    func reconnect(node: Node, element: JSObject) {
        guard bindings[ObjectIdentifier(node)] == nil,
            let stream = sourceObjectSlot[element]
        else { return }
        try? bind(node: node, element: element, to: stream, in: nil)
    }

    func detach(node: Node, element: JSObject? = nil) {
        let nodeID = ObjectIdentifier(node)
        if element != nil { boundNodes.remove(node) }
        guard let binding = bindings.removeValue(forKey: nodeID) else {
            if let element { sourceObjectSlot[element] = nil }
            return
        }
        binding.close()
        inbox.removeAll {
            switch $0 {
            case .audio(let pendingNodeID), .frame(let pendingNodeID), .event(let pendingNodeID, _):
                pendingNodeID == nodeID
            }
        }
        if let element { sourceObjectSlot[element] = nil }
    }

    var isEmpty: Bool { bindings.isEmpty }

    func detach(in subtree: Node) {
        guard !bindings.isEmpty else { return }
        var pending = [subtree]
        while let node = pending.popLast() {
            detach(node: node)
            if !node.children.isEmpty { pending.append(contentsOf: node.children) }
        }
    }

    func image(for node: Node) -> DecodedImage? {
        bindings[ObjectIdentifier(node)]?.surface.decodedImage()
    }

    func sourceObject(for element: JSObject) -> JSValue {
        sourceObjectSlot[element] ?? .null
    }

    func isBound(to node: Node) -> Bool { bindings[ObjectIdentifier(node)] != nil }

    fileprivate func interruptPlayback(for node: Node, in context: JSContext) throws {
        guard let binding = bindings[ObjectIdentifier(node)] else { return }
        try rejectPendingPlayPromises(for: binding, in: context)
    }

    func setAudioRoute(_ route: String?, for node: Node) throws {
        try bindings[ObjectIdentifier(node)]?.audioSink?.output.setOutputDevice(route)
    }

    func applyVolume(_ element: VideoElement, in bridge: ScriptBridge) throws {
        guard let binding = bindings[ObjectIdentifier(element.node)] else { return }
        if !element.paused, !allowsAutoplay(for: binding, element: element, in: bridge) {
            _ = try pause(node: element.node, in: bridge)
        }
        binding.updateAudio(element)
    }

    func currentTime(for node: Node) -> Double? {
        guard let binding = bindings[ObjectIdentifier(node)] else { return nil }
        return elapsedTime(for: binding, at: now())
    }

    func play(node: Node, in bridge: ScriptBridge) throws -> JSValue? {
        guard let binding = bindings[ObjectIdentifier(node)] else { return nil }
        let element = bridge.video.element(for: node)
        let promise = try bridge.context.makePromise()
        guard allowsAutoplay(for: binding, element: element, in: bridge) else {
            try bridge.context.reject(
                promise,
                because: JSHostException("NotAllowedError", "User input required")
            )
            return promise.value
        }
        binding.canAutoplay = false
        if element.paused {
            element.paused = false
            element.ended = false
            post(.event(ObjectIdentifier(node), "play"))
            if element.readyState < 2 {
                post(.event(ObjectIdentifier(node), "waiting"))
            } else {
                try startTimelineIfPossible(for: binding, element: element, in: bridge)
            }
        }
        if binding.playbackStartedAt == nil {
            binding.playPromises.append(promise)
        } else {
            try bridge.context.resolve(promise, with: .undefined)
        }
        return promise.value
    }

    func pause(node: Node, in bridge: ScriptBridge) throws -> Bool {
        guard let binding = bindings[ObjectIdentifier(node)] else { return false }
        let element = bridge.video.element(for: node)
        binding.canAutoplay = false
        guard !element.paused else { return true }
        binding.elapsedPlaybackTime = elapsedTime(for: binding, at: now())
        binding.playbackStartedAt = nil
        binding.timeUpdate = nil
        element.paused = true
        binding.surface.setPaused(true)
        binding.updateAudio(element)
        try rejectPendingPlayPromises(for: binding, in: bridge.context)
        post(.event(ObjectIdentifier(node), "timeupdate"))
        post(.event(ObjectIdentifier(node), "pause"))
        return true
    }

    /// Mirrors `DocumentVideo.reconcile(in:)` for source-backed live media.
    /// Attribute mutations and insertion can make muted autoplay eligible after
    /// the stream was first assigned, so this is intentionally revisited at
    /// every document checkpoint.
    func reconcile(in bridge: ScriptBridge) throws {
        for binding in bindings.values {
            let hadAudio = binding.hasAudio
            binding.reconcileTracks()
            let node = binding.node
            let element = bridge.video.element(for: node)
            if !hadAudio && binding.hasAudio {
                // A silent stream may have started without user activation.
                try applyVolume(element, in: bridge)
            } else {
                binding.updateAudio(element)
            }
            guard binding.canAutoplay,
                element.paused,
                node.root(composed: true) === bridge.document,
                node["autoplay"] != nil,
                allowsAutoplay(for: binding, element: element, in: bridge)
            else { continue }
            binding.canAutoplay = false
            element.paused = false
            element.ended = false
            post(.event(ObjectIdentifier(node), "play"))
            if element.readyState < 2 {
                post(.event(ObjectIdentifier(node), "waiting"))
            } else {
                try startTimelineIfPossible(for: binding, element: element, in: bridge)
            }
        }
    }

    /// Called only by the document executor. Returns whether a new natural
    /// size needs layout rather than merely repainting the latest frame.
    func deliver(before deadline: ContinuousClock.Instant?, in bridge: ScriptBridge) throws
        -> (didPresent: Bool, sizeChanged: Bool)
    {
        var didPresent = false
        var sizeChanged = false
        while let notification = inbox.take(before: deadline)?.message {
            switch notification {
            case .event(let nodeID, let name):
                guard let binding = bindings[nodeID] else { continue }
                try binding.node.dispatchEvent(DOMEvent(type: name))
            case .audio(let nodeID):
                guard let binding = bindings[nodeID], binding.hasAudio,
                    !binding.tracks.contains(where: { $0.kind == .video })
                else { continue }
                let element = bridge.video.element(for: binding.node)
                try mediaReady(binding, element: element, in: bridge)
            case .frame(let nodeID):
                guard let binding = bindings[nodeID] else { continue }
                didPresent = true
                let changed = binding.surface.takePresentation()
                sizeChanged = changed || sizeChanged
                guard let image = binding.surface.decodedImage() else { continue }
                let element = bridge.video.element(for: binding.node)
                element.recordPresentedFrames(1)
                if element.naturalSize != image.naturalSize {
                    element.naturalSize = image.naturalSize
                    sizeChanged = true
                }
                try mediaReady(binding, element: element, in: bridge)
                let current = elapsedTime(for: binding, at: self.now())
                try bridge.textTracks.updateActiveCues(
                    for: binding.node,
                    currentTime: current,
                    in: bridge
                )
                bridge.videoFrames.notifyFrame(
                    for: binding.node,
                    mediaTime: current,
                    width: Int(element.naturalSize.width.rounded(.towardZero)),
                    height: Int(element.naturalSize.height.rounded(.towardZero)),
                    presentedFrames: element.presentedVideoFrames,
                    in: bridge
                )
            }
        }
        let now = self.now()
        // When a document turn takes longer than the update interval, every
        // player can be overdue. Service the oldest one, or dictionary order
        // can leave a stale deadline ahead of every later frame and input.
        let cutoff = min(deadline ?? now, now)
        var oldest: Binding?
        for binding in bindings.values {
            guard let due = binding.timeUpdate, due <= cutoff else { continue }
            if let previous = oldest?.timeUpdate, previous <= due { continue }
            oldest = binding
        }
        if let binding = oldest {
            binding.timeUpdate = now + .milliseconds(250)
            try bridge.textTracks.updateActiveCues(
                for: binding.node,
                currentTime: elapsedTime(for: binding, at: now),
                in: bridge
            )
            try binding.node.dispatchEvent(DOMEvent(type: "timeupdate"))
        }
        return (didPresent, sizeChanged)
    }

    func close() {
        for binding in bindings.values {
            binding.close()
        }
        bindings.removeAll()
        inbox = DocumentInbox()
    }

    private func post(_ notification: Notification) {
        inbox.post(notification, at: now())
    }

    private func mediaReady(_ binding: Binding, element: VideoElement, in bridge: ScriptBridge) throws {
        if !binding.metadataLoaded {
            binding.metadataLoaded = true
            element.networkState = 1
            element.readyState = 4
            for event in ["loadedmetadata", "loadeddata", "canplay", "canplaythrough"] {
                post(.event(ObjectIdentifier(binding.node), event))
            }
        }
        try startTimelineIfPossible(for: binding, element: element, in: bridge)
    }

    private func startTimelineIfPossible(
        for binding: Binding,
        element: VideoElement,
        in bridge: ScriptBridge
    ) throws {
        guard !element.paused, element.readyState >= 2, binding.playbackStartedAt == nil else { return }
        binding.surface.setPaused(false)
        binding.updateAudio(element)
        binding.playbackStartedAt = now()
        binding.timeUpdate = now() + .milliseconds(250)
        post(.event(ObjectIdentifier(binding.node), "playing"))
        let promises = binding.playPromises
        binding.playPromises.removeAll()
        for promise in promises { try bridge.context.resolve(promise, with: .undefined) }
    }

    private func elapsedTime(for binding: Binding, at instant: ContinuousClock.Instant) -> Double {
        guard let start = binding.playbackStartedAt else { return binding.elapsedPlaybackTime }
        let elapsed = start.duration(to: instant).components
        return binding.elapsedPlaybackTime + Double(elapsed.seconds)
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000
    }

    private func rejectPendingPlayPromises(for binding: Binding, in context: JSContext) throws {
        let promises = binding.playPromises
        binding.playPromises.removeAll()
        for promise in promises {
            try context.reject(promise, because: JSHostException("AbortError", "Playback interrupted"))
        }
    }

    private func allowsAutoplay(
        for binding: Binding,
        element: VideoElement,
        in bridge: ScriptBridge
    ) -> Bool {
        // Live call playback may start while this document is actually
        // capturing. A prior permission grant alone is insufficient.
        if !binding.hasAudio || !bridge.activeInputLeases.allObjects.isEmpty {
            return bridge.video.allowsSilentAutoplay(in: bridge)
        }
        return bridge.video.allowsPlayback(of: element, in: bridge)
    }
}

extension ScriptBridge {
    func installSourceObject(on prototype: JSHostInterface) {
        prototype.accessor(
            "srcObject",
            get: { [weak self] receiver in
                _ = try self?.wrappedElement(receiver, as: .webHTMLMediaElement)
                guard let self, case .object(let object) = receiver else { return .null }
                return mediaPresentation.sourceObject(for: object)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLMediaElement)
                guard case .object(let object) = receiver else { return }
                let wasBound = mediaPresentation.isBound(to: node)
                switch value {
                case .null, .undefined:
                    if case .null = mediaPresentation.sourceObject(for: object) { return }
                    try mediaPresentation.interruptPlayback(for: node, in: context)
                    mediaPresentation.detach(node: node, element: object)
                default:
                    try mediaPresentation.bind(node: node, element: object, to: value, in: context)
                }
                if node.htmlInterface == .webHTMLAudioElement {
                    let previous = audio.element(for: node)
                    if !mediaPresentation.isBound(to: node) {
                        previous.muted = video.element(for: node).muted
                        video.discard(node)
                        previous.syncPseudoState()
                        return
                    }
                    try audio.resetForStream(previous, in: context)
                    if !wasBound { video.element(for: node).muted = previous.muted }
                    try mediaPresentation.setAudioRoute(previous.outputRoutingID, for: node)
                }
                try video.load(video.element(for: node), in: self)
                needsLayout = true
            }
        )
    }
}
