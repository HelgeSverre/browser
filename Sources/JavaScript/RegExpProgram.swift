/// A whole-string Unicode Sets match for host APIs. Anchoring the compiled
/// program preserves the original pattern's syntax and capture numbering.
package struct JSWholePattern: Sendable {
    private let program: JSRegExpProgram

    package init(_ source: JSString) throws {
        program = try JSRegExpProgram(source: source, flags: [.unicodeSets, .sticky], requireEnd: true)
    }

    package func matches(_ input: JSString) throws -> Bool {
        let workspace = JSRegExpWorkspace()
        return try withExtendedLifetime(input) {
            try program.search(workspace.input(for: input), from: 0, sticky: true, workspace) { _ in
                try Task.checkCancellation()
            }
        }
    }
}

/// The instructions of a compiled pattern. Each is one word, and the words behind it are its operands.
///
/// A register is a capture offset, a counter or a remembered position. Targets are word offsets in the
/// code. An instruction ending in `Back` moves towards the start of the input, inside of a lookbehind.
enum JSRegExpOpcode: UInt8 {
    case accept
    /// `unit`: one code unit.
    case unit
    case unitBack
    /// `unit`, `unit`: a code unit that is one of the two.
    case either
    /// `count`, the code units.
    case text
    /// `set`.
    case set
    case setBack
    /// `node` of the trie, `folds`: the longest member first.
    case strings
    case stringsBack
    case lineStart
    case lineStartMultiline
    case lineEnd
    case lineEndMultiline
    /// `negated`, `folds`.
    case wordBoundary
    /// `first`, `second`, two unused words. Continues at the first target and keeps the second.
    case split
    /// `first`, `second`, `firstSet`, `secondSet`: a split that leaves out a target whose set does not
    /// have the next character.
    case choose
    /// `target`, further on in the code.
    case jump
    /// `target`, further back in the code.
    case `repeat`
    /// `register`.
    case save
    /// `register`, `end`: the captures from the first register up to `end` have no value.
    case clear
    /// `register`.
    case counterStart
    /// `counter`, `min`, `max` or -1, `greedy`, `exit`: the head of a counted loop. Its body follows.
    case loop
    /// `counter`, `min`, `mark` or -1, `head`: the end of an iteration of a counted loop.
    case next
    /// `register`: where an iteration began.
    case mark
    /// `register`: refuses an iteration that ends where it began.
    case progress
    /// `set`, `min`, `max` or -1. A repeated set, followed by a `runBack` that it skips. Nothing behind
    /// it can match earlier, so it keeps no choice.
    case runPossessive
    /// The same, with a choice for every number of repetitions that `runBack` gives back one by one.
    case runGreedy
    /// `followingSet` or -1.
    case runBack
    /// `set`, `min`, `max` or -1, followed by a `runMore` that takes one more.
    case runLazy
    /// `followingSet` or -1.
    case runMore
    /// `count`, `folds`, `isBackward`, the numbers of the groups.
    case backreference
    /// `negated`, `register`, `end`. The body follows and ends in `lookEnd`. The register keeps the
    /// height of the stack, and the next one the position.
    case look
    /// `negated`, `register`.
    case lookEnd
}

/// A compiled regular expression: a program for a backtracking machine that keeps its choices on an
/// explicit stack, so the depth of a match does not depend on the length of the input.
final class JSRegExpProgram: @unchecked Sendable {
    /// Nothing changes the memory while the program lives.
    let code: UnsafePointer<Int32>
    let sets: UnsafePointer<JSRegExpSet>
    /// The members of class strings. A node has the words `accepts` and `count`, then a character and
    /// the offset of a node for each child, sorted by character.
    let trie: UnsafePointer<Int32>
    let codeCount: Int
    let setCount: Int
    let trieCount: Int
    let estimatedByteSize: Int

    let registerCount: Int
    /// The number of capturing groups, not counting the whole match.
    let groupCount: Int
    let groupNames: [String?]
    /// Every name once, with the groups that have it, in the order of the first one.
    let namedGroups: [(name: JSString, groups: [Int])]
    let flags: JSRegExpFlags
    let isUnicode: Bool

