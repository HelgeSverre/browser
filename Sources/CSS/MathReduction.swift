import Foundation
import Platform

/// Applies the grammar of a property to the math functions in its value.
///
/// CSS Values 4 §10.11 computes a calculation to a plain number, integer, angle, time or percentage.
/// Reducing them in one place lets layout, paint and animation read only the plain form. Lengths stay
/// calculations, because their percentages and units resolve during layout.
enum CSSMathReduction {
    struct Result {
        var text: String
        /// Whether a number still depends on the size of a font, viewport or container.
        var isRelative = false
    }

    /// Nil if a math function is malformed or has a type that its place in the value does not allow.
    /// `lengths` resolves relative lengths inside of numbers. Without it those calculations remain.
    /// `treeCount` resolves `sibling-index()` and `sibling-count()` for a specific element.
    static func reduce(
        _ value: String,
        for property: String,
        lengths: CSSLength? = nil,
        treeCount: CSSTreeCount? = nil
    ) -> Result? {
        guard containsMathFunction(value) else { return Result(text: value) }
        if placements.contains(property) {
            return reducePlacement(value, lengths: lengths, treeCount: treeCount)
        }
        // One value is an angle. Only the axis in front of an angle has numbers.
        let slot: Slot? =
            property == "rotate" && splitWhitespace(value).count == 1 ? .angle : slots[property]
        if CSSAnchorExpression.containsAnchorReference(value) {
            let allowAnchor = CSSAnchorExpression.allowsAnchor(for: property)
            let allowAnchorSize = CSSAnchorExpression.allowsAnchorSize(for: property)
            guard allowAnchor || allowAnchorSize,
                let prepared = CSSAnchorExpression.prepare(
                    value,
                    allowAnchor: allowAnchor,
                    allowAnchorSize: allowAnchorSize,
                    allowNegativeAnchorSizeFallback: true
                ),
                let checked = reduce(
                    prepared.probe,
                    slot: slot ?? .any,
                    lengths: lengths,
                    treeCount: treeCount
                )
            else { return nil }
            return Result(text: prepared.normalized, isRelative: checked.isRelative)
        }
        return reduce(value, slot: slot ?? .any, lengths: lengths, treeCount: treeCount)
    }

    /// `value` with plain numbers and angles in the arguments of its functions. Invalid calculations
    /// remain, so that the parser of the value rejects them.
    static func reducingArguments(_ value: String) -> String {
        guard containsMathFunction(value) else { return value }
        return reduce(value, slot: .any, lengths: nil)?.text ?? value
    }

    static func containsMathFunction(_ value: String) -> Bool {
        value.containsFunction { mathFunctions.contains($0) }
    }

    static func containsTreeCountingFunction(_ value: String) -> Bool {
        value.containsFunction { $0 == "sibling-index" || $0 == "sibling-count" }
    }

