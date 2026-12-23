import CoreGraphics
import DOM
import JavaScript

/// Something a canvas can paint. Reading its pixels is a separate step, because the
/// caller converts its other arguments first and that can run script.
enum CanvasImageSource {
    case bitmap(ImageBitmapState)
    case offscreen(OffscreenCanvas)
    case element(Node, ScriptBridge)

    struct Pixels {
        /// Nil for a canvas too large to have pixels.
        let image: CGImage?
        let size: CGSize
        let originClean: Bool
    }

    init(_ value: JSValue, in context: JSContext) throws {
        if case .object(let object) = value {
            switch object.hostState {
            case let bitmap as ImageBitmapState:
                self = .bitmap(bitmap)
                return
            case let canvas as OffscreenCanvas:
                self = .offscreen(canvas)
                return
            case let node as Node where node.namespace == .html && ["img", "canvas"].contains(node.tag):
                if let bridge = context.hostObjectCache as? ScriptBridge {
                    self = .element(node, bridge)
                    return
                }
            default: break
            }
        }
        throw JSError.type("Expected an image, canvas, or ImageBitmap")
    }

    /// Nil while an image is still loading.
    func read() throws -> Pixels? {
        switch self {
        case .bitmap(let bitmap):
            guard !bitmap.closed, let image = bitmap.cgImage else {
                throw JSHostException("InvalidStateError", "The ImageBitmap is closed")
            }
            return Pixels(
                image: image,
                size: CGSize(width: image.width, height: image.height),
                originClean: bitmap.originClean
            )
        case .offscreen(let canvas):
            return try Self.canvas(canvas.snapshot(), size: canvas.bitmapDimensions)
        case .element(let node, let bridge) where node.tag == "canvas":
            return try Self.canvas(
                bridge.canvases.snapshot(for: node),
                size: bridge.canvases.dimensions(of: node)
            )
        case .element(let node, let bridge):
            guard let selection = bridge.imageRequests.selection(for: node) else { return nil }
            if selection.state == .broken {
                throw JSHostException("InvalidStateError", "Broken source image")
            }
            guard selection.state == .available, let image = selection.image else { return nil }
            return Pixels(image: image.bitmap, size: image.naturalSize, originClean: image.originClean)
        }
    }

    private static func canvas(
        _ snapshot: (image: CGImage, originClean: Bool)?,
        size: CanvasDimensions
    ) throws -> Pixels {
        guard !size.isEmpty else { throw JSHostException("InvalidStateError", "Empty source canvas") }
        return Pixels(
            image: snapshot?.image,
            size: size.size,
            originClean: snapshot?.originClean ?? true
        )
    }
}
