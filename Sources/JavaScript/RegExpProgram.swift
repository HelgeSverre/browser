import Foundation

/// A whole-string Unicode Sets match for host APIs. Anchoring the compiled
/// program preserves the original pattern's syntax and capture numbering.
package struct JSWholePattern: Sendable {
    private let program: JSRegExpProgram

    package init(_ source: JSString) throws {
        program = try JSRegExpProgram(source: source, flags: [.unicodeSets, .sticky], requireEnd: true)
    }

    package func matches(_ input: JSString) throws -> Bool {
        try program.firstMatch(in: .utf16(input.utf16), from: 0, tick: Task.checkCancellation) != nil
    }
}

/// A compiled regular expression: a program for a backtracking machine that keeps its choice points
/// on an explicit stack, so the depth of the match does not depend on the length of the input.
struct JSRegExpProgram: Sendable {
    enum Instruction: Sendable {
        case character(UInt32, ignoreCase: Bool, backward: Bool)
        case any(dotAll: Bool, backward: Bool)
        case set(Int, negated: Bool, ignoreCase: Bool, backward: Bool)
        case strings(Int, ignoreCase: Bool, backward: Bool)
        case lineStart(multiline: Bool)
        case lineEnd(multiline: Bool)
        case wordBoundary(negated: Bool, ignoreCase: Bool)
        /// Continues at the first target and keeps the second as a choice point.
        case split(Int, Int)
        case jump(Int)
        case save(Int)
        /// Clears the captures of the groups in the range.
        case clear(Range<Int>)
        case counterStart(Int)
        /// The head of a repetition. The body follows it. `exit` is the instruction after the loop.
        case loop(counter: Int, min: Int, max: Int?, greedy: Bool, exit: Int)
        /// Records where an iteration began.
        case mark(Int)
        /// The end of an iteration: rejects an empty optional iteration, counts and returns to `head`.
        case next(counter: Int, min: Int, mark: Int, head: Int)
        case backreference([Int], ignoreCase: Bool, backward: Bool)
        /// The body follows and ends in `accept`. Matching continues at `end`.
        case look(negated: Bool, end: Int)
        case accept
    }

    /// String members share prefixes so a failed match need not try every emoji in a property.
    private struct Prefix: Sendable {
        var next: [UInt32: Int] = [:]
        var accepts = false
    }

    private var prefixes: [Prefix] = []
    var instructions: [Instruction] = []
    var sets: [JSRegExpClass] = []
    var counters = 0
    var marks = 0
    let groupCount: Int
    let groupNames: [String?]
    let flags: JSRegExpFlags

    init(
        source: JSString,
        flags: JSRegExpFlags,
        limits: JSExecutionLimits = JSExecutionLimits(),
        requireEnd: Bool = false
    ) throws {
        let pattern = try JSRegExpParser.parse(
            source,
            flags: flags,
            maximumSourceLength: limits.maximumSourceLength,
            maximumGroups: limits.maximumTokens
        )
        self.flags = flags
        groupCount = pattern.groupCount
        groupNames = pattern.groupNames
        instructions.append(.save(0))
        try compile(pattern)
        if requireEnd { instructions.append(.lineEnd(multiline: false)) }
        instructions.append(.save(1))
        instructions.append(.accept)
    }

    // MARK: Compilation

    private mutating func appendPrefix() -> Int {
        prefixes.append(Prefix())
        return prefixes.count - 1
    }

    /// Each task either emits an atom or finishes the instructions surrounding a child.
    private enum Compilation {
        case node(JSRegExpNode, JSRegExpFlags, backward: Bool)
        case sequence(ArraySlice<JSRegExpNode>, JSRegExpFlags, backward: Bool)
        case alternatives(ArraySlice<JSRegExpNode>, JSRegExpFlags, backward: Bool, previousSplit: Int?)
        case finishJump(Int)
        case save(Int)
        case finishLook(Int, negated: Bool)
        case finishLoop(head: Int, counter: Int, mark: Int, min: Int, max: Int?, greedy: Bool)
    }

