import Synchronization

/// The characters that one position of a pattern accepts.
///
/// ASCII is a bitmap. For the characters above it most sets have one answer; the others ask a table.
struct JSRegExpSet {
    enum Rest: UInt8 {
        case none
        case all
        /// Every character except U+2028 and U+2029.
        case notLineEnd
        case lookup
    }

    var low: UInt64 = 0
    var high: UInt64 = 0
    var rest = Rest.none
    /// Whether the end of the input is acceptable too, in a set that says what can come next.
    var atEnd = false
    /// The program that has the set owns the table.
    var table: Unmanaged<JSRegExpCharacterTable>?

    static let everything = JSRegExpSet(low: .max, high: .max, rest: .all, atEnd: true)

    @inline(__always)
    func containsASCII(_ value: UInt32) -> Bool {
        (value < 64 ? low : high) &>> UInt64(value) & 1 != 0
    }

    @inline(__always)
    func contains(_ value: UInt32) -> Bool {
        value < 128 ? containsASCII(value) : containsOther(value)
    }

    /// The answer for a character that is not ASCII.
    @inline(__always)
    func containsOther(_ value: UInt32) -> Bool {
        switch rest {
        case .none: return false
        case .all: return true
        case .notLineEnd: return value != 0x2028 && value != 0x2029
        case .lookup: return table.unsafelyUnwrapped._withUnsafeGuaranteedRef { $0.contains(value) }
        }
    }

    mutating func insert(_ value: UInt32) {
        if value < 64 { low |= 1 << UInt64(value) } else { high |= 1 << UInt64(value - 64) }
    }

    /// Whether every character and the end of the input are acceptable.
    var isEverything: Bool { low == .max && high == .max && rest == .all && atEnd }

    /// The only ASCII character of a set that has nothing else.
    var onlyMember: UInt8? {
        guard rest == .none, !atEnd, low.nonzeroBitCount + high.nonzeroBitCount == 1 else { return nil }
        return UInt8(low != 0 ? low.trailingZeroBitCount : 64 + high.trailingZeroBitCount)
    }

    /// Whether a character can be in both sets. Only the exact ASCII parts are compared.
    func intersects(_ other: JSRegExpSet) -> Bool {
        low & other.low != 0 || high & other.high != 0 || rest != .none && other.rest != .none
    }

    /// The characters of both sets, or more than those above ASCII.
    func union(_ other: JSRegExpSet) -> JSRegExpSet {
        JSRegExpSet(
            low: low | other.low,
            high: high | other.high,
            rest: rest == .none && other.rest == .none ? .none : .all,
            atEnd: atEnd || other.atEnd
        )
    }
}

/// Which characters above ASCII belong to a set that has no simple answer for them, such as one with a
/// Unicode property. The answers are computed for 64 characters at a time, when one of them is first
/// asked for, and kept.
///
/// Programs move between threads, so the memory is only read and written atomically.
final class JSRegExpCharacterTable: @unchecked Sendable {
    enum Source {
        case members(JSRegExpClass, ignoreCase: Bool)
        /// The characters that canonicalize to this one.
        case canonical(UInt32)
    }

    private typealias Leaf = UnsafeMutablePointer<Atomic<UInt64>>
    private typealias Root = UnsafeMutablePointer<Atomic<UInt>>

    /// A leaf covers 4096 characters in 64 words. The word behind them says which ones are known.
    private static let leafWords = 64
    private static let rootEntries = 0x11_0000 >> 12

    private let source: Source
    private let negated: Bool
    private let flags: JSRegExpFlags
    private let root = Atomic<UInt>(0)
    private let latin1Ready = Atomic<Bool>(false)
    private let latin1Low = Atomic<UInt64>(0)
    private let latin1High = Atomic<UInt64>(0)

    init(_ source: Source, negated: Bool, flags: JSRegExpFlags) {
        self.source = source
        self.negated = negated
        self.flags = flags
    }

    deinit {
        guard let root = Root(bitPattern: root.load(ordering: .acquiring)) else { return }
        for index in 0..<Self.rootEntries {
            guard let leaf = Leaf(bitPattern: root[index].load(ordering: .acquiring)) else { continue }
            leaf.deinitialize(count: Self.leafWords + 1)
            leaf.deallocate()
        }
        root.deinitialize(count: Self.rootEntries)
        root.deallocate()
    }

