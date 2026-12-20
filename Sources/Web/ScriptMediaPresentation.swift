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
    private var image: CGImage?
    private var pendingPresentation = false
    private var lastPresentedSize: CGSize?
    private let notify: @Sendable () -> Void

    init(notify: @escaping @Sendable () -> Void) {
        self.notify = notify
    }

    func receive(_ frame: RTCTrackRawFrame) {
        guard case .video(let video) = frame,
            let image = makeImage(from: video.pixelBuffer)
        else { return }

        let shouldNotify = lock.withLock {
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

    func decodedImage() -> DecodedImage? {
        lock.withLock { image.map(DecodedImage.init) }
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

/// Keeps `HTMLVideoElement.srcObject` bindings and presents remote video without
/// allowing a codec callback to access JavaScript or the DOM.
final class ScriptMediaPresentation: @unchecked Sendable {
    private final class Binding {
        let tracks: [ScriptMediaTrack]
        let surface: ScriptVideoPresentationSurface

        init(tracks: [ScriptMediaTrack], surface: ScriptVideoPresentationSurface) {
            self.tracks = tracks
            self.surface = surface
        }
    }

    private struct FrameNotification: Sendable {
        let nodeID: ObjectIdentifier
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sourceObjectSlot = JSHostSlot("media srcObject")
    private var inbox = DocumentInbox<FrameNotification>()
    private var bindings: [ObjectIdentifier: Binding] = [:]

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        inbox.observe(wake)
    }

    func bind(node: Node, element: JSObject, to streamValue: JSValue) throws {
        detach(node: node)
        guard case .object(let streamObject) = streamValue,
            let stream = streamObject.hostState as? ScriptMediaStream
        else {
            throw JSError.type("HTMLMediaElement.srcObject must be a MediaStream or null")
        }

        let nodeID = ObjectIdentifier(node)
        let surface = ScriptVideoPresentationSurface { [weak self] in
            guard let self else { return }
            self.inbox.post(FrameNotification(nodeID: nodeID), at: self.now())
        }
        let tracks = stream.tracks.compactMap { $0.hostState as? ScriptMediaTrack }.filter {
            $0.kind == .video
        }
        let binding = Binding(tracks: tracks, surface: surface)
        for track in tracks {
            track.addIncomingFrameHandler(for: binding) { [weak surface] frame in
                surface?.receive(frame)
            }
        }
        bindings[nodeID] = binding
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
        for track in binding.tracks { track.removeIncomingFrameHandler(for: binding) }
        binding.surface.close()
        inbox.removeAll { $0.nodeID == nodeID }
        if let element { sourceObjectSlot[element] = nil }
    }

    func detach(in subtree: Node) {
        var pending = [subtree]
        while let node = pending.popLast() {
            detach(node: node)
            pending.append(contentsOf: node.children)
        }
    }

    func image(for node: Node) -> DecodedImage? {
        bindings[ObjectIdentifier(node)]?.surface.decodedImage()
    }

    func sourceObject(for element: JSObject) -> JSValue {
        sourceObjectSlot[element] ?? .null
    }

    /// Called only by the document executor. Returns whether a new natural
    /// size needs layout rather than merely repainting the latest frame.
    func deliver(before deadline: ContinuousClock.Instant?) -> (didPresent: Bool, sizeChanged: Bool) {
        var didPresent = false
        var sizeChanged = false
        while let notification = inbox.take(before: deadline)?.message {
            guard let binding = bindings[notification.nodeID] else { continue }
            didPresent = true
            sizeChanged = binding.surface.takePresentation() || sizeChanged
        }
        return (didPresent, sizeChanged)
    }

    func close() {
        for binding in bindings.values {
            for track in binding.tracks { track.removeIncomingFrameHandler(for: binding) }
            binding.surface.close()
        }
        bindings.removeAll()
        inbox = DocumentInbox()
    }
}

extension ScriptBridge {
    func installVideo(on object: JSObject, node: Node) {
        object.defineThrowingAccessor(
            "srcObject",
            getter: { [weak self] in self?.mediaPresentation.sourceObject(for: object) ?? .null },
            setter: { [weak self, weak object] value in
                guard let self, let object else { return }
                switch value {
                case .null:
                    self.mediaPresentation.detach(node: node, element: object)
                default:
                    try self.mediaPresentation.bind(node: node, element: object, to: value)
                }
                self.needsLayout = true
            }
        )
    }
}