    private mutating func compile(_ pattern: JSRegExpPattern) throws {
        var pending: [Compilation] = [.node(pattern.node, flags, backward: false)]
        while let task = pending.popLast() {
            switch task {
            case .save(let slot):
                instructions.append(.save(slot))
            case .finishLook(let start, let negated):
                instructions.append(.accept)
                instructions[start] = .look(negated: negated, end: instructions.count)
            case .finishLoop(let head, let counter, let mark, let min, let max, let greedy):
                instructions.append(.next(counter: counter, min: min, mark: mark, head: head))
                instructions[head] = .loop(
                    counter: counter,
                    min: min,
                    max: max,
                    greedy: greedy,
                    exit: instructions.count
                )
            case .finishJump(let exit):
                instructions[exit] = .jump(instructions.count)
            case .sequence(var nodes, let flags, let backward):
                // Keep only the unvisited slice on the work list, even for long literals.
                guard let next = backward ? nodes.popLast() : nodes.popFirst() else { continue }
                if !nodes.isEmpty { pending.append(.sequence(nodes, flags, backward: backward)) }
                pending.append(.node(next, flags, backward: backward))
            case .alternatives(let branches, let flags, let backward, let previousSplit):
                // A successful alternative skips the rest. A failed one resumes
                // immediately after that jump, at the next alternative.
                if let split = previousSplit {
                    pending.append(.finishJump(instructions.count))
                    instructions.append(.jump(0))
                    instructions[split] = .split(split + 1, instructions.count)
                }
                guard let first = branches.first else { continue }
                if branches.count > 1 {
                    let split = instructions.count
                    instructions.append(.split(split + 1, 0))
                    pending.append(
                        .alternatives(branches.dropFirst(), flags, backward: backward, previousSplit: split)
                    )
                }
                pending.append(.node(first, flags, backward: backward))
            case .node(let node, let flags, let backward):
                try emit(node, in: pattern, flags: flags, backward: backward, pending: &pending)
            }
        }
    }