    /// The answer without the help of the table.
    func evaluate(_ value: UInt32) -> Bool {
        switch source {
        case .members(let members, let ignoreCase):
            JSRegExpProgram.isMember(value, of: members, ignoreCase: ignoreCase, flags: flags) != negated
        case .canonical(let canonical):
            (JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode) == canonical) != negated
        }
    }

    @inline(__always)
    func contains(_ value: UInt32) -> Bool {
        if value < 256 {
            if latin1Ready.load(ordering: .acquiring) {
                let word =
                    value < 192 ? latin1Low.load(ordering: .relaxed) : latin1High.load(ordering: .relaxed)
                return word &>> UInt64(value &- 128) & 1 != 0
            }
            return fillLatin1(value)
        }
        let block = Int(value >> 6) & 63
        if let root = Root(bitPattern: root.load(ordering: .acquiring)),
            let leaf = Leaf(bitPattern: root[Int(value >> 12)].load(ordering: .acquiring)),
            leaf[Self.leafWords].load(ordering: .acquiring) &>> UInt64(block) & 1 != 0
        {
            return leaf[block].load(ordering: .relaxed) &>> UInt64(value) & 1 != 0
        }
        return fill(block, of: value) &>> UInt64(value) & 1 != 0
    }

    @inline(never)
    private func fillLatin1(_ value: UInt32) -> Bool {
        var low: UInt64 = 0
        var high: UInt64 = 0
        for offset in 0..<UInt32(64) {
            if evaluate(128 + offset) { low |= 1 << UInt64(offset) }
            if evaluate(192 + offset) { high |= 1 << UInt64(offset) }
        }
        latin1Low.store(low, ordering: .relaxed)
        latin1High.store(high, ordering: .relaxed)
        latin1Ready.store(true, ordering: .releasing)
        return (value < 192 ? low : high) &>> UInt64(value &- 128) & 1 != 0
    }

    @inline(never)
    private func fill(_ block: Int, of value: UInt32) -> UInt64 {
        let root = Root(
            bitPattern: Self.memory(in: root) {
                let memory = Root.allocate(capacity: Self.rootEntries)
                for index in 0..<Self.rootEntries { (memory + index).initialize(to: Atomic(0)) }
                return UInt(bitPattern: memory)
            } discard: {
                Root(bitPattern: $0)?.deallocate()
            }
        ).unsafelyUnwrapped
        let leaf = Leaf(
            bitPattern: Self.memory(in: root[Int(value >> 12)]) {
                let memory = Leaf.allocate(capacity: Self.leafWords + 1)
                for index in 0...Self.leafWords { (memory + index).initialize(to: Atomic(0)) }
                return UInt(bitPattern: memory)
            } discard: {
                Leaf(bitPattern: $0)?.deallocate()
            }
        ).unsafelyUnwrapped
        var bits: UInt64 = 0
        let first = value & ~63
        for offset in 0..<UInt32(64) where evaluate(first + offset) { bits |= 1 << UInt64(offset) }
        leaf[block].store(bits, ordering: .relaxed)
        leaf[Self.leafWords].bitwiseOr(1 << UInt64(block), ordering: .releasing)
        return bits
    }

    /// The memory that `slot` names, made first if there is none. Another thread can be faster.
    private static func memory(
        in slot: borrowing Atomic<UInt>,
        make: () -> UInt,
        discard: (UInt) -> Void
    ) -> UInt {
        let current = slot.load(ordering: .acquiring)
        if current != 0 { return current }
        let made = make()
        let (exchanged, original) = slot.compareExchange(
            expected: 0,
            desired: made,
            ordering: .acquiringAndReleasing
        )
        if exchanged { return made }
        discard(made)
        return original
    }
}

