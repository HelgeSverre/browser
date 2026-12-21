import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import JavaScript
import Layout

/// The bitmap's natural dimensions are independent of CSS sizing. HTML's
/// non-negative integer parser accepts a leading plus and ignores trailing text.
struct CanvasDimensions {
    let width: Int
    let height: Int
    var size: CGSize { CGSize(width: width, height: height) }

    init(_ node: Node) {
        width = node.nonNegativeInteger("width") ?? 300
        height = node.nonNegativeInteger("height") ?? 150
    }
}

private final class CanvasPatternState {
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

private final class CanvasGradient {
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

private enum CanvasStyle {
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

    static func from(_ value: JSValue, in context: JSContext) throws -> CanvasStyle? {
        if case .object(let object) = value {
            if let pattern = object.hostState as? CanvasPatternState { return .pattern(object, pattern) }
            if let gradient = object.hostState as? CanvasGradient {
                return .gradient(object, gradient)
            }
        }
        return parseColor(try context.string(value)).map(Self.color)
    }
}

private struct CanvasDrawingState {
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
    var text = CanvasTextState()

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

private struct CanvasTextState {
    var font = CanvasFont.default
    var align = "start"
    var baseline = "alphabetic"
}

private struct CanvasFont {
    static var `default`: CanvasFont {
        CanvasFont(
            css: "10px sans-serif",
            size: 10,
            weight: CSSFontWeight.normal,
            coreText: resolvedSystemFont(
                family: "sans-serif",
                size: 10,
                weight: CSSFontWeight.normal,
                width: CSSFontWidth.normal,
                italic: false
            )
        )
    }

    let css: String
    let size: CGFloat
    let weight: Double
    let coreText: CTFont

    static func parse(_ css: String, inheriting current: CanvasFont) -> CanvasFont? {
        let source = css.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let parsed = CSSFontShorthand.parse(
                source,
                inheritedSize: Double(current.size),
                inheritedWeight: current.weight
            )
        else { return nil }
        return CanvasFont(
            css: source,
            size: CGFloat(parsed.size),
            weight: parsed.weight,
            coreText: resolvedSystemFont(
                family: parsed.family,
                size: parsed.size,
                weight: parsed.weight,
                width: parsed.width,
                italic: parsed.italic
            )
        )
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
        let line = CTLineCreateWithAttributedString(
            attributedText(
                String(
                    text.unicodeScalars.map {
                        "\t\n\r\u{C}".unicodeScalars.contains($0) ? " " : Character($0)
                    }
                ),
                font: state.text.font.coreText,
                spacing: .init()
            )
        )
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        guard width.isFinite else { return nil }
        if let maxWidth, !maxWidth.isFinite || maxWidth <= 0 { return nil }
        let effectiveWidth = min(width, maxWidth ?? width)
        let alignedX: CGFloat
        switch state.text.align {
        case "right", "end": alignedX = CGFloat(x) - effectiveWidth
        case "center": alignedX = CGFloat(x) - effectiveWidth / 2
        default: alignedX = CGFloat(x)
        }
        let baseline: CGFloat
        switch state.text.baseline {
        case "top": baseline = CGFloat(y) + ascent
        case "hanging": baseline = CGFloat(y) + ascent * 0.8
        case "middle": baseline = CGFloat(y) + (ascent - descent) / 2
        case "ideographic", "bottom": baseline = CGFloat(y) - descent
        default: baseline = CGFloat(y)
        }
        let glyphs = glyphPath(line, at: .zero)
        var transform = state.transform.translatedBy(x: alignedX, y: baseline)
        if width > effectiveWidth { transform = transform.scaledBy(x: effectiveWidth / width, y: 1) }
        guard let transformed = glyphs.copy(using: &transform) else { return nil }
        path = transformed
    }
}

/// Shared lifecycle and snapshot contract implemented by 2D and WebGL canvas contexts.
protocol CanvasBackingContext: AnyObject {
    var originClean: Bool { get }
    func snapshotImage() -> CGImage?
    func didPresentFrame()
    func close()
    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph)
}

/// A dimension assignment resets the backing store synchronously, including
/// assignments of the current value and changes made with setAttribute.
private final class CanvasContext: CanvasBackingContext, DOMMutationObserver {
    weak var node: Node?
    private weak var registration: DOMMutationRegistration?
    var bitmap: CanvasBitmap?
    var originClean = true
    var state = CanvasDrawingState()
    var stack: [CanvasDrawingState] = []
    var path = CGMutablePath()

    init(node: Node) {
        self.node = node
        registration =
            node.observeMutations(
                self,
                options: .init(attributes: true, attributeFilter: ["width", "height"])
            ).registration
    }

    func snapshotImage() -> CGImage? {
        bitmap?.image
    }

    func didPresentFrame() {}

    func close() {
        if let registration { node?.removeMutationRegistration(registration) }
    }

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

    func enqueueMutation(_ mutation: DOMMutation) {
        bitmap = nil
        originClean = true
        state = CanvasDrawingState()
        stack.removeAll()
        path = CGMutablePath()
    }

    func registerTransientMutationNode(_ node: Node) {}

    func ensureBitmap() -> CanvasBitmap? {
        guard let node else { return nil }
        if let bitmap { return bitmap }
        let size = CanvasDimensions(node)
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
            clips: state.clips
        )
    }