    /// Replaces zero-argument `sibling-index()` and `sibling-count()` invocations outside strings
    /// and comments with their element-specific integer values.
    static func replacingTreeCounting(in value: String, with treeCount: CSSTreeCount) -> String {
        guard containsTreeCountingFunction(value) else { return value }
        let bytes = Array(value.utf8)
        var position = 0
        var copied = 0
        var output: [UInt8] = []
        var changed = false

        while position < bytes.count {
            let byte = bytes[position]
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                position = endOfString(bytes, from: position)
            case UInt8(ascii: "\\"):
                position += 2
            case UInt8(ascii: "/")
            where position + 1 < bytes.count && bytes[position + 1] == UInt8(ascii: "*"):
                position += 2
                while position < bytes.count,
                    bytes[position] != UInt8(ascii: "/") || bytes[position - 1] != UInt8(ascii: "*")
                {
                    position += 1
                }
                position = min(position + 1, bytes.count)
            case UInt8(ascii: "s"), UInt8(ascii: "S"):
                let prevIsName = position > 0 && isIdentifierByte(bytes[position - 1])
                if !prevIsName, let match = matchTreeCountingCall(bytes, at: position) {
                    let number = match.isCount ? treeCount.siblingCount : treeCount.siblingIndex
                    output += bytes[copied..<position]
                    output += String(number).utf8
                    copied = match.end
                    changed = true
                    position = match.end
                    continue
                }
                position += 1
            default:
                position += 1
            }
        }
        guard changed else { return value }
        output += bytes[copied...]
        return String(decoding: output, as: UTF8.self)
    }

    private static func matchTreeCountingCall(_ bytes: [UInt8], at start: Int) -> (isCount: Bool, end: Int)? {
        guard start + 13 < bytes.count, bytes[start + 13] == UInt8(ascii: "(") else { return nil }
        let name = String(decoding: bytes[start..<(start + 13)], as: UTF8.self).asciiLowercased
        let isCount: Bool
        switch name {
        case "sibling-index": isCount = false
        case "sibling-count": isCount = true
        default: return nil
        }
        var cursor = start + 14
        while cursor < bytes.count {
            let byte = bytes[cursor]
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0C, 0x0D:
                cursor += 1
            case UInt8(ascii: "/")
            where cursor + 1 < bytes.count && bytes[cursor + 1] == UInt8(ascii: "*"):
                cursor += 2
                while cursor < bytes.count,
                    bytes[cursor] != UInt8(ascii: "/") || bytes[cursor - 1] != UInt8(ascii: "*")
                {
                    cursor += 1
                }
                cursor = min(cursor + 1, bytes.count)
            case UInt8(ascii: ")"):
                return (isCount: isCount, end: cursor + 1)
            default:
                return nil
            }
        }
        return nil
    }

    /// CSS Values 4 §10.9.1. Simplifies constant arithmetic and compatible units
    /// inside `calc(...)` at specified-value time without resolving relative units
    /// against dummy lengths, keeping the outer `calc(...)` wrapper.
    static func simplifySpecified(_ value: String) -> String {
        guard containsMathFunction(value) else { return value }
        let bytes = Array(value.utf8)
        var position = 0
        var copied = 0
        var output: [UInt8] = []
        var changed = false

        while position < bytes.count {
            let byte = bytes[position]
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                position = endOfString(bytes, from: position)
            case UInt8(ascii: "\\"):
                position += 2
            case UInt8(ascii: "c"), UInt8(ascii: "C"):
                let prevIsName =
                    position > 0 && isIdentifierByte(bytes[position - 1])
                if !prevIsName,
                    position + 4 < bytes.count,
                    (bytes[position + 1] | 0x20) == UInt8(ascii: "a"),
                    (bytes[position + 2] | 0x20) == UInt8(ascii: "l"),
                    (bytes[position + 3] | 0x20) == UInt8(ascii: "c"),
                    bytes[position + 4] == UInt8(ascii: "("),
                    let close = closingParenthesis(bytes, from: position + 4)
                {
                    let inner = String(decoding: bytes[(position + 5)..<close], as: UTF8.self)
                    if let simplified = SymbolicCalcSimplifier.simplify(inner) {
                        let replacement = "calc(\(simplified))"
                        output += bytes[copied..<position]
                        output += replacement.utf8
                        copied = close + 1
                        changed = true
                        position = close + 1
                        continue
                    }
                }
                position += 1
            default:
                position += 1
            }
        }
        guard changed else { return value }
        output += bytes[copied...]
        return String(decoding: output, as: UTF8.self)
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), 0x80...:
            true
        default: false
        }
    }

    /// CSS Grid 1 §8.3. Zero is not a line, but `span` takes at least one track.
    private static func reducePlacement(
        _ value: String,
        lengths: CSSLength?,
        treeCount: CSSTreeCount?
    ) -> Result? {
        var isRelative = false
        var lines: [String] = []
        for line in CSSComponentScanner.splitTopLevel(value, separator: "/", keepEmptyLast: true) {
            let isSpan = splitWhitespace(line).contains { $0.asciiLowercased == "span" }
            var slot = Slot.integer(from: isSpan ? 1 : -.infinity)
            slot.excludesZero = !isSpan
            guard let result = reduce(line, slot: slot, lengths: lengths, treeCount: treeCount) else {
                return nil
            }
            isRelative = isRelative || result.isRelative
            lines.append(result.text)
        }
        return Result(text: lines.joined(separator: " / "), isRelative: isRelative)
    }

    // MARK: Grammar

    private struct Types: OptionSet {
        let rawValue: Int
        static let number = Types(rawValue: 1)
        static let integer = Types(rawValue: 2)
        static let percentage = Types(rawValue: 4)
        static let length = Types(rawValue: 8)
        /// A length for which percentages stand in, too.
        static let lengthPercentage = Types(rawValue: 16)
        static let angle = Types(rawValue: 32)
        static let time = Types(rawValue: 64)
    }

    /// The types that a component accepts and the range of its numbers, angles and times.
    private struct Slot {
        var types: Types
        var minimum = -Double.infinity
        var maximum = Double.infinity
        var excludesZero = false
        /// SVG painting reads plain pixels.
        var computesLengths = false

        static let any = Slot(types: [.number, .lengthPercentage, .angle, .time])
        static let length = Slot(types: .length)
        static let lengthPercentage = Slot(types: .lengthPercentage)
        static let angle = Slot(types: .angle)
        static let number = Slot(types: .number)
        static let amount = Slot(types: [.number, .percentage], minimum: 0)
        static let time = Slot(types: .time)
        static let duration = Slot(types: .time, minimum: 0)

        static func integer(from minimum: Double = -.infinity) -> Slot {
            Slot(types: .integer, minimum: minimum)
        }
    }

    private static let placements: Set<String> = [
        "grid-area", "grid-row", "grid-row-start", "grid-row-end", "grid-column", "grid-column-start",
        "grid-column-end",
    ]

    /// Properties that are not listed accept a calculation of any type.
    private static let slots: [String: Slot] = {
        let groups: [(Slot, String)] = [
            (
                .lengthPercentage,
                """
                width height min-width max-width min-height max-height inline-size block-size min-inline-size
                max-inline-size min-block-size max-block-size top right bottom left inset inset-block
                inset-block-start inset-block-end inset-inline inset-inline-start inset-inline-end margin
                margin-top margin-right margin-bottom margin-left margin-block margin-block-start
                margin-block-end margin-inline margin-inline-start margin-inline-end padding padding-top
                padding-right padding-bottom padding-left padding-block padding-block-start
                padding-block-end padding-inline padding-inline-start padding-inline-end flex-basis gap
                row-gap column-gap grid-gap grid-row-gap grid-column-gap border-radius
                border-top-left-radius border-top-right-radius border-bottom-right-radius
                border-bottom-left-radius border-start-start-radius border-start-end-radius
                border-end-start-radius border-end-end-radius background-position background-position-x
                background-position-y background-size object-position mask-position mask-size
                -webkit-mask-position -webkit-mask-position-x -webkit-mask-position-y -webkit-mask-size
                transform-origin perspective-origin
                translate text-indent vertical-align letter-spacing word-spacing font-size
                text-decoration-thickness text-underline-offset scroll-padding scroll-padding-top
                scroll-padding-right scroll-padding-bottom scroll-padding-left clip-path
                grid-template-columns grid-template-rows grid-auto-columns grid-auto-rows
                """
            ),
            (
                .length,
                """
                border border-top border-right border-bottom border-left border-block border-inline
                border-block-start border-block-end border-inline-start border-inline-end border-width
                border-top-width border-right-width border-bottom-width border-left-width
                border-block-start-width border-block-end-width border-inline-start-width
                border-inline-end-width border-inline-width border-block-width border-spacing outline outline-width outline-offset column-width
                column-rule column-rule-width box-shadow text-shadow scroll-margin scroll-margin-top
                scroll-margin-right scroll-margin-bottom scroll-margin-left perspective
                """
            ),
            (Slot(types: .length, minimum: 0), "-webkit-text-stroke -webkit-text-stroke-width"),
            (Slot(types: .number, minimum: 1), "initial-letter"),
            (.integer(), "order z-index"),
            (.integer(from: 1), "column-count -webkit-line-clamp orphans widows"),
            (Slot(types: [.integer, .length], minimum: 1), "columns"),
            (Slot(types: .number, minimum: 0), "flex-grow flex-shrink aspect-ratio stroke-miterlimit"),
            (Slot(types: .number, minimum: 1, maximum: 1000), "font-weight"),
            (Slot(types: [.number, .lengthPercentage], minimum: 0), "flex line-height font"),
            (Slot(types: [.number, .length], minimum: 0), "tab-size"),
            (
                Slot(types: [.number, .lengthPercentage], minimum: 0, computesLengths: true),
                "stroke-width"
            ),
            (
                Slot(types: [.number, .percentage], minimum: 0, maximum: 1),
                "opacity fill-opacity stroke-opacity stop-opacity flood-opacity"
            ),
            (.amount, "zoom"),
            (Slot(types: [.number, .percentage]), "scale"),
            (Slot(types: .percentage, minimum: 0), "font-width"),
            (Slot(types: [.number, .angle]), "rotate"),
            (.duration, "animation-duration transition-duration"),
            (.time, "animation-delay transition-delay transition"),
            (Slot(types: .number, minimum: 0), "animation-iteration-count"),
            (Slot(types: [.number, .time]), "animation"),
        ]
        var slots: [String: Slot] = [:]
        for (slot, names) in groups {
            for name in names.split(whereSeparator: \.isWhitespace) { slots[String(name)] = slot }
        }
        return slots
    }()

    static let mathFunctions: Set<String> = [
        "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "hypot", "pow", "sqrt",
        "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "log", "exp", "progress",
        "sibling-index", "sibling-count",
    ]

    /// What the arguments of a function accept, or nil if the function handles calculations itself.
    private static func argumentSlot(of name: String, at index: Int) -> Slot? {
        switch name {
        case "repeat": return index == 0 ? .integer(from: 1) : .lengthPercentage
        case "translate", "translatex", "translatey", "minmax", "fit-content",
            "inset", "circle", "ellipse", "polygon", "xywh", "rect",
            "radial-gradient", "repeating-radial-gradient",
            "-webkit-radial-gradient", "-webkit-repeating-radial-gradient":
            return .lengthPercentage
        case "translate3d": return index == 2 ? .length : .lengthPercentage
        case "translatez", "perspective", "blur", "drop-shadow": return .length
        case "scale", "scalex", "scaley", "scalez", "scale3d":
            return Slot(types: [.number, .percentage])
        case "matrix", "matrix3d", "cubic-bezier": return .number
        case "rotate", "rotatex", "rotatey", "rotatez", "skew", "skewx", "skewy", "hue-rotate":
            return .angle
        case "rotate3d": return index == 3 ? .angle : .number
        case "brightness", "contrast", "grayscale", "invert", "opacity", "saturate", "sepia":
            return .amount
        case "steps": return .integer(from: 1)
        case "linear": return Slot(types: [.number, .percentage])
        case "linear-gradient", "repeating-linear-gradient",
            "-webkit-linear-gradient", "-webkit-repeating-linear-gradient":
            return index == 0 ? Slot(types: [.angle, .lengthPercentage]) : .lengthPercentage
        case "conic-gradient", "repeating-conic-gradient":
            return Slot(types: index == 0 ? [.angle, .lengthPercentage] : [.angle, .percentage])
        default: return nil
        }
    }

    // MARK: Traversal

    private static func reduce(
        _ value: String,
        slot: Slot,
        lengths: CSSLength?,
        treeCount: CSSTreeCount? = nil
    ) -> Result? {
        var reducer = Reducer(value, lengths: lengths, treeCount: treeCount)
        guard reducer.visit(to: reducer.bytes.count, slot: { _ in slot }) else { return nil }
        return Result(
            text: reducer.isChanged ? reducer.output() : value,
            isRelative: reducer.isRelative
        )
    }

    private struct Reducer {
        let bytes: [UInt8]
        let lengths: CSSLength?
        let treeCount: CSSTreeCount?
        private(set) var isRelative = false
        private(set) var isChanged = false
        private let stack = NativeStackLimit()
        private var position = 0
        /// Everything before this offset is in `result`.
        private var copied = 0
        private var result: [UInt8] = []

        init(_ value: String, lengths: CSSLength?, treeCount: CSSTreeCount?) {
            bytes = Array(value.utf8)
            self.lengths = lengths
            self.treeCount = treeCount
        }

        mutating func output() -> String {
            result += bytes[copied...]
            copied = bytes.count
            return String(decoding: result, as: UTF8.self)
        }

        /// Visits the functions up to `end`. `slot` gets the number of commas before a function.
        mutating func visit(to end: Int, slot: (Int) -> Slot?) -> Bool {
            var index = 0
            while position < end {
                let byte = bytes[position]
                switch byte {
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    position = CSSMathReduction.endOfString(bytes, from: position)
                case UInt8(ascii: "\\"): position += 2
                case UInt8(ascii: ","):
                    index += 1
                    position += 1
                case _ where isName(byte):
                    let start = position
                    while position < end, isName(bytes[position]) || bytes[position] == UInt8(ascii: "%") {
                        position += 1
                    }
                    guard position < end, bytes[position] == UInt8(ascii: "(") else { continue }
                    guard let close = CSSMathReduction.closingParenthesis(bytes, from: position), close < end
                    else {
                        position = end
                        continue
                    }
                    guard function(start..<close, slot: slot(index)) else { return false }
                default: position += 1
                }
            }
            return true
        }

        private func isName(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
                UInt8(ascii: "."), 0x80...:
                true
            default: false
            }
        }

        /// `range` ends at the closing parenthesis. The position is at the opening one.
        private mutating func function(_ range: Range<Int>, slot: Slot?) -> Bool {
            guard stack.hasSpace else { return false }
            let name = String(decoding: bytes[range.lowerBound..<position], as: UTF8.self).asciiLowercased
            position += 1
            if CSSMathReduction.mathFunctions.contains(name) {
                position = range.upperBound + 1
                guard let slot else { return true }
                return replace(range.lowerBound..<position, slot: slot)
            }
            if CSSMathReduction.argumentSlot(of: name, at: 0) != nil {
                guard
                    visit(to: range.upperBound, slot: { CSSMathReduction.argumentSlot(of: name, at: $0) })
                else { return false }
            }
            position = range.upperBound + 1
            return true
        }

        private mutating func replace(_ range: Range<Int>, slot: Slot) -> Bool {
            let text = String(decoding: bytes[range], as: UTF8.self)
            var context = CSSMathContext()
            if let lengths { context.lengths = lengths }
            if let treeCount { context.treeCount = treeCount }
            if !slot.types.isDisjoint(with: [.length, .lengthPercentage]) {
                if slot.types.contains(.lengthPercentage) { context.percentageBasis = 100 }
                if let value = context.evaluate(text), let pixels = value.value(as: .length) {
                    if value.isTreeDependent, treeCount == nil {
                        isRelative = true
                        return true
                    }
                    guard slot.computesLengths, !text.contains("%") else { return true }
                    if value.isRelative, lengths == nil {
                        isRelative = true
                    } else {
                        write(slot, pixels, unit: "px", at: range)
                    }
                    return true
                }
                context.percentageBasis = nil
            }
            guard let value = context.evaluate(text) else { return false }
            var slot = slot
            let number: Double
            let unit: String
            if let plain = value.value(as: nil), !slot.types.isDisjoint(with: [.number, .integer]) {
                number = plain
                unit = ""
            } else if let percent = value.value(as: .percent), slot.types.contains(.percentage) {
                number = percent
                unit = "%"
                slot.minimum *= 100
                slot.maximum *= 100
            } else if let degrees = value.value(as: .angle), slot.types.contains(.angle) {
                number = degrees
                unit = "deg"
            } else if let seconds = value.value(as: .time), slot.types.contains(.time) {
                number = seconds
                unit = "s"
            } else {
                return false
            }
            if (value.isRelative && lengths == nil)
                || (value.isTreeDependent && lengths == nil && treeCount == nil)
            {
                isRelative = true
                return true
            }
            if slot.excludesZero, !(value.isTreeDependent && treeCount == nil),
                CSSMathValue.integer(number) == 0
            {
                return false
            }
            write(slot, number, unit: unit, at: range)
            return true
        }

        /// A calculation outside of the range takes the nearest value inside of it.
        private mutating func write(_ slot: Slot, _ number: Double, unit: String, at range: Range<Int>) {
            var number = number
            if unit.isEmpty, slot.types.contains(.integer) {
                number = Double(CSSMathValue.integer(number))
            }
            number = min(slot.maximum, max(slot.minimum, number))
            result += bytes[copied..<range.lowerBound]
            result += (CSSPropertyValue.serialize(number) + unit).utf8
            copied = range.upperBound
            isChanged = true
        }
    }

    // MARK: Scanning

    /// The offset after the string that starts at `start`.
    fileprivate static func endOfString(_ bytes: [UInt8], from start: Int) -> Int {
        var position = start + 1
        while position < bytes.count {
            if bytes[position] == bytes[start] { return position + 1 }
            position += bytes[position] == UInt8(ascii: "\\") ? 2 : 1
        }
        return bytes.count
    }

    /// The parenthesis that closes the one at `open`.
    fileprivate static func closingParenthesis(_ bytes: [UInt8], from open: Int) -> Int? {
        var depth = 0
        var position = open
        while position < bytes.count {
            switch bytes[position] {
            case UInt8(ascii: "("): depth += 1
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 { return position }
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                position = endOfString(bytes, from: position)
                continue
            case UInt8(ascii: "\\"): position += 1
            default: break
            }
            position += 1
        }
        return nil
    }
}