    /// What the first character of a match can be. Nil if a match can start anywhere.
    let startSet: JSRegExpSet?
    /// The only character that a match can start with.
    let startByte: UInt8?
    /// Whether a match can only start where the input does.
    let isAnchored: Bool
    /// The set of a run at the start that takes all it can. If the rest of the pattern does not match
    /// behind it, no start inside of the run can match either.
    let startRun: JSRegExpSet?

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
        var compiler = JSRegExpCompiler(pattern, flags)
        do {
            try compiler.compile(requireEnd: requireEnd)
        } catch {
            compiler.releaseTables()
            throw error
        }
        func copy<Element>(_ values: [Element]) -> UnsafePointer<Element> {
            let memory = UnsafeMutableBufferPointer<Element>.allocate(capacity: max(values.count, 1))
            _ = memory.initialize(from: values)
            return UnsafePointer(memory.baseAddress!)
        }
        code = copy(compiler.code)
        sets = copy(compiler.sets)
        trie = copy(compiler.trie)
        codeCount = compiler.code.count
        setCount = compiler.sets.count
        trieCount = compiler.trie.count
        registerCount = compiler.registerCount
        groupCount = pattern.groupCount
        groupNames = pattern.groupNames
        self.flags = flags
        isUnicode = flags.isUnicode
        let start = compiler.analysis
        startSet = start.first.isEverything ? nil : start.first
        startByte = start.first.onlyMember
        isAnchored = start.isAnchored
        startRun = start.run.map { compiler.sets[$0] }

        var named: [(name: JSString, groups: [Int])] = []
        if !pattern.groupsByName.isEmpty {
            for (index, name) in pattern.groupNames.enumerated() {
                guard let name, let groups = pattern.groupsByName[name], groups.first == index else {
                    continue
                }
                named.append((JSString(name), groups))
            }
        }
        namedGroups = named

        var lookupTableCount = 0
        for set in compiler.sets where set.rest == .lookup { lookupTableCount += 1 }
        estimatedByteSize =
            compiler.code.count * MemoryLayout<Int32>.stride
            + compiler.sets.count * MemoryLayout<JSRegExpSet>.stride
            + compiler.trie.count * MemoryLayout<Int32>.stride
            + lookupTableCount * 512
            + pattern.groupNames.count * 16
            + named.count * 64
            + 128
    }

    deinit {
        for index in 0..<setCount { sets[index].table?.release() }
        code.deallocate()
        sets.deallocate()
        trie.deallocate()
    }
}

/// Turns the tree of a pattern into instructions.
struct JSRegExpCompiler {
    private(set) var code: [Int32] = []
    private(set) var sets: [JSRegExpSet] = []
    private(set) var trie: [Int32] = []
    private(set) var registerCount: Int
    private(set) var analysis = Analysis()
    /// The offset of every instruction.
    private var starts: [Int] = []
    private var hasBackreference = false
    /// What each group consumes, by its body.
    private var bodyWidths: [Width] = []
    /// The class that matches the same as each group, by its body.
    private var bodyClasses: [JSRegExpClass?] = []
    private let pattern: JSRegExpPattern
    private let flags: JSRegExpFlags

    /// What is known about a match before it is tried.
    struct Analysis {
        var first = JSRegExpSet.everything
        var isAnchored = false
        /// The index of a set.
        var run: Int?
    }

    init(_ pattern: JSRegExpPattern, _ flags: JSRegExpFlags) {
        self.pattern = pattern
        self.flags = flags
        registerCount = (pattern.groupCount + 1) * 2
    }

    func releaseTables() {
        for set in sets { set.table?.release() }
    }

    mutating func compile(requireEnd: Bool) throws {
        // The body of an inner group comes before those around it.
        for body in pattern.bodies {
            bodyWidths.append(width(of: body))
            bodyClasses.append(characters(of: body))
        }
        emit(.save, 0)
        try compileTree()
        if requireEnd { emit(.lineEnd) }
        emit(.save, 1)
        emit(.accept)
        optimize()
    }

