import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript
import Layout

/// The element that relative lengths and `currentcolor` refer to. The defaults apply to a
/// canvas without an element, whose font size is that of the `font` attribute's default.
struct CanvasFontStyleSource {
    private(set) var fontSize = 10.0
    private(set) var color = SIMD4<Float>(0, 0, 0, 1)
    private var rootFontSize = 16.0
    private var viewport = CGSize.zero

    init() {}

    init(_ element: Node, in bridge: ScriptBridge) {
        func pixels(_ style: ComputedStyle) -> Double? {
            style["font-size"].flatMap { cssNumber($0.replacingOccurrences(of: "px", with: "")) }
        }
        let style = bridge.computedStyle(element, nil)
        fontSize = pixels(style) ?? fontSize
        color = style["color"].flatMap(parseColor) ?? color
        if let root = bridge.document.firstElementChild {
            rootFontSize = pixels(bridge.computedStyle(root, nil)) ?? rootFontSize
        }
        viewport = bridge.clientGeometry?.viewport?.size ?? .zero
    }

    func lengths(fontSize: Double) -> CSSLength {
        CSSLength(fontSize: fontSize, viewport: viewport, rootFontSize: rootFontSize)
    }
}

/// A color from script. The style of the canvas is computed only for a color that depends on it.
func canvasColor(_ text: String, ink: @autoclosure () -> SIMD4<Float>) -> SIMD4<Float>? {
    parseColor(text) ?? GradientColor(text).flatMap { _ in parseColor(text, currentColor: ink()) }
}

/// The value of the `filter` attribute. Setting it keeps the text as it was given.
struct CanvasFilter {
    static let none = CanvasFilter(text: "none", operations: [])

    let text: String
    /// Nil for a value that depends on the canvas element's style when drawing.
    private let operations: [FilterOperation]?

    private init(text: String, operations: [FilterOperation]?) {
        self.text = text
        self.operations = operations
    }

    init?(_ text: String) {
        guard let functions = CSSColorFilter.parse(text) else { return nil }
        self.text = text
        operations = functions.contains(where: \.isContextual) ? nil : filterOperations(text)
    }

    func resolved(relativeTo source: () -> CanvasFontStyleSource) -> [FilterOperation] {
        if let operations { return operations }
        let source = source()
        return filterOperations(
            text,
            lengths: source.lengths(fontSize: source.fontSize),
            currentColor: source.color
        ) ?? []
    }
}

extension CanvasDrawingState {
    /// Every `imageSmoothingQuality` uses the best filter. In a reduced image, the lower Core
    /// Graphics qualities let detail finer than a pixel through as false patterns, and the
    /// attribute's default is "low".
    var interpolationQuality: CGInterpolationQuality { imageSmoothingEnabled ? .high : .none }

    /// A shadow needs a visible color, and an offset or a blur. Its deviation is half the blur.
    fileprivate var shadow: CastShadow? {
        guard shadowColor.w > 0, shadowBlur != 0 || shadowOffsetX != 0 || shadowOffsetY != 0 else {
            return nil
        }
        return CastShadow(
            offset: CGSize(width: shadowOffsetX, height: shadowOffsetY),
            blur: shadowBlur / 2,
            color: shadowColor
        )
    }
}

extension CanvasContext {
    var effects: CanvasEffects {
        CanvasEffects(
            filters: state.filter.resolved { surface.fontStyleSource },
            shadow: state.shadow
        )
    }
}

extension CanvasRealm {
    static func installEffectProperties<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        let numbers: [(String, WritableKeyPath<CanvasDrawingState, Double>, ClosedRange<Double>)] = [
            ("shadowOffsetX", \.shadowOffsetX, -.greatestFiniteMagnitude ... .greatestFiniteMagnitude),
            ("shadowOffsetY", \.shadowOffsetY, -.greatestFiniteMagnitude ... .greatestFiniteMagnitude),
            ("shadowBlur", \.shadowBlur, 0 ... .greatestFiniteMagnitude),
        ]
        for (name, property, range) in numbers {
            context.accessor(
                name,
                get: { .number(try Context.from($0).state[keyPath: property]) },
                set: { [weak realm] receiver, value in
                    guard let realm else { return }
                    let target = try Context.from(receiver)
                    let number = try realm.context.number(value)
                    if range.contains(number) { target.state[keyPath: property] = number }
                }
            )
        }
        context.accessor(
            "shadowColor",
            get: { .string(CanvasDrawingState.serializeColor(try Context.from($0).state.shadowColor)) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let text = try realm.context.string(value)
                if let color = canvasColor(text, ink: target.surface.fontStyleSource.color) {
                    target.state.shadowColor = color
                }
            }
        )
        context.accessor(
            "filter",
            get: { .string(try Context.from($0).state.filter.text) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                if let filter = CanvasFilter(try realm.context.string(value)) { target.state.filter = filter }
            }
        )
        installKeyword(
            "imageSmoothingQuality",
            \.imageSmoothingQuality,
            allowing: ["low", "medium", "high"],
            for: Context.self,
            on: context,
            realm: realm
        )
    }

    /// An attribute with a Web IDL enumeration type ignores any other string.
    static func installKeyword<Context: CanvasContext>(
        _ name: String,
        _ property: WritableKeyPath<CanvasDrawingState, String>,
        allowing keywords: Set<String>,
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        context.accessor(
            name,
            get: { .string(try Context.from($0).state[keyPath: property]) },
            set: { [weak realm] receiver, value in
                guard let realm else { return }
                let target = try Context.from(receiver)
                let keyword = try realm.context.string(value)
                if keywords.contains(keyword) { target.state[keyPath: property] = keyword }
            }
        )
    }
}
