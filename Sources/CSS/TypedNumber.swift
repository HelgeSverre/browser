import DOM
import Foundation
import Platform

/// CSS Typed OM 1 §4.3.2. The type of a numeric value: a power for each base type, and the base type
/// that percentages stand for when the two are mixed.
package struct CSSNumericType: Sendable, Equatable {
    package enum Base: String, CaseIterable, Sendable {
        case length, angle, time, frequency, resolution, flex, percent
    }

    /// The powers other than zero.
    package private(set) var powers: [Base: Int] = [:]
    package private(set) var percentHint: Base?

    init() {}

    /// Returns nil for an unknown unit.
    package init?(unit: String) {
        if unit == "number" { return }
        guard let base = CSSUnit.base(of: unit) else { return nil }
        powers[base] = 1
    }

    /// Whether the value is `base`, alone or with percentages if those are allowed.
    package func matches(_ base: Base?, percentages: Bool = false) -> Bool {
        if percentages, powers == [.percent: 1] { return true }
        guard percentHint == nil || percentages else { return false }
        return powers == (base.map { [$0: 1] } ?? [:])
    }

    mutating func apply(percentHint hint: Base) {
        percentHint = hint
        guard hint != .percent, let power = powers.removeValue(forKey: .percent) else { return }
        raise(hint, by: power)
    }

    private mutating func raise(_ base: Base, by power: Int) {
        let sum = powers[base, default: 0] + power
        powers[base] = sum == 0 ? nil : sum
    }

    /// Two types share a hint, or one of them takes the hint of the other.
    private static func reconciled(_ first: Self, _ second: Self) -> (Self, Self)? {
        var (first, second) = (first, second)
        switch (first.percentHint, second.percentHint) {
        case (let left?, let right?): guard left == right else { return nil }
        case (let hint?, nil): second.apply(percentHint: hint)
        case (nil, let hint?): first.apply(percentHint: hint)
        case (nil, nil): break
        }
        return (first, second)
    }

    package static func adding(_ first: Self, _ second: Self) -> Self? {
        guard let (first, second) = reconciled(first, second) else { return nil }
        if first.powers == second.powers { return first }
        let bases = Set(first.powers.keys).union(second.powers.keys)
        guard bases.contains(.percent), bases.count > 1 else { return nil }
        for hint in Base.allCases where hint != .percent {
            var (left, right) = (first, second)
            left.apply(percentHint: hint)
            right.apply(percentHint: hint)
            if left.powers == right.powers { return left }
        }
        return nil
    }

    static func multiplying(_ first: Self, _ second: Self) -> Self? {
        guard var (result, second) = reconciled(first, second) else { return nil }
        for (base, power) in second.powers { result.raise(base, by: power) }
        return result
    }

    var inverted: Self {
        var result = self
        result.powers = powers.mapValues(-)
        return result
    }
}

/// The units of CSS Values 4, in lowercase. Typed OM names plain numbers and percentages as units.
package enum CSSUnit {
    private static let canonical: [String: (unit: String, factor: Double)] = [
        "px": ("px", 1), "cm": ("px", 96 / 2.54), "mm": ("px", 96 / 25.4), "q": ("px", 96 / 101.6),
        "in": ("px", 96), "pc": ("px", 16), "pt": ("px", 96 / 72.0),
        "deg": ("deg", 1), "grad": ("deg", 0.9), "rad": ("deg", 180 / .pi), "turn": ("deg", 360),
        "s": ("s", 1), "ms": ("s", 0.001),
        "hz": ("hz", 1), "khz": ("hz", 1000),
        "dppx": ("dppx", 1), "dpi": ("dppx", 1 / 96.0), "dpcm": ("dppx", 2.54 / 96), "x": ("dppx", 1),
    ]

    static func base(of unit: String) -> CSSNumericType.Base? {
        if unit == "percent" { return .percent }
        if unit == "fr" { return .flex }
        switch canonical[unit]?.unit {
        case "deg": return .angle
        case "s": return .time
        case "hz": return .frequency
        case "dppx": return .resolution
        default: return CSSPropertyValue.lengthUnits.contains(unit) ? .length : nil
        }
    }

    /// The value in the unit that represents its group of compatible units.
    package static func canonicalized(_ value: Double, _ unit: String) -> (value: Double, unit: String) {
        guard let entry = canonical[unit] else { return (value, unit) }
        return (value * entry.factor, entry.unit)
    }

    /// Returns nil if the units do not have a fixed ratio.
    static func convert(_ value: Double, from: String, to: String) -> Double? {
        if from == to { return value }
        guard let source = canonical[from], let target = canonical[to], source.unit == target.unit else {
            return nil
        }
        return value * source.factor / target.factor
    }
}

