import CoreGraphics
import Foundation

/// Resolves the CSS `<length-percentage>` values used during layout.
///
/// The parser deliberately produces `nil` for a value whose type cannot be
/// used as a length. This keeps invalid declarations out of the layout code.
package struct CSSLength: Equatable {
    /// CSS Environment Variables resolved by this layout context. A rectangular
    /// viewport has no unsafe area, so the standard safe-area variables start
    /// at zero and can be supplied by an embedding surface later.
    package struct Environment: Sendable, Equatable {
        package var safeAreaTop: Double
        package var safeAreaRight: Double
        package var safeAreaBottom: Double
        package var safeAreaLeft: Double

        package init(
            safeAreaTop: Double = 0,
            safeAreaRight: Double = 0,
            safeAreaBottom: Double = 0,
            safeAreaLeft: Double = 0
        ) {
            self.safeAreaTop = safeAreaTop
            self.safeAreaRight = safeAreaRight
            self.safeAreaBottom = safeAreaBottom
            self.safeAreaLeft = safeAreaLeft
        }

        func value(for name: String) -> Double? {
            switch name {
            case "safe-area-inset-top": safeAreaTop
            case "safe-area-inset-right": safeAreaRight
            case "safe-area-inset-bottom": safeAreaBottom
            case "safe-area-inset-left": safeAreaLeft
            default: nil
            }
        }
    }

    let fontSize: Double
    let viewport: CGSize
    let rootFontSize: Double
    private let zeroAdvance: Double?
    private let capHeight: Double?
    private let xHeight: Double?
    private let icAdvance: Double?
    private let lineHeight: Double?
    private let rootZeroAdvance: Double?
    private let rootCapHeight: Double?
    private let rootXHeight: Double?
    private let rootIcAdvance: Double?
    private let rootLineHeight: Double?
    private let containerWidth: Double?
    private let containerHeight: Double?
    private let environment: Environment

    package init(
        fontSize: Double,
        viewport: CGSize,
        rootFontSize: Double = 16,
        zeroAdvance: Double? = nil,
        capHeight: Double? = nil,
        xHeight: Double? = nil,
        icAdvance: Double? = nil,
        lineHeight: Double? = nil,
        rootZeroAdvance: Double? = nil,
        rootCapHeight: Double? = nil,
        rootXHeight: Double? = nil,
        rootIcAdvance: Double? = nil,
        rootLineHeight: Double? = nil,
        containerWidth: Double? = nil,
        containerHeight: Double? = nil,
        environment: Environment = Environment()
    ) {
        self.fontSize = fontSize
        self.viewport = viewport
        self.rootFontSize = rootFontSize
        self.zeroAdvance = zeroAdvance
        self.capHeight = capHeight
        self.xHeight = xHeight
        self.icAdvance = icAdvance
        self.lineHeight = lineHeight
        self.rootZeroAdvance = rootZeroAdvance
        self.rootCapHeight = rootCapHeight
        self.rootXHeight = rootXHeight
        self.rootIcAdvance = rootIcAdvance
        self.rootLineHeight = rootLineHeight
        self.containerWidth = containerWidth
        self.containerHeight = containerHeight
        self.environment = environment
    }

    package enum Value: Equatable {
        case number(Double)
        case length(Double)

        var rawValue: Double {
            switch self {
            case .number(let value), .length(let value): return value
            }
        }

        fileprivate init?(_ value: CSSMathValue) {
            if let pixels = value.value(as: .length) {
                self = .length(pixels)
            } else if let number = value.value(as: nil) {
                self = .number(number)
            } else {
                return nil
            }
        }
    }

    /// Check the type of a length-percentage expression before the cascade.
    static func accepts(_ value: String) -> Bool {
        lengthComponent(value) != nil || acceptsCalculation(value)
    }

    static func acceptsCalculation(_ value: String) -> Bool {
        guard CSSPropertyValue.mathFunction(value) != nil,
            case .length = CSSMathContext().lengths.evaluate(value, basis: 1)
        else { return false }
        return true
    }

    package func resolve(_ value: String, basis: Double) -> Double? {
        switch evaluate(value, basis: basis) {
        case .length(let length): return length
        case .number(0): return 0
        default: return nil
        }
    }

    /// The value of a calculation that consists of numbers and percentages only.
    static func calculatedPercentage(_ value: String) -> Double? {
        CSSMathContext().evaluate(value)?.value(as: .percent)
    }

    /// Whether a value has a length in a unit of the viewport or of a query container, which can
    /// stand for the viewport.
    package static func dependsOnViewport(_ value: String) -> Bool {
        // Skip substring searches for absolute and font-relative lengths.
        guard
            value.utf8.contains(where: {
                let letter = $0 | 0x20
                return letter == UInt8(ascii: "v") || letter == UInt8(ascii: "q")
            })
        else { return false }
        let text = value.asciiLowercased
        return ["vw", "vh", "vi", "vb", "vmin", "vmax", "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax"]
            .contains { text.contains($0) }
    }

    /// Reject context-dependent units even inside a branch of min(), max() or clamp().
    package static func absoluteValue(_ text: String) -> Value? {
        guard let value = CSSMathContext().evaluate(text), !value.isRelative else { return nil }
        return Value(value)
    }

    /// Preserve a number-valued calculation for properties such as line-height.
    package func evaluate(_ value: String, basis: Double) -> Value? {
        guard !value.isEmpty else { return nil }
        // Bare dimensions don't need the stack check or expression grammar.
        if let number = numberPrefix(value),
            let result = dimension(number.value, unit: String(value[number.end...]), percentageBasis: basis)
        {
            return result.rawValue.isFinite ? result : nil
        }
        // Raw values from standalone length consumers haven't gone through the cascade yet.
        let expression: String
        if containsSubstitutionFunction(value) {
            var resolver = CustomPropertyResolver(values: [:], environment: environment)
            guard let substituted = resolver.substituting(value) else { return nil }
            expression = substituted
        } else {
            expression = value
        }
        return CSSMathContext(lengths: self, percentageBasis: basis).evaluate(expression)
            .flatMap(Value.init)
    }

    func dimension(_ value: Double, unit: String, percentageBasis: Double) -> Value? {
        switch unit.lowercased() {
        case "": return .number(value)
        case "px": return .length(value)
        case "%": return .length(value * percentageBasis / 100)
        case "em": return .length(value * fontSize)
        case "rem": return .length(value * rootFontSize)
        case "ex": return .length(value * (xHeight ?? fontSize * 0.5))
        case "rex": return .length(value * (rootXHeight ?? rootFontSize * 0.5))
        case "cap": return .length(value * (capHeight ?? fontSize * 0.7))
        case "rcap": return .length(value * (rootCapHeight ?? rootFontSize * 0.7))
        case "ch": return .length(value * (zeroAdvance ?? fontSize * 0.5))
        case "rch": return .length(value * (rootZeroAdvance ?? rootFontSize * 0.5))
        case "ic": return .length(value * (icAdvance ?? fontSize))
        case "ric": return .length(value * (rootIcAdvance ?? rootFontSize))
        case "lh": return .length(value * (lineHeight ?? fontSize * 1.2))
        case "rlh": return .length(value * (rootLineHeight ?? rootFontSize * 1.2))
        case "vw", "svw", "lvw", "dvw", "vi", "svi", "lvi", "dvi":
            return .length(value * viewport.width / 100)
        case "vh", "svh", "lvh", "dvh", "vb", "svb", "lvb", "dvb":
            return .length(value * viewport.height / 100)
        case "vmin", "svmin", "lvmin", "dvmin":
            guard viewport.width.isFinite, viewport.height.isFinite else { return nil }
            return .length(value * min(viewport.width, viewport.height) / 100)
        case "vmax", "svmax", "lvmax", "dvmax":
            guard viewport.width.isFinite, viewport.height.isFinite else { return nil }
            return .length(value * max(viewport.width, viewport.height) / 100)
        case "cqw", "cqi":
            return .length(value * (containerWidth ?? viewport.width) / 100)
        case "cqh", "cqb":
            return .length(value * (containerHeight ?? viewport.height) / 100)
        case "cqmin":
            guard (containerWidth ?? viewport.width).isFinite, (containerHeight ?? viewport.height).isFinite
            else { return nil }
            return .length(
                value * min(containerWidth ?? viewport.width, containerHeight ?? viewport.height) / 100
            )
        case "cqmax":
            guard (containerWidth ?? viewport.width).isFinite, (containerHeight ?? viewport.height).isFinite
            else { return nil }
            return .length(
                value * max(containerWidth ?? viewport.width, containerHeight ?? viewport.height) / 100
            )
        case "cm": return .length(value * 96 / 2.54)
        case "mm": return .length(value * 96 / 25.4)
        case "q": return .length(value * 96 / 101.6)
        case "in": return .length(value * 96)
        case "pt": return .length(value * 96 / 72)
        case "pc": return .length(value * 16)
        default: return nil
        }
    }
}