    func stroke(_ path: CGPath) -> Bool {
        guard !path.isEmpty, let bitmap = ensureBitmap() else { return false }
        if !state.strokeStyle.originClean { originClean = false }
        return bitmap.strokePath(
            path,
            transform: state.transform,
            paint: state.strokeStyle.paint,
            lineWidth: state.lineWidth,
            lineCap: state.cgLineCap,
            lineJoin: state.cgLineJoin,
            miterLimit: state.miterLimit,
            lineDash: state.lineDash,
            lineDashOffset: state.lineDashOffset,
            alpha: state.globalAlpha,
            blendMode: state.cgBlendMode,
            clips: state.clips
        )
    }

    static func from(_ receiver: JSValue) throws -> CanvasContext {
        guard case .object(let object) = receiver, let state = object.hostState as? CanvasContext else {
            throw JSError.type("Expected a CanvasRenderingContext2D")
        }
        return state
    }
}

final class CanvasBindings {
    private unowned let bridge: ScriptBridge
    private let contextPrototype: JSObject
    private let patternPrototype: JSObject
    private let gradientPrototype: JSObject
    private let imagePrototype: JSObject
    private var captureTrackPrototype: JSObject?
    let webgl: WebGLBindings
    private var contexts: [ObjectIdentifier: JSObject] = [:]
    private var captures: [UUID: CanvasCaptureSource] = [:]

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        imagePrototype = ImageData.install(in: bridge.context)
        webgl = WebGLBindings(bridge)
        patternPrototype = bridge.context.installHostInterface("CanvasPattern") { pattern in
            pattern.method("setTransform", length: 0) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let state = try CanvasPatternState.from(receiver)
                guard let first = arguments.first, case .object(let obj) = first else {
                    if let first = arguments.first, case .undefined = first {
                        state.transform = .identity
                        return .undefined
                    }
                    if arguments.isEmpty {
                        state.transform = .identity
                        return .undefined
                    }
                    throw JSError.type("Expected a DOMMatrix2DInit")
                }
                func read(_ primary: String, _ fallback: String?, defaultValue: Double) throws -> Double {
                    let v1 = try bridge.context.property(primary, of: .object(obj))
                    if case .undefined = v1, let fallback {
                        let v2 = try bridge.context.property(fallback, of: .object(obj))
                        if case .undefined = v2 { return defaultValue }
                        return try bridge.context.number(v2)
                    }
                    if case .undefined = v1 { return defaultValue }
                    return try bridge.context.number(v1)
                }
                let a = try read("a", "m11", defaultValue: 1)
                let b = try read("b", "m12", defaultValue: 0)
                let c = try read("c", "m21", defaultValue: 0)
                let d = try read("d", "m22", defaultValue: 1)
                let e = try read("e", "m41", defaultValue: 0)
                let f = try read("f", "m42", defaultValue: 0)
                if [a, b, c, d, e, f].allSatisfy(\.isFinite) {
                    state.transform = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                }
                return .undefined
            }
        }
        gradientPrototype = bridge.context.installHostInterface("CanvasGradient") { gradient in
            gradient.method("addColorStop", length: 2) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                guard case .object(let object) = receiver,
                    let state = object.hostState as? CanvasGradient
                else {
                    throw JSError.type("Expected a CanvasGradient")
                }
                guard arguments.count >= 2 else {
                    throw JSError.type("addColorStop requires an offset and color")
                }
                let offset = try bridge.context.number(arguments[0])
                guard offset.isFinite else {
                    throw JSError.type("Canvas gradient offset must be finite")
                }
                let color = try bridge.context.string(arguments[1])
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
        contextPrototype = bridge.context.installHostInterface("CanvasRenderingContext2D") { context in
            context.getter("canvas") { [weak bridge] receiver in
                try bridge?.wrap(CanvasContext.from(receiver).node) ?? .null
            }
            Self.installStateProperties(on: context, bridge: bridge)
            Self.installStateMethods(on: context, bridge: bridge)
            Self.installTransformMethods(on: context, bridge: bridge)
            Self.installRectAndPathMethods(on: context, bridge: bridge)
            Self.installTextMethods(on: context, bridge: bridge)
            context.method("createPattern", length: 2) { [weak bridge] receiver, arguments in
                _ = try CanvasContext.from(receiver)
                return try bridge?.canvases.createPattern(arguments) ?? .null
            }
            context.method("createLinearGradient", length: 4) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                _ = try CanvasContext.from(receiver)
                return try bridge.canvases.createGradient(arguments, radial: false)
            }
            context.method("createRadialGradient", length: 6) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                _ = try CanvasContext.from(receiver)
                return try bridge.canvases.createGradient(arguments, radial: true)
            }
            context.method("createImageData", length: 1) { [weak bridge] receiver, arguments in
                _ = try CanvasContext.from(receiver)
                return try bridge?.canvases.createImageData(arguments) ?? .undefined
            }
            context.method("drawImage", length: 3) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                try bridge?.canvases.drawImage(arguments, into: target)
                return .undefined
            }
            context.method("getImageData", length: 4) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                return try bridge?.canvases.getImageData(arguments, from: target) ?? .undefined
            }
            context.method("putImageData", length: 3) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                try bridge?.canvases.putImageData(arguments, into: target)
                return .undefined
            }
        }
    }

    /// Installs the Web IDL subtype eagerly, so feature detection is stable
    /// before a page creates its first canvas capture stream.
    func installCaptureTrack(inheriting trackPrototype: JSObject) {
        guard captureTrackPrototype == nil else { return }
        let prototype = bridge.context.installHostInterface(
            "CanvasCaptureMediaStreamTrack",
            inheriting: trackPrototype
        ) { interface in
            interface.getter("canvas") { receiver in
                let (object, track) = try ScriptMediaTrack.require(receiver)
                guard track.kind == .video,
                    let canvas = ScriptMedia.canvasCaptureElementSlot[object]
                else {
                    throw JSError.type("Expected a CanvasCaptureMediaStreamTrack receiver")
                }
                return canvas
            }
            interface.method("requestFrame", length: 0) { receiver, _ in
                let (_, track) = try ScriptMediaTrack.require(receiver)
                guard let source = track.captureSource as? CanvasCaptureSource else {
                    throw JSHostException("InvalidStateError", "The canvas capture track has ended")
                }
                try source.requestFrame()
                return .undefined
            }
        }
        captureTrackPrototype = prototype
    }

    private static func installStateProperties(on context: JSHostInterface, bridge: ScriptBridge) {
        context.accessor(
            "fillStyle",
            get: { try CanvasContext.from($0).state.fillStyle.jsValue },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                if let style = try CanvasStyle.from(value, in: bridge.context) {
                    target.state.fillStyle = style
                }
            }
        )
        context.accessor(
            "strokeStyle",
            get: { try CanvasContext.from($0).state.strokeStyle.jsValue },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                if let style = try CanvasStyle.from(value, in: bridge.context) {
                    target.state.strokeStyle = style
                }
            }
        )
        context.accessor(
            "lineDashOffset",
            get: { .number(try CanvasContext.from($0).state.lineDashOffset) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let offset = try bridge.context.number(value)
                if offset.isFinite { target.state.lineDashOffset = offset }
            }
        )
        context.method("setLineDash", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard let first = arguments.first else {
                throw JSError.type("setLineDash requires a sequence of numbers")
            }
            var segments: [Double] = []
            var valid = true
            let iterable = try bridge.context.forEachIterable(first) { item in
                let value = try bridge.context.number(item)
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
        context.method("getLineDash", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            return try bridge.context.makeArray(target.state.lineDash.map(JSValue.number))
        }
        context.accessor(
            "lineWidth",
            get: { .number(try CanvasContext.from($0).state.lineWidth) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let width = try bridge.context.number(value)
                if width.isFinite && width > 0 { target.state.lineWidth = width }
            }
        )
        context.accessor(
            "lineCap",
            get: { .string(try CanvasContext.from($0).state.lineCap) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let cap = try bridge.context.string(value)
                if ["butt", "round", "square"].contains(cap) { target.state.lineCap = cap }
            }
        )
        context.accessor(
            "lineJoin",
            get: { .string(try CanvasContext.from($0).state.lineJoin) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let join = try bridge.context.string(value)
                if ["miter", "round", "bevel"].contains(join) { target.state.lineJoin = join }
            }
        )
        context.accessor(
            "miterLimit",
            get: { .number(try CanvasContext.from($0).state.miterLimit) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let limit = try bridge.context.number(value)
                if limit.isFinite && limit > 0 { target.state.miterLimit = limit }
            }
        )
        context.accessor(
            "globalAlpha",
            get: { .number(try CanvasContext.from($0).state.globalAlpha) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let alpha = try bridge.context.number(value)
                if alpha.isFinite && alpha >= 0 && alpha <= 1 { target.state.globalAlpha = alpha }
            }
        )
        context.accessor(
            "globalCompositeOperation",
            get: { .string(try CanvasContext.from($0).state.globalCompositeOperation) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let mode = try bridge.context.string(value)
                if CanvasDrawingState.compositeModes[mode] != nil {
                    target.state.globalCompositeOperation = mode
                }
            }
        )
        context.accessor(
            "imageSmoothingEnabled",
            get: { .boolean(try CanvasContext.from($0).state.imageSmoothingEnabled) },
            set: { receiver, value in
                try CanvasContext.from(receiver).state.imageSmoothingEnabled = value.isTruthy
            }
        )
        context.accessor(
            "font",
            get: { .string(try CanvasContext.from($0).state.text.font.css) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let font = try bridge.context.string(value)
                if let parsed = CanvasFont.parse(font, inheriting: target.state.text.font) {
                    target.state.text.font = parsed
                }
            }
        )
        context.accessor(
            "textAlign",
            get: { .string(try CanvasContext.from($0).state.text.align) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let align = try bridge.context.string(value)
                if ["start", "end", "left", "right", "center"].contains(align) {
                    target.state.text.align = align
                }
            }
        )
        context.accessor(
            "textBaseline",
            get: { .string(try CanvasContext.from($0).state.text.baseline) },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let target = try CanvasContext.from(receiver)
                let baseline = try bridge.context.string(value)
                if ["top", "hanging", "middle", "alphabetic", "ideographic", "bottom"].contains(baseline) {
                    target.state.text.baseline = baseline
                }
            }
        )
    }

    private static func installStateMethods(on context: JSHostInterface, bridge: ScriptBridge) {
        context.method("save", length: 0) { receiver, _ in
            let target = try CanvasContext.from(receiver)
            target.stack.append(target.state)
            return .undefined
        }
        context.method("restore", length: 0) { receiver, _ in
            let target = try CanvasContext.from(receiver)
            if let saved = target.stack.popLast() { target.state = saved }
            return .undefined
        }
        context.method("reset", length: 0) { [weak bridge] receiver, _ in
            let target = try CanvasContext.from(receiver)
            target.bitmap = nil
            target.state = CanvasDrawingState()
            target.stack.removeAll()
            target.path = CGMutablePath()
            bridge?.needsLayout = true
            return .undefined
        }
    }

    private static func installTransformMethods(on context: JSHostInterface, bridge: ScriptBridge) {
        context.method("scale", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("scale requires x and y") }
            let x = try bridge.context.number(arguments[0])
            let y = try bridge.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            target.state.transform = target.state.transform.scaledBy(x: x, y: y)
            return .undefined
        }
        context.method("rotate", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard let first = arguments.first else { throw JSError.type("rotate requires an angle") }
            let angle = try bridge.context.number(first)
            guard angle.isFinite else { return .undefined }
            target.state.transform = target.state.transform.rotated(by: angle)
            return .undefined
        }
        context.method("translate", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("translate requires x and y") }
            let x = try bridge.context.number(arguments[0])
            let y = try bridge.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            target.state.transform = target.state.transform.translatedBy(x: x, y: y)
            return .undefined
        }
        context.method("transform", length: 6) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 6 else { throw JSError.type("transform requires 6 matrix components") }
            let values = try arguments.prefix(6).map { try bridge.context.number($0) }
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
        context.method("setTransform", length: 0) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            if arguments.isEmpty {
                target.state.transform = .identity
                return .undefined
            }
            if arguments.count == 1 {
                let input = arguments[0]
                switch input {
                case .undefined, .null:
                    target.state.transform = .identity
                    return .undefined
                case .object:
                    func component(_ primary: String, _ fallback: String, default value: Double) throws
                        -> Double
                    {
                        let p = try bridge.context.property(primary, of: input)
                        if case .undefined = p {
                            let f = try bridge.context.property(fallback, of: input)
                            if case .undefined = f { return value }
                            return try bridge.context.number(f)
                        }
                        return try bridge.context.number(p)
                    }
                    let a = try component("a", "m11", default: 1)
                    let b = try component("b", "m12", default: 0)
                    let c = try component("c", "m21", default: 0)
                    let d = try component("d", "m22", default: 1)
                    let e = try component("e", "m41", default: 0)
                    let f = try component("f", "m42", default: 0)
                    guard [a, b, c, d, e, f].allSatisfy(\.isFinite) else { return .undefined }
                    target.state.transform = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                    return .undefined
                default:
                    throw JSError.type("Expected a DOMMatrix2DInit dictionary")
                }
            }
            guard arguments.count >= 6 else {
                throw JSError.type("setTransform requires 6 matrix components")
            }
            let values = try arguments.prefix(6).map { try bridge.context.number($0) }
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
        context.method("resetTransform", length: 0) { receiver, _ in
            try CanvasContext.from(receiver).state.transform = .identity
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

    private static func rectPath(_ rect: CGRect, transform: CGAffineTransform) -> CGPath {
        let path = CGMutablePath()
        let p0 = CGPoint(x: rect.origin.x, y: rect.origin.y).applying(transform)
        let p1 = CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y).applying(transform)
        let p2 = CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y + rect.size.height)
            .applying(transform)
        let p3 = CGPoint(x: rect.origin.x, y: rect.origin.y + rect.size.height).applying(transform)
        path.move(to: p0)
        path.addLine(to: p1)
        path.addLine(to: p2)
        path.addLine(to: p3)
        path.closeSubpath()
        return path
    }

    /// Appends an HTML Canvas ellipse. Canvas angles increase clockwise because
    /// the canvas coordinate system has a downward-pointing y axis.
    private static func appendEllipse(
        to path: CGMutablePath,
        center: CGPoint,
        radiusX: Double,
        radiusY: Double,
        rotation: Double,
        startAngle: Double,
        endAngle: Double,
        counterclockwise: Bool,
        transform: CGAffineTransform
    ) {
        let turn = 2 * Double.pi
        let direction = counterclockwise ? -1.0 : 1.0
        let distance = (endAngle - startAngle) * direction
        let start = atan2(sin(startAngle), cos(startAngle))
        let sweep: Double
        if distance >= turn || distance == -turn {
            sweep = direction * turn
        } else if distance >= 0 {
            sweep = direction * distance
        } else {
            // Reduce endpoints separately: finite inputs can overflow when subtracted.
            let end = atan2(sin(endAngle), cos(endAngle))
            let delta = (end - start).truncatingRemainder(dividingBy: turn)
            sweep = delta * direction < 0 ? delta + direction * turn : delta
        }

        let ellipse = transform.translatedBy(x: center.x, y: center.y)
            .rotated(by: rotation).scaledBy(x: radiusX, y: radiusY)
        if sweep == 0 {
            let point = CGPoint(x: cos(start), y: sin(start)).applying(ellipse)
            if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
        } else {
            path.addRelativeArc(center: .zero, radius: 1, startAngle: start, delta: sweep, transform: ellipse)
        }
    }

    private static func installTextMethods(on context: JSHostInterface, bridge: ScriptBridge) {
        for (name, stroke) in [("fillText", false), ("strokeText", true)] {
            context.method(name, length: 3) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let target = try CanvasContext.from(receiver)
                guard arguments.count >= 3 else { throw JSError.type("\(name) requires text, x, and y") }
                let text = try bridge.context.string(arguments[0])
                let x = try bridge.context.number(arguments[1])
                let y = try bridge.context.number(arguments[2])
                let maxWidth = arguments.count >= 4 ? try bridge.context.number(arguments[3]) : nil
                guard x.isFinite, y.isFinite,
                    let layout = CanvasTextLayout(
                        text: text,
                        state: target.state,
                        x: x,
                        y: y,
                        maxWidth: maxWidth
                    )
                else { return .undefined }
                let painted = stroke ? target.stroke(layout.path) : target.fill(layout.path)
                if painted { bridge.needsLayout = true }
                return .undefined
            }
        }
    }

    private static func installRectAndPathMethods(on context: JSHostInterface, bridge: ScriptBridge) {
        context.method("clearRect", length: 4) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("clearRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try bridge.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3]).standardized
            guard !rect.isEmpty, let bitmap = target.bitmap else { return .undefined }
            if bitmap.clearRect(rect, transform: target.state.transform, clips: target.state.clips) {
                bridge.needsLayout = true
            }
            return .undefined
        }
        context.method("fillRect", length: 4) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("fillRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try bridge.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            guard values[2] != 0, values[3] != 0 else {
                return .undefined
            }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            let path = Self.rectPath(rect, transform: target.state.transform)
            if target.fill(path) { bridge.needsLayout = true }
            return .undefined
        }
        context.method("strokeRect", length: 4) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("strokeRect requires x, y, width, height") }
            let values = try arguments.prefix(4).map { try bridge.context.number($0) }
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            guard values[2] != 0 || values[3] != 0 else {
                return .undefined
            }
            let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            let path = Self.rectPath(rect, transform: target.state.transform)
            if target.stroke(path) { bridge.needsLayout = true }
            return .undefined
        }
        context.method("beginPath", length: 0) { receiver, _ in
            try CanvasContext.from(receiver).path = CGMutablePath()
            return .undefined
        }
        context.method("closePath", length: 0) { receiver, _ in
            let target = try CanvasContext.from(receiver)
            if !target.path.isEmpty { target.path.closeSubpath() }
            return .undefined
        }
        context.method("moveTo", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("moveTo requires x and y") }
            let x = try bridge.context.number(arguments[0])
            let y = try bridge.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            target.path.move(to: CGPoint(x: x, y: y), transform: target.state.transform)
            return .undefined
        }
        context.method("lineTo", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("lineTo requires x and y") }
            let x = try bridge.context.number(arguments[0])
            let y = try bridge.context.number(arguments[1])
            guard x.isFinite, y.isFinite else { return .undefined }
            let point = CGPoint(x: x, y: y)
            if target.path.isEmpty {
                target.path.move(to: point, transform: target.state.transform)
            } else {
                target.path.addLine(to: point, transform: target.state.transform)
            }
            return .undefined
        }
        context.method("quadraticCurveTo", length: 4) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("quadraticCurveTo requires 4 coordinates") }
            let v = try arguments.prefix(4).map { try bridge.context.number($0) }
            guard v.allSatisfy(\.isFinite) else { return .undefined }
            if target.path.isEmpty {
                target.path.move(to: CGPoint(x: v[0], y: v[1]), transform: target.state.transform)
            }
            target.path.addQuadCurve(
                to: CGPoint(x: v[2], y: v[3]),
                control: CGPoint(x: v[0], y: v[1]),
                transform: target.state.transform
            )
            return .undefined
        }
        context.method("bezierCurveTo", length: 6) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 6 else { throw JSError.type("bezierCurveTo requires 6 coordinates") }
            let v = try arguments.prefix(6).map { try bridge.context.number($0) }
            guard v.allSatisfy(\.isFinite) else { return .undefined }
            if target.path.isEmpty {
                target.path.move(to: CGPoint(x: v[0], y: v[1]), transform: target.state.transform)
            }
            target.path.addCurve(
                to: CGPoint(x: v[4], y: v[5]),
                control1: CGPoint(x: v[0], y: v[1]),
                control2: CGPoint(x: v[2], y: v[3]),
                transform: target.state.transform
            )
            return .undefined
        }
        context.method("rect", length: 4) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 4 else { throw JSError.type("rect requires x, y, width, height") }
            let v = try arguments.prefix(4).map { try bridge.context.number($0) }
            guard v.allSatisfy(\.isFinite) else { return .undefined }
            let rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            target.path.addPath(Self.rectPath(rect, transform: target.state.transform))
            return .undefined
        }
        context.method("arc", length: 5) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 5 else {
                throw JSError.type("arc requires x, y, radius, startAngle, endAngle")
            }
            let x = try bridge.context.number(arguments[0])
            let y = try bridge.context.number(arguments[1])
            let radius = try bridge.context.number(arguments[2])
            let startAngle = try bridge.context.number(arguments[3])
            let endAngle = try bridge.context.number(arguments[4])
            let counterclockwise = arguments.dropFirst(5).first?.isTruthy ?? false
            guard x.isFinite, y.isFinite, radius.isFinite, startAngle.isFinite, endAngle.isFinite else {
                return .undefined
            }
            guard radius >= 0 else {
                throw JSHostException("IndexSizeError", "Canvas arc radius must be non-negative")
            }
            Self.appendEllipse(
                to: target.path,
                center: CGPoint(x: x, y: y),
                radiusX: radius,
                radiusY: radius,
                rotation: 0,
                startAngle: startAngle,
                endAngle: endAngle,
                counterclockwise: counterclockwise,
                transform: target.state.transform
            )
            return .undefined
        }
        context.method("ellipse", length: 7) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            guard arguments.count >= 7 else {
                throw JSError.type(
                    "ellipse requires x, y, radiusX, radiusY, rotation, startAngle and endAngle"
                )
            }
            let values = try arguments.prefix(7).map { try bridge.context.number($0) }
            let counterclockwise = arguments.dropFirst(7).first?.isTruthy ?? false
            guard values.allSatisfy(\.isFinite) else { return .undefined }
            guard values[2] >= 0, values[3] >= 0 else {
                throw JSHostException("IndexSizeError", "Canvas ellipse radii must be non-negative")
            }
            Self.appendEllipse(
                to: target.path,
                center: CGPoint(x: values[0], y: values[1]),
                radiusX: values[2],
                radiusY: values[3],
                rotation: values[4],
                startAngle: values[5],
                endAngle: values[6],
                counterclockwise: counterclockwise,
                transform: target.state.transform
            )
            return .undefined
        }
        context.method("fill", length: 0) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            let evenOdd = try Self.parseFillRule(arguments.first, in: bridge.context)
            if target.fill(target.path, evenOdd: evenOdd) { bridge.needsLayout = true }
            return .undefined
        }
        context.method("stroke", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            if target.stroke(target.path) { bridge.needsLayout = true }
            return .undefined
        }
        context.method("clip", length: 0) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let target = try CanvasContext.from(receiver)
            let evenOdd = try Self.parseFillRule(arguments.first, in: bridge.context)
            if let copy = target.path.copy() {
                target.state.clips.append(CanvasClipPath(path: copy, evenOdd: evenOdd))
            }
            return .undefined
        }
    }

    func installElement(inheriting html: JSObject) -> JSObject {
        bridge.context.installHostInterface("HTMLCanvasElement", inheriting: html) { element in
            for attribute in ["width", "height"] {
                element.accessor(
                    attribute,
                    get: { [weak self] receiver in
                        guard let self else { return .undefined }
                        let dimensions = CanvasDimensions(try canvas(receiver))
                        return .number(Double(attribute == "width" ? dimensions.width : dimensions.height))
                    },
                    set: { [weak self] receiver, value in
                        guard let self else { return }
                        let node = try canvas(receiver)
                        let size = try bridge.context.int32(value)
                        node.setAttribute(
                            attribute,
                            value: String(size < 0 ? (attribute == "width" ? 300 : 150) : size)
                        )
                        bridge.needsLayout = true
                    }
                )
            }
            element.method("getContext", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try canvas(receiver)
                guard let typeArg = arguments.first else { throw JSError.type("Missing context type") }
                let type = try bridge.context.string(typeArg)
                let id = ObjectIdentifier(node)
                switch type {
                case "2d":
                    if let existing = contexts[id] {
                        return existing.hostState is CanvasContext ? .object(existing) : .null
                    }
                    let object = bridge.context.makeHostObject(prototype: contextPrototype)
                    object.hostState = CanvasContext(node: node)
                    contexts[id] = object
                    return .object(object)
                case "webgl", "experimental-webgl", "webgl2":
                    let wantsWebGL2 = type == "webgl2"
                    if let existing = contexts[id] {
                        guard let gl = existing.hostState as? WebGLContext, gl.isWebGL2 == wantsWebGL2 else {
                            return .null
                        }
                        return .object(existing)
                    }
                    let attributes = try WebGLBindings.parseAttributes(
                        arguments.dropFirst().first,
                        in: bridge.context
                    )
                    guard
                        let gl = WebGLContext(
                            node: node,
                            bridge: bridge,
                            attributes: attributes,
                            isWebGL2: wantsWebGL2
                        )
                    else {
                        if case .object(let canvasObj) = receiver {
                            _ = try? bridge.events.dispatchWebGLContextEvent(
                                "webglcontextcreationerror",
                                on: canvasObj,
                                statusMessage: "Could not create a WebGL context"
                            )
                        }
                        return .null
                    }
                    let proto = wantsWebGL2 ? webgl.context2Prototype : webgl.context1Prototype
                    let object = bridge.context.makeHostObject(prototype: proto)
                    object.hostState = gl
                    contexts[id] = object
                    return .object(object)
                default:
                    return .null
                }
            }
            element.method("captureStream", length: 0) { [weak self] receiver, arguments in
                guard let self else { throw JSError.host("Document closed") }
                let node = try self.canvas(receiver)
                let frameRequestRate: Double?
                if let argument = arguments.first, case .undefined = argument {
                    frameRequestRate = nil
                } else if let argument = arguments.first {
                    let rate = try bridge.context.number(argument)
                    guard rate.isFinite, rate >= 0 else {
                        throw JSHostException(
                            "NotSupportedError",
                            "Canvas capture frame rate must be non-negative"
                        )
                    }
                    frameRequestRate = rate
                } else {
                    frameRequestRate = nil
                }
                let backing = contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext
                if backing?.originClean == false {
                    throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
                }
                guard let trackPrototype = self.captureTrackPrototype else {
                    throw JSError.host("CanvasCaptureMediaStreamTrack is unavailable")
                }
                let captureID = UUID()
                let source = CanvasCaptureSource(
                    identifier: captureID,
                    canvas: node,
                    frameRequestRate: frameRequestRate,
                    onStop: { [weak self] identifier in self?.captures.removeValue(forKey: identifier) }
                )
                self.captures[captureID] = source
                let stream = try ScriptMedia.makeLocalStream(
                    kind: .video,
                    source: source,
                    in: bridge,
                    trackPrototype: trackPrototype
                )
                guard let streamState = stream.hostState as? ScriptMediaStream,
                    let track = streamState.tracks.first
                else { throw JSError.host("Canvas capture stream initialization failed") }
                ScriptMedia.canvasCaptureElementSlot[track] = receiver
                return .object(stream)
            }
            element.method("toDataURL", length: 0) { [weak self] receiver, arguments in
                guard let self else { return .string("data:,") }
                let node = try canvas(receiver)
                let id = ObjectIdentifier(node)
                let existing = contexts[id]?.hostState as? any CanvasBackingContext
                if existing?.originClean == false {
                    throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
                }
                let size = CanvasDimensions(node)
                guard size.width > 0, size.height > 0 else { return .string("data:,") }
                let mimeType: String
                if let first = arguments.first, case .undefined = first {
                    mimeType = "image/png"
                } else if let first = arguments.first {
                    mimeType = try bridge.context.string(first)
                } else {
                    mimeType = "image/png"
                }
                var quality: Double?
                if let second = arguments.dropFirst().first, case .number(let q) = second,
                    q.isFinite, (0...1).contains(q)
                {
                    quality = q
                }
                let encoded: (mimeType: String, data: Data)?
                if let image = existing?.snapshotImage() {
                    encoded = CanvasBitmap.encode(image, mimeType: mimeType, quality: quality)
                } else {
                    encoded = CanvasBitmap(width: size.width, height: size.height)?.encoded(
                        mimeType: mimeType,
                        quality: quality
                    )
                }
                guard let encoded else { return .string("data:,") }
                return .string("data:\(encoded.mimeType);base64,\(encoded.data.base64EncodedString())")
            }
        }
    }

    private func canvas(_ receiver: JSValue) throws -> Node {
        let node = try bridge.wrappedElement(from: receiver)
        guard node.namespace == .html, node.tag == "canvas" else {
            throw JSError.type("Expected an HTMLCanvasElement")
        }
        return node
    }

    func visitCachedContext(for node: Node, alongside owner: JSObject, in graph: inout JSReferenceGraph) {
        if let context = contexts[ObjectIdentifier(node)] {
            graph.visitCached(context, alongside: owner)
            if let state = context.hostState as? any CanvasBackingContext {
                state.visitReferences(contextObject: context, in: &graph)
            }
        }
    }

    func forget(_ node: Node) {
        (contexts.removeValue(forKey: ObjectIdentifier(node))?.hostState as? any CanvasBackingContext)?
            .close()
    }

    func image(for node: Node) -> CGImage? {
        (contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext)?.snapshotImage()
    }

    func didPresentFrame() {
        // Read WebGL buffers before presentation schedules their implicit clear.
        for source in captures.values {
            guard let node = source.canvas else { continue }
            let backing = contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext
            source.canvasDidPaint(node, originClean: backing?.originClean ?? true, in: bridge)
        }
        for context in contexts.values {
            (context.hostState as? any CanvasBackingContext)?.didPresentFrame()
        }
    }

    func snapshot(for node: Node) -> (image: CGImage, originClean: Bool)? {
        let natural = CanvasDimensions(node)
        guard natural.width > 0, natural.height > 0 else { return nil }
        let source = contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext
        let clean = source?.originClean ?? true
        if let cgImage = source?.snapshotImage() {
            return (cgImage, clean)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: Data(count: natural.width * natural.height * 4) as CFData)
        else { return nil }
        let format = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard
            let blank = CGImage(
                width: natural.width,
                height: natural.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: natural.width * 4,
                space: space,
                bitmapInfo: format,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else { return nil }
        return (blank, clean)
    }

    func close() {
        for context in contexts.values {
            (context.hostState as? any CanvasBackingContext)?.close()
        }
        contexts.removeAll()
        let activeCaptures = captures.values
        captures.removeAll()
        for source in activeCaptures { source.stop() }
    }

    /// Canvas pixel operations use Web IDL [EnforceRange] long, so out-of-range
    /// values must be rejected before computing rectangle bounds.
    private func coordinate(_ value: JSValue) throws -> Int {
        let number = try bridge.context.number(value).rounded(.towardZero)
        guard let result = Int32(exactly: number) else { throw JSError.type("Invalid pixel coordinate") }
        return Int(result)
    }

    private func createGradient(_ arguments: [JSValue], radial: Bool) throws -> JSValue {
        let count = radial ? 6 : 4
        guard arguments.count >= count else {
            throw JSError.type("Gradient requires \(count) coordinates")
        }
        let values = try arguments.prefix(count).map { argument in
            let value = try bridge.context.number(argument)
            guard value.isFinite else { throw JSError.type("Canvas gradient coordinates must be finite") }
            return value
        }
        let start = CGPoint(x: values[0], y: values[1])
        let shape: CanvasGradientPaint.Shape
        if radial {
            guard values[2] >= 0 && values[5] >= 0 else {
                throw JSHostException("IndexSizeError", "Gradient radii cannot be negative")
            }
            shape = .radial(
                start: start,
                startRadius: values[2],
                end: CGPoint(x: values[3], y: values[4]),
                endRadius: values[5]
            )
        } else {
            shape = .linear(start: start, end: CGPoint(x: values[2], y: values[3]))
        }
        let object = bridge.context.makeHostObject(prototype: gradientPrototype)
        object.hostState = CanvasGradient(shape: shape)
        return .object(object)
    }

    private func createPattern(_ arguments: [JSValue]) throws -> JSValue {
        guard arguments.count >= 2 else {
            throw JSError.type("createPattern requires an image and repetition")
        }
        let imageBitmap: ImageBitmapState?
        let node: Node?
        if case .object(let object) = arguments[0], let state = object.hostState as? ImageBitmapState {
            imageBitmap = state
            node = nil
        } else {
            let element = try bridge.wrappedElement(from: arguments[0])
            guard element.namespace == .html, element.tag == "img" || element.tag == "canvas" else {
                throw JSError.type("Expected an image, canvas, or ImageBitmap")
            }
            imageBitmap = nil
            node = element
        }
        let repetitionText: String
        if case .null = arguments[1] {
            repetitionText = ""
        } else {
            repetitionText = try bridge.context.string(arguments[1])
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
        let image: CGImage
        let clean: Bool
        if let imageBitmap {
            guard !imageBitmap.closed, let cgImage = imageBitmap.cgImage else {
                throw JSHostException("InvalidStateError", "The ImageBitmap is closed")
            }
            image = cgImage
            clean = imageBitmap.originClean
        } else if let node, node.tag == "canvas" {
            let natural = CanvasDimensions(node)
            guard natural.width > 0, natural.height > 0 else {
                throw JSHostException("InvalidStateError", "Empty source canvas")
            }
            guard let snap = snapshot(for: node) else { return .null }
            image = snap.image
            clean = snap.originClean
        } else if let node {
            guard let selection = bridge.imageRequests.selection(for: node) else { return .null }
            if selection.state == .broken {
                throw JSHostException("InvalidStateError", "Broken source image")
            }
            guard selection.state == .available, let source = selection.image else {
                return .null
            }
            image = source.bitmap
            clean = source.originClean
        } else {
            return .null
        }
        let object = bridge.context.makeHostObject(prototype: patternPrototype)
        object.hostState = CanvasPatternState(image: image, repetition: repetition, originClean: clean)
        return .object(object)
    }

    private func createImageData(_ arguments: [JSValue]) throws -> JSValue {
        let context = bridge.context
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
        let context = bridge.context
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
        let imageBitmap: ImageBitmapState?
        let node: Node?
        if case .object(let object) = arguments[0], let state = object.hostState as? ImageBitmapState {
            imageBitmap = state
            node = nil
        } else {
            let element = try bridge.wrappedElement(from: arguments[0])
            guard element.namespace == .html, element.tag == "img" || element.tag == "canvas" else {
                throw JSError.type("Expected an image, canvas, or ImageBitmap")
            }
            imageBitmap = nil
            node = element
        }
        let values = try arguments.dropFirst().prefix(8).map { try bridge.context.number($0) }
        guard values.allSatisfy(\.isFinite), let canvas = target.node else { return }

        let image: CGImage?
        let natural: CGSize
        let clean: Bool
        if let imageBitmap {
            guard !imageBitmap.closed, let cgImage = imageBitmap.cgImage else {
                throw JSHostException("InvalidStateError", "The ImageBitmap is closed")
            }
            image = cgImage
            natural = CGSize(width: cgImage.width, height: cgImage.height)
            clean = imageBitmap.originClean
        } else if let node, node.tag == "canvas" {
            natural = CanvasDimensions(node).size
            guard natural.width > 0, natural.height > 0 else {
                throw JSHostException("InvalidStateError", "Empty source canvas")
            }
            guard let source = contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext
            else { return }
            clean = source.originClean
            image = source.snapshotImage()
        } else if let node {
            guard let selection = bridge.imageRequests.selection(for: node) else { return }
            if selection.state == .broken {
                throw JSHostException("InvalidStateError", "Broken source image")
            }
            guard selection.state == .available, let source = selection.image else { return }
            image = source.bitmap
            natural = source.naturalSize
            clean = source.originClean
        } else {
            return
        }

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
        if !clean { target.originClean = false }
        guard let image else { return }
        let size = CanvasDimensions(canvas)
        guard let bitmap = target.bitmap ?? CanvasBitmap(width: size.width, height: size.height),
            bitmap.draw(
                image,
                in: full,
                clippedTo: destination,
                transform: target.state.transform,
                clips: target.state.clips,
                alpha: target.state.globalAlpha,
                blendMode: target.state.cgBlendMode,
                smoothing: target.state.imageSmoothingEnabled
            )
        else { return }
        target.bitmap = bitmap
        bridge.needsLayout = true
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
            bytes = try bridge.context.uint8ClampedArrayBytes(source.data, operation: "putImageData")
        } catch JSError.type {
            throw JSHostException("InvalidStateError", "The ImageData buffer is detached")
        }
        guard let node = target.node else { return }
        let size = CanvasDimensions(node)
        guard let bitmap = target.bitmap ?? CanvasBitmap(width: size.width, height: size.height),
            bitmap.replace(bytes, width: source.width, height: source.height, at: origin, dirty: dirty)
        else { return }
        target.bitmap = bitmap
        bridge.needsLayout = true
    }
}