extension String {
    /// Whether the name in lowercase of any function in this value, at any depth, meets the condition.
    func containsFunction(_ condition: (String) -> Bool) -> Bool {
        let bytes = utf8
        var start = bytes.startIndex
        while let open = bytes[start...].firstIndex(of: UInt8(ascii: "(")) {
            var name = open
            while name > start {
                let previous = bytes.index(before: name)
                switch bytes[previous] {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"):
                    name = previous
                    continue
                default: break
                }
                break
            }
            if name < open, condition(String(self[name..<open]).asciiLowercased) { return true }
            start = bytes.index(after: open)
        }
        return false
    }
}

/// Symbolic linear-combination simplifier for CSS Values 4 §10.9.1 `calc(...)`
/// specified values. Combines compatible units and constant arithmetic without
/// resolving relative units (`%`, `em`, `rem`, `vw`, `cq*`, etc.) against dummy sizes.
private struct SymbolicCalcSimplifier {
    private struct Term {
        var value: Double
        var unit: String
    }

    private let bytes: [UInt8]
    private var position = 0
    private var isSpaced = false
    private let stack = NativeStackLimit()

    static func simplify(_ inner: String) -> String? {
        var parser = SymbolicCalcSimplifier(bytes: Array(inner.utf8))
        parser.skipSpace()
        guard let terms = parser.sum() else { return nil }
        parser.skipSpace()
        guard parser.position == parser.bytes.count else { return nil }
        return format(terms)
    }