extension JSRegExpClass {
    /// The answer for every character above ASCII, if there is one. Without the `u` and `v` flags the
    /// characters are code units.
    func membershipAboveASCII(isUnicode: Bool) -> Bool? {
        switch self {
        case .ranges(let ranges):
            guard let last = ranges.last, last.upperBound >= 128 else { return false }
            return last.lowerBound <= 128 && last.upperBound >= (isUnicode ? 0x10_FFFF : 0xFFFF) ? true : nil
        case .property: return nil
        case .negated(let inner):
            return inner.membershipAboveASCII(isUnicode: isUnicode).map { !$0 }
        case .union(let members):
            var result: Bool? = false
            for member in members {
                switch member.membershipAboveASCII(isUnicode: isUnicode) {
                case true?: return true
                case false?: break
                case nil: result = nil
                }
            }
            return result
        case .intersection(let left, let right):
            let left = left.membershipAboveASCII(isUnicode: isUnicode)
            let right = right.membershipAboveASCII(isUnicode: isUnicode)
            if left == false || right == false { return false }
            return left == true && right == true ? true : nil
        case .subtraction(let left, let right):
            let left = left.membershipAboveASCII(isUnicode: isUnicode)
            let right = right.membershipAboveASCII(isUnicode: isUnicode)
            if left == false || right == true { return false }
            return left == true && right == false ? true : nil
        }
    }
    /// The exact ASCII bitmap `(low, high)` for this class when case is sensitive.
    var asciiBitmap: (low: UInt64, high: UInt64) {
        switch self {
        case .ranges(let ranges):
            var low: UInt64 = 0
            var high: UInt64 = 0
            for range in ranges where range.lowerBound < 128 {
                let end = min(range.upperBound, 127)
                if range.lowerBound < 64 {
                    let top = min(end, 63)
                    let width = top - range.lowerBound + 1
                    let mask: UInt64 = width == 64 ? .max : ((1 << UInt64(width)) - 1)
                    low |= mask << UInt64(range.lowerBound)
                }
                if end >= 64 {
                    let start = max(range.lowerBound, 64) - 64
                    let width = end - max(range.lowerBound, 64) + 1
                    let mask: UInt64 = width == 64 ? .max : ((1 << UInt64(width)) - 1)
                    high |= mask << UInt64(start)
                }
            }
            return (low, high)
        case .property(let property):
            return (property.asciiLow, property.asciiHigh)
        case .negated(let inner):
            let bits = inner.asciiBitmap
            return (~bits.low, ~bits.high)
        case .union(let members):
            var low: UInt64 = 0
            var high: UInt64 = 0
            for member in members {
                let bits = member.asciiBitmap
                low |= bits.low
                high |= bits.high
            }
            return (low, high)
        case .intersection(let left, let right):
            let a = left.asciiBitmap
            let b = right.asciiBitmap
            return (a.low & b.low, a.high & b.high)
        case .subtraction(let left, let right):
            let a = left.asciiBitmap
            let b = right.asciiBitmap
            return (a.low & ~b.low, a.high & ~b.high)
        }
    }
}

extension JSRegExpSet {
    /// The members of a class. A set that needs a table gets it with a reference that the caller owns.
    init(_ members: JSRegExpClass, negated: Bool, ignoreCase: Bool, flags: JSRegExpFlags) {
        if !ignoreCase {
            let bits = members.asciiBitmap
            low = negated ? ~bits.low : bits.low
            high = negated ? ~bits.high : bits.high
        } else {
            for value in 0..<UInt32(128)
            where JSRegExpProgram.isMember(value, of: members, ignoreCase: ignoreCase, flags: flags)
                != negated
            {
                insert(value)
            }
        }
        // Without the `u` flag no character above ASCII is a case variant of one in it.
        if !ignoreCase || !flags.isUnicode,
            let answer = members.membershipAboveASCII(isUnicode: flags.isUnicode)
        {
            rest = answer != negated ? .all : .none
        } else {
            rest = .lookup
            table = .passRetained(
                JSRegExpCharacterTable(
                    .members(members, ignoreCase: ignoreCase),
                    negated: negated,
                    flags: flags
                )
            )
        }
    }

    /// The case variants of a character.
    init(canonical: UInt32, flags: JSRegExpFlags) {
        for value in 0..<UInt32(128)
        where JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode) == canonical { insert(value) }
        guard flags.isUnicode || canonical >= 128 else { return }
        rest = .lookup
        table = .passRetained(JSRegExpCharacterTable(.canonical(canonical), negated: false, flags: flags))
    }
}

// MARK: Case folding

extension JSRegExpProgram {
    /// Members of a case orbit that the upper and lower mappings of one another do not reach.
    private static let extraOrbits: [[UInt32]] = [
        [0x73, 0x53, 0x17F], [0x6B, 0x4B, 0x212A], [0xE5, 0xC5, 0x212B], [0x3B8, 0x398, 0x3D1, 0x3F4],
        [0xB5, 0x3BC, 0x39C], [0x3B9, 0x399, 0x345, 0x1FBE], [0x3B2, 0x392, 0x3D0], [0x3B5, 0x395, 0x3F5],
        [0x3BA, 0x39A, 0x3F0], [0x3C0, 0x3A0, 0x3D6], [0x3C1, 0x3A1, 0x3F1], [0x3C3, 0x3A3, 0x3C2],
        [0x3C6, 0x3A6, 0x3D5], [0x3C9, 0x3A9, 0x2126], [0x1E61, 0x1E60, 0x1E9B], [0x1C4, 0x1C5, 0x1C6],
        [0x1C7, 0x1C8, 0x1C9], [0x1CA, 0x1CB, 0x1CC], [0x1F1, 0x1F2, 0x1F3], [0xDF, 0x1E9E],
        [0x432, 0x412, 0x1C80], [0x434, 0x414, 0x1C81], [0x43E, 0x41E, 0x1C82], [0x441, 0x421, 0x1C83],
        [0x442, 0x422, 0x1C84, 0x1C85], [0x44A, 0x42A, 0x1C86], [0x463, 0x462, 0x1C87],
        [0xA64B, 0xA64A, 0x1C88], [0x390, 0x1FD3], [0x3B0, 0x1FE3], [0xFB05, 0xFB06],
    ]

