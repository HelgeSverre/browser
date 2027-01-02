import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import JavaScript
import Layout

/// The bitmap's natural dimensions are independent of CSS sizing.
struct CanvasDimensions: Equatable {
    let width: Int
    let height: Int
    var size: CGSize { CGSize(width: width, height: height) }
    var isEmpty: Bool { width <= 0 || height <= 0 }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// HTML's non-negative integer parser accepts a leading plus and ignores trailing text.
    init(_ node: Node) {
        width = node.nonNegativeInteger("width") ?? 300
        height = node.nonNegativeInteger("height") ?? 150
    }

    /// The pixels of a canvas nothing has been drawn on.
    var blankImage: CGImage? {
        guard DecodedImage.canRepresentRGBA(width: width, height: height),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: Data(count: width * height * 4) as CFData)
        else { return nil }
        let format = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: format,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// The current pixels of a canvas, or nil when it has none.
func canvasSnapshot(_ backing: (any CanvasBackingContext)?, size: CanvasDimensions) -> (
    image: CGImage, originClean: Bool
)? {
    guard !size.isEmpty, let image = backing?.snapshotImage() ?? size.blankImage else { return nil }
    return (image, backing?.originClean ?? true)
}

final class CanvasPatternState {
    let image: CGImage
    let repetition: CanvasPatternRepetition
    let originClean: Bool
    var transform: CGAffineTransform = .identity

    init(image: CGImage, repetition: CanvasPatternRepetition, originClean: Bool) {
        self.image = image
        self.repetition = repetition
        self.originClean = originClean
    }

    var fill: CanvasPatternFill {
        CanvasPatternFill(image: image, repetition: repetition, transform: transform)
    }

    static func from(_ receiver: JSValue) throws -> CanvasPatternState {
        guard case .object(let object) = receiver, let state = object.hostState as? CanvasPatternState
        else { throw JSError.type("Expected a CanvasPattern") }
        return state
    }
}

final class CanvasGradient {
    private let shape: CanvasGradientPaint.Shape
    private var stops: [(offset: Double, color: GradientColor)] = []
    private var cachedPaint: CanvasGradientPaint?

    init(shape: CanvasGradientPaint.Shape) {
        self.shape = shape
    }

    func addColorStop(offset: Double, color: GradientColor) {
        stops.append((offset, color))
        cachedPaint = nil
    }

    var paint: CanvasGradientPaint {
        if let cachedPaint { return cachedPaint }
        // Stable ordering preserves the discontinuity between coincident stops.
        stops.sort { $0.offset < $1.offset }
        let result = CanvasGradientPaint(shape: shape, stops: paintStops())
        cachedPaint = result
        return result
    }

    private typealias Stop = (offset: Double, color: SIMD4<Float>)

    /// Core Graphics interpolates in sRGB. For gradients with modern color
    /// stops, subdivide the Oklab curve until the midpoint error is below
    /// half a channel step in the canvas's 8-bit backing store.
    private func paintStops() -> [Stop] {
        let colors = stops.map { (offset: $0.offset, color: $0.color.rgba) }
        guard colors.count > 1, stops.contains(where: { !$0.color.isLegacy }) else { return colors }
        var result = [colors[0]]
        func lab(_ stop: Stop) -> SIMD3<Double> {
            let value = stop.color
            return oklab(from: SIMD3(Double(value.x), Double(value.y), Double(value.z)))
        }
        func append(_ left: Stop, _ right: Stop, from: SIMD3<Double>, to: SIMD3<Double>) {
            let offset = (left.offset + right.offset) * 0.5
            let middle = (from + to) * 0.5
            if offset > left.offset, offset < right.offset, middle != from, middle != to {
                let rgb = gamutMappedSRGB(for: middle)
                let linear = (left.color + right.color) * 0.5
                let color = SIMD4(SIMD3<Float>(rgb), linear.w)
                let delta = color - linear
                if max(delta.max(), -delta.min()) > 0.5 / 255 {
                    let stop = (offset, color)
                    append(left, stop, from: from, to: middle)
                    append(stop, right, from: middle, to: to)
                    return
                }
            }
            result.append(right)
        }
        for (left, right) in zip(colors, colors.dropFirst()) {
            append(left, right, from: lab(left), to: lab(right))
        }
        return result
    }
}

enum CanvasStyle {
    case color(SIMD4<Float>)
    case pattern(JSObject, CanvasPatternState)
    case gradient(JSObject, CanvasGradient)

    var paint: CanvasPaint {
        switch self {
        case .color(let color): .color(color)
        case .pattern(_, let pattern): .pattern(pattern.fill)
        case .gradient(_, let gradient): .gradient(gradient.paint)
        }
    }

    var originClean: Bool {
        switch self {
        case .color, .gradient: true
        case .pattern(_, let pattern): pattern.originClean
        }
    }

    var jsValue: JSValue {
        switch self {
        case .color(let color): .string(CanvasDrawingState.serializeColor(color))
        case .pattern(let object, _), .gradient(let object, _): .object(object)
        }
    }

    var styleObject: JSObject? {
        switch self {
        case .color: nil
        case .pattern(let object, _), .gradient(let object, _): object
        }
    }

    /// `ink` is the color of the canvas element.
    static func from(
        _ value: JSValue,
        in context: JSContext,
        ink: @autoclosure () -> SIMD4<Float>
    ) throws -> CanvasStyle? {
        if case .object(let object) = value {
            if let pattern = object.hostState as? CanvasPatternState { return .pattern(object, pattern) }
            if let gradient = object.hostState as? CanvasGradient {
                return .gradient(object, gradient)
            }
        }
        return canvasColor(try context.string(value), ink: ink()).map(Self.color)
    }
}

struct CanvasDrawingState {
    var transform: CGAffineTransform = .identity
    var clips: [CanvasClipPath] = []
    var fillStyle: CanvasStyle = .color(SIMD4<Float>(0, 0, 0, 1))
    var strokeStyle: CanvasStyle = .color(SIMD4<Float>(0, 0, 0, 1))
    var lineWidth = 1.0
    var lineCap = "butt"
    var lineJoin = "miter"
    var miterLimit = 10.0
    var lineDash: [Double] = []
    var lineDashOffset = 0.0
    var globalAlpha = 1.0
    var globalCompositeOperation = "source-over"
    var imageSmoothingEnabled = true
    var imageSmoothingQuality = "low"
    var shadowColor = SIMD4<Float>.zero
    var shadowBlur = 0.0
    var shadowOffsetX = 0.0
    var shadowOffsetY = 0.0
    var filter = CanvasFilter.none
    var text = CanvasTextState()