    // MARK: Emitting

    private mutating func emit(_ opcode: JSRegExpOpcode, _ operands: Int...) {
        starts.append(code.count)
        code.append(Int32(opcode.rawValue))
        for operand in operands { code.append(Int32(truncatingIfNeeded: operand)) }
    }

    private mutating func patch(_ word: Int, _ value: Int) { code[word] = Int32(value) }

    private mutating func add(_ set: JSRegExpSet) -> Int {
        sets.append(set)
        return sets.count - 1
    }

    private mutating func addRegisters(_ count: Int) -> Int {
        registerCount += count
        return registerCount - count
    }

    /// Each task either emits an atom or finishes the instructions surrounding a child.
    private enum Task {
        case node(JSRegExpNode, JSRegExpFlags, backward: Bool)
        case sequence(ArraySlice<JSRegExpNode>, JSRegExpFlags, backward: Bool)
        case alternatives(ArraySlice<JSRegExpNode>, JSRegExpFlags, backward: Bool, previousSplit: Int?)
        case finishJump(Int)
        case save(Int)
        case finishLook(Int, negated: Bool, register: Int)
        case finishLoop(Loop)
    }

    private struct Loop {
        enum Form {
            /// The body runs at most once.
            case optional
            /// `split`, the body and a jump back.
            case star
            /// The body and a split back. The body always consumes a character.
            case plus
            case counted
        }

        let form: Form
        let head: Int
        let isGreedy: Bool
        let minimum: Int
        /// -1 without one.
        let counter: Int
        let mark: Int
    }

    private mutating func compileTree() throws {
        var pending: [Task] = [.node(pattern.node, flags, backward: false)]
        while let task = pending.popLast() {
            switch task {
            case .save(let register): emit(.save, register)
            case .finishLook(let start, let negated, let register):
                emit(.lookEnd, negated ? 1 : 0, register)
                patch(start + 3, code.count)
            case .finishLoop(let loop): finish(loop)
            case .finishJump(let jump): patch(jump + 1, code.count)
            case .sequence(var nodes, let flags, let backward):
                if !backward, !flags.contains(.ignoreCase), emitText(&nodes) {
                    if !nodes.isEmpty { pending.append(.sequence(nodes, flags, backward: false)) }
                    continue
                }
                // Keep only the unvisited slice on the work list, even for long literals.
                guard let next = backward ? nodes.popLast() : nodes.popFirst() else { continue }
                if !nodes.isEmpty { pending.append(.sequence(nodes, flags, backward: backward)) }
                pending.append(.node(next, flags, backward: backward))
            case .alternatives(let branches, let flags, let backward, let previousSplit):
                // A successful alternative skips the rest. A failed one resumes
                // immediately after that jump, at the next alternative.
                if let split = previousSplit {
                    pending.append(.finishJump(code.count))
                    emit(.jump, 0)
                    patch(split + 2, code.count)
                }
                guard let first = branches.first else { continue }
                if branches.count > 1 {
                    let split = emitSplit()
                    patch(split + 1, code.count)
                    pending.append(
                        .alternatives(branches.dropFirst(), flags, backward: backward, previousSplit: split)
                    )
                }
                pending.append(.node(first, flags, backward: backward))
            case .node(let node, let flags, let backward):
                try emit(node, flags: flags, backward: backward, pending: &pending)
            }
        }
    }

    /// Returns the offset of a split whose targets the caller sets.
    private mutating func emitSplit() -> Int {
        emit(.split, 0, 0, -1, -1)
        return code.count - 5
    }

    /// Whether a character is compared as code units, so that it needs no look at what surrounds it.
    private func isPlain(_ value: UInt32) -> Bool {
        !flags.isUnicode || !(0xD800...0xDFFF).contains(value)
    }

