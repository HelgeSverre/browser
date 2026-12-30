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

/// Keeps `HTMLVideoElement.srcObject` bindings and presents decoded remote and
/// locally-produced video without allowing a media callback to access
/// JavaScript or the DOM.
final class ScriptMediaPresentation: @unchecked Sendable {
    private final class Binding {
        let node: Node
        private weak var stream: ScriptMediaStream?
        private var trackRevision: Int?
        private(set) var tracks: [ScriptMediaTrack] = []
        private(set) var hasAudio = false
        let surface: ScriptVideoPresentationSurface
        var metadataLoaded = false
        var playbackStartedAt: ContinuousClock.Instant?
        var elapsedPlaybackTime = 0.0
        var timeUpdate: ContinuousClock.Instant?
        var canAutoplay = true
        var playPromises: [JSHostPromise] = []

        init(node: Node, stream: ScriptMediaStream, surface: ScriptVideoPresentationSurface) {
            self.node = node
            self.stream = stream
            self.surface = surface
            reconcileTracks()
        }

        // A bound stream can gain or lose tracks without a new srcObject.
        func reconcileTracks() {
            guard let stream, trackRevision != stream.trackRevision else { return }
            trackRevision = stream.trackRevision
            let allTracks = stream.tracks.compactMap { $0.hostState as? ScriptMediaTrack }
            hasAudio = allTracks.contains { $0.kind == .audio }
            let video = allTracks.filter { $0.kind == .video }
            for track in tracks where !video.contains(where: { $0 === track }) {
                track.removePresentationFrameHandler(for: self)
            }
            for track in video where !tracks.contains(where: { $0 === track }) {
                track.addPresentationFrameHandler(for: self) { [weak surface] frame in
                    surface?.receive(frame)
                }
            }
            tracks = video
        }
    }

    private enum Notification: Sendable {
        case frame(ObjectIdentifier)
        case event(ObjectIdentifier, String)
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sourceObjectSlot = JSHostSlot("media srcObject")
    private var inbox = DocumentInbox<Notification>()
    private var bindings: [ObjectIdentifier: Binding] = [:]

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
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

    func bind(node: Node, element: JSObject, to streamValue: JSValue) throws {
        guard case .object(let streamObject) = streamValue,
            let stream = streamObject.hostState as? ScriptMediaStream
        else {
            throw JSError.type("HTMLMediaElement.srcObject must be a MediaStream or null")
        }

        detach(node: node)
        let nodeID = ObjectIdentifier(node)
        let surface = ScriptVideoPresentationSurface { [weak self] in
            guard let self else { return }
            self.inbox.post(.frame(nodeID), at: self.now())
        }
        bindings[nodeID] = Binding(node: node, stream: stream, surface: surface)
        sourceObjectSlot[element] = .object(streamObject)
    }

    /// A disconnected element retains its `srcObject`, but its presentation
    /// resources are released. Reconnect them when the node re-enters a tree.
    func reconnect(node: Node, element: JSObject) {
        guard bindings[ObjectIdentifier(node)] == nil,
            let stream = sourceObjectSlot[element]
        else { return }
        try? bind(node: node, element: element, to: stream)
    }

    func detach(node: Node, element: JSObject? = nil) {
        let nodeID = ObjectIdentifier(node)
        guard let binding = bindings.removeValue(forKey: nodeID) else {
            if let element { sourceObjectSlot[element] = nil }
            return
        }
        for track in binding.tracks { track.removePresentationFrameHandler(for: binding) }
        binding.surface.close()
        inbox.removeAll {
            switch $0 {
            case .frame(let pendingNodeID), .event(let pendingNodeID, _): pendingNodeID == nodeID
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
            binding.reconcileTracks()
            let node = binding.node
            let element = bridge.video.element(for: node)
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
            case .frame(let nodeID):
                guard let binding = bindings[nodeID] else { continue }
                didPresent = true
                let changed = binding.surface.takePresentation()
                sizeChanged = changed || sizeChanged
                guard let image = binding.surface.decodedImage() else { continue }
                let element = bridge.video.element(for: binding.node)
                element.recordPresentedFrame()
                if element.naturalSize != image.naturalSize {
                    element.naturalSize = image.naturalSize
                    sizeChanged = true
                }
                if !binding.metadataLoaded {
                    binding.metadataLoaded = true
                    element.networkState = 1
                    element.readyState = 4
                    for event in ["loadedmetadata", "loadeddata", "canplay", "canplaythrough"] {
                        post(.event(nodeID, event))
                    }
                }
                try startTimelineIfPossible(for: binding, element: element, in: bridge)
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
        for binding in bindings.values {
            guard let timeUpdate = binding.timeUpdate, timeUpdate <= now else { continue }
            binding.timeUpdate = now + .milliseconds(250)
            try bridge.textTracks.updateActiveCues(
                for: binding.node,
                currentTime: elapsedTime(for: binding, at: now),
                in: bridge
            )
            try binding.node.dispatchEvent(DOMEvent(type: "timeupdate"))
            break
        }
        return (didPresent, sizeChanged)
    }

    func close() {
        for binding in bindings.values {
            for track in binding.tracks { track.removePresentationFrameHandler(for: binding) }
            binding.surface.close()
        }
        bindings.removeAll()
        inbox = DocumentInbox()
    }

    private func post(_ notification: Notification) {
        inbox.post(notification, at: now())
    }

    private func startTimelineIfPossible(
        for binding: Binding,
        element: VideoElement,
        in bridge: ScriptBridge
    ) throws {
        guard !element.paused, element.readyState >= 2, binding.playbackStartedAt == nil else { return }
        binding.surface.setPaused(false)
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
    /// Only the video pipeline presents a stream, so `audio` lacks this member.
    func installSourceObject(on prototype: JSHostInterface) {
        prototype.accessor(
            "srcObject",
            get: { [weak self] receiver in
                _ = try self?.wrappedElement(receiver, as: .webHTMLVideoElement)
                guard let self, case .object(let object) = receiver else { return .null }
                return mediaPresentation.sourceObject(for: object)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                guard case .object(let object) = receiver else { return }
                switch value {
                case .null, .undefined:
                    mediaPresentation.detach(node: node, element: object)
                default:
                    try mediaPresentation.bind(node: node, element: object, to: value)
                }
                try video.load(video.element(for: node), in: self)
                needsLayout = true
            }
        )
    }
}