package enum CSSMathOperator: String, Sendable {
    case sum, product, negate, invert, min, max, clamp
}

/// CSS Typed OM 1 §4.3. A number with a unit, or a calculation on such numbers.
package indirect enum CSSTypedNumber: Sendable, Equatable {
    case unit(Double, String)
    case math(CSSMathOperator, [CSSTypedNumber])

    package static func number(_ value: Double) -> Self { .unit(value, "number") }

    /// Nil if the operands cannot be combined.
    package var type: CSSNumericType? {
        switch self {
        case .unit(_, let unit): return CSSNumericType(unit: unit)
        case .math(let kind, let operands):
            guard let first = operands.first?.type else { return nil }
            if kind == .invert { return first.inverted }
            return operands.dropFirst().reduce(first) { result, operand in
                guard let result, let type = operand.type else { return nil }
                return kind == .product
                    ? CSSNumericType.multiplying(result, type) : CSSNumericType.adding(result, type)
            }
        }
    }

    // MARK: Conversion

    /// CSS Typed OM 1 §4.3.3. One addend of a sum value.
    private struct Addend {
        var value: Double
        var units: [String: Int]

        /// Nil if the addend is not a number with a single unit.
        var single: (value: Double, unit: String)? {
            if units.isEmpty { return (value, "number") }
            guard units.count == 1, let entry = units.first, entry.value == 1 else { return nil }
            return (value, entry.key)
        }

        var type: CSSNumericType? {
            var result = CSSNumericType()
            for (unit, power) in units {
                guard var factor = CSSNumericType(unit: unit) else { return nil }
                if power < 0 { factor = factor.inverted }
                for _ in 0..<abs(power) {
                    guard let product = CSSNumericType.multiplying(result, factor) else { return nil }
                    result = product
                }
            }
            return result
        }
    }

    private var sumValue: [Addend]? {
        switch self {
        case .unit(let value, let unit):
            let (value, unit) = CSSUnit.canonicalized(value, unit)
            return [Addend(value: value, units: unit == "number" ? [:] : [unit: 1])]
        case .math(let kind, let operands):
            var values: [[Addend]] = []
            for operand in operands {
                guard let value = operand.sumValue else { return nil }
                values.append(value)
            }
            guard let first = values.first else { return nil }
            switch kind {
            case .sum:
                var result: [Addend] = []
                for addend in values.joined() {
                    if let index = result.firstIndex(where: { $0.units == addend.units }) {
                        result[index].value += addend.value
                    } else {
                        result.append(addend)
                    }
                }
                guard var type = result[0].type else { return nil }
                for addend in result.dropFirst() {
                    guard let sum = addend.type.flatMap({ CSSNumericType.adding(type, $0) }) else {
                        return nil
                    }
                    type = sum
                }
                return result
            case .negate:
                return first.map { Addend(value: -$0.value, units: $0.units) }
            case .product:
                return values.dropFirst().reduce(first) { left, right in
                    left.flatMap { a in
                        right.map { b in
                            Addend(
                                value: a.value * b.value,
                                units: a.units.merging(b.units, uniquingKeysWith: +).filter { $0.value != 0 }
                            )
                        }
                    }
                }
            case .invert:
                guard first.count == 1 else { return nil }
                return [Addend(value: 1 / first[0].value, units: first[0].units.mapValues(-))]
            case .min, .max, .clamp:
                guard values.allSatisfy({ $0.count == 1 && $0[0].units == first[0].units }) else {
                    return nil
                }
                let numbers = values.map { $0[0].value }
                let value =
                    switch kind {
                    case .min: numbers.min()!
                    case .max: numbers.max()!
                    default: Swift.max(numbers[0], Swift.min(numbers[1], numbers[2]))
                    }
                return [Addend(value: value, units: first[0].units)]
            }
        }
    }

    /// The value in another unit, or nil if it has none.
    package func converted(to unit: String) -> Double? {
        if case .unit(let value, unit) = self { return value }
        guard let sum = sumValue, sum.count == 1, let single = sum[0].single else { return nil }
        return CSSUnit.convert(single.value, from: single.unit, to: unit)
    }

    /// The addends in the given units, or in the units they come in when there are none. Nil if an
    /// addend has no unit or fits none of the given ones.
    package func addends(in units: [String]) -> [CSSTypedNumber]? {
        guard let sum = sumValue else { return nil }
        var values: [(value: Double, unit: String)] = []
        for addend in sum {
            guard let single = addend.single else { return nil }
            values.append(single)
        }
        if units.isEmpty {
            values.sort { $0.unit.unicodeScalars.lexicographicallyPrecedes($1.unit.unicodeScalars) }
            return values.map { .unit($0.value, $0.unit) }
        }
        let result = units.map { unit -> CSSTypedNumber in
            var total = 0.0
            values.removeAll { value in
                guard let converted = CSSUnit.convert(value.value, from: value.unit, to: unit) else {
                    return false
                }
                total += converted
                return true
            }
            return .unit(total, unit)
        }
        return values.isEmpty ? result : nil
    }

    /// The computed value. `pixels` gives the size of a length in a relative unit.
    func computed(_ pixels: (Double, String) -> Double?) -> CSSTypedNumber {
        let absolute = mappingUnits { value, unit in
            if CSSUnit.base(of: unit) == .length, let length = pixels(value, unit) {
                return .unit(length, "px")
            }
            let (value, unit) = CSSUnit.canonicalized(value, unit)
            return .unit(value, unit)
        }
        guard case .math = absolute, let addends = absolute.addends(in: []) else { return absolute }
        return addends.count == 1 ? addends[0] : .math(.sum, addends)
    }

    private func mappingUnits(_ transform: (Double, String) -> CSSTypedNumber) -> CSSTypedNumber {
        switch self {
        case .unit(let value, let unit): transform(value, unit)
        case .math(let kind, let operands): .math(kind, operands.map { $0.mappingUnits(transform) })
        }
    }

    // MARK: Serialization

    /// CSS Typed OM 1 §6.7.
    package var cssText: String { text(nested: false, bare: false) }

    private func text(nested: Bool, bare: Bool) -> String {
        guard case .math(let kind, let operands) = self else {
            guard case .unit(let value, let unit) = self else { return "" }
            return Self.text(value, unit, nested: nested || bare)
        }
        func wrapped(_ body: String) -> String {
            bare ? body : (nested ? "(" : "calc(") + body + ")"
        }
        switch kind {
        case .min, .max, .clamp:
            let list = operands.map { $0.text(nested: true, bare: true) }.joined(separator: ", ")
            return "\(kind.rawValue)(\(list))"
        case .negate: return wrapped("-" + operands[0].text(nested: true, bare: false))
        case .invert: return wrapped("1 / " + operands[0].text(nested: true, bare: false))
        case .sum, .product:
            var body = operands[0].text(nested: true, bare: false)
            for operand in operands.dropFirst() {
                switch (kind, operand) {
                case (.sum, .math(.negate, let value)):
                    body += " - " + value[0].text(nested: true, bare: false)
                case (.product, .math(.invert, let value)):
                    body += " / " + value[0].text(nested: true, bare: false)
                default: body += (kind == .sum ? " + " : " * ") + operand.text(nested: true, bare: false)
                }
            }
            return wrapped(body)
        }
    }

    private static func text(_ value: Double, _ unit: String, nested: Bool) -> String {
        let suffix = unit == "number" ? "" : unit == "percent" ? "%" : unit
        if value.isFinite { return CSSPropertyValue.serialize(value) + suffix }
        // CSS Values 4 §10.13. Only a calculation can hold these numbers.
        let keyword = value.isNaN ? "NaN" : value < 0 ? "-infinity" : "infinity"
        let body = suffix.isEmpty ? keyword : "\(keyword) * 1\(suffix)"
        return (nested ? "(" : "calc(") + body + ")"
    }

    // MARK: Parsing

    /// Parses a number, dimension, percentage or a calculation. Returns nil for anything else, and
    /// for calculations with functions that the typed values cannot represent.
    package init?(parsing input: String) {
        let text = CSSComponentScanner.strippingComments(CSSInput.preprocess(input)).trimmingCSSWhitespace()
        var parser = TypedNumberParser(text)
        guard let value = parser.component(), parser.isAtEnd, value.type != nil else { return nil }
        // A calculation stays one, so that it is still clamped to the range of the property.
        if case .unit = value, text.utf8.contains(0x28) {
            self = .math(.sum, [value])
        } else {
            self = value
        }
    }
}