    var stroke: CanvasStroke {
        CanvasStroke(
            lineWidth: lineWidth,
            lineCap: cgLineCap,
            lineJoin: cgLineJoin,
            miterLimit: miterLimit,
            lineDash: lineDash,
            lineDashOffset: lineDashOffset
        )
    }

    var cgLineCap: CGLineCap {
        switch lineCap {
        case "round": .round
        case "square": .square
        default: .butt
        }
    }

    var cgLineJoin: CGLineJoin {
        switch lineJoin {
        case "round": .round
        case "bevel": .bevel
        default: .miter
        }
    }

    var cgBlendMode: CGBlendMode {
        Self.compositeModes[globalCompositeOperation] ?? .normal
    }

    static let compositeModes: [String: CGBlendMode] = [
        "source-over": .normal,
        "source-in": .sourceIn,
        "source-out": .sourceOut,
        "source-atop": .sourceAtop,
        "destination-over": .destinationOver,
        "destination-in": .destinationIn,
        "destination-out": .destinationOut,
        "destination-atop": .destinationAtop,
        "lighter": .plusLighter,
        "copy": .copy,
        "xor": .xor,
        "multiply": .multiply,
        "screen": .screen,
        "overlay": .overlay,
        "darken": .darken,
        "lighten": .lighten,
        "color-dodge": .colorDodge,
        "color-burn": .colorBurn,
        "hard-light": .hardLight,
        "soft-light": .softLight,
        "difference": .difference,
        "exclusion": .exclusion,
        "hue": .hue,
        "saturation": .saturation,
        "color": .color,
        "luminosity": .luminosity,
    ]

    static func serializeColor(_ color: SIMD4<Float>) -> String {
        let r = Int((max(0, min(1, color.x)) * 255).rounded())
        let g = Int((max(0, min(1, color.y)) * 255).rounded())
        let b = Int((max(0, min(1, color.z)) * 255).rounded())
        let a = max(0, min(1, Double(color.w)))
        if a >= 1 {
            return String(format: "#%02x%02x%02x", r, g, b)
        }
        let roundedAlpha = (a * 1000).rounded() / 1000
        let alphaText =
            roundedAlpha == roundedAlpha.rounded()
            ? String(Int(roundedAlpha))
            : String(roundedAlpha)
        return "rgba(\(r), \(g), \(b), \(alphaText))"
    }
}

private func canvasTextOffset(_ state: CanvasTextState, width: CGFloat) -> CGFloat {
    let rightToLeft = state.direction == "rtl"
    return switch state.align {
    case "right": -width
    case "center": -width / 2
    case "end": rightToLeft ? 0 : -width
    case "start": rightToLeft ? -width : 0
    default: 0
    }
}

private struct CanvasBaselines {
    let ascent: CGFloat
    let descent: CGFloat
    let emAscent: CGFloat
    let emDescent: CGFloat
    let offset: CGFloat
    var hanging: CGFloat { ascent * 0.8 }

    init(_ state: CanvasTextState) {
        // Use the first font's typographic metrics, not the union of all
        // glyph outlines. Alignment must not change with the measured string.
        let rawAscent = CTFontGetAscent(state.font.coreText)
        let rawDescent = CTFontGetDescent(state.font.coreText)
        let ascent = rawAscent.rounded()
        let descent = rawDescent.rounded()
        let height = rawAscent + rawDescent
        let emAscent = height > 0 ? state.font.size * rawAscent / height : state.font.size
        let emDescent = state.font.size - emAscent
        self.ascent = ascent
        self.descent = descent
        self.emAscent = emAscent
        self.emDescent = emDescent
        // HTML Canvas 2D §4.12.5.1.10–11: top/middle/bottom align to the em square,
        // while hanging/alphabetic/ideographic align to their respective baselines.
        offset =
            switch state.baseline {
            case "top": emAscent
            case "hanging": ascent * 0.8
            case "middle": (emAscent - emDescent) / 2
            case "ideographic": -descent
            case "bottom": -emDescent
            default: 0
            }
    }
}

/// Metrics returned by `CanvasRenderingContext2D.measureText`.
private final class CanvasTextMetrics {
    let width: Double
    let actualBoundingBoxLeft: Double
    let actualBoundingBoxRight: Double
    let fontBoundingBoxAscent: Double
    let fontBoundingBoxDescent: Double
    let actualBoundingBoxAscent: Double
    let actualBoundingBoxDescent: Double
    let emHeightAscent: Double
    let emHeightDescent: Double
    let hangingBaseline: Double
    let alphabeticBaseline: Double
    let ideographicBaseline: Double

    init?(text: String, state: CanvasTextState) {
        let line = canvasTextLine(text, state: state)
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        guard advance.isFinite else { return nil }

        let glyphBounds = outlineBounds(of: line)
        let baselines = CanvasBaselines(state)
        let baseline = baselines.offset
        let hasInk = !glyphBounds.isNull && !glyphBounds.isEmpty
        let offset = Double(canvasTextOffset(state, width: CGFloat(advance)))

        width = max(0, advance)
        actualBoundingBoxLeft = hasInk ? -glyphBounds.minX - offset : 0
        actualBoundingBoxRight = hasInk ? glyphBounds.maxX + offset : 0
        fontBoundingBoxAscent = baselines.ascent - baseline
        fontBoundingBoxDescent = baselines.descent + baseline
        actualBoundingBoxAscent = (hasInk ? glyphBounds.maxY : 0) - baseline
        actualBoundingBoxDescent = (hasInk ? -glyphBounds.minY : 0) + baseline
        emHeightAscent = baselines.emAscent - baseline
        emHeightDescent = baselines.emDescent + baseline
        hangingBaseline = baselines.hanging - baseline
        alphabeticBaseline = -baseline
        ideographicBaseline = -baselines.descent - baseline
    }
}

private struct CanvasTextLayout {
    let path: CGPath

