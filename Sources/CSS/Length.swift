import CoreGraphics
import Foundation
import Platform

/// Resolves the CSS `<length-percentage>` values used during layout.
///
/// The parser deliberately produces `nil` for a value whose type cannot be
/// used as a length. This keeps invalid declarations out of the layout code.
package struct CSSLength {
    /// CSS Environment Variables resolved by this layout context. A rectangular
    /// viewport has no unsafe area, so the standard safe-area variables start
    /// at zero and can be supplied by an embedding surface later.
    package struct Environment: Sendable {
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

    private let fontSize: Double
    private let viewport: CGSize
    private let rootFontSize: Double
    private let zeroAdvance: Double?
    private let containerWidth: Double?
    private let containerHeight: Double?
    private let environment: Environment

    package init(
        fontSize: Double,
        viewport: CGSize,
        rootFontSize: Double = 16,
        zeroAdvance: Double? = nil,
        containerWidth: Double? = nil,
        containerHeight: Double? = nil,
        environment: Environment = Environment()
    ) {
        self.fontSize = fontSize
        self.viewport = viewport
        self.rootFontSize = rootFontSize
        self.zeroAdvance = zeroAdvance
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
    }

    /// Check the type of a length-percentage expression before the cascade.
    static func accepts(_ value: String) -> Bool {
        lengthComponent(value) != nil || acceptsCalculation(value)
    }

    static func acceptsCalculation(_ value: String) -> Bool {
        guard CSSPropertyValue.mathFunction(value) != nil else { return false }
        let context = CSSLength(fontSize: 16, viewport: CGSize(width: 1, height: 1))
        guard case .length = context.evaluate(value, basis: 1) else { return false }
        return true
    }

    package func resolve(_ value: String, basis: Double) -> Double? {
        switch evaluate(value, basis: basis) {
        case .length(let length): return length
        case .number(0): return 0
        default: return nil
        }
    }

    /// For a percentage-only property the expression must stay independent
    /// of font and viewport units. A basis of 100 preserves percentage units.
    static func calculatedPercentage(_ value: String) -> Double? {
        let context = CSSLength(fontSize: 0, viewport: .zero, rootFontSize: 0)
        var parser = LengthExpressionParser(
            value,
            context: context,
            percentageBasis: 100,
            units: .percentage
        )
        guard case .length(let result) = parser.parse(), result.isFinite else { return nil }
        return result
    }

    /// Reject context-dependent units even inside a branch of min(), max() or clamp().
    package static func absoluteValue(_ text: String) -> Value? {
        guard
            CSSPropertyValue.primitive(text)?.unit.allSatisfy(\.isLetter) == true
                || CSSPropertyValue.mathFunction(text) != nil
        else { return nil }
        var parser = LengthExpressionParser(
            text,
            context: CSSLength(fontSize: 0, viewport: .zero),
            percentageBasis: 0,
            units: .absolute
        )
        guard let result = parser.parse(), result.rawValue.isFinite else { return nil }
        return result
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
        var parser = LengthExpressionParser(expression, context: self, percentageBasis: basis)
        guard let result = parser.parse(), result.rawValue.isFinite else { return nil }
        return result
    }

    fileprivate func dimension(_ value: Double, unit: String, percentageBasis: Double) -> Value? {
        switch unit.lowercased() {
        case "": return .number(value)
        case "px": return .length(value)
        case "%": return .length(value * percentageBasis / 100)
        case "em": return .length(value * fontSize)
        case "rem": return .length(value * rootFontSize)
        case "ex", "rex": return .length(value * fontSize * 0.5)
        case "ch": return .length(value * (zeroAdvance ?? fontSize * 0.5))
        case "rch", "ic", "ric": return .length(value * fontSize * 0.5)
        case "lh", "rlh": return .length(value * fontSize * 1.2)
        case "vw", "svw", "lvw", "dvw", "vi", "svi", "lvi", "dvi":
            return .length(value * viewport.width / 100)
        case "vh", "svh", "lvh", "dvh", "vb", "svb", "lvb", "dvb":
            return .length(value * viewport.height / 100)
        case "vmin", "svmin", "lvmin", "dvmin":
            return .length(value * min(viewport.width, viewport.height) / 100)
        case "vmax", "svmax", "lvmax", "dvmax":
            return .length(value * max(viewport.width, viewport.height) / 100)
        case "cqw", "cqi":
            return .length(value * (containerWidth ?? viewport.width) / 100)
        case "cqh", "cqb":
            return .length(value * (containerHeight ?? viewport.height) / 100)
        case "cqmin":
            return .length(
                value * min(containerWidth ?? viewport.width, containerHeight ?? viewport.height) / 100
            )
        case "cqmax":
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

private struct LengthExpressionParser {
    private let stack = NativeStackLimit()
    typealias Value = CSSLength.Value
    private var input: Substring.UnicodeScalarView
    enum Units { case layout, percentage, absolute }
    private let units: Units
    private let context: CSSLength
    private let percentageBasis: Double

    init(_ input: String, context: CSSLength, percentageBasis: Double, units: Units = .layout) {
        self.input = input.unicodeScalars[...]
        self.units = units
        self.context = context
        self.percentageBasis = percentageBasis
    }

    // Consume scalars as the grammar needs them, leaving the next operator
    // or argument separator in place for the calling production.
    mutating func parse() -> Value? {
        skipWhitespace()
        let result = expression()
        return input.isEmpty ? result : nil
    }

    private mutating func skipWhitespace() {
        guard input.first?.properties.isWhitespace == true else { return }
        // Skip complete whitespace characters, including any combining marks.
        input = Substring(input).drop(while: \.isWhitespace).unicodeScalars
    }

    private mutating func accept(_ symbol: Unicode.Scalar) -> Bool {
        guard input.first == symbol else { return false }
        input.removeFirst()
        skipWhitespace()
        return true
    }

    private mutating func expression() -> Value? {
        guard var value = term() else { return nil }
        while true {
            if accept("+") {
                guard let right = term() else { return nil }
                guard let result = add(value, right) else { return nil }
                value = result
            } else if accept("-") {
                guard let right = term() else { return nil }
                guard let result = subtract(value, right) else { return nil }
                value = result
            } else {
                return value
            }
        }
    }
    private mutating func term() -> Value? {
        guard var value = primary() else { return nil }
        while true {
            if accept("*") {
                guard let right = primary() else { return nil }
                guard let result = multiply(value, right) else { return nil }
                value = result
            } else if accept("/") {
                guard let right = primary(), case .number(let divisor) = right, divisor != 0 else {
                    return nil
                }
                value = map(value) { $0 / divisor }
            } else {
                return value
            }
        }
    }
    private mutating func primary() -> Value? {
        guard stack.hasSpace else { return nil }
        if accept("+") { return primary() }
        if accept("-") { return primary().map { map($0) { -$0 } } }
        if accept("(") {
            let value = expression()
            return accept(")") ? value : nil
        }
        guard let first = input.first else { return nil }
        if "0"..."9" ~= first || first == "." { return number() }
        let name = input.prefix(while: Self.isLetter)
        guard !name.isEmpty else { return nil }
        input = input[name.endIndex...]
        skipWhitespace()
        guard accept("(") else { return nil }
        return function(String(name).lowercased())
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        "a"..."z" ~= scalar || "A"..."Z" ~= scalar
    }

    private mutating func number() -> Value? {
        let start = input
        var sawExponent = false
        while let next = input.first {
            if "0"..."9" ~= next || next == "." {
                input.removeFirst()
            } else if !sawExponent && (next == "e" || next == "E") {
                // Leave the e of units like em intact unless an exponent follows.
                var exponent = input.dropFirst()
                if exponent.first == "+" || exponent.first == "-" { exponent.removeFirst() }
                guard let digit = exponent.first, "0"..."9" ~= digit else { break }
                input = exponent
                sawExponent = true
            } else {
                break
            }
        }
        guard let number = Double(Substring(start[..<input.startIndex])) else { return nil }
        let unit = input.prefix { Self.isLetter($0) || $0 == "%" }
        input = input[unit.endIndex...]
        skipWhitespace()
        let suffix = String(unit)
        if !suffix.isEmpty {
            switch units {
            case .layout: break
            case .percentage: guard suffix == "%" else { return nil }
            case .absolute:
                guard ["px", "in", "cm", "mm", "q", "pt", "pc"].contains(suffix.lowercased()) else {
                    return nil
                }
            }
        }
        return context.dimension(number, unit: suffix, percentageBasis: percentageBasis)
    }

    private mutating func function(_ name: String) -> Value? {
        switch name {
        case "calc":
            let value = expression()
            return accept(")") ? value : nil
        case "min", "max":
            var values: [Value] = []
            repeat {
                guard let value = expression() else { return nil }
                values.append(value)
                if accept(")") { break }
                guard accept(",") else { return nil }
            } while true
            guard let first = values.first, values.allSatisfy({ sameType($0, first) }) else { return nil }
            return name == "min"
                ? values.min { $0.rawValue < $1.rawValue }
                : values.max { $0.rawValue < $1.rawValue }
        case "clamp":
            guard let low = expression(), accept(","), let value = expression(), accept(","),
                let high = expression(), accept(")")
            else { return nil }
            guard sameType(low, value), sameType(value, high) else { return nil }
            return map(value) { max(low.rawValue, min($0, high.rawValue)) }
        default: return nil
        }
    }

    /// CSS Environment Variables accepts a dashed identifier followed by an
    /// optional fallback token stream. The length evaluator then validates the
    /// fallback in the grammar of the property that requested it.
    private func map(_ value: Value, _ transform: (Double) -> Double) -> Value {
        switch value {
        case .number(let raw): return .number(transform(raw))
        case .length(let raw): return .length(transform(raw))
        }
    }

    private func sameType(_ left: Value, _ right: Value) -> Bool {
        switch (left, right) {
        case (.number, .number), (.length, .length): return true
        default: return false
        }
    }

    private func add(_ left: Value, _ right: Value) -> Value? {
        guard sameType(left, right) else { return nil }
        return map(left) { $0 + right.rawValue }
    }

    private func subtract(_ left: Value, _ right: Value) -> Value? {
        guard sameType(left, right) else { return nil }
        return map(left) { $0 - right.rawValue }
    }

    private func multiply(_ left: Value, _ right: Value) -> Value? {
        switch (left, right) {
        case (.number(let left), .number(let right)): return .number(left * right)
        case (.number(let factor), .length(let length)), (.length(let length), .number(let factor)):
            return .length(length * factor)
        default: return nil
        }
    }
}
