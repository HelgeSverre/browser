import Foundation
import Platform

/// The flags of a regular expression.
struct JSRegExpFlags: OptionSet, Hashable {
    let rawValue: Int

    static let hasIndices = JSRegExpFlags(rawValue: 1 << 0)
    static let global = JSRegExpFlags(rawValue: 1 << 1)
    static let ignoreCase = JSRegExpFlags(rawValue: 1 << 2)
    static let multiline = JSRegExpFlags(rawValue: 1 << 3)
    static let dotAll = JSRegExpFlags(rawValue: 1 << 4)
    static let unicode = JSRegExpFlags(rawValue: 1 << 5)
    static let unicodeSets = JSRegExpFlags(rawValue: 1 << 6)
    static let sticky = JSRegExpFlags(rawValue: 1 << 7)

    /// The flags in the order of the `flags` accessor.
    static let letters: [(Character, JSRegExpFlags)] = [
        ("d", .hasIndices), ("g", .global), ("i", .ignoreCase), ("m", .multiline), ("s", .dotAll),
        ("u", .unicode), ("v", .unicodeSets), ("y", .sticky),
    ]

    init(rawValue: Int) { self.rawValue = rawValue }

    /// Nil for an unknown or repeated letter, and for `u` together with `v`.
    init?(parsing text: String) {
        var flags: JSRegExpFlags = []
        for character in text {
            guard let flag = JSRegExpFlags.letters.first(where: { $0.0 == character })?.1,
                !flags.contains(flag)
            else { return nil }
            flags.insert(flag)
        }
        guard !flags.isSuperset(of: [.unicode, .unicodeSets]) else { return nil }
        self = flags
    }

    /// Whether the pattern is matched by code point.
    var isUnicode: Bool { contains(.unicode) || contains(.unicodeSets) }

    var text: String { String(JSRegExpFlags.letters.filter { contains($0.1) }.map(\.0)) }
}