    /// Emits the characters at the start of a sequence as one instruction, if there are at least two.
    private mutating func emitText(_ nodes: inout ArraySlice<JSRegExpNode>) -> Bool {
        var end = nodes.startIndex
        while end < nodes.endIndex, case .character(let value) = nodes[end], isPlain(value) { end += 1 }
        guard end - nodes.startIndex > 1 else { return false }
        emit(.text, 0)
        let start = code.count
        for node in nodes[..<end] {
            guard case .character(let value) = node else { continue }
            if value > 0xFFFF {
                code.append(Int32(0xD800 + (value - 0x10000) >> 10))
                code.append(Int32(0xDC00 + (value - 0x10000) & 0x3FF))
            } else {
                code.append(Int32(value))
            }
        }
        patch(start - 1, code.count - start)
        nodes = nodes[end...]
        return true
    }

    /// The set of a node that matches one character. Nil for any other node.
    private func set(of node: JSRegExpNode, _ flags: JSRegExpFlags) -> JSRegExpSet? {
        let ignoreCase = flags.contains(.ignoreCase)
        switch node {
        case .character(let value):
            if ignoreCase {
                return JSRegExpSet(
                    canonical: JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode),
                    flags: self.flags
                )
            }
            return JSRegExpSet(.ranges([value...value]), negated: false, ignoreCase: false, flags: self.flags)
        case .any:
            if flags.contains(.dotAll) { return JSRegExpSet(low: .max, high: .max, rest: .all) }
            return JSRegExpSet(low: ~(1 << 10 | 1 << 13), high: .max, rest: .notLineEnd)
        case .set(let members, let negated):
            return JSRegExpSet(members, negated: negated, ignoreCase: ignoreCase, flags: self.flags)
        case .alternation, .group(.noncapturing, _):
            return characters(of: node).map {
                JSRegExpSet($0, negated: false, ignoreCase: ignoreCase, flags: self.flags)
            }
        default: return nil
        }
    }

    /// The class for a choice between single characters. The answers for the groups in a node are known.
    private func characters(of node: JSRegExpNode) -> JSRegExpClass? {
        switch node {
        case .character(let value): return .ranges([value...value])
        case .set(let members, negated: false): return members
        case .alternation(let branches):
            var members: [JSRegExpClass] = []
            for branch in branches {
                guard let characters = characters(of: branch) else { return nil }
                if case .union(let inner) = characters {
                    members += inner
                } else {
                    members.append(characters)
                }
            }
            return .union(members)
        case .group(.noncapturing, let body): return bodyClasses[body]
        default: return nil
        }
    }

    private mutating func emit(
        _ node: JSRegExpNode,
        flags: JSRegExpFlags,
        backward: Bool,
        pending: inout [Task]
    ) throws {
        let ignoreCase = flags.contains(.ignoreCase)
        switch node {
        case .empty: break
        case .character(let value):
            let canonical = ignoreCase ? JSRegExpProgram.canonicalize(value, unicode: flags.isUnicode) : value
            let isLetter = (65...90).contains(canonical) || (97...122).contains(canonical)
            if !ignoreCase && value <= 0xFFFF && isPlain(value) || ignoreCase && canonical < 128 && !isLetter
            {
                emit(backward ? .unitBack : .unit, Int(canonical))
            } else if ignoreCase, isLetter, !flags.isUnicode, !backward {
                emit(.either, Int(canonical), Int(canonical ^ 32))
            } else if let set = set(of: node, flags) {
                emit(backward ? .setBack : .set, add(set))
            }
        case .any, .set:
            if let set = set(of: node, flags) { emit(backward ? .setBack : .set, add(set)) }
        case .strings(let strings):
            let root = addTrie(strings, backward: backward)
            emit(backward ? .stringsBack : .strings, root, ignoreCase ? 1 : 0)
        case .sequence(let nodes): pending.append(.sequence(nodes[...], flags, backward: backward))
        case .alternation(let branches):
            if let set = set(of: node, flags) {
                emit(backward ? .setBack : .set, add(set))
                return
            }
            pending.append(.alternatives(branches[...], flags, backward: backward, previousSplit: nil))
        case .group(let group, let body):
            let inner = pattern.bodies[body]
            switch group {
            case .noncapturing: pending.append(.node(inner, flags, backward: backward))
            case .capture(let index):
                emit(.save, backward ? index * 2 + 1 : index * 2)
                pending.append(.save(backward ? index * 2 : index * 2 + 1))
                pending.append(.node(inner, flags, backward: backward))
            case .modifiers(let add, let remove):
                pending.append(.node(inner, flags.union(add).subtracting(remove), backward: backward))
            case .look(let behind, let negated):
                let register = addRegisters(2)
                pending.append(.finishLook(code.count, negated: negated, register: register))
                emit(.look, negated ? 1 : 0, register, 0)
                pending.append(.node(inner, flags, backward: behind))
            }
        case .quantified(let inner, let min, let max, let greedy, let groups):
            if !backward, max != 0, let set = set(of: inner, flags) {
                emit(greedy ? .runGreedy : .runLazy, add(set), min, max ?? -1)
                emit(greedy ? .runBack : .runMore, -1)
                return
            }
            begin(inner, min: min, max: max, greedy: greedy, groups: groups, pending: &pending)
            pending.append(.node(inner, flags, backward: backward))
        case .lineStart: emit(flags.contains(.multiline) ? .lineStartMultiline : .lineStart)
        case .lineEnd: emit(flags.contains(.multiline) ? .lineEndMultiline : .lineEnd)
        case .wordBoundary(let negated):
            emit(.wordBoundary, negated ? 1 : 0, ignoreCase && flags.isUnicode ? 1 : 0)
        case .backreference(let groups): emitBackreference(groups, ignoreCase, backward)
        case .namedBackreference(let name):
            guard let groups = pattern.groupsByName[name] else {
                throw JSSyntaxFailure("invalid regular expression: reference to a group that does not exist")
            }
            emitBackreference(groups, ignoreCase, backward)
        }
    }

    private mutating func emitBackreference(_ groups: [Int], _ ignoreCase: Bool, _ backward: Bool) {
        hasBackreference = true
        emit(.backreference, groups.count, ignoreCase ? 1 : 0, backward ? 1 : 0)
        code.append(contentsOf: groups.map(Int32.init))
    }

    // MARK: Loops

    private mutating func begin(
        _ inner: JSRegExpNode,
        min: Int,
        max: Int?,
        greedy: Bool,
        groups: Range<Int>,
        pending: inout [Task]
    ) {
        if max == 0 {
            pending.append(.finishJump(code.count))
            emit(.jump, 0)
            return
        }
        let width = width(of: inner)
        let canBeEmpty = width != .always
        // Each repetition of something that never moves on gives the same result.
        let (min, max) = width == .never && min > 0 ? (1, 1) : (min, max)
        let form: Loop.Form
        switch (min, max) {
        case (0, 1?): form = .optional
        case (0, nil): form = .star
        case (1, nil) where !canBeEmpty: form = .plus
        default: form = .counted
        }
        let counter = form == .counted ? addRegisters(1) : -1
        let mark = canBeEmpty ? addRegisters(1) : -1
        if form == .counted { emit(.counterStart, counter) }
        let head = code.count
        switch form {
        case .optional, .star: patch(emitSplit() + (greedy ? 1 : 2), code.count)
        case .plus: break
        case .counted: emit(.loop, counter, min, max ?? -1, greedy ? 1 : 0, 0)
        }
        if canBeEmpty { emit(.mark, mark) }
        if !groups.isEmpty { emit(.clear, groups.lowerBound * 2, groups.upperBound * 2) }
        pending.append(
            .finishLoop(
                Loop(form: form, head: head, isGreedy: greedy, minimum: min, counter: counter, mark: mark)
            )
        )
    }

    private mutating func finish(_ loop: Loop) {
        switch loop.form {
        case .optional, .star:
            if loop.mark >= 0 { emit(.progress, loop.mark) }
            if loop.form == .star { emit(.repeat, loop.head) }
            patch(loop.head + (loop.isGreedy ? 2 : 1), code.count)
        case .plus:
            let split = emitSplit()
            patch(split + (loop.isGreedy ? 1 : 2), loop.head)
            patch(split + (loop.isGreedy ? 2 : 1), code.count)
        case .counted:
            emit(.next, loop.counter, loop.minimum, loop.mark, loop.head)
            patch(loop.head + 5, code.count)
        }
    }

    /// Whether a match consumes characters.
    private enum Width {
        case never
        case sometimes
        case always
    }

    /// The answers for the groups in a node are known.
    private func width(of node: JSRegExpNode) -> Width {
        switch node {
        case .character, .any, .set, .strings: return .always
        case .empty, .lineStart, .lineEnd, .wordBoundary, .group(.look, _): return .never
        case .backreference, .namedBackreference: return .sometimes
        case .sequence(let nodes):
            var result = Width.never
            for node in nodes {
                switch width(of: node) {
                case .never: break
                case .sometimes: result = .sometimes
                case .always: return .always
                }
            }
            return result
        case .alternation(let branches):
            let widths = branches.map(width)
            return widths.dropFirst().allSatisfy { $0 == widths[0] } ? widths[0] : .sometimes
        case .group(_, let body): return bodyWidths[body]
        case .quantified(let inner, let min, let max, _, _):
            let inner = width(of: inner)
            if max == 0 || inner == .never { return .never }
            return min == 0 ? .sometimes : inner
        }
    }

    // MARK: Class strings

    /// Adds the nodes for a set of strings and returns the offset of the first. Strings share prefixes, so
    /// a failed match need not try every emoji of a property.
    private mutating func addTrie(_ strings: Set<[UInt32]>, backward: Bool) -> Int {
        var members = strings.filter { !$0.isEmpty }.map { backward ? $0.reversed() : $0 }
        members.sort { $0.lexicographicallyPrecedes($1) }
        let root = trie.count
        /// The members of a node, and the word that has to name it.
        var nodes: [(members: Range<Int>, depth: Int, reference: Int?)] = [(members.indices, 0, nil)]
        var next = 0
        while next < nodes.count {
            var (range, depth, reference) = nodes[next]
            next += 1
            if let reference { trie[reference] = Int32(trie.count) }
            // Only the first string can end here, because the others are longer.
            var accepts = false
            if let first = range.first, members[first].count == depth {
                accepts = true
                range.removeFirst()
            }
            let count = trie.count + 1
            trie += [accepts ? 1 : 0, 0]
            while let first = range.first {
                let value = members[first][depth]
                var end = first + 1
                while end < range.upperBound, members[end][depth] == value { end += 1 }
                trie[count] += 1
                trie += [Int32(value), 0]
                nodes.append((first..<end, depth + 1, trie.count - 1))
                range = end..<range.upperBound
            }
        }
        return root
    }

    // MARK: Optimizing

    /// What can come next at an instruction.
    private struct Continuation {
        /// The characters that let the program get past the instructions before the next character. More
        /// than those can be in the set, never fewer.
        var first = JSRegExpSet.everything
        /// Whether the program can only fail before it accepts, or before a look around ends.
        var succeeds = false
        var isAnchored = false
    }

    /// Finds out what can come next everywhere, and leaves out the choices that cannot succeed.
    private mutating func optimize() {
        // An empty entry, as one that is not known yet, allows everything.
        var known = [Continuation](repeating: Continuation(), count: code.count)
        // A jump back leads to instructions that the first pass has not seen.
        for _ in 0..<2 {
            for start in starts.reversed() { known[start] = continuation(at: start, known) }
        }
        analysis.first = known[0].first
        analysis.isAnchored = known[0].isAnchored
        for start in starts {
            switch opcode(at: start) {
            case .split:
                let first = known[target(start + 1)].first
                let second = known[target(start + 2)].first
                guard !first.isEverything || !second.isEverything else { continue }
                code[start] = Int32(JSRegExpOpcode.choose.rawValue)
                patch(start + 3, add(first.withoutTable))
                patch(start + 4, add(second.withoutTable))
            case .runGreedy, .runLazy:
                let next = known[start + 6]
                let isLazy = opcode(at: start) == .runLazy
                let isFixed = code[start + 2] == code[start + 3]
                if isFixed || !next.first.intersects(sets[target(start + 1)]) || !isLazy && next.succeeds {
                    code[start] = Int32(JSRegExpOpcode.runPossessive.rawValue)
                } else if !next.first.isEverything {
                    patch(start + 5, add(next.first.withoutTable))
                }
            default: break
            }
        }
        findStartRun()
    }

    private mutating func findStartRun() {
        guard !hasBackreference else { return }
        var start = 0
        while opcode(at: start) == .save { start += 2 }
        if opcode(at: start) == .runPossessive, code[start + 3] < 0 { analysis.run = target(start + 1) }
    }

    private func opcode(at start: Int) -> JSRegExpOpcode {
        JSRegExpOpcode(rawValue: UInt8(code[start])).unsafelyUnwrapped
    }

    private func target(_ word: Int) -> Int { Int(code[word]) }

    /// What can come next at `start`, from what can come next at the instructions that follow it.
    private func continuation(at start: Int, _ known: [Continuation]) -> Continuation {
        func one(_ values: Int32...) -> Continuation {
            var set = JSRegExpSet()
            for value in values {
                if value < 128 { set.insert(UInt32(value)) } else { set.rest = .all }
            }
            return Continuation(first: set)
        }
        /// The instruction reads no character itself.
        func through(_ next: Int) -> Continuation { known[next] }
        func union(_ left: Int, _ right: Int) -> Continuation {
            Continuation(
                first: known[left].first.union(known[right].first),
                succeeds: known[left].succeeds && known[right].succeeds,
                isAnchored: known[left].isAnchored && known[right].isAnchored
            )
        }
        switch opcode(at: start) {
        case .accept: return Continuation(succeeds: true)
        case .lookEnd: return Continuation(succeeds: true)
        case .unit: return one(code[start + 1])
        case .either: return one(code[start + 1], code[start + 2])
        case .text: return one(code[start + 2])
        case .set: return Continuation(first: sets[target(start + 1)].withoutTable)
        case .unitBack, .setBack, .strings, .stringsBack, .backreference: return Continuation()
        case .lineStart:
            var next = through(start + 1)
            next.succeeds = false
            next.isAnchored = true
            return next
        case .lineStartMultiline:
            var next = through(start + 1)
            next.succeeds = false
            return next
        case .lineEnd, .lineEndMultiline:
            let next = known[start + 1].first
            var set = JSRegExpSet(atEnd: next.atEnd)
            if opcode(at: start) == .lineEndMultiline {
                set.low = next.low & (1 << 10 | 1 << 13)
                set.rest = next.rest == .none ? .none : .all
            }
            return Continuation(first: set)
        case .wordBoundary:
            var next = through(start + 3)
            next.succeeds = false
            return next
        case .split, .choose: return union(target(start + 1), target(start + 2))
        case .jump, .repeat: return through(target(start + 1))
        case .save, .counterStart, .mark: return through(start + 2)
        case .clear: return through(start + 3)
        case .progress:
            var next = through(start + 2)
            next.succeeds = false
            return next
        case .loop:
            var next = union(start + 6, target(start + 5))
            next.succeeds = false
            return next
        case .next:
            var next = through(target(start + 4))
            next.succeeds = false
            return next
        case .runGreedy, .runLazy, .runPossessive:
            var next = Continuation(first: sets[target(start + 1)].withoutTable)
            if code[start + 2] == 0 {
                next.first = next.first.union(known[start + 6].first)
                next.succeeds = known[start + 6].succeeds
            }
            return next
        case .runBack, .runMore: return through(start + 2)
        case .look:
            var next = through(target(start + 3))
            next.succeeds = false
            return next
        }
    }
}

extension JSRegExpSet {
    /// A set with at least the same characters that asks no table.
    fileprivate var withoutTable: JSRegExpSet {
        JSRegExpSet(low: low, high: high, rest: rest == .none ? .none : .all, atEnd: atEnd)
    }
}
