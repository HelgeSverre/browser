import Foundation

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
    private let maximumInstructions: Int

    init(source: JSString, flags: JSRegExpFlags, limits: JSExecutionLimits = JSExecutionLimits()) throws {
        let maximumSourceLength = min(max(0, limits.maximumSourceLength), 1_000_000)
        let maximumTokens = min(max(0, limits.maximumTokens), 1_000_000)
        let maximumGroups = min(65_536, maximumSourceLength / 2, maximumTokens)
        maximumInstructions = min(1_000_000, max(64, maximumTokens * 8))
        let pattern = try JSRegExpParser.parse(
            source,
            flags: flags,
            maximumSourceLength: maximumSourceLength,
            maximumGroups: maximumGroups
        )
        self.flags = flags
        groupCount = pattern.groupCount
        groupNames = pattern.groupNames
        try append(.save(0))
        try compile(pattern.node, flags: flags, backward: false)
        try append(.save(1))
        try append(.accept)
    }

    // MARK: Compilation

    private mutating func append(_ instruction: Instruction) throws {
        guard instructions.count < maximumInstructions else {
            throw JSError.budgetExceeded("regular expression program is too large")
        }
        instructions.append(instruction)
    }

    private mutating func appendSet(_ members: JSRegExpClass) throws -> Int {
        guard sets.count < maximumInstructions else {
            throw JSError.budgetExceeded("regular expression program is too large")
        }
        sets.append(members)
        return sets.count - 1
    }

    private mutating func appendPrefix() throws -> Int {
        guard prefixes.count < maximumInstructions else {
            throw JSError.budgetExceeded("regular expression program is too large")
        }
        prefixes.append(Prefix())
        return prefixes.count - 1
    }

    private mutating func compile(_ node: JSRegExpNode, flags: JSRegExpFlags, backward: Bool) throws {
        let ignoreCase = flags.contains(.ignoreCase)
        switch node {
        case .empty: break
        case .character(let value):
            let stored = ignoreCase ? JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode) : value
            try append(.character(stored, ignoreCase: ignoreCase, backward: backward))
        case .any: try append(.any(dotAll: flags.contains(.dotAll), backward: backward))
        case .set(let members, let negated):
            let index = try appendSet(members)
            try append(.set(index, negated: negated, ignoreCase: ignoreCase, backward: backward))
        case .strings(let strings):
            let root = try appendPrefix()
            for string in strings where !string.isEmpty {
                var prefix = root
                for value in backward ? string.reversed() : string {
                    if let next = prefixes[prefix].next[value] {
                        prefix = next
                    } else {
                        let next = try appendPrefix()
                        prefixes[prefix].next[value] = next
                        prefix = next
                    }
                }
                prefixes[prefix].accepts = true
            }
            try append(.strings(root, ignoreCase: ignoreCase, backward: backward))
        case .sequence(let nodes):
            for node in backward ? nodes.reversed() : nodes {
                try compile(node, flags: flags, backward: backward)
            }
        case .alternation(let branches):
            var exits: [Int] = []
            for (position, branch) in branches.enumerated() {
                if position == branches.count - 1 {
                    try compile(branch, flags: flags, backward: backward)
                    break
                }
                let split = instructions.count
                try append(.split(split + 1, 0))
                try compile(branch, flags: flags, backward: backward)
                exits.append(instructions.count)
                try append(.jump(0))
                instructions[split] = .split(split + 1, instructions.count)
            }
            for exit in exits { instructions[exit] = .jump(instructions.count) }
        case .group(let inner, let index):
            try append(.save(backward ? index * 2 + 1 : index * 2))
            try compile(inner, flags: flags, backward: backward)
            try append(.save(backward ? index * 2 : index * 2 + 1))
        case .modifiers(let inner, let add, let remove):
            try compile(inner, flags: flags.union(add).subtracting(remove), backward: backward)
        case .quantified(let inner, let min, let max, let greedy, let groups):
            let counter = counters
            let mark = marks
            counters += 1
            marks += 1
            try append(.counterStart(counter))
            let head = instructions.count
            try append(.loop(counter: counter, min: min, max: max, greedy: greedy, exit: 0))
            try append(.mark(mark))
            if !groups.isEmpty { try append(.clear(groups)) }
            try compile(inner, flags: flags, backward: backward)
            try append(.next(counter: counter, min: min, mark: mark, head: head))
            instructions[head] = .loop(
                counter: counter,
                min: min,
                max: max,
                greedy: greedy,
                exit: instructions.count
            )
        case .lineStart: try append(.lineStart(multiline: flags.contains(.multiline)))
        case .lineEnd: try append(.lineEnd(multiline: flags.contains(.multiline)))
        case .wordBoundary(let negated):
            try append(.wordBoundary(negated: negated, ignoreCase: ignoreCase && flags.isUnicode))
        case .look(let inner, let behind, let negated):
            let start = instructions.count
            try append(.look(negated: negated, end: 0))
            try compile(inner, flags: flags, backward: behind)
            try append(.accept)
            instructions[start] = .look(negated: negated, end: instructions.count)
        case .backreference(let groups):
            try append(.backreference(groups, ignoreCase: ignoreCase, backward: backward))
        case .namedBackreference: break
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
        if value < 128, !flags.isUnicode, case .ranges = members {
            // Only the other case of an ASCII letter canonicalizes like it.
            let other =
                (65...90).contains(value) ? value + 32 : (97...122).contains(value) ? value - 32 : value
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

    /// The working storage for one search. Failed attempts unwind to the initial state.
    private struct Machine {
        let program: JSRegExpProgram
        let input: [UInt16]
        let unicode: Bool
        var captures: [Int]
        var counters: [Int]
        var marks: [Int]
        var stack: [Choice] = []
        var executed = 0
        let tick: () throws -> Void

        static let maximumStack = 1 << 20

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

        mutating func push(_ choice: Choice) throws {
            guard stack.count < Machine.maximumStack else {
                throw JSError.budgetExceeded("regular expression backtracking is too deep")
            }
            stack.append(choice)
        }

        mutating func push(contentsOf choices: [Choice]) throws {
            guard choices.count <= Machine.maximumStack - stack.count else {
                throw JSError.budgetExceeded("regular expression backtracking is too deep")
            }
            stack.append(contentsOf: choices)
        }

        mutating func setCapture(_ slot: Int, _ value: Int) throws {
            try push(.capture(slot, captures[slot]))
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
                            if matched { try push(.branch(pc: pc + 1, position: position)) }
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
                    try push(.branch(pc: second, position: position))
                    pc = first
                case .jump(let target): pc = target
                case .save(let slot):
                    try setCapture(slot, position)
                    pc += 1
                case .clear(let groups):
                    for slot in (groups.lowerBound * 2)..<(groups.upperBound * 2) {
                        try accountForWork()
                        if captures[slot] != -1 { try setCapture(slot, -1) }
                    }
                    pc += 1
                case .counterStart(let counter):
                    try push(.counter(counter, counters[counter]))
                    counters[counter] = 0
                    pc += 1
                case .loop(let counter, let min, let max, let greedy, let exit):
                    let count = counters[counter]
                    if count < min {
                        pc += 1
                    } else if let max, count >= max {
                        pc = exit
                    } else if greedy {
                        try push(.branch(pc: exit, position: position))
                        pc += 1
                    } else {
                        try push(.branch(pc: pc + 1, position: position))
                        pc = exit
                    }
                case .mark(let mark):
                    try push(.mark(mark, marks[mark]))
                    marks[mark] = position
                    pc += 1
                case .next(let counter, let min, let mark, let head):
                    if counters[counter] >= min, marks[mark] == position {
                        matched = false
                    } else {
                        try push(.counter(counter, counters[counter]))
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
                        try push(contentsOf: kept)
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
    func firstMatch(in input: [UInt16], from start: Int, tick: @escaping () throws -> Void) throws -> [Int]? {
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
        while true {
            // Short attempts can finish before the first periodic budget check.
            try tick()
            if try machine.run(from: 0, at: index) != nil { return machine.captures }
            guard !flags.contains(.sticky), let next = machine.forward(at: index) else { return nil }
            index += next.length
        }
    }
}