/// A set of code points. In a pattern without the `u` or `v` flag the members are UTF-16 code units.
indirect enum JSRegExpClass: Sendable {
    /// Sorted and without overlap.
    case ranges([ClosedRange<UInt32>])
    case property(JSRegExpProperty)
    case union([JSRegExpClass])
    case intersection(JSRegExpClass, JSRegExpClass)
    case subtraction(JSRegExpClass, JSRegExpClass)
    case negated(JSRegExpClass)

    static let digits = JSRegExpClass.ranges([48...57])
    static let word = JSRegExpClass.ranges([48...57, 65...90, 95...95, 97...122])
    static let space = JSRegExpClass.ranges([
        9...13, 32...32, 0xA0...0xA0, 0x1680...0x1680, 0x2000...0x200A, 0x2028...0x2029, 0x202F...0x202F,
        0x205F...0x205F, 0x3000...0x3000, 0xFEFF...0xFEFF,
    ])

    static func of(_ values: [ClosedRange<UInt32>]) -> JSRegExpClass {
        var merged: [ClosedRange<UInt32>] = []
        for range in values.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound &+ 1, last.upperBound != .max {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return .ranges(merged)
    }

    func contains(_ value: UInt32) -> Bool {
        switch self {
        case .ranges(let ranges):
            var low = 0
            var high = ranges.count - 1
            while low <= high {
                let middle = (low + high) / 2
                if value < ranges[middle].lowerBound {
                    high = middle - 1
                } else if value > ranges[middle].upperBound {
                    low = middle + 1
                } else {
                    return true
                }
            }
            return false
        case .property(let property): return property.contains(value)
        case .union(let members): return members.contains { $0.contains(value) }
        case .intersection(let left, let right): return left.contains(value) && right.contains(value)
        case .subtraction(let left, let right): return left.contains(value) && !right.contains(value)
        case .negated(let inner): return !inner.contains(value)
        }
    }
}

/// The single-code-point members of a v-mode class share the ordinary character class machinery.
struct JSRegExpClassSet: Sendable {
    var members: JSRegExpClass
    /// nil means MayContainStrings is false. Subtraction can leave an empty but non-nil set.
    var strings: Set<[UInt32]>?

    init(_ members: JSRegExpClass, _ strings: Set<[UInt32]>? = nil) {
        self.members = members
        self.strings = strings
    }

    var node: JSRegExpNode {
        let single = JSRegExpNode.set(members, negated: false)
        guard let strings, !strings.isEmpty else { return single }
        var alternatives: [JSRegExpNode] = [.strings(strings), single]
        if strings.contains([]) { alternatives.append(.empty) }
        return .alternation(alternatives)
    }
}

indirect enum JSRegExpNode: Sendable {
    case empty
    case character(UInt32)
    case any
    case set(JSRegExpClass, negated: Bool)
    case strings(Set<[UInt32]>)
    case sequence([JSRegExpNode])
    case alternation([JSRegExpNode])
    /// A capturing group. Index 1 is the first.
    case group(JSRegExpNode, index: Int)
    /// `(?i-m:...)`.
    case modifiers(JSRegExpNode, add: JSRegExpFlags, remove: JSRegExpFlags)
    /// `groups` is the range of capturing groups inside the repeated term. `max` is nil for no limit.
    case quantified(JSRegExpNode, min: Int, max: Int?, greedy: Bool, groups: Range<Int>)
    case lineStart
    case lineEnd
    case wordBoundary(negated: Bool)
    case look(JSRegExpNode, behind: Bool, negated: Bool)
    /// The groups a reference may stand for. Duplicate names give more than one.
    case backreference([Int])
    case namedBackreference(String)
}

struct JSRegExpPattern {
    let node: JSRegExpNode
    /// The number of capturing groups, not counting the whole match.
    let groupCount: Int
    /// The name of each group, by group index. Index 0 is unused.
    let groupNames: [String?]
}

/// Parses the pattern grammar of ECMA-262, with the Annex B extensions when neither `u` nor `v` is set.
final class JSRegExpParser {
    private let units: [UInt32]
    private let flags: JSRegExpFlags
    private let isUnicode: Bool
    private let isSets: Bool
    private var index = 0
    private var groupCount = 0
    private var groupNames: [String?] = [nil]
    private var groupsByName: [String: [Int]] = [:]
    /// The alternatives enclosing each named group, to tell duplicates in the same alternative.
    private var groupPaths: [Int: [(alternation: Int, branch: Int)]] = [:]
    private var path: [(alternation: Int, branch: Int)] = []
    private var alternations = 0
    private var totalGroups = 0
    private var hasNamedGroups = false
    private var hasNamedReferences = false
    private let stackLimit = NativeStackLimit()
    private let maximumGroups: Int
    /// Whether case is ignored at the current position, which modifier groups change.
    private var ignoresCase: Bool

    private init(_ source: JSString, _ flags: JSRegExpFlags, maximumGroups: Int) {
        self.flags = flags
        isUnicode = flags.isUnicode
        isSets = flags.contains(.unicodeSets)
        ignoresCase = flags.contains(.ignoreCase)
        self.maximumGroups = maximumGroups
        units = isUnicode ? source.codePoints : source.utf16.map(UInt32.init)
    }

    static func parse(
        _ source: JSString,
        flags: JSRegExpFlags,
        maximumSourceLength: Int,
        maximumGroups: Int
    ) throws -> JSRegExpPattern {
        guard source.byteCount <= maximumSourceLength else {
            throw JSError.budgetExceeded("regular expression source is larger than maximumSourceLength")
        }
        let parser = JSRegExpParser(source, flags, maximumGroups: maximumGroups)
        try parser.scanGroups()
        var node = try parser.disjunction()
        guard parser.index == parser.units.count else {
            throw JSSyntaxFailure(
                parser.peek() == 41 ? "unmatched ')' in regular expression" : "invalid regular expression"
            )
        }
        node = try parser.resolve(node)
        return JSRegExpPattern(node: node, groupCount: parser.groupCount, groupNames: parser.groupNames)
    }

    // MARK: Cursor

    private func peek(_ offset: Int = 0) -> UInt32? {
        index + offset < units.count ? units[index + offset] : nil
    }

    private func isAt(_ character: Character, _ offset: Int = 0) -> Bool {
        peek(offset) == character.unicodeScalars.first?.value
    }

    private func consume(_ character: Character) -> Bool {
        guard isAt(character) else { return false }
        index += 1
        return true
    }

    private func consume(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.map(\.value)
        guard index + scalars.count <= units.count, Array(units[index..<index + scalars.count]) == scalars
        else {
            return false
        }
        index += scalars.count
        return true
    }

    private func failure(_ message: String) -> JSSyntaxFailure {
        JSSyntaxFailure("invalid regular expression: \(message)")
    }

    /// Counts the capturing groups, which decides how `\1` and `\k` read without the `u` flag.
    private func scanGroups() throws {
        var position = 0
        var inClass = false
        while position < units.count {
            let unit = units[position]
            if unit == 92 {
                position += 2
                continue
            }
            if inClass {
                if unit == 93 { inClass = false }
            } else if unit == 91 {
                inClass = true
            } else if unit == 40 {
                if position + 1 < units.count, units[position + 1] == 63 {
                    if position + 3 < units.count, units[position + 2] == 60, units[position + 3] != 61,
                        units[position + 3] != 33
                    {
                        try countGroup()
                        hasNamedGroups = true
                    }
                } else {
                    try countGroup()
                }
            }
            position += 1
        }
    }

    private func countGroup() throws {
        guard totalGroups < maximumGroups else {
            throw JSError.budgetExceeded("regular expression has too many capture groups")
        }
        totalGroups += 1
    }

    // MARK: Disjunction and terms

    private func disjunction() throws -> JSRegExpNode {
        guard stackLimit.hasSpace else { throw JSError.range("regular expression nesting is too deep") }
        alternations += 1
        let identifier = alternations
        var branches: [JSRegExpNode] = []
        repeat {
            path.append((identifier, branches.count))
            defer { path.removeLast() }
            var terms: [JSRegExpNode] = []
            while let unit = peek(), unit != 124, unit != 41 { terms.append(try term()) }
            branches.append(terms.count == 1 ? terms[0] : terms.isEmpty ? .empty : .sequence(terms))
        } while consume("|")
        return branches.count == 1 ? branches[0] : .alternation(branches)
    }

    private func term() throws -> JSRegExpNode {
        let firstGroup = groupCount + 1
        var atom: JSRegExpNode
        var isQuantifiable = true
        guard let unit = peek() else { return .empty }
        switch unit {
        case 94:
            index += 1
            return .lineStart
        case 36:
            index += 1
            return .lineEnd
        case 40:
            index += 1
            (atom, isQuantifiable) = try group()
        case 92:
            if peek(1) == 98 || peek(1) == 66 {
                let negated = peek(1) == 66
                index += 2
                return .wordBoundary(negated: negated)
            }
            index += 1
            atom = try atomEscape()
        case 46:
            index += 1
            atom = .any
        case 91:
            index += 1
            atom = try characterClass()
        case 42, 43, 63: throw failure("nothing to repeat")
        case 123:
            if isUnicode { throw failure("lone quantifier bracket") }
            if quantifierBounds(consuming: false) != nil { throw failure("nothing to repeat") }
            index += 1
            atom = .character(unit)
        case 125, 93:
            if isUnicode { throw failure("lone quantifier bracket") }
            index += 1
            atom = .character(unit)
        default:
            index += 1
            atom = .character(unit)
        }
        return try quantifier(atom, isQuantifiable: isQuantifiable, groups: firstGroup..<groupCount + 1)
    }

    /// Reads `{n}`, `{n,}` or `{n,m}` at the cursor.
    private func quantifierBounds(consuming: Bool) -> (Int, Int?)? {
        var position = index
        guard position < units.count, units[position] == 123 else { return nil }
        position += 1
        func number() -> Int? {
            var value = 0
            var count = 0
            while position < units.count, (48...57).contains(units[position]) {
                value = min(value * 10 + Int(units[position] - 48), Int(Int32.max))
                position += 1
                count += 1
            }
            return count > 0 ? value : nil
        }
        guard let minimum = number() else { return nil }
        var maximum: Int? = minimum
        if position < units.count, units[position] == 44 {
            position += 1
            maximum = number()
        }
        guard position < units.count, units[position] == 125 else { return nil }
        if consuming { index = position + 1 }
        return (minimum, maximum)
    }

    private func quantifier(_ atom: JSRegExpNode, isQuantifiable: Bool, groups: Range<Int>) throws
        -> JSRegExpNode
    {
        var minimum = 0
        var maximum: Int?
        if consume("*") {
        } else if consume("+") {
            minimum = 1
        } else if consume("?") {
            maximum = 1
        } else if let bounds = quantifierBounds(consuming: true) {
            (minimum, maximum) = bounds
            if let maximum, maximum < minimum { throw failure("numbers out of order in quantifier") }
        } else {
            return atom
        }
        guard isQuantifiable else { throw failure("nothing to repeat") }
        let greedy = !consume("?")
        return .quantified(atom, min: minimum, max: maximum, greedy: greedy, groups: groups)
    }

    private func closeGroup() throws {
        guard consume(")") else { throw failure("unterminated group") }
    }

    private func group() throws -> (JSRegExpNode, isQuantifiable: Bool) {
        if consume("?") {
            if consume(":") {
                let body = try disjunction()
                try closeGroup()
                return (body, true)
            }
            if isAt("=") || isAt("!") {
                let negated = isAt("!")
                index += 1
                let body = try disjunction()
                try closeGroup()
                return (.look(body, behind: false, negated: negated), !isUnicode)
            }
            if consume("<=") || consume("<!") {
                let negated = units[index - 1] == 33
                let body = try disjunction()
                try closeGroup()
                return (.look(body, behind: true, negated: negated), false)
            }
            if consume("<") {
                let name = try groupName()
                let number = try openGroup(name: name)
                let body = try disjunction()
                try closeGroup()
                return (.group(body, index: number), true)
            }
            return (try modifierGroup(), true)
        }
        let number = try openGroup(name: nil)
        let body = try disjunction()
        try closeGroup()
        return (.group(body, index: number), true)
    }

    private func openGroup(name: String?) throws -> Int {
        guard groupCount < maximumGroups else {
            throw JSError.budgetExceeded("regular expression has too many capture groups")
        }
        groupCount += 1
        groupNames.append(name)
        if let name {
            for other in groupsByName[name] ?? [] {
                // The same name may be used again in a different alternative.
                let otherPath = groupPaths[other] ?? []
                let separated = path.contains { step in
                    otherPath.contains { $0.alternation == step.alternation && $0.branch != step.branch }
                }
                guard separated else { throw failure("duplicate group name '\(name)'") }
            }
            groupPaths[groupCount] = path
            groupsByName[name, default: []].append(groupCount)
        }
        return groupCount
    }

    private func modifierGroup() throws -> JSRegExpNode {
        func letters() throws -> JSRegExpFlags {
            var result: JSRegExpFlags = []
            while let unit = peek(), unit == 105 || unit == 109 || unit == 115 {
                let flag: JSRegExpFlags = unit == 105 ? .ignoreCase : unit == 109 ? .multiline : .dotAll
                guard !result.contains(flag) else { throw failure("repeated modifier flag") }
                result.insert(flag)
                index += 1
            }
            return result
        }
        let add = try letters()
        var remove: JSRegExpFlags = []
        if consume("-") {
            remove = try letters()
            guard !(add.isEmpty && remove.isEmpty), add.isDisjoint(with: remove) else {
                throw failure("invalid modifier flags")
            }
        }
        guard consume(":") else { throw failure("invalid group") }
        let outer = ignoresCase
        if add.contains(.ignoreCase) { ignoresCase = true }
        if remove.contains(.ignoreCase) { ignoresCase = false }
        defer { ignoresCase = outer }
        let body = try disjunction()
        try closeGroup()
        return .modifiers(body, add: add, remove: remove)
    }

    /// Reads a group name after `<`, up to and including `>`.
    private func groupName() throws -> String {
        var name = String.UnicodeScalarView()
        while true {
            guard var unit = peek() else { throw failure("unterminated group name") }
            index += 1
            if unit == 62 { break }
            if unit == 92 {
                guard consume("u") else { throw failure("invalid escape in group name") }
                guard let value = try unicodeEscape(allowBraces: true, joinSurrogates: true) else {
                    throw failure("invalid escape in group name")
                }
                unit = value
            } else if (0xD800...0xDBFF).contains(unit), let next = peek(), (0xDC00...0xDFFF).contains(next) {
                index += 1
                unit = 0x10000 + ((unit - 0xD800) << 10) + (next - 0xDC00)
            }
            guard let scalar = Unicode.Scalar(unit),
                name.isEmpty ? JSLexer.isIdentifierStart(scalar) : JSLexer.isIdentifierPart(scalar)
            else { throw failure("invalid group name") }
            name.append(scalar)
        }
        guard !name.isEmpty else { throw failure("empty group name") }
        return String(name)
    }

    // MARK: Escapes

    private func hexDigits(_ count: Int) -> UInt32? {
        guard index + count <= units.count else { return nil }
        var value: UInt32 = 0
        for unit in units[index..<index + count] {
            guard let scalar = Unicode.Scalar(unit), let digit = JSNumber.digitValue(scalar), digit < 16
            else {
                return nil
            }
            value = value * 16 + UInt32(digit)
        }
        index += count
        return value
    }

    /// Reads the rest of a `\u` escape. Returns nil, consuming nothing, if it is not well formed.
    private func unicodeEscape(allowBraces: Bool, joinSurrogates: Bool) throws -> UInt32? {
        let start = index
        if allowBraces, consume("{") {
            var value: UInt32 = 0
            var count = 0
            while let unit = peek(), let scalar = Unicode.Scalar(unit),
                let digit = JSNumber.digitValue(scalar),
                digit < 16
            {
                value = value * 16 + UInt32(digit)
                guard value <= 0x10FFFF else { throw failure("code point out of range") }
                count += 1
                index += 1
            }
            guard count > 0, consume("}") else {
                index = start
                return nil
            }
            return value
        }
        guard let lead = hexDigits(4) else { return nil }
        if joinSurrogates, (0xD800...0xDBFF).contains(lead), isAt("\\"), isAt("u", 1) {
            let rewind = index
            index += 2
            if let trail = hexDigits(4), (0xDC00...0xDFFF).contains(trail) {
                return 0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00)
            }
            index = rewind
        }
        return lead
    }

    private func legacyOctal() -> UInt32 {
        var value: UInt32 = 0
        var count = 0
        while count < 3, let unit = peek(), (48...55).contains(unit), value * 8 + (unit - 48) <= 255 {
            value = value * 8 + (unit - 48)
            index += 1
            count += 1
        }
        return value
    }

    private func classEscape(_ unit: UInt32) throws -> JSRegExpClassSet? {
        switch unit {
        case 100: return .init(.digits)
        case 68: return .init(.negated(.digits))
        case 115: return .init(.space)
        case 83: return .init(.negated(.space))
        case 119: return .init(.word)
        case 87: return .init(.negated(.word))
        case 112, 80:
            guard isUnicode else { return nil }
            guard consume("{") else { throw failure("invalid property escape") }
            var text = ""
            while let next = peek(), next != 125 {
                // Reject non-ASCII before Swift string equality can fold e.g. the Kelvin sign into K.
                guard next < 128, let scalar = Unicode.Scalar(next) else {
                    throw failure("invalid property escape")
                }
                text.unicodeScalars.append(scalar)
                index += 1
            }
            guard consume("}") else { throw failure("invalid property escape") }
            if isSets, unit == 112,
                let property = JSRegExpProperty.stringProperty(text, ignoreCase: ignoresCase)
            {
                return property
            }
            let property = try JSRegExpProperty.named(text)
            return .init(unit == 80 ? .negated(.property(property)) : .property(property))
        default: return nil
        }
    }

    /// A `CharacterEscape`, after the backslash. `inClass` selects the forms only a class allows.
    private func characterEscape(inClass: Bool) throws -> UInt32 {
        guard let unit = peek() else { throw failure("\\ at end of pattern") }
        index += 1
        switch unit {
        case 116: return 9
        case 110: return 10
        case 118: return 11
        case 102: return 12
        case 114: return 13
        case 99:
            if let letter = peek(), (65...90).contains(letter) || (97...122).contains(letter) {
                index += 1
                return letter % 32
            }
            if isUnicode { throw failure("invalid control escape") }
            if inClass, let next = peek(), (48...57).contains(next) || next == 95 {
                index += 1
                return next % 32
            }
            // Annex B: the backslash stands for itself and `c` is read again.
            index -= 1
            return 92
        case 48:
            if let next = peek(), (48...57).contains(next) {
                if isUnicode { throw failure("invalid decimal escape") }
                index -= 1
                return legacyOctal()
            }
            return 0
        case 49...57:
            if isUnicode { throw failure("invalid escape") }
            if unit >= 56 { return unit }
            index -= 1
            return legacyOctal()
        case 120:
            if let value = hexDigits(2) { return value }
            if isUnicode { throw failure("invalid hexadecimal escape") }
            return unit
        case 117:
            if let value = try unicodeEscape(allowBraces: isUnicode, joinSurrogates: isUnicode) {
                return value
            }
            if isUnicode { throw failure("invalid Unicode escape") }
            return unit
        default:
            if isUnicode {
                let syntax: [UInt32] = [94, 36, 92, 46, 42, 43, 63, 40, 41, 91, 93, 123, 125, 124, 47]
                guard syntax.contains(unit) || (inClass && unit == 45) else {
                    throw failure("invalid escape")
                }
                return unit
            }
            if unit == 107, hasNamedGroups { throw failure("invalid named reference") }
            return unit
        }
    }

    private func atomEscape() throws -> JSRegExpNode {
        guard let unit = peek() else { throw failure("\\ at end of pattern") }
        if (49...57).contains(unit) {
            let start = index
            var value = 0
            while let digit = peek(), (48...57).contains(digit) {
                value = min(value * 10 + Int(digit - 48), Int(Int32.max))
                index += 1
            }
            if value <= totalGroups { return .backreference([value]) }
            if isUnicode { throw failure("reference to a group that does not exist") }
            index = start
        }
        if unit == 107, isUnicode || hasNamedGroups {
            index += 1
            guard consume("<") else { throw failure("invalid named reference") }
            hasNamedReferences = true
            return .namedBackreference(try groupName())
        }
        let start = index
        index += 1
        if let escaped = try classEscape(unit) { return escaped.node }
        index = start
        return .character(try characterEscape(inClass: false))
    }

    // MARK: Classes

    private enum ClassAtom {
        case character(UInt32)
        case members(JSRegExpClass)
    }

    private func classAtom() throws -> ClassAtom {
        guard let unit = peek() else { throw failure("unterminated character class") }
        index += 1
        guard unit == 92 else { return .character(unit) }
        guard let escaped = peek() else { throw failure("\\ at end of pattern") }
        if escaped == 98 {
            index += 1
            return .character(8)
        }
        index += 1
        if let set = try classEscape(escaped) { return .members(set.members) }
        index -= 1
        if isUnicode, escaped == 66 { throw failure("invalid escape") }
        return .character(try characterEscape(inClass: true))
    }

    private func characterClass() throws -> JSRegExpNode {
        let negated = consume("^")
        if isSets {
            return try classSetExpression(negated: negated).node
        }
        var members: [JSRegExpClass] = []
        var ranges: [ClosedRange<UInt32>] = []
        while !consume("]") {
            let first = try classAtom()
            if isAt("-"), !isAt("]", 1), peek(1) != nil {
                index += 1
                let second = try classAtom()
                switch (first, second) {
                case (.character(let low), .character(let high)):
                    guard low <= high else { throw failure("range out of order in character class") }
                    ranges.append(low...high)
                    continue
                default:
                    if isUnicode { throw failure("invalid character class range") }
                    ranges.append(45...45)
                    for atom in [first, second] {
                        switch atom {
                        case .character(let value): ranges.append(value...value)
                        case .members(let inner): members.append(inner)
                        }
                    }
                    continue
                }
            }
            switch first {
            case .character(let value): ranges.append(value...value)
            case .members(let inner): members.append(inner)
            }
        }
        members.append(.of(ranges))
        return .set(members.count == 1 ? members[0] : .union(members), negated: negated)
    }

    private static let classSetSyntax: Set<UInt32> = [40, 41, 91, 93, 123, 125, 47, 45, 92, 124]
    private static let classSetReservedDouble: Set<UInt32> = [
        38, 33, 35, 36, 37, 42, 43, 44, 46, 58, 59, 60, 61, 62, 63, 64, 94, 96, 126,
    ]
    private static let classSetReservedPunctuator: Set<UInt32> = [
        38, 45, 33, 35, 37, 44, 58, 59, 60, 61, 62, 64, 96, 126,
    ]

    private func classSetCharacter() throws -> UInt32 {
        guard let unit = peek() else { throw failure("unterminated character class") }
        index += 1
        if unit == 92 {
            guard let escaped = peek() else { throw failure("\\ at end of pattern") }
            if escaped == 98 {
                index += 1
                return 8
            }
            if JSRegExpParser.classSetReservedPunctuator.contains(escaped) {
                index += 1
                return escaped
            }
            return try characterEscape(inClass: true)
        }
        guard !JSRegExpParser.classSetSyntax.contains(unit) else {
            throw failure("invalid character in class")
        }
        if JSRegExpParser.classSetReservedDouble.contains(unit), peek() == unit {
            throw failure("invalid set operation in class")
        }
        return unit
    }

    private func classSetOperand() throws -> (JSRegExpClassSet, isCharacter: UInt32?) {
        if consume("[") {
            return (try classSetExpression(negated: consume("^")), nil)
        }
        if isAt("\\") {
            if isAt("q", 1) {
                index += 2
                guard consume("{") else { throw failure("invalid class string") }
                var strings: Set<[UInt32]> = []
                var singles: [ClosedRange<UInt32>] = []
                var current: [UInt32] = []
                func finish() {
                    // Set operations compare class strings after simple case folding.
                    if ignoresCase {
                        current = current.map { JSRegExpProgram.canonicalize($0, unicode: true) }
                    }
                    if current.count == 1 {
                        singles.append(current[0]...current[0])
                    } else {
                        strings.insert(current)
                    }
                    current = []
                }
                while !consume("}") {
                    if consume("|") {
                        finish()
                        continue
                    }
                    guard let unit = peek() else { throw failure("unterminated class string") }
                    if unit == 92 {
                        index += 1
                        if isAt("b") {
                            index += 1
                            current.append(8)
                        } else if let escaped = peek(),
                            JSRegExpParser.classSetReservedPunctuator.contains(escaped)
                        {
                            index += 1
                            current.append(escaped)
                        } else {
                            current.append(try characterEscape(inClass: true))
                        }
                    } else {
                        current.append(try classSetCharacter())
                    }
                }
                finish()
                return (.init(.of(singles), strings.isEmpty ? nil : strings), nil)
            }
            if let escaped = peek(1) {
                index += 2
                if let set = try classEscape(escaped) { return (set, nil) }
                index -= 2
            }
        }
        let value = try classSetCharacter()
        return (.init(.of([value...value])), value)
    }

    /// The contents of a `v`-mode class after `[` and `^`, up to and including `]`.
    private func classSetExpression(negated: Bool) throws -> JSRegExpClassSet {
        guard stackLimit.hasSpace else { throw JSError.range("regular expression nesting is too deep") }
        if consume("]") { return .init(negated ? .negated(.ranges([])) : .ranges([])) }
        var (result, character) = try classSetOperand()
        enum Operation {
            case union
            case intersection
            case subtraction
        }
        var operation: Operation?
        var unionMembers = [result.members]
        while !consume("]") {
            if consume("--") {
                guard operation == nil || operation == .subtraction else {
                    throw failure("mixed set operations in class")
                }
                operation = .subtraction
                let (operand, _) = try classSetOperand()
                result.members = .subtraction(result.members, operand.members)
                if let strings = operand.strings { result.strings?.subtract(strings) }
                continue
            }
            if consume("&&") {
                guard operation == nil || operation == .intersection else {
                    throw failure("mixed set operations in class")
                }
                guard !isAt("&") else { throw failure("invalid set operation in class") }
                operation = .intersection
                let (operand, _) = try classSetOperand()
                result.members = .intersection(result.members, operand.members)
                if let strings = operand.strings {
                    result.strings?.formIntersection(strings)
                } else {
                    result.strings = nil
                }
                continue
            }
            guard operation == nil || operation == .union else {
                throw failure("mixed set operations in class")
            }
            if consume("-") {
                guard let low = character else { throw failure("invalid character class range") }
                let high = try classSetCharacter()
                guard low <= high else { throw failure("range out of order in character class") }
                unionMembers.append(.of([low...high]))
                result.members = .union(unionMembers)
                character = nil
                operation = .union
                continue
            }
            let (operand, single) = try classSetOperand()
            character = single
            unionMembers.append(operand.members)
            result.members = .union(unionMembers)
            if let strings = operand.strings {
                if result.strings == nil {
                    result.strings = strings
                } else {
                    result.strings?.formUnion(strings)
                }
            }
            // A second operand without an operator makes this a union, which no operator may follow.
            if isAt("-"), isAt("-", 1) || isAt("&") && isAt("&", 1) {
                throw failure("mixed set operations in class")
            }
            operation = .union
        }
        if negated {
            guard result.strings == nil else { throw failure("a negated class cannot contain strings") }
            result.members = .negated(result.members)
        }
        return result
    }

    // MARK: Named references

    /// Replaces each named reference with the groups of that name.
    private func resolve(_ node: JSRegExpNode) throws -> JSRegExpNode {
        guard hasNamedReferences else { return node }
        guard stackLimit.hasSpace else { throw JSError.range("regular expression nesting is too deep") }
        switch node {
        case .namedBackreference(let name):
            guard let indices = groupsByName[name] else {
                throw failure("reference to a group that does not exist")
            }
            return .backreference(indices)
        case .sequence(let nodes): return .sequence(try nodes.map(resolve))
        case .alternation(let nodes): return .alternation(try nodes.map(resolve))
        case .group(let inner, let index): return .group(try resolve(inner), index: index)
        case .modifiers(let inner, let add, let remove):
            return .modifiers(try resolve(inner), add: add, remove: remove)
        case .quantified(let inner, let min, let max, let greedy, let groups):
            return .quantified(try resolve(inner), min: min, max: max, greedy: greedy, groups: groups)
        case .look(let inner, let behind, let negated):
            return .look(try resolve(inner), behind: behind, negated: negated)
        default: return node
        }
    }
}
