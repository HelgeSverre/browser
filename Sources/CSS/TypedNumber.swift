import DOM
import Foundation
import Platform

/// CSS Typed OM 1 §4.3.2. The type of a numeric value: a power for each base type, and the base type
/// that percentages stand for when the two are mixed.
package struct CSSNumericType: Sendable, Equatable {
    package enum Base: String, CaseIterable, Sendable {
        case length, angle, time, frequency, resolution, flex, percent

        fileprivate var index: Int {
            switch self {
            case .length: 0
            case .angle: 1
            case .time: 2
            case .frequency: 3
            case .resolution: 4
            case .flex: 5
            case .percent: 6
            }
        }
    }

    static let length = Self(.length)
    static let angle = Self(.angle)
    static let percent = Self(.percent)

    /// The power of each base type, in the order of their declaration.
    private var exponents = SIMD8<Int>.zero
    package private(set) var percentHint: Base?

    /// The powers other than zero.
    package var powers: [Base: Int] {
        var powers: [Base: Int] = [:]
        for base in Base.allCases where exponents[base.index] != 0 { powers[base] = exponents[base.index] }
        return powers
    }

    /// Web IDL gives scripts each power as a `long`, so a type with others does not exist.
    fileprivate static let validPowers = Int(Int32.min)...Int(Int32.max)

    init() {}

    private init(_ base: Base) { exponents[base.index] = 1 }

    /// Returns nil for an unknown unit.
    package init?(unit: String) {
        if unit == "number" { return }
        guard let base = CSSUnit.base(of: unit) else { return nil }
        exponents[base.index] = 1
    }

    /// The type of a calculation. Nil if the operands cannot be combined, or one of them has no type.
    package init?(_ kind: CSSMathOperator, _ operands: [CSSNumericType?]) {
        guard let first = operands.first, var result = first else { return nil }
        if kind == .invert { result = result.inverted }
        for operand in operands.dropFirst() {
            guard let operand,
                let combined = kind == .product
                    ? Self.multiplying(result, operand) : Self.adding(result, operand)
            else { return nil }
            result = combined
        }
        self = result
    }

    /// Whether the value is `base`, alone or with percentages if those are allowed.
    package func matches(_ base: Base?, percentages: Bool = false) -> Bool {
        if percentages, exponents == Self.percent.exponents { return true }
        guard percentHint == nil || percentages else { return false }
        return exponents == (base.map { Self($0).exponents } ?? .zero)
    }

    mutating func apply(percentHint hint: Base) {
        percentHint = hint
        let power = exponents[Base.percent.index]
        guard hint != .percent, power != 0 else { return }
        exponents[Base.percent.index] = 0
        raise(hint, by: power)
    }

    fileprivate mutating func raise(_ base: Base, by power: Int) {
        exponents[base.index] += power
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
        if first.exponents == second.exponents { return first }
        let used = first.exponents .!= 0 .| second.exponents .!= 0
        guard used[Base.percent.index], used != (Self.percent.exponents .!= 0) else { return nil }
        for hint in Base.allCases where hint != .percent {
            var (left, right) = (first, second)
            left.apply(percentHint: hint)
            right.apply(percentHint: hint)
            if left.exponents == right.exponents { return left }
        }
        return nil
    }

    static func multiplying(_ first: Self, _ second: Self) -> Self? {
        guard var (result, second) = reconciled(first, second) else { return nil }
        result.exponents &+= second.exponents
        for index in result.exponents.indices where !validPowers.contains(result.exponents[index]) {
            return nil
        }
        return result
    }

    var inverted: Self {
        var result = self
        result.exponents = .zero &- exponents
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

    /// Whether the unit has a fixed ratio to a canonical unit.
    static func isAbsolute(_ unit: String) -> Bool { canonical[unit] != nil }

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
///
/// The calculation is a list of steps, so that no operation has to recurse and an operand that occurs
/// more than once is stored once. `checkpoint` parameters are called throughout a long operation and
/// can end it with an error.
package struct CSSTypedNumber: Sendable, Equatable {
    package enum Step: Sendable {
        case unit(Double, String)
        /// The operands are positions of earlier steps.
        case math(CSSMathOperator, [Int])
    }

    /// The last step gives the value.
    package let steps: [Step]

    /// `steps` cannot be empty.
    package init(steps: [Step]) { self.steps = steps }

    package static func unit(_ value: Double, _ unit: String) -> Self { Self(steps: [.unit(value, unit)]) }

    package static func number(_ value: Double) -> Self { .unit(value, "number") }

    package static func math(_ kind: CSSMathOperator, _ operands: [Self]) -> Self {
        var steps: [Step] = []
        var positions: [Int] = []
        for operand in operands {
            let offset = steps.count
            for step in operand.steps {
                switch step {
                case .unit: steps.append(step)
                case .math(let kind, let operands): steps.append(.math(kind, operands.map { $0 + offset }))
                }
            }
            positions.append(steps.count - 1)
        }
        steps.append(.math(kind, positions))
        return Self(steps: steps)
    }

    package var root: Step { steps[steps.count - 1] }

    /// Nil if the operands cannot be combined.
    package var type: CSSNumericType? {
        var types: [CSSNumericType?] = []
        for step in steps {
            switch step {
            case .unit(_, let unit): types.append(CSSNumericType(unit: unit))
            case .math(let kind, let operands):
                types.append(CSSNumericType(kind, operands.map { types[$0] }))
            }
        }
        return types[types.count - 1]
    }

    // MARK: Comparison

    package static func == (first: Self, second: Self) -> Bool { first.equals(second, checkpoint: {}) }

    /// CSS Typed OM 1 §4.3.4. Whether both have the same structure, units and numbers.
    package func equals(_ other: Self, checkpoint: () throws -> Void) rethrows -> Bool {
        struct Pair: Hashable {
            let first: Int
            let second: Int
        }
        var pending = [Pair(first: steps.count - 1, second: other.steps.count - 1)]
        var seen = Set(pending)
        while let pair = pending.popLast() {
            try checkpoint()
            switch (steps[pair.first], other.steps[pair.second]) {
            case (.unit(let value, let unit), .unit(let otherValue, let otherUnit)):
                guard value == otherValue, unit == otherUnit else { return false }
            case (.math(let kind, let operands), .math(let otherKind, let otherOperands)):
                guard kind == otherKind, operands.count == otherOperands.count else { return false }
                for (first, second) in zip(operands, otherOperands) {
                    let next = Pair(first: first, second: second)
                    if seen.insert(next).inserted { pending.append(next) }
                }
            default: return false
            }
        }
        return true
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
                guard let base = CSSUnit.base(of: unit) else { return nil }
                result.raise(base, by: power)
            }
            return result
        }
    }

    /// Addends with the same units become one.
    private struct Sum {
        private(set) var addends: [Addend] = []
        private var positions: [[String: Int]: Int] = [:]

        mutating func add(_ addend: Addend) {
            if let position = positions[addend.units] {
                addends[position].value += addend.value
            } else {
                positions[addend.units] = addends.count
                addends.append(addend)
            }
        }
    }

    private func sumValue(_ checkpoint: () throws -> Void) rethrows -> [Addend]? {
        var lastUses = [Int](repeating: 0, count: steps.count)
        for (position, step) in steps.enumerated() {
            guard case .math(_, let operands) = step else { continue }
            for operand in operands { lastUses[operand] = position }
        }
        var values: [[Addend]] = []
        for (position, step) in steps.enumerated() {
            try checkpoint()
            switch step {
            case .unit(let value, let unit):
                let (value, unit) = CSSUnit.canonicalized(value, unit)
                values.append([Addend(value: value, units: unit == "number" ? [:] : [unit: 1])])
            case .math(let kind, let operands):
                guard let value = try Self.combined(kind, operands.map { values[$0] }, checkpoint) else {
                    return nil
                }
                values.append(value)
                for operand in operands where lastUses[operand] == position { values[operand] = [] }
            }
        }
        return values.last
    }

    private static func combined(
        _ kind: CSSMathOperator,
        _ values: [[Addend]],
        _ checkpoint: () throws -> Void
    ) rethrows -> [Addend]? {
        guard let first = values.first else { return nil }
        switch kind {
        case .sum:
            var result = Sum()
            for addend in values.joined() { result.add(addend) }
            guard var type = result.addends[0].type else { return nil }
            for addend in result.addends.dropFirst() {
                guard let sum = addend.type.flatMap({ CSSNumericType.adding(type, $0) }) else { return nil }
                type = sum
            }
            return result.addends
        case .negate:
            return first.map { Addend(value: -$0.value, units: $0.units) }
        case .product:
            var result = first
            for factor in values.dropFirst() {
                var product = Sum()
                for left in result {
                    for right in factor {
                        try checkpoint()
                        let units = left.units.merging(right.units, uniquingKeysWith: +)
                            .filter { $0.value != 0 }
                        guard units.values.allSatisfy(CSSNumericType.validPowers.contains) else {
                            return nil
                        }
                        product.add(Addend(value: left.value * right.value, units: units))
                    }
                }
                result = product.addends
            }
            return result
        case .invert:
            guard first.count == 1 else { return nil }
            return [Addend(value: 1 / first[0].value, units: first[0].units.mapValues(-))]
        case .min, .max, .clamp:
            guard values.allSatisfy({ $0.count == 1 && $0[0].units == first[0].units }) else { return nil }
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

    /// The value in another unit, or nil if it has none.
    package func converted(to unit: String, checkpoint: () throws -> Void) rethrows -> Double? {
        if case .unit(let value, unit) = root { return value }
        guard let sum = try sumValue(checkpoint), sum.count == 1, let single = sum[0].single else {
            return nil
        }
        return CSSUnit.convert(single.value, from: single.unit, to: unit)
    }

    /// The addends in the given units, or in the units they come in when there are none. Nil if an
    /// addend has no unit or fits none of the given ones.
    package func addends(
        in units: [String],
        checkpoint: () throws -> Void
    ) rethrows -> [CSSTypedNumber]? {
        guard let sum = try sumValue(checkpoint) else { return nil }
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
        let absolute = Self(
            steps: steps.map { step in
                guard case .unit(let value, let unit) = step else { return step }
                if CSSUnit.base(of: unit) == .length, let length = pixels(value, unit) {
                    return .unit(length, "px")
                }
                let (number, canonical) = CSSUnit.canonicalized(value, unit)
                return .unit(number, canonical)
            }
        )
        guard case .math = absolute.root, let addends = absolute.addends(in: [], checkpoint: {}) else {
            return absolute
        }
        return addends.count == 1 ? addends[0] : .math(.sum, addends)
    }

    // MARK: Serialization

    package var cssText: String { textGraph.text(checkpoint: {}) ?? "" }

    /// CSS Typed OM 1 §6.7.
    package var textGraph: CSSTextGraph {
        func isFunction(_ kind: CSSMathOperator) -> Bool { [.min, .max, .clamp].contains(kind) }
        func operand(_ position: Int, bare: Bool = false) -> [CSSTextGraph.Part] {
            switch steps[position] {
            case .unit(let value, let unit): return [.text(Self.text(value, unit, nested: true))]
            case .math(let kind, _):
                let node = CSSTextGraph.Part.node(position)
                return bare || isFunction(kind) ? [node] : [.text("("), node, .text(")")]
            }
        }
        var graph = CSSTextGraph()
        for step in steps {
            guard case .math(let kind, let operands) = step else {
                guard case .unit(let value, let unit) = step else { continue }
                graph.append([.text(Self.text(value, unit, nested: false))])
                continue
            }
            var parts: [CSSTextGraph.Part]
            switch kind {
            case .min, .max, .clamp:
                parts = [.text("\(kind.rawValue)(")]
                for (index, position) in operands.enumerated() {
                    if index > 0 { parts.append(.text(", ")) }
                    parts += operand(position, bare: true)
                }
                parts.append(.text(")"))
            case .negate: parts = [.text("-")] + operand(operands[0])
            case .invert: parts = [.text("1 / ")] + operand(operands[0])
            case .sum, .product:
                parts = operand(operands[0])
                for position in operands.dropFirst() {
                    switch (kind, steps[position]) {
                    case (.sum, .math(.negate, let value)): parts += [.text(" - ")] + operand(value[0])
                    case (.product, .math(.invert, let value)): parts += [.text(" / ")] + operand(value[0])
                    default: parts += [.text(kind == .sum ? " + " : " * ")] + operand(position)
                    }
                }
            }
            graph.append(parts)
        }
        if case .math(let kind, _) = root, !isFunction(kind) {
            graph.append([.text("calc("), .node(steps.count - 1), .text(")")])
        }
        return graph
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
        if case .unit = value.root, text.utf8.contains(0x28) {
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
