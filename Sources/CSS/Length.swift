import CoreGraphics
import Foundation

/// Resolves the CSS `<length-percentage>` values used during layout.
///
/// The parser deliberately produces `nil` for a value whose type cannot be
/// used as a length. This keeps invalid declarations out of the layout code.
package struct CSSLength {
    private let fontSize: Double
    private let viewport: CGSize
    private let rootFontSize: Double
    private let zeroAdvance: Double?

    package init(fontSize: Double, viewport: CGSize, rootFontSize: Double = 16, zeroAdvance: Double? = nil) {
        self.fontSize = fontSize
        self.viewport = viewport
        self.rootFontSize = rootFontSize
        self.zeroAdvance = zeroAdvance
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
        if lengthComponent(value) != nil { return true }
        let context = CSSLength(fontSize: 16, viewport: CGSize(width: 1, height: 1))
        guard isLengthOrPercentage(value), case .length = context.evaluate(value, basis: 1) else {
            return false
        }
        return true
    }

    package func resolve(_ value: String, basis: Double) -> Double? {
        switch evaluate(value, basis: basis) {
        case .length(let length): return min(33_554_431, max(-33_554_431, length))
        case .number(0): return 0
        default: return nil
        }
    }

    /// For a percentage-only property the expression must stay independent
    /// of font and viewport units. A basis of 100 preserves percentage units.
    static func calculatedPercentage(_ value: String) -> Double? {
        guard value.utf8.count <= 65_536 else { return nil }
        var parser = LengthExpressionParser(
            fontSize: 0,
            rootFontSize: 0,
            zeroAdvance: nil,
            viewport: .zero,
            percentageBasis: 100
        )
        guard case .length(let result) = parser.parse(value, percentagesOnly: true),
            result.isFinite
        else { return nil }
        return result
    }

    /// Preserve a number-valued calculation for properties such as line-height.
    package func evaluate(_ value: String, basis: Double) -> Value? {
        guard !value.isEmpty, value.utf8.count <= 65_536 else { return nil }
        var parser = LengthExpressionParser(
            fontSize: fontSize,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance,
            viewport: viewport,
            percentageBasis: basis
        )
        guard let result = parser.parse(value), result.rawValue.isFinite else { return nil }
        return result
    }
}

private struct LengthExpressionParser {
    private var depth = 0
    typealias Value = CSSLength.Value
    private enum Token: Equatable {
        case number(Double, String)
        case symbol(Character)
        case identifier(String)
        case end
    }
    private var tokens: [Token] = []
    private var index = 0
    private let fontSize: Double
    private let rootFontSize: Double
    private let zeroAdvance: Double?
    private let viewport: CGSize
    private let percentageBasis: Double

    init(
        fontSize: Double,
        rootFontSize: Double,
        zeroAdvance: Double?,
        viewport: CGSize,
        percentageBasis: Double
    ) {
        self.fontSize = fontSize
        self.rootFontSize = rootFontSize
        self.zeroAdvance = zeroAdvance
        self.viewport = viewport
        self.percentageBasis = percentageBasis
    }

    private var hasOnlyNumbersAndPercentages: Bool {
        for case .number(_, let unit) in tokens where !unit.isEmpty && unit != "%" { return false }
        return true
    }

    mutating func parse(_ input: String, percentagesOnly: Bool = false) -> Value? {
        // A bare number or dimension needs no expression tokens. Let the
        // full parser handle operators, whitespace and unknown suffixes.
        if !percentagesOnly, let number = numberPrefix(input),
            let result = dimension(number.value, unit: String(input[number.end...]))
        {
            return result
        }
        tokens = Self.tokenize(input) + [.end]
        if percentagesOnly && !hasOnlyNumbersAndPercentages { return nil }
        let result = expression()
        return peek == .end ? result : nil
    }

    private var peek: Token { tokens[index] }
    private mutating func consume() -> Token {
        defer { index += 1 }
        return tokens[index]
    }
    private mutating func accept(_ character: Character) -> Bool {
        guard peek == .symbol(character) else { return false }
        index += 1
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
        guard depth < 48 else { return nil }
        depth += 1
        defer { depth -= 1 }
        if accept("+") { return primary() }
        if accept("-") { return primary().map { map($0) { -$0 } } }
        if accept("(") {
            let value = expression()
            return accept(")") ? value : nil
        }
        // Never consume `.end`. Besides making malformed declarations benign,
        // this means all callers can reliably inspect the final token.
        switch peek {
        case .number(let value, let unit):
            index += 1
            return dimension(value, unit: unit)
        case .identifier(let name):
            index += 1
            guard accept("(") else { return nil }
            return function(name)
        default: return nil
        }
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
    private func dimension(_ value: Double, unit: String) -> Value? {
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
        case "vw": return .length(value * viewport.width / 100)
        case "vh": return .length(value * viewport.height / 100)
        case "vmin": return .length(value * min(viewport.width, viewport.height) / 100)
        case "vmax": return .length(value * max(viewport.width, viewport.height) / 100)
        case "cm": return .length(value * 96 / 2.54)
        case "mm": return .length(value * 96 / 25.4)
        case "q": return .length(value * 96 / 101.6)
        case "in": return .length(value * 96)
        case "pt": return .length(value * 96 / 72)
        case "pc": return .length(value * 16)
        default: return nil
        }
    }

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
    private static func tokenize(_ string: String) -> [Token] {
        let characters = Array(string.lowercased())
        var output: [Token] = []
        var position = 0
        while position < characters.count {
            let character = characters[position]
            if character.isWhitespace {
                position += 1
                continue
            }
            if "+-*/(),".contains(character) {
                output.append(.symbol(character))
                position += 1
                continue
            }
            if character.isNumber || character == "." {
                let start = position
                var sawExponent = false
                position += 1
                while position < characters.count {
                    let next = characters[position]
                    if next.isNumber || next == "." {
                        position += 1
                    } else if (next == "e" || next == "E") && !sawExponent
                        && validExponent(in: characters, at: position)
                    {
                        sawExponent = true
                        position += 1
                        if position < characters.count && "+-".contains(characters[position]) {
                            position += 1
                        }
                    } else {
                        break
                    }
                }
                let number = Double(String(characters[start..<position]))
                let unitStart = position
                while position < characters.count,
                    characters[position].isLetter || characters[position] == "%"
                { position += 1 }
                if let number {
                    output.append(.number(number, String(characters[unitStart..<position])))
                } else {
                    return []
                }
                continue
            }
            if character.isLetter || character == "-" {
                let start = position
                position += 1
                while position < characters.count,
                    characters[position].isLetter || characters[position] == "-"
                { position += 1 }
                output.append(.identifier(String(characters[start..<position])))
                continue
            }
            return []
        }
        return output
    }

    /// `e` begins an exponent only when it is followed by exponent digits.
    /// In particular it must remain part of the `em` unit in `2em`.
    private static func validExponent(in characters: [Character], at position: Int) -> Bool {
        var next = position + 1
        if next < characters.count && "+-".contains(characters[next]) { next += 1 }
        return next < characters.count && characters[next].isNumber
    }
}