private struct TypedNumberParser {
    private var input: Substring

    init(_ text: String) { input = text[...] }

    var isAtEnd: Bool { input.isEmpty }

    @discardableResult
    private mutating func skipSpace() -> Bool {
        let count = input.count
        input = input.drop(while: isCSSWhitespace)
        return input.count != count
    }

    private mutating func take(_ character: Character) -> Bool {
        guard input.first == character else { return false }
        input.removeFirst()
        return true
    }

    mutating func component() -> CSSTypedNumber? {
        let text = String(input)
        if let number = numberPrefix(text) {
            input = input.dropFirst(text.distance(from: text.startIndex, to: number.end))
            if take("%") { return .unit(number.value, "percent") }
            let unit = String(input.prefix { $0.isASCII && $0.isLetter }).asciiLowercased
            input = input.dropFirst(unit.count)
            let name = unit.isEmpty ? "number" : unit
            return CSSNumericType(unit: name) == nil ? nil : .unit(number.value, name)
        }
        let name = String(input.prefix { $0.isASCII && $0.isLetter }).asciiLowercased
        input = input.dropFirst(name.count)
        guard take("(") else { return nil }
        if name == "calc" { return group() }
        guard let kind = CSSMathOperator(rawValue: name), [.min, .max, .clamp].contains(kind) else {
            return nil
        }
        var operands: [CSSTypedNumber] = []
        repeat {
            skipSpace()
            guard let operand = sum() else { return nil }
            operands.append(operand)
        } while take(",")
        guard take(")"), kind != .clamp || operands.count == 3 else { return nil }
        return .math(kind, operands)
    }

