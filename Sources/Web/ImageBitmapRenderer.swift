import CoreGraphics
import JavaScript

/// The `bitmaprenderer` context. It shows one bitmap at a time and takes it over without a copy.
final class ImageBitmapRenderer: CanvasBackingContext {
    private let surface: any CanvasSurface
    private let alpha: Bool
    private(set) var originClean = true
    /// Nil until a bitmap is transferred. The canvas's dimensions then apply.
    private(set) var bitmapSize: CanvasDimensions?
    private var image: CGImage?
    /// An opaque canvas composites its bitmap over black. The result is kept until either changes.
    private var opaqueImage: CGImage?

    init(surface: any CanvasSurface, alpha: Bool) {
        self.surface = surface
        self.alpha = alpha
    }

    static func install(in context: JSContext) -> JSObject {
        context.installHostInterface("ImageBitmapRenderingContext") { interface in
            interface.getter("canvas") { try from($0).surface.object }
            interface.method("transferFromImageBitmap", length: 1) { receiver, arguments in
                let renderer = try from(receiver)
                switch arguments.first {
                case nil: throw JSError.type("transferFromImageBitmap requires an ImageBitmap or null")
                case .null, .undefined: renderer.show(nil)
                case .some(let value):
                    let bitmap = try ImageBitmapState.from(value)
                    guard let image = bitmap.cgImage else {
                        throw JSHostException("InvalidStateError", "The ImageBitmap is detached")
                    }
                    renderer.show((image, bitmap.originClean))
                    bitmap.close()
                }
                return .undefined
            }
        }
    }

    private static func from(_ receiver: JSValue) throws -> ImageBitmapRenderer {
        guard case .object(let object) = receiver, let state = object.hostState as? ImageBitmapRenderer else {
            throw JSError.type("Expected an ImageBitmapRenderingContext")
        }
        return state
    }

    private func show(_ bitmap: (image: CGImage, originClean: Bool)?) {
        let oldSize = bitmapSize ?? surface.dimensions
        image = bitmap?.image
        bitmapSize = bitmap.map { CanvasDimensions(width: $0.image.width, height: $0.image.height) }
        originClean = bitmap?.originClean ?? true
        opaqueImage = nil
        surface.didPaint(sizeChanged: oldSize != (bitmapSize ?? surface.dimensions))
    }

    func snapshotImage() -> CGImage? {
        guard !alpha else { return image }
        if opaqueImage == nil { opaqueImage = makeOpaqueImage() }
        return opaqueImage
    }

    private func makeOpaqueImage() -> CGImage? {
        let size = bitmapSize ?? surface.dimensions
        guard let blank = size.blankImage, let space = blank.colorSpace,
            let context = CGContext(
                data: nil,
                width: size.width,
                height: size.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: blank.bitmapInfo.rawValue
            )
        else { return nil }
        let bounds = CGRect(origin: .zero, size: size.size)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(bounds)
        if let image { context.draw(image, in: bounds) }
        return context.makeImage()
    }

    /// The new bitmap has the size of the one it replaces.
    func discardImage() {
        image = nil
        originClean = true
        opaqueImage = nil
    }

    func canvasDidResize() {
        // A transferred bitmap keeps its own size.
        if bitmapSize == nil { opaqueImage = nil }
    }

    func didPresentFrame() {}
    func close() { surface.close() }
    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph) {}
}