    private mutating func emit(
        _ node: JSRegExpNode,
        in pattern: JSRegExpPattern,
        flags: JSRegExpFlags,
        backward: Bool,
        pending: inout [Compilation]
    ) throws {
        let ignoreCase = flags.contains(.ignoreCase)
        switch node {
        case .empty: break
        case .character(let value):
            let stored = ignoreCase ? JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode) : value
            instructions.append(.character(stored, ignoreCase: ignoreCase, backward: backward))
        case .any: instructions.append(.any(dotAll: flags.contains(.dotAll), backward: backward))
        case .set(let members, let negated):
            let index = sets.count
            sets.append(members)
            instructions.append(.set(index, negated: negated, ignoreCase: ignoreCase, backward: backward))
        case .strings(let strings):
            let root = appendPrefix()
            for string in strings where !string.isEmpty {
                var prefix = root
                for value in backward ? string.reversed() : string {
                    if let next = prefixes[prefix].next[value] {
                        prefix = next
                    } else {
                        let next = appendPrefix()
                        prefixes[prefix].next[value] = next
                        prefix = next
                    }
                }
                prefixes[prefix].accepts = true
            }
            instructions.append(.strings(root, ignoreCase: ignoreCase, backward: backward))
        case .sequence(let nodes):
            pending.append(.sequence(nodes[...], flags, backward: backward))
        case .alternation(let branches):
            pending.append(.alternatives(branches[...], flags, backward: backward, previousSplit: nil))
        case .group(let group, let body):
            let inner = pattern.bodies[body]
            switch group {
            case .noncapturing:
                pending.append(.node(inner, flags, backward: backward))
            case .capture(let index):
                instructions.append(.save(backward ? index * 2 + 1 : index * 2))
                pending.append(.save(backward ? index * 2 : index * 2 + 1))
                pending.append(.node(inner, flags, backward: backward))
            case .modifiers(let add, let remove):
                pending.append(.node(inner, flags.union(add).subtracting(remove), backward: backward))
            case .look(let behind, let negated):
                pending.append(.finishLook(instructions.count, negated: negated))
                instructions.append(.look(negated: negated, end: 0))
                pending.append(.node(inner, flags, backward: behind))
            }
        case .quantified(let inner, let min, let max, let greedy, let groups):
            let counter = counters
            let mark = marks
            counters += 1
            marks += 1
            instructions.append(.counterStart(counter))
            let head = instructions.count
            instructions.append(.loop(counter: counter, min: min, max: max, greedy: greedy, exit: 0))
            instructions.append(.mark(mark))
            if !groups.isEmpty { instructions.append(.clear(groups)) }
            pending.append(
                .finishLoop(head: head, counter: counter, mark: mark, min: min, max: max, greedy: greedy)
            )
            pending.append(.node(inner, flags, backward: backward))
        case .lineStart: instructions.append(.lineStart(multiline: flags.contains(.multiline)))
        case .lineEnd: instructions.append(.lineEnd(multiline: flags.contains(.multiline)))
        case .wordBoundary(let negated):
            instructions.append(.wordBoundary(negated: negated, ignoreCase: ignoreCase && flags.isUnicode))
        case .backreference(let groups):
            instructions.append(.backreference(groups, ignoreCase: ignoreCase, backward: backward))
        case .namedBackreference(let name):
            guard let groups = pattern.groupsByName[name] else {
                throw JSSyntaxFailure("invalid regular expression: reference to a group that does not exist")
            }
            instructions.append(.backreference(groups, ignoreCase: ignoreCase, backward: backward))
        }
    }

    // MARK: Case folding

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

    private static func isMember(
        _ value: UInt32,
        of members: JSRegExpClass,
        ignoreCase: Bool,
        flags: JSRegExpFlags
    )
        -> Bool
    {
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
            orbit(of: value, unicode: flags.isUnicode),
            of: members,
            sets: flags.contains(.unicodeSets),
            unicode: flags.isUnicode
        )
    }

    // MARK: Matching

    private enum Choice {
        case branch(pc: Int, position: Int)
        case capture(Int, Int)
        case counter(Int, Int)
        case mark(Int, Int)
    }

    /// ASCII byte offsets are also UTF-16 offsets. The caller keeps the
    /// contiguous bytes alive for the synchronous search and capture copies.
    enum Input {
        case ascii(UnsafeBufferPointer<UInt8>)
        case utf16([UInt16])

        var count: Int {
            switch self {
            case .ascii(let bytes): bytes.count
            case .utf16(let units): units.count
            }
        }

        subscript(_ index: Int) -> UInt16 {
            switch self {
            case .ascii(let bytes): UInt16(bytes[index])
            case .utf16(let units): units[index]
            }
        }

        func substring(_ range: Range<Int>) -> JSString {
            switch self {
            case .ascii(let bytes): JSString(String(decoding: bytes[range], as: UTF8.self))
            case .utf16(let units): JSString(utf16: units[range])
            }
        }
    }

    /// The working storage for one search. Failed attempts unwind to the initial state.
    private struct Machine {
        let program: JSRegExpProgram
        let input: Input
        let unicode: Bool
        var captures: [Int]
        var counters: [Int]
        var marks: [Int]
        var stack: [Choice] = []
        var executed = 0
        let tick: () throws -> Void

        func forward(at position: Int) -> (value: UInt32, length: Int)? {
            guard position < input.count else { return nil }
            let unit = input[position]
            if unicode, UTF16.isLeadSurrogate(unit), position + 1 < input.count,
                UTF16.isTrailSurrogate(input[position + 1])
            {
                return (0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(input[position + 1]) - 0xDC00), 2)
            }
            return (UInt32(unit), 1)
        }

        func backward(at position: Int) -> (value: UInt32, length: Int)? {
            guard position > 0 else { return nil }
            let unit = input[position - 1]
            if unicode, UTF16.isTrailSurrogate(unit), position > 1, UTF16.isLeadSurrogate(input[position - 2])
            {
                return (0x10000 + ((UInt32(input[position - 2]) - 0xD800) << 10) + (UInt32(unit) - 0xDC00), 2)
            }
            return (UInt32(unit), 1)
        }

        func read(_ position: Int, backward isBackward: Bool) -> (value: UInt32, length: Int)? {
            isBackward ? backward(at: position) : forward(at: position)
        }

        static func isLineTerminator(_ unit: UInt16) -> Bool {
            unit == 10 || unit == 13 || unit == 0x2028 || unit == 0x2029
        }

        func isWord(at position: Int, ignoreCase: Bool) -> Bool {
            guard position >= 0, position < input.count else { return false }
            let unit = UInt32(input[position])
            if JSRegExpClass.word.contains(unit) { return true }
            return ignoreCase && (unit == 0x17F || unit == 0x212A)
        }

        mutating func setCapture(_ slot: Int, _ value: Int) {
            stack.append(.capture(slot, captures[slot]))
            captures[slot] = value
        }

        mutating func accountForWork() throws {
            executed += 1
            if executed & 15 == 0 { try tick() }
        }

        mutating func foldedBackreference(
            _ range: Range<Int>,
            at position: Int,
            backward isBackward: Bool
        ) throws -> Int? {
            var capturePosition = isBackward ? range.upperBound : range.lowerBound
            var inputPosition = position
            while isBackward ? capturePosition > range.lowerBound : capturePosition < range.upperBound {
                try accountForWork()
                guard let captured = read(capturePosition, backward: isBackward),
                    let candidate = read(inputPosition, backward: isBackward),
                    JSRegExpProgram.canonicalize(captured.value, unicode: true)
                        == JSRegExpProgram.canonicalize(candidate.value, unicode: true)
                else { return nil }
                capturePosition += isBackward ? -captured.length : captured.length
                inputPosition += isBackward ? -candidate.length : candidate.length
            }
            return inputPosition
        }

        /// Undoes work down to the nearest choice point above `base`. Returns where to resume.
        mutating func backtrack(to base: Int) -> (pc: Int, position: Int)? {
            while stack.count > base {
                switch stack.removeLast() {
                case .branch(let pc, let position): return (pc, position)
                case .capture(let slot, let value): captures[slot] = value
                case .counter(let index, let value): counters[index] = value
                case .mark(let index, let value): marks[index] = value
                }
            }
            return nil
        }

        /// Runs from `start` until `accept`. Choice points below `base` belong to an enclosing run.
        mutating func run(from start: Int, at origin: Int) throws -> Int? {
            let base = stack.count
            var pc = start
            var position = origin
            while true {
                try accountForWork()
                var matched = true
                switch program.instructions[pc] {
                case .character(let expected, let ignoreCase, let isBackward):
                    if let (value, length) = read(position, backward: isBackward),
                        (ignoreCase ? JSRegExpProgram.canonicalize(value, unicode: unicode) : value)
                            == expected
                    {
                        position += isBackward ? -length : length
                        pc += 1
                    } else {
                        matched = false
                    }
                case .any(let dotAll, let isBackward):
                    if let (value, length) = read(position, backward: isBackward),
                        dotAll || value > 0xFFFF || !Machine.isLineTerminator(UInt16(value))
                    {
                        position += isBackward ? -length : length
                        pc += 1
                    } else {
                        matched = false
                    }
                case .set(let index, let negated, let ignoreCase, let isBackward):
                    if let (value, length) = read(position, backward: isBackward),
                        JSRegExpProgram.isMember(
                            value,
                            of: program.sets[index],
                            ignoreCase: ignoreCase,
                            flags: program.flags
                        )
                            != negated
                    {
                        position += isBackward ? -length : length
                        pc += 1
                    } else {
                        matched = false
                    }
                case .strings(let root, let ignoreCase, let isBackward):
                    var prefix = root
                    var cursor = position
                    matched = false
                    while let (value, length) = read(cursor, backward: isBackward) {
                        try accountForWork()
                        let key = ignoreCase ? JSRegExpProgram.canonicalize(value, unicode: true) : value
                        guard let next = program.prefixes[prefix].next[key] else { break }
                        prefix = next
                        cursor += isBackward ? -length : length
                        if program.prefixes[prefix].accepts {
                            // Prefer the longest match and retain shorter matches for backtracking.
                            if matched { stack.append(.branch(pc: pc + 1, position: position)) }
                            matched = true
                            position = cursor
                        }
                    }
                    pc += 1
                case .lineStart(let multiline):
                    matched = position == 0 || (multiline && Machine.isLineTerminator(input[position - 1]))
                    pc += 1
                case .lineEnd(let multiline):
                    matched =
                        position == input.count || (multiline && Machine.isLineTerminator(input[position]))
                    pc += 1
                case .wordBoundary(let negated, let ignoreCase):
                    let isBoundary =
                        isWord(at: position - 1, ignoreCase: ignoreCase)
                        != isWord(at: position, ignoreCase: ignoreCase)
                    matched = isBoundary != negated
                    pc += 1
                case .split(let first, let second):
                    stack.append(.branch(pc: second, position: position))
                    pc = first
                case .jump(let target): pc = target
                case .save(let slot):
                    // The outer match starts before all choice points and
                    // ends immediately before accept. No alternative can
                    // read either slot, so neither needs an undo record.
                    if slot < 2 {
                        captures[slot] = position
                    } else {
                        setCapture(slot, position)
                    }
                    pc += 1
                case .clear(let groups):
                    for slot in (groups.lowerBound * 2)..<(groups.upperBound * 2) {
                        try accountForWork()
                        if captures[slot] != -1 { setCapture(slot, -1) }
                    }
                    pc += 1
                case .counterStart(let counter):
                    stack.append(.counter(counter, counters[counter]))
                    counters[counter] = 0
                    pc += 1
                case .loop(let counter, let min, let max, let greedy, let exit):
                    let count = counters[counter]
                    if count < min {
                        pc += 1
                    } else if let max, count >= max {
                        pc = exit
                    } else if greedy {
                        stack.append(.branch(pc: exit, position: position))
                        pc += 1
                    } else {
                        stack.append(.branch(pc: pc + 1, position: position))
                        pc = exit
                    }
                case .mark(let mark):
                    stack.append(.mark(mark, marks[mark]))
                    marks[mark] = position
                    pc += 1
                case .next(let counter, let min, let mark, let head):
                    if counters[counter] >= min, marks[mark] == position {
                        matched = false
                    } else {
                        stack.append(.counter(counter, counters[counter]))
                        counters[counter] += 1
                        pc = head
                    }
                case .backreference(let groups, let ignoreCase, let isBackward):
                    var range: Range<Int>?
                    for group in groups where captures[group * 2] >= 0 && captures[group * 2 + 1] >= 0 {
                        range = captures[group * 2]..<captures[group * 2 + 1]
                        break
                    }
                    pc += 1
                    guard let range, !range.isEmpty else { break }
                    if unicode, ignoreCase {
                        guard let end = try foldedBackreference(range, at: position, backward: isBackward)
                        else {
                            matched = false
                            break
                        }
                        position = end
                    } else {
                        let start = isBackward ? position - range.count : position
                        guard start >= 0, start + range.count <= input.count else {
                            matched = false
                            break
                        }
                        for offset in 0..<range.count {
                            try accountForWork()
                            let left = UInt32(input[range.lowerBound + offset])
                            let right = UInt32(input[start + offset])
                            guard
                                left == right
                                    || (ignoreCase
                                        && JSRegExpProgram.canonicalize(left, unicode: unicode)
                                            == JSRegExpProgram.canonicalize(right, unicode: unicode))
                            else {
                                matched = false
                                break
                            }
                        }
                        if matched { position = isBackward ? start : start + range.count }
                    }
                case .look(let negated, let end):
                    let height = stack.count
                    let found = try run(from: pc + 1, at: position) != nil
                    if found, !negated {
                        // Keep the captures the assertion set, and drop its choice points.
                        var kept: [Choice] = []
                        for choice in stack[height...] {
                            if case .branch = choice { continue }
                            kept.append(choice)
                        }
                        stack.removeSubrange(height...)
                        stack.append(contentsOf: kept)
                    } else {
                        drain(to: height)
                    }
                    matched = found != negated
                    pc = end
                case .accept:
                    return position
                }
                if !matched {
                    guard let resume = backtrack(to: base) else { return nil }
                    (pc, position) = resume
                }
            }
        }

        /// Undoes everything above `height`, including choice points.
        mutating func drain(to height: Int) {
            while backtrack(to: height) != nil {}
        }
    }

    /// Each failed attempt has already popped its undo records. Reuse the working
    /// storage without clearing every capture for each possible start position.
    func firstMatch(in input: Input, from start: Int, tick: @escaping () throws -> Void) throws -> [Int]? {
        guard start <= input.count else { return nil }
        var machine = Machine(
            program: self,
            input: input,
            unicode: flags.isUnicode,
            captures: Array(repeating: -1, count: (groupCount + 1) * 2),
            counters: Array(repeating: 0, count: counters),
            marks: Array(repeating: -1, count: marks),
            tick: tick
        )
        var index = start
        // Every program starts by saving capture zero. If the next instruction
        // requires a literal, reject impossible starting positions before
        // pushing capture undo records. Keep the same work accounting.
        let literal: (value: UInt32, ignoreCase: Bool)?
        if case .character(let expected, let ignoreCase, false) = instructions[1] {
            literal = (expected, ignoreCase)
        } else {
            literal = nil
        }
        while true {
            // Short attempts can finish before the first periodic budget check.
            try tick()
            let next = machine.forward(at: index)
            if let literal, let next,
                (literal.ignoreCase ? Self.canonicalize(next.value, unicode: machine.unicode) : next.value)
                    != literal.value
            {
                try machine.accountForWork()  // save
                try machine.accountForWork()  // character
            } else if try machine.run(from: 0, at: index) != nil {
                return machine.captures
            }
            guard !flags.contains(.sticky), let next else { return nil }
            index += next.length
        }
    }
}