    /// A sum up to the closing parenthesis.
    private mutating func group() -> CSSTypedNumber? {
        skipSpace()
        guard let value = sum(), take(")") else { return nil }
        return value
    }

    /// Also consumes the space that follows.
    private mutating func sum() -> CSSTypedNumber? {
        guard NativeStackLimit().hasSpace, let first = product() else { return nil }
        var operands = [first.value]
        var spaced = first.spaced
        while let sign = input.first, sign == "+" || sign == "-" {
            input.removeFirst()
            guard spaced, skipSpace(), let next = product() else { return nil }
            operands.append(sign == "-" ? .math(.negate, [next.value]) : next.value)
            spaced = next.spaced
        }
        return operands.count == 1 ? operands[0] : .math(.sum, operands)
    }

    private mutating func product() -> (value: CSSTypedNumber, spaced: Bool)? {
        guard let first = operand() else { return nil }
        var operands = [first]
        var spaced = skipSpace()
        while let sign = input.first, sign == "*" || sign == "/" {
            input.removeFirst()
            skipSpace()
            guard let next = operand() else { return nil }
            operands.append(sign == "/" ? .math(.invert, [next]) : next)
            spaced = skipSpace()
        }
        return (operands.count == 1 ? operands[0] : .math(.product, operands), spaced)
    }

    private mutating func operand() -> CSSTypedNumber? {
        take("(") ? group() : component()
    }
}
