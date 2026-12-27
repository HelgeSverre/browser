import CoreGraphics
import Foundation
import Platform

/// CSS Values 4 §10. Evaluates numbers, dimensions and math functions together with their type, so that
/// every consumer applies the same syntax, type and range rules.
struct CSSMathValue {
    /// In the canonical unit of the type: pixels, degrees, seconds, hertz, dots per pixel or percent.
    fileprivate(set) var number: Double
    fileprivate(set) var type: CSSNumericType
    /// Whether another font, viewport or container could change the value.
    fileprivate(set) var isRelative = false
    /// Whether the element's position among its siblings could change the value.
    fileprivate(set) var isTreeDependent = false

    /// Nil if the value has another type. A plain number has no base type.
    func value(as base: CSSNumericType.Base?) -> Double? { type.matches(base) ? number : nil }

    /// The integer that CSS Values 4 §10.10 rounds a calculated number to.
    static func integer(_ number: Double) -> Int {
        let floor = number.rounded(.down)
        let nearest = number - floor < 0.5 ? floor : floor + 1
        return Int(min(max(nearest, Double(Int32.min)), Double(Int32.max)))
    }
}

/// Element position among its parent's element children, for CSS Values 5 §5.1 tree-counting functions.
struct CSSTreeCount: Equatable, Sendable {
    var siblingIndex: Int
    var siblingCount: Int

    static let root = CSSTreeCount(siblingIndex: 1, siblingCount: 1)
}

/// The surroundings of a calculation.
struct CSSMathContext {
    var lengths = CSSLength(fontSize: 16, viewport: CGSize(width: 1, height: 1))
    /// The length that 100% stands for. Without one, percentages keep their own type.
    var percentageBasis: Double?
    /// Numbers with a name, such as the channels of a relative color. Names are in lowercase.
    var keywords: [String: Double] = [:]
    /// Tree-counting values for the current element. When nil, defaults to root/detached (`1`/`1`).
    var treeCount: CSSTreeCount?

    /// Evaluates one number, dimension or math function with optional space around it. Nil for a
    /// malformed or ill-typed expression.
    func evaluate(_ text: String) -> CSSMathValue? {
        var text = text
        return text.withUTF8 { bytes in
            var parser = CSSMathParser(bytes, context: self)
            guard var value = parser.parse() else { return nil }
            value.number = Self.censored(value.number, type: value.type)
            return value
        }
    }

    /// CSS Values 4 §10.9. Outside of a calculation NaN is zero and infinities are the largest value.
    private static func censored(_ number: Double, type: CSSNumericType) -> Double {
        if number.isFinite { return number }
        if number.isNaN { return 0 }
        let limit: Double
        if type.matches(.length) {
            // The range of the fixed point numbers that layout engines commonly use for pixels.
            limit = 33_554_428
        } else if type.matches(.angle) {
            // §10.9: an angle becomes a multiple of a full turn.
            limit = 0
        } else if type.matches(.time) {
            // About 31 years. Clocks count nanoseconds in 64 bits and need room for sums of times.
            limit = 1e9
        } else {
            limit = Double(Float.greatestFiniteMagnitude)
        }
        return number < 0 ? -limit : limit
    }
}

private struct CSSMathParser {
    private let bytes: UnsafeBufferPointer<UInt8>
    private let context: CSSMathContext
    private let stack = NativeStackLimit()
    private var position = 0
    /// Whether white space came before the current position.
    private var isSpaced = false

    init(_ bytes: UnsafeBufferPointer<UInt8>, context: CSSMathContext) {
        self.bytes = bytes
        self.context = context
    }

    mutating func parse() -> CSSMathValue? {
        skipSpace()
        let first = peek
        guard let first, let value = operand(isNested: false) else { return nil }
        // An infinite number only exists inside of a calculation.
        guard value.number.isFinite || isLetter(first) else { return nil }
        skipSpace()
        return position == bytes.count ? value : nil
    }

    // MARK: Tokens

    private var peek: UInt8? { position < bytes.count ? bytes[position] : nil }

