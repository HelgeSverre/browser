import CoreGraphics
import CoreVideo
import DOM
import Foundation
import JavaScript
import WebRTC

/// Produces WebRTC-ready frames from one canvas. Snapshotting happens on the
/// document executor, while conversion and delivery are serialized on the
/// source's media queue.
final class CanvasCaptureSource: ScriptMediaRawFrameSource, @unchecked Sendable {
    // Only the document executor touches the source element and its tracks.
    weak var canvas: Node?
    let tracks = NSHashTable<ScriptMediaTrack>.weakObjects()

    private let lock = NSLock()
    private let onStop: (UUID) -> Void
    private let queue = DispatchQueue(label: "browser.canvas-capture")
    private let identifier: UUID
    private let requestedRate: Double?
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var stopped = false
    private var frameCaptureRequested = true
    private var lastRequest: TimeInterval?
    private weak var lastImage: CGImage?
    private var settings: ScriptVideoSettings

    init(
        identifier: UUID,
        canvas: Node,
        frameRequestRate: Double?,
        onStop: @escaping (UUID) -> Void
    ) {
        self.identifier = identifier
        self.canvas = canvas
        let dimensions = CanvasDimensions(canvas)
        settings = ScriptVideoSettings(
            width: dimensions.width,
            height: dimensions.height,
            frameRate: frameRequestRate ?? 0
        )
        requestedRate = frameRequestRate
        self.onStop = onStop
    }

    var videoSettings: ScriptVideoSettings? { lock.withLock { settings } }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        lock.withLock {
            let handlerID = UUID()
            guard !stopped else { return handlerID }
            handlers[handlerID] = handler
            return handlerID
        }
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
    }

    /// A paint can make a requested frame visible. The default capture mode
    /// requests a frame after every paint. A zero rate only permits explicit
    /// requests, as required by Media Capture from DOM Elements.
    func canvasDidPaint(_ canvas: Node, originClean: Bool, in bridge: ScriptBridge) {
        for track in tracks.allObjects { track.setMuted(!originClean, in: bridge) }
        let dimensions = bridge.canvases.dimensions(of: canvas)
        lock.withLock {
            settings = ScriptVideoSettings(
                width: dimensions.width,
                height: dimensions.height,
                frameRate: requestedRate ?? 0
            )
        }
        guard originClean else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldCapture = lock.withLock {
            guard !stopped, !handlers.isEmpty else { return false }
            guard !frameCaptureRequested, let rate = requestedRate else { return true }
            return rate > 0 && (lastRequest.map { now - $0 >= 1 / rate } ?? true)
        }
        guard shouldCapture, let snapshot = bridge.canvases.snapshot(for: canvas), snapshot.originClean else {
            return
        }
        // An unchanged 2D canvas returns the same immutable bitmap. Unrelated
        // page repaints must not consume a pending requestFrame().
        guard snapshot.image !== lastImage else { return }
        lastImage = snapshot.image
        lock.withLock {
            lastRequest = now
            frameCaptureRequested = false
        }
        let timestamp = Int64((now * 90_000).rounded(.down))
        queue.async { [weak self, image = snapshot.image] in
            self?.deliver(image, ticks: timestamp)
        }
    }

    /// This only marks the next paint for capture. It intentionally does not
    /// sample synchronously, preventing partial canvas updates from escaping.
    func requestFrame() throws {
        try lock.withLock {
            guard !stopped else {
                throw JSHostException("InvalidStateError", "The canvas capture track has ended")
            }
            frameCaptureRequested = true
        }
    }

    func stop() {
        let didStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            handlers.removeAll()
            return true
        }
        if didStop { onStop(identifier) }
    }

    private func deliver(_ image: CGImage, ticks: Int64) {
        let handlers = lock.withLock { stopped ? [] : Array(handlers.values) }
        guard !handlers.isEmpty, let pixelBuffer = Self.pixelBuffer(from: image) else { return }
        guard let timestamp = try? RTCMediaTime(value: ticks, timescale: 90_000) else { return }
        let frame = RTCTrackRawFrame.video(RTCVideoFrame(pixelBuffer: pixelBuffer, timestamp: timestamp))
        for handler in handlers { handler(frame) }
    }

    private static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                nil,
                image.width,
                image.height,
                kCVPixelFormatType_32BGRA,
                [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                ]
                    as CFDictionary,
                &pixelBuffer
            ) == kCVReturnSuccess, let pixelBuffer,
            CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )
        else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixelBuffer
    }
}