    private static func single(_ mapping: String) -> UInt32? {
        let scalars = mapping.unicodeScalars
        return scalars.count == 1 ? scalars.first?.value : nil
    }

    /// `Canonicalize`. Without the `u` flag this is the upper case of a code unit when that is one code
    /// unit. With it, this approximates simple case folding with the single-scalar case mappings.
    static func canonicalize(_ value: UInt32, unicode: Bool) -> UInt32 {
        if value < 128 {
            if unicode { return (65...90).contains(value) ? value + 32 : value }
            return (97...122).contains(value) ? value - 32 : value
        }
        guard let scalar = Unicode.Scalar(value) else { return value }
        if unicode {
            for orbit in extraOrbits where orbit.contains(value) { return orbit[0] }
            guard let upper = single(scalar.properties.uppercaseMapping),
                let upperScalar = Unicode.Scalar(upper)
            else { return single(scalar.properties.lowercaseMapping) ?? value }
            return single(upperScalar.properties.lowercaseMapping) ?? value
        }
        guard value <= 0xFFFF, let upper = single(scalar.properties.uppercaseMapping), upper <= 0xFFFF,
            upper >= 128
        else { return value }
        return upper
    }

    /// The code points that canonicalize to the same value as `value`, including itself.
    private static func orbit(of value: UInt32, unicode: Bool) -> [UInt32] {
        let target = canonicalize(value, unicode: unicode)
        var candidates = [value, target]
        for start in [value, target] {
            guard let scalar = Unicode.Scalar(start) else { continue }
            candidates += [
                single(scalar.properties.uppercaseMapping), single(scalar.properties.lowercaseMapping),
            ]
            .compactMap { $0 }
        }
        for orbit in extraOrbits where orbit.contains(value) || orbit.contains(target) { candidates += orbit }
        return candidates.filter { $0 == value || canonicalize($0, unicode: unicode) == target }
    }

    /// `orbit` for an ASCII character of a pattern with the `u` or `v` flag.
    private static func asciiOrbit(of value: UInt32) -> [UInt32] {
        switch value | 32 {
        case 0x6B: [0x6B, 0x4B, 0x212A]
        case 0x73: [0x73, 0x53, 0x17F]
        case 97...122: [value | 32, value & ~32]
        default: [value]
        }
    }

    /// Whether a class matches `value` when case is ignored.
    ///
    /// The general rule is that some member of the class canonicalizes like `value`. With the `v` flag
    /// the operands of a set operation are folded first, so a complement excludes every case variant.
    /// With the `u` flag that also holds for `\W`, whose word characters include the variants.
    private static func isFoldedMember(
        _ variants: [UInt32],
        of members: JSRegExpClass,
        sets: Bool,
        unicode: Bool
    ) -> Bool {
        switch members {
        case .union(let parts):
            return parts.contains { isFoldedMember(variants, of: $0, sets: sets, unicode: unicode) }
        case .intersection(let left, let right):
            return isFoldedMember(variants, of: left, sets: sets, unicode: unicode)
                && isFoldedMember(variants, of: right, sets: sets, unicode: unicode)
        case .subtraction(let left, let right):
            return isFoldedMember(variants, of: left, sets: sets, unicode: unicode)
                && !isFoldedMember(variants, of: right, sets: sets, unicode: unicode)
        case .negated(let inner):
            if case .property = inner, !sets { return variants.contains { !inner.contains($0) } }
            guard unicode else { return variants.contains { !inner.contains($0) } }
            return !isFoldedMember(variants, of: inner, sets: sets, unicode: unicode)
        case .ranges, .property: return variants.contains { members.contains($0) }
        }
    }

    static func isMember(
        _ value: UInt32,
        of members: JSRegExpClass,
        ignoreCase: Bool,
        flags: JSRegExpFlags
    ) -> Bool {
        guard ignoreCase else { return members.contains(value) }
        if value < 128, !flags.isUnicode {
            // Non-Unicode Canonicalize never maps a non-ASCII character to
            // ASCII. Test the complete orbit without building case mappings.
            let other: UInt32
            switch value {
            case 65...90: other = value + 32
            case 97...122: other = value - 32
            default: return members.contains(value)
            }
            // Intersections and subtractions require Unicode Sets mode.
            // In legacy mode even a complemented escape is tested per variant.
            return members.contains(value) || members.contains(other)
        }
        return isFoldedMember(
            value < 128 ? asciiOrbit(of: value) : orbit(of: value, unicode: flags.isUnicode),
            of: members,
            sets: flags.contains(.unicodeSets),
            unicode: flags.isUnicode
        )
    }
}