    private mutating func skipSpace() {
        isSpaced = false
        while let byte = peek {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0C, 0x0D:
                isSpaced = true
                position += 1
            case UInt8(ascii: "/")
            where position + 1 < bytes.count && bytes[position + 1] == UInt8(ascii: "*"):
                position += 2
                while position < bytes.count,
                    bytes[position] != UInt8(ascii: "/") || bytes[position - 1] != UInt8(ascii: "*")
                {
                    position += 1
                }
                position = min(position + 1, bytes.count)
            default: return
            }
        }
    }

    /// Consumes a symbol and the space that follows.
    private mutating func accept(_ symbol: UInt8) -> Bool {
        guard peek == symbol else { return false }
        position += 1
        skipSpace()
        return true
    }

    private func isLetter(_ byte: UInt8) -> Bool {
        UInt8(ascii: "a")...UInt8(ascii: "z") ~= byte | 0x20
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte
    }

    private func isNumber(at position: Int) -> Bool {
        guard position < bytes.count else { return false }
        if isDigit(bytes[position]) { return true }
        return bytes[position] == UInt8(ascii: ".") && position + 1 < bytes.count
            && isDigit(bytes[position + 1])
    }

    private var startsNumber: Bool {
        let isSigned = peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-")
        return isNumber(at: isSigned ? position + 1 : position)
    }

    private func text(_ range: Range<Int>) -> String {
        String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
    }

    /// Letters with digits and hyphens after the first one, in lowercase.
    private mutating func identifier() -> String? {
        let start = position
        if peek == UInt8(ascii: "-") { position += 1 }
        guard let first = peek, isLetter(first) else {
            position = start
            return nil
        }
        while let byte = peek, isLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "-") { position += 1 }
        return text(start..<position).asciiLowercased
    }

    // MARK: Grammar

    // Nested calculations recur through `sum`, `product` and `operand`, so these leave the work with
    // values to other functions, which keeps their stack frames small.

    private mutating func sum() -> CSSMathValue? {
        guard var value = product() else { return nil }
        while let sign = peek, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
            // §10.1 requires white space on both sides of the operator.
            guard isSpaced else { return nil }
            position += 1
            skipSpace()
            guard isSpaced, let right = product(), combine(&value, right) else { return nil }
            value.number += sign == UInt8(ascii: "-") ? -right.number : right.number
        }
        return value
    }

    private mutating func product() -> CSSMathValue? {
        guard var value = operand(isNested: true) else { return nil }
        skipSpace()
        while let sign = peek, sign == UInt8(ascii: "*") || sign == UInt8(ascii: "/") {
            position += 1
            skipSpace()
            guard let right = operand(isNested: true),
                multiply(&value, right, inverted: sign == UInt8(ascii: "/"))
            else { return nil }
            skipSpace()
        }
        return value
    }

    private func multiply(_ value: inout CSSMathValue, _ other: CSSMathValue, inverted: Bool) -> Bool {
        guard let type = CSSNumericType.multiplying(value.type, inverted ? other.type.inverted : other.type)
        else { return false }
        if inverted { value.number /= other.number } else { value.number *= other.number }
        value.type = type
        value.isRelative = value.isRelative || other.isRelative
        value.isTreeDependent = value.isTreeDependent || other.isTreeDependent
        return true
    }

    /// Whether both have the same type, so that they can be added or compared.
    private func combine(_ value: inout CSSMathValue, _ other: CSSMathValue) -> Bool {
        guard value.type == other.type else { return false }
        value.isRelative = value.isRelative || other.isRelative
        value.isTreeDependent = value.isTreeDependent || other.isTreeDependent
        return true
    }

    /// Leaves the space after the operand in place.
    private mutating func operand(isNested: Bool) -> CSSMathValue? {
        guard stack.hasSpace else { return nil }
        guard entersCalculation(isNested: isNested) else { return atom(isNested: isNested) }
        let value = sum()
        guard peek == UInt8(ascii: ")") else { return nil }
        position += 1
        return value
    }

    /// Consumes the start of `calc()` or, inside of another function, of parentheses.
    private mutating func entersCalculation(isNested: Bool) -> Bool {
        if isNested, peek == UInt8(ascii: "(") {
            position += 1
        } else if position + 4 < bytes.count, bytes[position + 4] == UInt8(ascii: "("),
            bytes[position] | 0x20 == UInt8(ascii: "c"), bytes[position + 1] | 0x20 == UInt8(ascii: "a"),
            bytes[position + 2] | 0x20 == UInt8(ascii: "l"), bytes[position + 3] | 0x20 == UInt8(ascii: "c")
        {
            position += 5
        } else {
            return false
        }
        skipSpace()
        return true
    }

    private mutating func atom(isNested: Bool) -> CSSMathValue? {
        if startsNumber { return dimension() }
        guard let name = identifier() else { return nil }
        guard peek == UInt8(ascii: "(") else { return isNested ? constant(name) : nil }
        position += 1
        skipSpace()
        return function(name)
    }

    private mutating func closing(_ value: CSSMathValue?) -> CSSMathValue? {
        guard let value, peek == UInt8(ascii: ")") else { return nil }
        position += 1
        return value
    }

    private func constant(_ name: String) -> CSSMathValue? {
        let number: Double? =
            switch name {
            case "pi": .pi
            case "e": M_E
            case "infinity": .infinity
            case "-infinity": -.infinity
            case "nan": .nan
            default: nil
            }
        return (context.keywords[name] ?? number).map {
            CSSMathValue(number: $0, type: CSSNumericType())
        }
    }

    // MARK: Numbers

    private mutating func dimension() -> CSSMathValue? {
        guard let number = number() else { return nil }
        let start = position
        if peek == UInt8(ascii: "%") {
            position += 1
            if let basis = context.percentageBasis {
                return length(number * basis / 100, from: number)
            }
            return CSSMathValue(number: number, type: .percent)
        }
        while let byte = peek, isLetter(byte) { position += 1 }
        if position == start { return CSSMathValue(number: number, type: CSSNumericType()) }
        let unit = text(start..<position).asciiLowercased
        if unit == "px" { return CSSMathValue(number: number, type: .length) }
        if case .length(let pixels)? = context.lengths.dimension(number, unit: unit, percentageBasis: 0) {
            return length(pixels, from: number, isRelative: !CSSUnit.isAbsolute(unit))
        }
        guard unit != "fr", CSSUnit.isAbsolute(unit), let type = CSSNumericType(unit: unit) else {
            return nil
        }
        return CSSMathValue(number: CSSUnit.canonicalized(number, unit).value, type: type)
    }

    /// Nil if the basis or the size that the unit refers to is indefinite.
    private func length(_ pixels: Double, from number: Double, isRelative: Bool = false) -> CSSMathValue? {
        guard pixels.isFinite || number.isInfinite else { return nil }
        return CSSMathValue(number: pixels, type: .length, isRelative: isRelative)
    }

    /// CSS Syntax §4.3.12.
    private mutating func number() -> Double? {
        let start = position
        let isNegative = peek == UInt8(ascii: "-")
        if isNegative || peek == UInt8(ascii: "+") { position += 1 }
        var digits: UInt64 = 0
        var digitCount = 0
        var fractionCount = 0
        var isAfterPoint = false
        while let byte = peek {
            if isDigit(byte) {
                digits = digits &* 10 &+ UInt64(byte - UInt8(ascii: "0"))
                digitCount += 1
                if isAfterPoint { fractionCount += 1 }
            } else if !isAfterPoint, isNumber(at: position) {
                isAfterPoint = true
            } else {
                break
            }
            position += 1
        }
        var hasExponent = false
        if let byte = peek, byte | 0x20 == UInt8(ascii: "e") {
            // The letter can also start a unit such as em.
            var next = position + 1
            if next < bytes.count, bytes[next] == UInt8(ascii: "+") || bytes[next] == UInt8(ascii: "-") {
                next += 1
            }
            if next < bytes.count, isDigit(bytes[next]) {
                hasExponent = true
                position = next
                while let byte = peek, isDigit(byte) { position += 1 }
            }
        }
        // Both operands are exact in this range, so the quotient is the nearest number.
        if !hasExponent, digitCount <= 15 {
            let value = Double(digits) / Self.powersOfTen[fractionCount]
            return isNegative ? -value : value
        }
        return Double(text(start..<position))
    }

    private static let powersOfTen: [Double] = (0...15).map { pow(10, Double($0)) }

    // MARK: Functions

    private mutating func function(_ name: String) -> CSSMathValue? {
        switch name {
        case "min": return fold(Self.lesser)
        case "max": return fold(Self.greater)
        case "hypot": return fold(first: { abs($0) }, { Foundation.hypot($0, $1) })
        case "clamp": return clamp()
        case "round": return round()
        case "mod": return binary(Self.modulus)
        case "rem": return binary { $1 == 0 ? .nan : fmod($0, $1) }
        case "abs": return unary { abs($0) }
        case "sign": return unary(as: CSSNumericType()) { $0 > 0 ? 1 : $0 < 0 ? -1 : $0 }
        case "sin": return trigonometric { __sinpi($0) }
        case "cos": return trigonometric { __cospi($0) }
        case "tan": return trigonometric { __tanpi($0) }
        case "asin": return numeric(as: .angle) { Foundation.asin($0) * 180 / .pi }
        case "acos": return numeric(as: .angle) { Foundation.acos($0) * 180 / .pi }
        case "atan": return numeric(as: .angle) { Foundation.atan($0) * 180 / .pi }
        case "atan2": return binary(as: .angle) { Foundation.atan2($0, $1) * 180 / .pi }
        case "sqrt": return numeric { $0.squareRoot() }
        case "exp": return numeric { Foundation.exp($0) }
        case "pow": return binary(of: CSSNumericType()) { Foundation.pow($0, $1) }
        case "log": return logarithm()
        case "progress": return progress()
        case "sibling-index": return treeCount(isCount: false)
        case "sibling-count": return treeCount(isCount: true)
        default: return nil
        }
    }

    /// CSS Values 5 §5.1. Zero-argument `<integer>` tree-counting functions.
    private mutating func treeCount(isCount: Bool) -> CSSMathValue? {
        guard peek == UInt8(ascii: ")") else { return nil }
        position += 1
        let counts = context.treeCount ?? .root
        let number = Double(isCount ? counts.siblingCount : counts.siblingIndex)
        return CSSMathValue(number: number, type: CSSNumericType(), isTreeDependent: true)
    }

    /// Applies an operation to one or more arguments of the same type.
    private mutating func fold(
        first: (Double) -> Double = { $0 },
        _ operation: (Double, Double) -> Double
    ) -> CSSMathValue? {
        guard var value = sum() else { return nil }
        value.number = first(value.number)
        while accept(UInt8(ascii: ",")) {
            guard let next = sum(), combine(&value, next) else { return nil }
            value.number = operation(value.number, next.number)
        }
        return closing(value)
    }

    private mutating func unary(
        as type: CSSNumericType? = nil,
        _ operation: (Double) -> Double
    ) -> CSSMathValue? {
        guard var value = closing(sum()) else { return nil }
        value.number = operation(value.number)
        if let type { value.type = type }
        return value
    }

    /// A function of a plain number.
    private mutating func numeric(
        as type: CSSNumericType = CSSNumericType(),
        _ operation: (Double) -> Double
    ) -> CSSMathValue? {
        guard var value = closing(sum()), value.type.matches(nil) else { return nil }
        value.number = operation(value.number)
        value.type = type
        return value
    }

    /// Two arguments of the same type, which is `input` if that is given.
    private mutating func binary(
        of input: CSSNumericType? = nil,
        as type: CSSNumericType? = nil,
        _ operation: (Double, Double) -> Double
    ) -> CSSMathValue? {
        guard var value = sum(), accept(UInt8(ascii: ",")), let second = closing(sum()),
            combine(&value, second), input == nil || input == value.type
        else { return nil }
        value.number = operation(value.number, second.number)
        if let type { value.type = type }
        return value
    }

    /// The operation takes multiples of pi, which gives exact results for the common angles in degrees.
    private mutating func trigonometric(_ operation: (Double) -> Double) -> CSSMathValue? {
        guard var value = closing(sum()) else { return nil }
        if value.type.matches(.angle) {
            value.number = operation(fmod(value.number, 360) / 180)
        } else if value.type.matches(nil) {
            value.number = operation(value.number / .pi)
        } else {
            return nil
        }
        value.type = CSSNumericType()
        return value
    }

    private enum Limit {
        case unlimited
        case value(CSSMathValue)
    }

    /// An argument of `clamp()` that can be left out with `none`.
    private mutating func limit() -> Limit? {
        let start = position
        if identifier() == "none" {
            skipSpace()
            return .unlimited
        }
        position = start
        return sum().map(Limit.value)
    }

    /// `clamp(<minimum> | none, <value>, <maximum> | none)`. The minimum wins over the maximum.
    private mutating func clamp() -> CSSMathValue? {
        guard let minimum = limit(), accept(UInt8(ascii: ",")), var value = sum(),
            accept(UInt8(ascii: ",")), let maximum = limit()
        else { return nil }
        if case .value(let maximum) = maximum {
            guard combine(&value, maximum) else { return nil }
            value.number = Self.lesser(value.number, maximum.number)
        }
        if case .value(let minimum) = minimum {
            guard combine(&value, minimum) else { return nil }
            value.number = Self.greater(value.number, minimum.number)
        }
        return closing(value)
    }

    /// Unlike the library functions these always pass on NaN.
    private static func lesser(_ first: Double, _ second: Double) -> Double {
        first.isNaN || second.isNaN ? .nan : min(first, second)
    }

    private static func greater(_ first: Double, _ second: Double) -> Double {
        first.isNaN || second.isNaN ? .nan : max(first, second)
    }

    private enum Rounding: String {
        case nearest, up, down
        case toZero = "to-zero"
    }

    /// `round(<strategy>?, <value>, <interval>?)`. Only a plain number has a default interval.
    private mutating func round() -> CSSMathValue? {
        var strategy = Rounding.nearest
        let start = position
        if let name = identifier(), let named = Rounding(rawValue: name) {
            skipSpace()
            guard accept(UInt8(ascii: ",")) else { return nil }
            strategy = named
        } else {
            position = start
        }
        guard var value = sum() else { return nil }
        var interval = 1.0
        if accept(UInt8(ascii: ",")) {
            guard let next = sum(), combine(&value, next) else { return nil }
            interval = next.number
        } else if !value.type.matches(nil) {
            return nil
        }
        value.number = Self.rounded(value.number, to: abs(interval), strategy)
        return closing(value)
    }

    /// CSS Values 4 §10.3.1.
    private static func rounded(_ value: Double, to interval: Double, _ strategy: Rounding) -> Double {
        if value.isNaN || interval.isNaN || interval == 0 || value.isInfinite && interval.isInfinite {
            return .nan
        }
        if value.isInfinite || value == 0 { return value }
        if interval.isInfinite {
            switch strategy {
            case .up where value > 0: return .infinity
            case .down where value < 0: return -.infinity
            default: return value < 0 ? -0.0 : 0
            }
        }
        let steps = value / interval
        let lower = steps.rounded(.down)
        if lower == steps { return value }
        let isUpper =
            switch strategy {
            case .nearest: steps - lower >= 0.5
            case .up: true
            case .down: false
            case .toZero: steps < 0
            }
        return (isUpper ? steps.rounded(.up) : lower) * interval
    }

    /// CSS Values 4 §10.3. The result has the sign of the divisor.
    private static func modulus(_ value: Double, _ divisor: Double) -> Double {
        if divisor == 0 || value.isInfinite { return .nan }
        if divisor.isInfinite, value != 0, (value < 0) != (divisor < 0) { return .nan }
        let remainder = fmod(value, divisor)
        return remainder != 0 && (remainder < 0) != (divisor < 0) ? remainder + divisor : remainder
    }

    private mutating func logarithm() -> CSSMathValue? {
        guard var value = sum(), value.type.matches(nil) else { return nil }
        if accept(UInt8(ascii: ",")) {
            guard let base = sum(), combine(&value, base) else { return nil }
            value.number =
                base.number == 2
                ? log2(value.number)
                : base.number == 10 ? log10(value.number) : log(value.number) / log(base.number)
        } else {
            value.number = log(value.number)
        }
        return closing(value)
    }

    /// CSS Values 5 §7.1. How far the first value is on the way between the other two.
    private mutating func progress() -> CSSMathValue? {
        guard var value = sum(), accept(UInt8(ascii: ",")), let start = sum(),
            accept(UInt8(ascii: ",")), let end = closing(sum()), combine(&value, start), combine(&value, end)
        else { return nil }
        let distance = end.number - start.number
        let offset = value.number - start.number
        if distance == 0 {
            value.number = offset > 0 ? 1 : 0
        } else {
            let fraction = offset / distance
            value.number = fraction.isNaN ? fraction : min(1, max(0, fraction))
        }
        value.type = CSSNumericType()
        return value
    }
}