    init?(
        text: String,
        state: CanvasDrawingState,
        x: Double,
        y: Double,
        maxWidth: Double?
    ) {
        guard !text.isEmpty, state.text.font.size > 0 else { return nil }
        let line = canvasTextLine(text, state: state.text)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        guard width.isFinite else { return nil }
        if let maxWidth, !maxWidth.isFinite || maxWidth <= 0 { return nil }
        let effectiveWidth = min(width, maxWidth ?? width)
        let alignedX = CGFloat(x) + canvasTextOffset(state.text, width: effectiveWidth)
        let baseline = CGFloat(y) + CanvasBaselines(state.text).offset
        let glyphs = glyphPath(line, at: .zero)
        var transform = state.transform.translatedBy(x: alignedX, y: baseline)
        if width > effectiveWidth { transform = transform.scaledBy(x: effectiveWidth / width, y: 1) }
        guard let transformed = glyphs.copy(using: &transform) else { return nil }
        path = transformed
    }
}

/// The canvas that a rendering context draws to.
protocol CanvasSurface: AnyObject {
    var dimensions: CanvasDimensions { get }
    /// The value of the context's `canvas` attribute.
    var object: JSValue { get }
    /// What a text direction of "inherit" resolves to.
    var textDirection: String { get }
    /// What relative lengths and `currentcolor` resolve to.
    var fontStyleSource: CanvasFontStyleSource { get }
    var backing: (any CanvasBackingContext)? { get set }
    func didPaint(sizeChanged: Bool)
    func close()
}

extension CanvasSurface {
    func didPaint() { didPaint(sizeChanged: false) }
}

/// Shared lifecycle and snapshot contract implemented by 2D and WebGL canvas contexts.
protocol CanvasBackingContext: AnyObject {
    var originClean: Bool { get }
    /// The size of a bitmap that does not follow the canvas's own dimensions.
    var bitmapSize: CanvasDimensions? { get }
    func snapshotImage() -> CGImage?
    /// Replaces the bitmap with a transparent one and keeps the drawing state.
    func discardImage()
    func canvasDidResize()
    func didPresentFrame()
    func close()
    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph)
}

extension CanvasBackingContext {
    var bitmapSize: CanvasDimensions? { nil }
}

/// A dimension assignment resets the backing store synchronously, including
/// assignments of the current value and changes made with setAttribute.
class CanvasContext: CanvasBackingContext, CanvasPathOwner {
    class var interfaceName: String { "CanvasRenderingContext2D" }

    let surface: any CanvasSurface
    var bitmap: CanvasBitmap?
    var originClean = true
    let willReadFrequently: Bool
    var state = CanvasDrawingState()
    var stack: [CanvasDrawingState] = []
    var path = CGMutablePath()
    var pathTransform: CGAffineTransform { state.transform }

    init(surface: any CanvasSurface, willReadFrequently: Bool) {
        self.surface = surface
        self.willReadFrequently = willReadFrequently
    }

    func snapshotImage() -> CGImage? {
        bitmap?.image
    }

    func discardImage() {
        bitmap = nil
        originClean = true
    }

    func didPresentFrame() {}

    func close() { surface.close() }

    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph) {
        func visit(_ drawing: CanvasDrawingState) {
            if let fill = drawing.fillStyle.styleObject {
                graph.visitCached(fill, alongside: contextObject)
            }
            if let stroke = drawing.strokeStyle.styleObject {
                graph.visitCached(stroke, alongside: contextObject)
            }
        }
        visit(state)
        for saved in stack { visit(saved) }
    }

    func canvasDidResize() {
        discardImage()
        state = CanvasDrawingState()
        stack.removeAll()
        path = CGMutablePath()
    }

    func ensureBitmap() -> CanvasBitmap? {
        if let bitmap { return bitmap }
        let size = surface.dimensions
        guard let created = CanvasBitmap(width: size.width, height: size.height) else { return nil }
        bitmap = created
        return created
    }

    func fill(_ path: CGPath, evenOdd: Bool = false) -> Bool {
        guard !path.isEmpty, let bitmap = ensureBitmap() else { return false }
        if !state.fillStyle.originClean { originClean = false }
        return bitmap.fillPath(
            path,
            evenOdd: evenOdd,
            paint: state.fillStyle.paint,
            transform: state.transform,
            alpha: state.globalAlpha,
            blendMode: state.cgBlendMode,
            clips: state.clips,
            effects: effects
        )
    }

    func stroke(_ path: CGPath) -> Bool {
        guard !path.isEmpty, let bitmap = ensureBitmap() else { return false }
        if !state.strokeStyle.originClean { originClean = false }
        return bitmap.strokePath(
            path,
            transform: state.transform,
            paint: state.strokeStyle.paint,
            stroke: state.stroke,
            alpha: state.globalAlpha,
            blendMode: state.cgBlendMode,
            clips: state.clips,
            effects: effects
        )
    }

    static func from(_ receiver: JSValue) throws -> Self {
        guard case .object(let object) = receiver, let state = object.hostState as? Self else {
            throw JSError.type("Expected an instance of \(interfaceName)")
        }
        return state
    }
}

/// The two interfaces share their members, but neither accepts the other's receivers.
private final class ElementCanvasContext: CanvasContext {}

private final class OffscreenCanvasContext: CanvasContext {
    override class var interfaceName: String { "OffscreenCanvasRenderingContext2D" }
}

/// The canvas interfaces of one realm. A document and a worker install the same drawing code.
final class CanvasRealm {
    unowned let context: JSContext
    unowned let events: EventInterfaces
    private let matrixPrototypeProvider: () -> JSObject
    var matrixPrototype: JSObject { matrixPrototypeProvider() }
    let blobPrototype: JSObject
    private var patternPrototype: JSObject!
    private var gradientPrototype: JSObject!
    private var elementContextPrototype: JSObject?
    private var offscreenContextPrototype: JSObject!
    private var bitmapRendererPrototype: JSObject!
    private let imagePrototype: JSObject
    private(set) var offscreenPrototype: JSObject!
    private var webglBindings: WebGLBindings?
    var webgl: WebGLBindings {
        if let webglBindings { return webglBindings }
        let installed = WebGLBindings(self)
        webglBindings = installed
        return installed
    }
    /// Offscreen canvases with a frame that their placeholder element has not received.
    private var painted: [OffscreenCanvas] = []