    private var peek: UInt8? { position < bytes.count ? bytes[position] : nil }

    private mutating func skipSpace() {
        isSpaced = false
        while let byte = peek {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0C, 0x0D:
                isSpaced = true
                position += 1
            default: return
            }
        }
    }

    private mutating func sum() -> [Term]? {
        guard var terms = product() else { return nil }
        while let sign = peek, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
            guard isSpaced else { return nil }
            position += 1
            skipSpace()
            guard isSpaced, var right = product() else { return nil }
            if sign == UInt8(ascii: "-") {
                for i in right.indices { right[i].value = -right[i].value }
            }
            terms = Self.combine(terms, right)
        }
        return terms
    }

    private mutating func product() -> [Term]? {
        guard var terms = operand() else { return nil }
        skipSpace()
        while let sign = peek, sign == UInt8(ascii: "*") || sign == UInt8(ascii: "/") {
            position += 1
            skipSpace()
            guard let right = operand() else { return nil }
            skipSpace()
            if sign == UInt8(ascii: "*") {
                if let scalar = Self.plainScalar(terms) {
                    terms = right.map { Term(value: $0.value * scalar, unit: $0.unit) }
                } else if let scalar = Self.plainScalar(right) {
                    terms = terms.map { Term(value: $0.value * scalar, unit: $0.unit) }
                } else {
                    return nil
                }
            } else {
                guard let scalar = Self.plainScalar(right), scalar != 0 else { return nil }
                terms = terms.map { Term(value: $0.value / scalar, unit: $0.unit) }
            }
            guard terms.allSatisfy({ $0.value.isFinite }) else { return nil }
        }
        return terms
    }

    private mutating func operand() -> [Term]? {
        guard stack.hasSpace else { return nil }
        if peek == UInt8(ascii: "(") {
            position += 1
            skipSpace()
            let inner = sum()
            guard peek == UInt8(ascii: ")") else { return nil }
            position += 1
            return inner
        }
        if position + 4 < bytes.count, bytes[position + 4] == UInt8(ascii: "("),
            (bytes[position] | 0x20) == UInt8(ascii: "c"),
            (bytes[position + 1] | 0x20) == UInt8(ascii: "a"),
            (bytes[position + 2] | 0x20) == UInt8(ascii: "l"),
            (bytes[position + 3] | 0x20) == UInt8(ascii: "c")
        {
            position += 5
            skipSpace()
            let inner = sum()
            guard peek == UInt8(ascii: ")") else { return nil }
            position += 1
            return inner
        }
        return atom()
    }

    private mutating func atom() -> [Term]? {
        guard let first = peek else { return nil }
        if isStartsNumber() {
            return dimension()
        }
        if isLetter(first) {
            let start = position
            while let byte = peek, isLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "-") {
                position += 1
            }
            guard peek != UInt8(ascii: "(") else { return nil }
            let ident = String(decoding: bytes[start..<position], as: UTF8.self).asciiLowercased
            switch ident {
            case "pi": return [Term(value: .pi, unit: "")]
            case "e": return [Term(value: M_E, unit: "")]
            default: return nil
            }
        }
        return nil
    }

    private mutating func dimension() -> [Term]? {
        let start = position
        if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { position += 1 }
        var hasDigits = false
        while let b = peek, isDigit(b) {
            hasDigits = true
            position += 1
        }
        if peek == UInt8(ascii: ".") {
            let dot = position
            position += 1
            var frac = false
            while let b = peek, isDigit(b) {
                frac = true
                position += 1
            }
            if !frac { position = dot } else { hasDigits = true }
        }
        guard hasDigits else { return nil }
        if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
            let exp = position
            position += 1
            if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { position += 1 }
            var expDigits = false
            while let b = peek, isDigit(b) {
                expDigits = true
                position += 1
            }
            if !expDigits { position = exp }
        }
        let numberText = String(decoding: bytes[start..<position], as: UTF8.self)
        guard let number = Double(numberText), number.isFinite else { return nil }
        let unitStart = position
        if peek == UInt8(ascii: "%") {
            position += 1
        } else {
            while let b = peek, isLetter(b) || isDigit(b) || b == UInt8(ascii: "-") { position += 1 }
        }
        let rawUnit = String(decoding: bytes[unitStart..<position], as: UTF8.self).asciiLowercased
        let (canonicalValue, canonicalUnit) = Self.canonicalize(number, unit: rawUnit)
        guard canonicalValue.isFinite else { return nil }
        return [Term(value: canonicalValue, unit: canonicalUnit)]
    }

    private func isStartsNumber() -> Bool {
        let idx = (peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-")) ? position + 1 : position
        guard idx < bytes.count else { return false }
        if isDigit(bytes[idx]) { return true }
        return bytes[idx] == UInt8(ascii: ".") && idx + 1 < bytes.count && isDigit(bytes[idx + 1])
    }

    private func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func plainScalar(_ terms: [Term]) -> Double? {
        guard terms.count == 1, terms[0].unit.isEmpty else { return nil }
        return terms[0].value
    }

    private static func canonicalize(_ value: Double, unit: String) -> (Double, String) {
        switch unit {
        case "": (value, "")
        case "px": (value, "px")
        case "in": (value * 96, "px")
        case "cm": (value * 96 / 2.54, "px")
        case "mm": (value * 96 / 25.4, "px")
        case "q": (value * 96 / 101.6, "px")
        case "pt": (value * 96 / 72, "px")
        case "pc": (value * 16, "px")
        case "deg": (value, "deg")
        case "grad": (value * 0.9, "deg")
        case "turn": (value * 360, "deg")
        case "rad": (value * 180 / .pi, "deg")
        case "s": (value, "s")
        case "ms": (value / 1000, "s")
        case "hz": (value, "hz")
        case "khz": (value * 1000, "hz")
        case "dppx", "x": (value, "dppx")
        case "dpi": (value / 96, "dppx")
        case "dpcm": (value * 2.54 / 96, "dppx")
        default: (value, unit)
        }
    }

    private static func combine(_ lhs: [Term], _ rhs: [Term]) -> [Term] {
        var result = lhs
        for term in rhs {
            if let idx = result.firstIndex(where: { $0.unit == term.unit }) {
                result[idx].value += term.value
            } else {
                result.append(term)
            }
        }
        return result
    }

    private static func format(_ terms: [Term]) -> String? {
        guard !terms.isEmpty else { return nil }
        let nonZero = terms.filter { $0.value != 0 }
        let active = nonZero.isEmpty ? [Term(value: 0, unit: terms[0].unit)] : nonZero
        var text = ""
        for (index, term) in active.enumerated() {
            if index == 0 {
                text += CSSPropertyValue.serialize(term.value) + term.unit
            } else if term.value < 0 {
                text += " - " + CSSPropertyValue.serialize(-term.value) + term.unit
            } else {
                text += " + " + CSSPropertyValue.serialize(term.value) + term.unit
            }
        }
        return text
    }
}