    init(
        in context: JSContext,
        events: EventInterfaces,
        matrixPrototype: @escaping () -> JSObject,
        blobPrototype: JSObject,
        isWindow: Bool
    ) {
        self.context = context
        self.events = events
        self.matrixPrototypeProvider = matrixPrototype
        self.blobPrototype = blobPrototype
        CanvasPath2D.install(in: context)
        imagePrototype = ImageData.install(in: context)
        if !isWindow {
            context.defineLazyGlobals(schema: LazyWebAPIs.webGL) { [weak self] _ in
                guard let self else { return }
                _ = self.webgl
            }
        }
        let textMetricsPrototype = context.installHostInterface("TextMetrics") { metrics in
            let properties: [(String, (CanvasTextMetrics) -> Double)] = [
                ("width", { $0.width }),
                ("actualBoundingBoxLeft", { $0.actualBoundingBoxLeft }),
                ("actualBoundingBoxRight", { $0.actualBoundingBoxRight }),
                ("fontBoundingBoxAscent", { $0.fontBoundingBoxAscent }),
                ("fontBoundingBoxDescent", { $0.fontBoundingBoxDescent }),
                ("actualBoundingBoxAscent", { $0.actualBoundingBoxAscent }),
                ("actualBoundingBoxDescent", { $0.actualBoundingBoxDescent }),
                ("emHeightAscent", { $0.emHeightAscent }),
                ("emHeightDescent", { $0.emHeightDescent }),
                ("hangingBaseline", { $0.hangingBaseline }),
                ("alphabeticBaseline", { $0.alphabeticBaseline }),
                ("ideographicBaseline", { $0.ideographicBaseline }),
            ]
            for (name, value) in properties {
                metrics.getter(name) { receiver in
                    guard case .object(let object) = receiver,
                        let state = object.hostState as? CanvasTextMetrics
                    else {
                        throw JSError.type("TextMetrics.\(name) requires a TextMetrics receiver")
                    }
                    return .number(value(state))
                }
            }
        }
        patternPrototype = context.installHostInterface("CanvasPattern") { pattern in
            pattern.method("setTransform", length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let state = try CanvasPatternState.from(receiver)
                if let transform = try DOMMatrixValue.affineTransform(
                    arguments.first ?? .undefined,
                    in: self.context
                ) {
                    state.transform = transform
                }
                return .undefined
            }
        }
        gradientPrototype = context.installHostInterface("CanvasGradient") { gradient in
            gradient.method("addColorStop", length: 2) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                guard case .object(let object) = receiver,
                    let state = object.hostState as? CanvasGradient
                else {
                    throw JSError.type("Expected a CanvasGradient")
                }
                guard arguments.count >= 2 else {
                    throw JSError.type("addColorStop requires an offset and color")
                }
                let offset = try self.context.number(arguments[0])
                guard offset.isFinite else {
                    throw JSError.type("Canvas gradient offset must be finite")
                }
                let color = try self.context.string(arguments[1])
                guard (0...1).contains(offset) else {
                    throw JSHostException("IndexSizeError", "Canvas gradient offset must be between 0 and 1")
                }
                guard let parsed = GradientColor(color) else {
                    throw JSHostException("SyntaxError", "Canvas gradient color must be a CSS color")
                }
                state.addColorStop(offset: offset, color: parsed)
                return .undefined
            }
        }
        func installContext<Context: CanvasContext>(_: Context.Type) -> JSObject {
            context.installHostInterface(Context.interfaceName) { interface in
                installMembers(for: Context.self, on: interface, textMetricsPrototype: textMetricsPrototype)
            }
        }
        if isWindow { elementContextPrototype = installContext(ElementCanvasContext.self) }
        offscreenContextPrototype = installContext(OffscreenCanvasContext.self)
        bitmapRendererPrototype = ImageBitmapRenderer.install(in: context)
        offscreenPrototype = OffscreenCanvas.install(in: self)
        events.ports.canvases = self
    }

    private func installMembers<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        textMetricsPrototype: JSObject
    ) {
        context.getter("canvas") { try Context.from($0).surface.object }
        Self.installStateProperties(for: Context.self, on: context, realm: self)
        Self.installEffectProperties(for: Context.self, on: context, realm: self)
        Self.installTextProperties(for: Context.self, on: context, realm: self)
        Self.installStateMethods(for: Context.self, on: context, realm: self)
        Self.installTransformMethods(for: Context.self, on: context, realm: self)
        Self.installRectAndPathMethods(for: Context.self, on: context, realm: self)
        Self.installTextMethods(
            for: Context.self,
            on: context,
            realm: self,
            textMetricsPrototype: textMetricsPrototype
        )
        context.method("createPattern", length: 2) { [weak self] receiver, arguments in
            _ = try Context.from(receiver)
            return try self?.createPattern(arguments) ?? .null
        }
        context.method("createLinearGradient", length: 4) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try Context.from(receiver)
            return try self.createGradient(arguments, .linear)
        }
        context.method("createRadialGradient", length: 6) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try Context.from(receiver)
            return try self.createGradient(arguments, .radial)
        }
        context.method("createConicGradient", length: 3) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try Context.from(receiver)
            return try self.createGradient(arguments, .conic)
        }
        context.method("createImageData", length: 1) { [weak self] receiver, arguments in
            _ = try Context.from(receiver)
            return try self?.createImageData(arguments) ?? .undefined
        }
        context.method("drawImage", length: 3) { [weak self] receiver, arguments in
            let target = try Context.from(receiver)
            try self?.drawImage(arguments, into: target)
            return .undefined
        }
        context.method("getImageData", length: 4) { [weak self] receiver, arguments in
            let target = try Context.from(receiver)
            return try self?.getImageData(arguments, from: target) ?? .undefined
        }
        context.method("putImageData", length: 3) { [weak self] receiver, arguments in
            let target = try Context.from(receiver)
            try self?.putImageData(arguments, into: target)
            return .undefined
        }
    }

    /// The context for a canvas whose context mode is `existing`, or null when the
    /// canvas has another mode or the type is unsupported.
    func context(
        _ type: String,
        existing: JSObject?,
        options: JSValue?,
        surface: () -> any CanvasSurface
    ) throws -> JSObject? {
        switch type {
        case "2d":
            if let existing { return existing.hostState is CanvasContext ? existing : nil }
            var willReadFrequently = false
            if case .object? = options, let options {
                willReadFrequently = try context.property("willReadFrequently", of: options).isTruthy
            }
            let surface = surface()
            let object: JSObject
            if surface is OffscreenSurface {
                object = context.makeHostObject(prototype: offscreenContextPrototype)
                object.hostState = OffscreenCanvasContext(
                    surface: surface,
                    willReadFrequently: willReadFrequently
                )
            } else {
                guard let elementContextPrototype else { return nil }
                object = context.makeHostObject(prototype: elementContextPrototype)
                object.hostState = ElementCanvasContext(
                    surface: surface,
                    willReadFrequently: willReadFrequently
                )
            }
            surface.backing = object.hostState as? any CanvasBackingContext
            return object
        case "webgl", "experimental-webgl", "webgl2":
            let isWebGL2 = type == "webgl2"
            if let existing {
                return (existing.hostState as? WebGLContext)?.isWebGL2 == isWebGL2 ? existing : nil
            }
            let attributes = try WebGLBindings.parseAttributes(options, in: context)
            let surface = surface()
            guard
                let state = WebGLContext(
                    surface: surface,
                    realm: self,
                    attributes: attributes,
                    isWebGL2: isWebGL2
                )
            else {
                surface.close()
                if case .object(let canvas) = surface.object {
                    _ = try? events.dispatchWebGLContextEvent(
                        "webglcontextcreationerror",
                        on: canvas,
                        statusMessage: "Could not create a WebGL context"
                    )
                }
                return nil
            }
            let prototype = isWebGL2 ? webgl.context2Prototype : webgl.context1Prototype
            let object = context.makeHostObject(prototype: prototype)
            object.hostState = state
            surface.backing = state
            return object
        case "bitmaprenderer":
            if let existing { return existing.hostState is ImageBitmapRenderer ? existing : nil }
            var alpha = true
            if case .object? = options, let options {
                let field = try context.property("alpha", of: options)
                if case .undefined = field {} else { alpha = field.isTruthy }
            }
            let surface = surface()
            let state = ImageBitmapRenderer(surface: surface, alpha: alpha)
            let object = context.makeHostObject(prototype: bitmapRendererPrototype)
            object.hostState = state
            surface.backing = state
            return object
        default:
            return nil
        }
    }

    func didPaint(_ canvas: OffscreenCanvas) {
        if !painted.contains(where: { $0 === canvas }) { painted.append(canvas) }
    }

    /// Runs after a task and its microtasks, so an element never shows a partial drawing.
    func sendFrames() {
        guard !painted.isEmpty else { return }
        let canvases = painted
        painted.removeAll()
        for canvas in canvases { canvas.sendFrame() }
    }

    private static func installStateProperties<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        context.accessor(
            "fillStyle",
            get: { try Context.from($0).state.fillStyle.jsValue },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                if let style = try CanvasStyle.from(
                    value,
                    in: realm.context,
                    ink: target.surface.fontStyleSource.color
                ) {
                    target.state.fillStyle = style
                }
            }
        )
        context.accessor(
            "strokeStyle",
            get: { try Context.from($0).state.strokeStyle.jsValue },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                if let style = try CanvasStyle.from(
                    value,
                    in: realm.context,
                    ink: target.surface.fontStyleSource.color
                ) {
                    target.state.strokeStyle = style
                }
            }
        )
        context.accessor(
            "lineDashOffset",
            get: { .number(try Context.from($0).state.lineDashOffset) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let offset = try realm.context.number(value)
                if offset.isFinite { target.state.lineDashOffset = offset }
            }
        )
        context.method("setLineDash", length: 1) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard let first = arguments.first else {
                throw JSError.type("setLineDash requires a sequence of numbers")
            }
            var segments: [Double] = []
            var valid = true
            let iterable = try realm.context.forEachIterable(first) { item in
                let value = try realm.context.number(item)
                if !value.isFinite || value < 0 {
                    valid = false
                } else {
                    segments.append(value)
                }
            }
            guard iterable else {
                throw JSError.type("setLineDash requires an iterable sequence of numbers")
            }
            guard valid else { return .undefined }
            if segments.count % 2 == 1 { segments.append(contentsOf: segments) }
            target.state.lineDash = segments
            return .undefined
        }
        context.method("getLineDash", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            return try realm.context.makeArray(target.state.lineDash.map(JSValue.number))
        }
        context.accessor(
            "lineWidth",
            get: { .number(try Context.from($0).state.lineWidth) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let width = try realm.context.number(value)
                if width.isFinite && width > 0 { target.state.lineWidth = width }
            }
        )
        context.accessor(
            "lineCap",
            get: { .string(try Context.from($0).state.lineCap) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let cap = try realm.context.string(value)
                if ["butt", "round", "square"].contains(cap) { target.state.lineCap = cap }
            }
        )
        context.accessor(
            "lineJoin",
            get: { .string(try Context.from($0).state.lineJoin) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let join = try realm.context.string(value)
                if ["miter", "round", "bevel"].contains(join) { target.state.lineJoin = join }
            }
        )
        context.accessor(
            "miterLimit",
            get: { .number(try Context.from($0).state.miterLimit) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let limit = try realm.context.number(value)
                if limit.isFinite && limit > 0 { target.state.miterLimit = limit }
            }
        )
        context.accessor(
            "globalAlpha",
            get: { .number(try Context.from($0).state.globalAlpha) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let alpha = try realm.context.number(value)
                if alpha.isFinite && alpha >= 0 && alpha <= 1 { target.state.globalAlpha = alpha }
            }
        )
        context.accessor(
            "globalCompositeOperation",
            get: { .string(try Context.from($0).state.globalCompositeOperation) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let mode = try realm.context.string(value)
                if CanvasDrawingState.compositeModes[mode] != nil {
                    target.state.globalCompositeOperation = mode
                }
            }
        )
        // The settings in effect: a request for an opaque, wide-gamut or desynchronized canvas is not honored.
        context.method("getContextAttributes", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            let settings = try realm.context.makeObject()
            settings["alpha"] = .boolean(true)
            settings["colorSpace"] = .string("srgb")
            settings["desynchronized"] = .boolean(false)
            settings["willReadFrequently"] = .boolean(target.willReadFrequently)
            return .object(settings)
        }
        context.accessor(
            "imageSmoothingEnabled",
            get: { .boolean(try Context.from($0).state.imageSmoothingEnabled) },
            set: { receiver, value in
                try Context.from(receiver).state.imageSmoothingEnabled = value.isTruthy
            }
        )
        context.accessor(
            "font",
            get: { .string(try Context.from($0).state.text.font.css) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let font = try realm.context.string(value)
                target.state.text.setFont(font)
            }
        )
        context.accessor(
            "textAlign",
            get: { .string(try Context.from($0).state.text.align) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let align = try realm.context.string(value)
                if ["start", "end", "left", "right", "center"].contains(align) {
                    target.state.text.align = align
                }
            }
        )
        context.accessor(
            "textBaseline",
            get: { .string(try Context.from($0).state.text.baseline) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let baseline = try realm.context.string(value)
                if ["top", "hanging", "middle", "alphabetic", "ideographic", "bottom"].contains(baseline) {
                    target.state.text.baseline = baseline
                }
            }
        )
        context.accessor(
            "direction",
            get: { .string(try Context.from($0).state.text.direction) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let direction = try realm.context.string(value)
                if ["ltr", "rtl", "inherit"].contains(direction) {
                    target.state.text.direction = direction
                }
            }
        )
    }

    private static func installStateMethods<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        context.method("save", length: 0) { receiver, _ in
            let target = try Context.from(receiver)
            target.stack.append(target.state)
            return .undefined
        }
        context.method("restore", length: 0) { receiver, _ in
            let target = try Context.from(receiver)
            if let saved = target.stack.popLast() { target.state = saved }
            return .undefined
        }
        // Contexts keep their pixels in memory for as long as they live, so none is ever lost.
        context.method("isContextLost", length: 0) { receiver, _ in
            _ = try Context.from(receiver)
            return .boolean(false)
        }
        context.method("reset", length: 0) { receiver, _ in
            let target = try Context.from(receiver)
            target.bitmap = nil
            target.state = CanvasDrawingState()
            target.stack.removeAll()
            target.path = CGMutablePath()
            target.surface.didPaint()
            return .undefined
        }
    }

    private static func installTransformMethods<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        context.method("scale", length: 2) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("scale requires x and y") }
            let x = try realm.context.number(arguments[0])
            let y = try realm.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            target.state.transform = target.state.transform.scaledBy(x: x, y: y)
            return .undefined
        }
        context.method("rotate", length: 1) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard let first = arguments.first else { throw JSError.type("rotate requires an angle") }
            let angle = try realm.context.number(first)
            guard angle.isFinite else { return .undefined }
            target.state.transform = target.state.transform.rotated(by: angle)
            return .undefined
        }
        context.method("translate", length: 2) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("translate requires x and y") }
            let x = try realm.context.number(arguments[0])
            let y = try realm.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            target.state.transform = target.state.transform.translatedBy(x: x, y: y)
            return .undefined
        }
        context.method("transform", length: 6) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 6 else { throw JSError.type("transform requires 6 matrix components") }
            let values = try arguments.prefix(6).map { try realm.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            let next = CGAffineTransform(
                a: values[0],
                b: values[1],
                c: values[2],
                d: values[3],
                tx: values[4],
                ty: values[5]
            )
            target.state.transform = next.concatenating(target.state.transform)
            return .undefined
        }
        context.method("setTransform", length: 0) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            if arguments.count <= 1 {
                if let transform = try DOMMatrixValue.affineTransform(
                    arguments.first ?? .undefined,
                    in: realm.context
                ) {
                    target.state.transform = transform
                }
                return .undefined
            }
            guard arguments.count >= 6 else {
                throw JSError.type("setTransform requires 6 matrix components")
            }
            let values = try arguments.prefix(6).map { try realm.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            target.state.transform = CGAffineTransform(
                a: values[0],
                b: values[1],
                c: values[2],
                d: values[3],
                tx: values[4],
                ty: values[5]
            )
            return .undefined
        }
        context.method("getTransform", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .undefined }
            let transform = try Context.from(receiver).state.transform
            return try DOMMatrix.snapshot(transform, in: realm.context, prototype: realm.matrixPrototype)
        }
        context.method("resetTransform", length: 0) { receiver, _ in
            try Context.from(receiver).state.transform = .identity
            return .undefined
        }
    }

    private static func parseFillRule(_ value: JSValue?, in context: JSContext) throws -> Bool {
        guard let value else { return false }
        if case .undefined = value { return false }
        let rule = try context.string(value)
        switch rule {
        case "nonzero": return false
        case "evenodd": return true
        default: throw JSError.type("Invalid CanvasFillRule: \(rule)")
        }
    }

    private static func resolvedTextState(for target: CanvasContext) -> CanvasTextState {
        var text = target.state.text
        if text.direction == "inherit" { text.direction = target.surface.textDirection }
        text.resolveSpacing(relativeTo: { target.surface.fontStyleSource })
        return text
    }

    private static func installTextMethods<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm,
        textMetricsPrototype: JSObject
    ) {
        context.method("measureText", length: 1) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard let argument = arguments.first else {
                throw JSError.type("measureText requires text")
            }
            let text = try realm.context.string(argument)
            guard
                let metrics = CanvasTextMetrics(
                    text: text,
                    state: resolvedTextState(for: target)
                )
            else {
                throw JSError.type("Cannot measure text")
            }
            let object = realm.context.makeHostObject(prototype: textMetricsPrototype)
            object.hostState = metrics
            return .object(object)
        }
        for (name, stroke) in [("fillText", false), ("strokeText", true)] {
            context.method(name, length: 3) { [weak realm] receiver, arguments in
                guard let realm else { return .undefined }
                let target = try Context.from(receiver)
                guard arguments.count >= 3 else { throw JSError.type("\(name) requires text, x, and y") }
                let text = try realm.context.string(arguments[0])
                let x = try realm.context.number(arguments[1])
                let y = try realm.context.number(arguments[2])
                let maxWidth = arguments.count >= 4 ? try realm.context.number(arguments[3]) : nil
                var drawing = target.state
                drawing.text = resolvedTextState(for: target)
                guard x.isFinite, y.isFinite,
                    let layout = CanvasTextLayout(
                        text: text,
                        state: drawing,
                        x: x,
                        y: y,
                        maxWidth: maxWidth
                    )
                else { return .undefined }
                let painted = stroke ? target.stroke(layout.path) : target.fill(layout.path)
                if painted { target.surface.didPaint() }
                return .undefined
            }
        }
    }

    private static func installRectAndPathMethods<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        context.method("clearRect", length: 4) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("clearRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try realm.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3]).standardized
            guard !rect.isEmpty, let bitmap = target.bitmap else { return .undefined }
            if bitmap.clearRect(rect, transform: target.state.transform, clips: target.state.clips) {
                target.surface.didPaint()
            }
            return .undefined
        }
        context.method("fillRect", length: 4) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("fillRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try realm.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            guard values[2] != 0, values[3] != 0 else {
                return .undefined
            }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            let path = canvasRectPath(rect, transform: target.state.transform)
            if target.fill(path) { target.surface.didPaint() }
            return .undefined
        }
        context.method("strokeRect", length: 4) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("strokeRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try realm.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            guard values[2] != 0 || values[3] != 0 else {
                return .undefined
            }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            let path = canvasRectPath(rect, transform: target.state.transform)
            if target.stroke(path) { target.surface.didPaint() }
            return .undefined
        }
        context.method("beginPath", length: 0) { receiver, _ in
            try Context.from(receiver).path = CGMutablePath()
            return .undefined
        }
        installCanvasPath(on: context, in: realm.context, receiver: Context.from)
        context.method("fill", length: 0) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            let input = try PathArgument(arguments, coordinates: 0, hasFillRule: true)
            let evenOdd = try parseFillRule(input.rest.first, in: realm.context)
            if target.fill(input.resolve(in: target), evenOdd: evenOdd) { target.surface.didPaint() }
            return .undefined
        }
        context.method("stroke", length: 0) { receiver, arguments in
            let target = try Context.from(receiver)
            let input = try PathArgument(arguments, coordinates: 0, hasFillRule: false)
            if target.stroke(input.resolve(in: target)) { target.surface.didPaint() }
            return .undefined
        }
        context.method("clip", length: 0) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let target = try Context.from(receiver)
            let input = try PathArgument(arguments, coordinates: 0, hasFillRule: true)
            let evenOdd = try parseFillRule(input.rest.first, in: realm.context)
            if let copy = input.resolve(in: target).copy() {
                target.state.clips.append(CanvasClipPath(path: copy, evenOdd: evenOdd))
            }
            return .undefined
        }
        for (name, stroke) in [("isPointInPath", false), ("isPointInStroke", true)] {
            context.method(name, length: 2) { [weak realm] receiver, arguments in
                guard let realm else { return .undefined }
                let target = try Context.from(receiver)
                let input = try PathArgument(arguments, coordinates: 2, hasFillRule: !stroke)
                let x = try realm.context.number(input.rest[input.rest.startIndex])
                let y = try realm.context.number(input.rest[input.rest.startIndex + 1])
                let evenOdd = try !stroke && parseFillRule(input.rest.dropFirst(2).first, in: realm.context)
                let transform = target.state.transform
                guard x.isFinite, y.isFinite, transform.a * transform.d != transform.b * transform.c else {
                    return .boolean(false)
                }
                var path = input.resolve(in: target)
                if stroke { path = target.state.stroke.outline(of: path, transform: transform) }
                guard !path.boundingBoxOfPath.isEmpty else { return .boolean(false) }
                return .boolean(path.contains(CGPoint(x: x, y: y), using: evenOdd ? .evenOdd : .winding))
            }
        }
    }

    /// The overloads differ only by a leading Path2D. Delay taking the
    /// transformed path until all observable argument conversions finish.
    private struct PathArgument {
        let source: CanvasPath2D?
        let rest: ArraySlice<JSValue>

        init(_ arguments: [JSValue], coordinates: Int, hasFillRule: Bool) throws {
            guard arguments.count >= coordinates else { throw JSError.type("Expected x and y coordinates") }
            if arguments.count > coordinates, let first = arguments.first,
                arguments.count > coordinates + (hasFillRule ? 1 : 0) || CanvasPath2D.unwrap(first) != nil
            {
                source = try CanvasPath2D.require(first)
                rest = arguments.dropFirst()
            } else {
                source = nil
                rest = arguments[...]
            }
        }

        func resolve(in target: CanvasContext) -> CGPath {
            guard let source else { return target.path }
            var transform = target.state.transform
            if transform.isIdentity { return source.path }
            return source.path.copy(using: &transform) ?? CGMutablePath()
        }
    }

    /// Canvas pixel operations use Web IDL [EnforceRange] long, so out-of-range
    /// values must be rejected before computing rectangle bounds.
    private func coordinate(_ value: JSValue) throws -> Int {
        let number = try context.number(value).rounded(.towardZero)
        guard let result = Int32(exactly: number) else { throw JSError.type("Invalid pixel coordinate") }
        return Int(result)
    }

    private enum GradientKind: Int {
        case conic = 3
        case linear = 4
        case radial = 6

        var argumentCount: Int { rawValue }
    }

    private func createGradient(_ arguments: [JSValue], _ kind: GradientKind) throws -> JSValue {
        guard arguments.count >= kind.argumentCount else {
            throw JSError.type("Gradient requires \(kind.argumentCount) coordinates")
        }
        let values = try arguments.prefix(kind.argumentCount).map { argument in
            let value = try context.number(argument)
            guard value.isFinite else { throw JSError.type("Canvas gradient coordinates must be finite") }
            return value
        }
        let shape: CanvasGradientPaint.Shape
        switch kind {
        case .conic:
            shape = .conic(center: CGPoint(x: values[1], y: values[2]), angle: values[0])
        case .linear:
            shape = .linear(
                start: CGPoint(x: values[0], y: values[1]),
                end: CGPoint(x: values[2], y: values[3])
            )
        case .radial:
            guard values[2] >= 0 && values[5] >= 0 else {
                throw JSHostException("IndexSizeError", "Gradient radii cannot be negative")
            }
            shape = .radial(
                start: CGPoint(x: values[0], y: values[1]),
                startRadius: values[2],
                end: CGPoint(x: values[3], y: values[4]),
                endRadius: values[5]
            )
        }
        let object = context.makeHostObject(prototype: gradientPrototype)
        object.hostState = CanvasGradient(shape: shape)
        return .object(object)
    }

    private func createPattern(_ arguments: [JSValue]) throws -> JSValue {
        guard arguments.count >= 2 else {
            throw JSError.type("createPattern requires an image and repetition")
        }
        let source = try CanvasImageSource(arguments[0], in: context)
        let repetitionText: String
        if case .null = arguments[1] {
            repetitionText = ""
        } else {
            repetitionText = try context.string(arguments[1])
        }
        let repetition: CanvasPatternRepetition
        switch repetitionText {
        case "", "repeat": repetition = .repeatBoth
        case "repeat-x": repetition = .repeatX
        case "repeat-y": repetition = .repeatY
        case "no-repeat": repetition = .noRepeat
        default:
            throw JSHostException("SyntaxError", "Invalid CanvasPattern repetition")
        }
        guard let pixels = try source.read(), let image = pixels.image else { return .null }
        let object = context.makeHostObject(prototype: patternPrototype)
        object.hostState = CanvasPatternState(
            image: image,
            repetition: repetition,
            originClean: pixels.originClean
        )
        return .object(object)
    }

    private func createImageData(_ arguments: [JSValue]) throws -> JSValue {
        let width: Int
        let height: Int
        if arguments.count == 1 {
            let source = try ImageData.from(arguments[0])
            width = source.width
            height = source.height
        } else {
            guard arguments.count >= 2 else { throw JSError.type("Missing ImageData dimensions") }
            width = abs(try coordinate(arguments[0]))
            height = abs(try coordinate(arguments[1]))
            try ImageData.validateSettings(arguments.dropFirst(2).first, in: context)
        }
        let object = context.makeHostObject(prototype: imagePrototype)
        object.hostState = try ImageData(width: width, height: height, context: context)
        return .object(object)
    }

    private func getImageData(_ arguments: [JSValue], from target: CanvasContext) throws -> JSValue {
        guard arguments.count >= 4 else { throw JSError.type("Missing source rectangle") }
        let x = try coordinate(arguments[0])
        let y = try coordinate(arguments[1])
        let width = try coordinate(arguments[2])
        let height = try coordinate(arguments[3])
        try ImageData.validateSettings(arguments.dropFirst(4).first, in: context)
        guard width != 0, height != 0 else {
            throw JSHostException("IndexSizeError", "ImageData dimensions must be nonzero")
        }
        guard target.originClean else {
            throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
        }
        let object = context.makeHostObject(prototype: imagePrototype)
        object.hostState = try ImageData(
            width: abs(width),
            height: abs(height),
            context: context,
            bitmap: target.bitmap,
            x: x + min(0, width),
            y: y + min(0, height)
        )
        return .object(object)
    }

    private func drawImage(_ arguments: [JSValue], into target: CanvasContext) throws {
        guard arguments.count == 3 || arguments.count == 5 || arguments.count >= 9 else {
            throw JSError.type("Expected an image and destination, optionally a source rectangle")
        }
        let input = try CanvasImageSource(arguments[0], in: context)
        let values = try arguments.dropFirst().prefix(8).map { try context.number($0) }
        guard values.allSatisfy(\.isFinite), let pixels = try input.read() else { return }
        let natural = pixels.size
        let source =
            values.count == 8
            ? CGRect(x: values[0], y: values[1], width: values[2], height: values[3]).standardized
            : CGRect(origin: .zero, size: natural)
        let i = values.count == 8 ? 4 : 0
        let destination = CGRect(
            x: values[i],
            y: values[i + 1],
            width: values.count == 2 ? natural.width : values[i + 2],
            height: values.count == 2 ? natural.height : values[i + 3]
        ).standardized
        guard !source.isEmpty, !destination.isEmpty else { return }
        let scaleX = destination.width / source.width
        let scaleY = destination.height / source.height
        let full = CGRect(
            x: destination.minX - source.minX * scaleX,
            y: destination.minY - source.minY * scaleY,
            width: natural.width * scaleX,
            height: natural.height * scaleY
        )
        guard full.minX.isFinite, full.minY.isFinite, full.maxX.isFinite, full.maxY.isFinite,
            full.intersects(destination)
        else { return }
        if !pixels.originClean { target.originClean = false }
        guard let image = pixels.image, let bitmap = target.ensureBitmap(),
            bitmap.draw(
                image,
                in: full,
                clippedTo: destination,
                transform: target.state.transform,
                clips: target.state.clips,
                alpha: target.state.globalAlpha,
                blendMode: target.state.cgBlendMode,
                interpolation: target.state.interpolationQuality,
                effects: target.effects
            )
        else { return }
        target.surface.didPaint()
    }

    private func putImageData(_ arguments: [JSValue], into target: CanvasContext) throws {
        guard arguments.count == 3 || arguments.count >= 7 else {
            throw JSError.type("Expected an image, destination and optional dirty rectangle")
        }
        let source = try ImageData.from(arguments[0])
        let origin = try CGPoint(x: coordinate(arguments[1]), y: coordinate(arguments[2]))
        let dirty =
            arguments.count == 3
            ? CGRect(x: 0, y: 0, width: source.width, height: source.height)
            : try CGRect(
                x: coordinate(arguments[3]),
                y: coordinate(arguments[4]),
                width: coordinate(arguments[5]),
                height: coordinate(arguments[6])
            )
        let bytes: [UInt8]
        do {
            bytes = try context.uint8ClampedArrayBytes(source.data, operation: "putImageData")
        } catch JSError.type {
            throw JSHostException("InvalidStateError", "The ImageData buffer is detached")
        }
        guard let bitmap = target.ensureBitmap(),
            bitmap.replace(bytes, width: source.width, height: source.height, at: origin, dirty: dirty)
        else { return }
        target.surface.didPaint()
    }
}
