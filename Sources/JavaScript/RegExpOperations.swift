/// Bounded per-interpreter LRU cache of compiled regular expression programs.
/// Keyed by exact source pattern, canonical flags, and compilation limits.
final class JSRegExpProgramCache {
    static let defaultMaximumEntries = 256
    static let defaultMaximumBytes = 1 * 1024 * 1024

    struct Key: Hashable {
        let source: JSString
        let flags: JSRegExpFlags
        let maximumSourceLength: Int
        let maximumTokens: Int
    }

    private struct Slot {
        var key: Key
        var program: JSRegExpProgram?
        var byteCost: Int
        var previous: Int
        var next: Int
    }

    let maximumEntries: Int
    let maximumBytes: Int
    private var indexByKey: [Key: Int] = [:]
    private var slots: [Slot] = []
    private var freeList: [Int] = []
    private var head = -1
    private var tail = -1
    private(set) var totalBytes = 0
    private(set) var hitCount = 0
    private(set) var missCount = 0
    private(set) var evictionCount = 0

    var count: Int { indexByKey.count }

    init(
        maximumEntries: Int = defaultMaximumEntries,
        maximumBytes: Int = defaultMaximumBytes
    ) {
        self.maximumEntries = maximumEntries
        self.maximumBytes = maximumBytes
    }

    func get(_ key: Key) -> JSRegExpProgram? {
        guard let index = indexByKey[key], let program = slots[index].program else {
            missCount += 1
            return nil
        }
        hitCount += 1
        moveToHead(index)
        return program
    }

    func insert(_ key: Key, program: JSRegExpProgram) {
        guard maximumEntries > 0, maximumBytes > 0 else { return }
        let byteCost = program.estimatedByteSize + key.source.byteCount + 64
        if byteCost > maximumBytes { return }

        if let existing = indexByKey[key] {
            totalBytes -= slots[existing].byteCost
            slots[existing].program = program
            slots[existing].byteCost = byteCost
            totalBytes += byteCost
            moveToHead(existing)
            evictIfNeeded()
            return
        }

        evictFor(incomingBytes: byteCost)
        let index: Int
        if let reused = freeList.popLast() {
            index = reused
            slots[index] = Slot(key: key, program: program, byteCost: byteCost, previous: -1, next: head)
        } else {
            index = slots.count
            slots.append(Slot(key: key, program: program, byteCost: byteCost, previous: -1, next: head))
        }
        if head != -1 { slots[head].previous = index }
        head = index
        if tail == -1 { tail = index }
        indexByKey[key] = index
        totalBytes += byteCost
    }

    func release() {
        indexByKey.removeAll()
        slots.removeAll()
        freeList.removeAll()
        head = -1
        tail = -1
        totalBytes = 0
    }

    private func moveToHead(_ index: Int) {
        guard index != head else { return }
        let previous = slots[index].previous
        let next = slots[index].next
        if previous != -1 { slots[previous].next = next }
        if next != -1 { slots[next].previous = previous } else { tail = previous }
        slots[index].previous = -1
        slots[index].next = head
        if head != -1 { slots[head].previous = index }
        head = index
    }

    private func evictFor(incomingBytes: Int) {
        while tail != -1 && (indexByKey.count >= maximumEntries || totalBytes + incomingBytes > maximumBytes)
        {
            evictTail()
        }
    }

    private func evictIfNeeded() {
        while tail != -1 && (indexByKey.count > maximumEntries || totalBytes > maximumBytes) {
            evictTail()
        }
    }

    private func evictTail() {
        let victim = tail
        guard victim != -1 else { return }
        let previous = slots[victim].previous
        if previous != -1 { slots[previous].next = -1 } else { head = -1 }
        tail = previous
        indexByKey.removeValue(forKey: slots[victim].key)
        totalBytes -= slots[victim].byteCost
        slots[victim].program = nil
        slots[victim].previous = -1
        slots[victim].next = -1
        freeList.append(victim)
        evictionCount += 1
    }
}

/// What the operations on regular expressions use of their realm, so that they can carry out several
/// steps of the specification at once while script has changed none of the properties involved.
final class JSRegExpIntrinsics {
    private var methods: JSPropertyGuard?
    private var species: JSPropertyGuard?
    /// The shape of an object that `RegExp` has made and that has no other own property than `lastIndex`.
    private(set) var objectShapeID: UInt32 = 0
    /// The shape of an ordinary match result array (`index`, `input`, `groups`).
    private(set) var matchResultShapeID: UInt32 = 0
    private(set) var stringMatch: JSObject?
    private(set) var exec: JSObject?
    private(set) var iteratorPrototype: JSObject?
    private(set) var iteratorNext: JSObject?
    private var workspace = JSRegExpWorkspace()
    /// The shape of the `groups` object of the pattern that made the last one.
    private var groups: (program: JSRegExpProgram, shape: Unmanaged<JSShape>, generation: UInt32)?
    let programCache = JSRegExpProgramCache()

    func compile(
        _ source: JSString,
        flags: JSRegExpFlags,
        limits: JSExecutionLimits
    ) throws -> JSRegExpProgram {
        let key = JSRegExpProgramCache.Key(
            source: source,
            flags: flags,
            maximumSourceLength: limits.maximumSourceLength,
            maximumTokens: limits.maximumTokens
        )
        if let cached = programCache.get(key) { return cached }
        let program = try JSRegExpProgram(source: source, flags: flags, limits: limits)
        programCache.insert(key, program: program)
        return program
    }

    /// Notes the functions of a realm that has all of them, before any script runs.
    func install(prototype: JSObject, constructor: JSObject, stringMatch: JSObject, _ realm: JSRealm) {
        let symbols = JSWellKnownSymbols.shared
        methods = JSPropertyGuard(
            prototype,
            [
                "exec", "flags", "hasIndices", "global", "ignoreCase", "multiline", "dotAll", "unicode",
                "unicodeSets", "sticky", "constructor", .symbol(symbols.match), .symbol(symbols.matchAll),
                .symbol(symbols.replace), .symbol(symbols.search), .symbol(symbols.split),
            ]
        )
        species = JSPropertyGuard(constructor, [.symbol(symbols.species)])
        if case .data(.object(let function)) = prototype.ownProperty("exec")?.slot { exec = function }
        self.stringMatch = stringMatch
        objectShapeID = realm.shapes.regExp.id
        matchResultShapeID = realm.shapes.matchResult.id
    }

    func setIterator(prototype: JSObject, next: JSObject) {
        iteratorPrototype = prototype
        iteratorNext = next
    }

    /// Lets go of everything that the realm owns.
    func release() {
        methods = nil
        species = nil
        exec = nil
        stringMatch = nil
        iteratorPrototype = nil
        iteratorNext = nil
        groups = nil
        programCache.release()
        workspace = JSRegExpWorkspace()
        objectShapeID = 0
        matchResultShapeID = 0
    }

    /// Whether `exec` of the prototype is the one of the realm.
    @inline(__always)
    var execIsIntact: Bool { methods?.holds(1) ?? false }

    /// Whether the methods and accessors of the prototype are those of the realm.
    @inline(__always)
    var methodsAreIntact: Bool { methods?.holds() ?? false }

    /// Whether the methods would make other patterns with the constructor of the realm.
    @inline(__always)
    var speciesIsIntact: Bool { species?.holds() ?? false }

    /// The workspace, unless a search that contains this one uses it. The caller gives it back.
    @inline(__always)
    func takeWorkspace() -> JSRegExpWorkspace {
        if workspace.isInUse { return JSRegExpWorkspace() }
        workspace.isInUse = true
        return workspace
    }

    @inline(__always)
    func giveBack(_ used: JSRegExpWorkspace) {
        used.trim()
        used.isInUse = false
    }

    /// The shape of an object with a property for every name of a group, or nil if the names need a
    /// dictionary.
    func groupsShape(of program: JSRegExpProgram, in shapes: JSShapeTable) -> JSShape? {
        if let groups, groups.program === program, groups.generation == shapes.generation.pointee {
            return groups.shape.takeUnretainedValue()
        }
        var shape = shapes.root(.ordinary)
        for (name, _) in program.namedGroups {
            guard let next = shapes.child(of: shape, .add(.string(name), .plain)) else { return nil }
            shape = next
        }
        // Making the shapes can free others, so the number is read afterwards. At 0 nothing is kept.
        let generation = shapes.generation.pointee
        groups = generation == 0 ? nil : (program, .passUnretained(shape), generation)
        return shape
    }
}

extension JSInterpreter {
    // MARK: Unchanged patterns

    /// The pattern of an object that has no own property but a `lastIndex` that is a number, and that
    /// inherits from the prototype of this realm. Reading and writing its `lastIndex` runs no script.
    @inline(__always)
    func plainPattern(_ object: JSObject) -> JSRegExpState? {
        guard object.shapeID == regExpIntrinsics.objectShapeID, object.shapeID != 0,
            object.prototypeRef?.toOpaque() == Unmanaged.passUnretained(regExpPrototype).toOpaque(),
            object.cachedStorage(at: 0).isNumber
        else { return nil }
        return object.regExp
    }

    /// The pattern of such an object while its methods are those of the realm, too. Then an operation is
    /// carried out without looking up the properties that the specification has it read.
    func intactPattern(_ value: JSValue, needsSpecies: Bool = false) -> JSRegExpState? {
        guard case .object(let object) = value, let state = plainPattern(object),
            regExpIntrinsics.methodsAreIntact, !needsSpecies || regExpIntrinsics.speciesIsIntact
        else { return nil }
        return state
    }

    /// `lastIndex` of a plain pattern object, as a position that may lie past the end of any string.
    @inline(__always)
    private func plainLastIndex(_ object: JSObject) -> Int {
        let index = object.cachedStorage(at: 0).number
        return index > 0 ? Int(min(index, Double(Int.max / 2))) : 0
    }

    @inline(__always)
    private func setPlainLastIndex(_ object: JSObject, _ index: Int) {
        // A number replaces a number, so that nothing is released.
        object.cachedStorage(at: 0).initialize(to: .number(Double(index)))
    }

    /// `ToLength` of a `lastIndex` value, as a position that may lie past the end of any string.
    func lastIndex(of object: JSObject) throws -> Int {
        Int(min(try toLength(try get(object, "lastIndex")), Double(Int.max / 2)))
    }

    // MARK: Searching

    /// Calls `body` with a workspace and the code units of a text.
    @inline(__always)
    private func withRegExpInput<Result>(
        _ text: JSString,
        _ body: (JSRegExpWorkspace, JSTextView) throws -> Result
    ) throws -> Result {
        let workspace = regExpIntrinsics.takeWorkspace()
        defer { regExpIntrinsics.giveBack(workspace) }
        return try withExtendedLifetime(text) { try body(workspace, workspace.input(for: text)) }
    }

    @inline(__always)
    private func find(
        _ program: JSRegExpProgram,
        _ input: JSTextView,
        from index: Int,
        sticky: Bool,
        _ workspace: JSRegExpWorkspace
    ) throws -> Bool {
        try program.search(input, from: index, sticky: sticky, workspace) { try self.step(count: $0) }
    }

    /// Finds the next match, moves `lastIndex` and remembers the match for `RegExp.$1` and its siblings.
    @inline(__always)
    private func findNext(
        _ object: JSObject?,
        isPlain: Bool = true,
        _ state: JSRegExpState,
        _ text: JSString,
        _ input: JSTextView,
        from index: Int,
        _ workspace: JSRegExpWorkspace
    ) throws -> Bool {
        let program = state.program
        let flags = program.flags
        let isSticky = flags.contains(.sticky)
        let movesIndex = isSticky || flags.contains(.global)
        let isFound = try find(
            program,
            input,
            from: movesIndex ? index : 0,
            sticky: isSticky,
            workspace
        )
        if movesIndex, let object {
            let index = isFound ? workspace.registers[1] : 0
            if isPlain {
                setPlainLastIndex(object, index)
            } else {
                try setOrThrow(object, "lastIndex", .number(Double(index)))
            }
        }
        if isFound, object == nil || object?.realm === realm {
            noteMatch(program, recordsLegacyMatch: state.recordsLegacyMatch, text, workspace)
        }
        return isFound
    }

    @inline(__always)
    private func noteMatch(
        _ program: JSRegExpProgram,
        recordsLegacyMatch: Bool,
        _ text: JSString,
        _ workspace: JSRegExpWorkspace
    ) {
        legacyMatch.record(
            text,
            workspace.registers,
            count: (program.groupCount + 1) * 2,
            isAvailable: recordsLegacyMatch
        )
    }

    @inline(__always)
    private func noteMatch(_ state: JSRegExpState, _ text: JSString, _ workspace: JSRegExpWorkspace) {
        noteMatch(state.program, recordsLegacyMatch: state.recordsLegacyMatch, text, workspace)
    }

    /// `RegExpBuiltinExec`.
    func builtinExec(_ object: JSObject, _ state: JSRegExpState, _ text: JSString) throws -> JSValue {
        let isPlain = plainPattern(object) != nil
        let index = isPlain ? plainLastIndex(object) : try lastIndex(of: object)
        return try withRegExpInput(text) { workspace, input in
            guard try findNext(object, isPlain: isPlain, state, text, input, from: index, workspace) else {
                return .null
            }
            return .object(try makeMatch(state.program, text, input, workspace.registers))
        }
    }

    /// Whether `RegExpBuiltinExec` finds a match, which a plain pattern object tells without its result.
    func builtinTest(_ object: JSObject, _ text: JSString) throws -> Bool? {
        guard let state = plainPattern(object), regExpIntrinsics.execIsIntact else { return nil }
        let index = plainLastIndex(object)
        return try withRegExpInput(text) { workspace, input in
            try findNext(object, state, text, input, from: index, workspace)
        }
    }

    /// The receiver is already a primitive and the literal cannot escape
    /// through any user code. Its initial lastIndex is zero.
    func matchLiteral(_ function: JSValue, _ receiver: JSValue, _ argument: JSExpression) throws -> JSValue? {
        guard case .regExp(let state) = argument, case .string(let text) = receiver,
            case .object(let method) = function, method === regExpIntrinsics.stringMatch,
            regExpIntrinsics.methodsAreIntact
        else { return nil }
        try step()  // evaluation of the literal
        if !state.isCompiled { try compileRegExpLiteral(state) }
        return try match(nil, state, text)
    }

    // MARK: Results

    /// The array that `exec` returns.
    private func makeMatch(
        _ program: JSRegExpProgram,
        _ text: JSString,
        _ input: JSTextView,
        _ captures: UnsafePointer<Int>
    ) throws -> JSObject {
        let count = program.groupCount + 1
        // An array of the realm's pool, which a dropped result goes back to.
        let result = makeArray()
        withUnsafeTemporaryAllocation(of: JSValue.self, capacity: 3) { fields in
            fields.initializeElement(at: 0, to: .number(Double(captures[0])))
            fields.initializeElement(at: 1, to: .string(text))
            fields.initializeElement(at: 2, to: .undefined)
            result.initializeStored(realm.shapes.matchResult, fields)
            _ = fields.deinitialize()
        }
        if count == 1 {
            result.appendElement(capture(0, input, captures))
        } else {
            result.addElements(count) { capture($0, input, captures) }
        }
        if !program.namedGroups.isEmpty {
            result.replaceCachedData(
                at: 2,
                of: "groups",
                .object(try makeGroups(program) { result.elements[$0] })
            )
        }
        if program.flags.contains(.hasIndices) {
            let pairs = (0..<count).map { group -> JSValue in
                let (start, end) = (captures[group * 2], captures[group * 2 + 1])
                guard start >= 0, end >= 0 else { return .undefined }
                return .object(makeArray([.number(Double(start)), .number(Double(end))]))
            }
            let indices = makeArray(pairs)
            let groups: JSValue =
                program.namedGroups.isEmpty ? .undefined : .object(try makeGroups(program) { pairs[$0] })
            try createDataProperty(indices, "groups", groups)
            try createDataProperty(result, "indices", .object(indices))
        }
        return result
    }

    @inline(__always)
    private func capture(_ group: Int, _ input: JSTextView, _ captures: UnsafePointer<Int>) -> JSValue {
        let (start, end) = (captures[group * 2], captures[group * 2 + 1])
        return start >= 0 && end >= 0 ? .string(input.substring(start, end)) : .undefined
    }

    /// The value of a name. If several groups share it, that is the one that took part in the match.
    private static func value(of groups: [Int], _ capture: (Int) -> JSValue) -> JSValue {
        for group in groups {
            let value = capture(group)
            if case .undefined = value { continue }
            return value
        }
        return .undefined
    }

    /// The object with the value of every named group.
    private func makeGroups(_ program: JSRegExpProgram, _ capture: (Int) -> JSValue) throws -> JSObject {
        let names = program.namedGroups
        guard let shape = regExpIntrinsics.groupsShape(of: program, in: realm.shapes) else {
            let object = makeObject(prototype: nil)
            for (name, groups) in names {
                try createDataProperty(object, .string(name), Self.value(of: groups, capture))
            }
            return object
        }
        let object = makeObject(prototype: nil)
        withUnsafeTemporaryAllocation(of: JSValue.self, capacity: names.count) { values in
            for index in 0..<names.count {
                values.initializeElement(at: index, to: Self.value(of: names[index].groups, capture))
            }
            object.initializeStored(shape, values)
            _ = values.deinitialize()
        }
        return object
    }

    // MARK: Operations on intact patterns

    /// `RegExp.prototype[Symbol.match]`. Without an object, the pattern is that of a literal.
    func match(_ object: JSObject?, _ state: JSRegExpState, _ text: JSString) throws -> JSValue {
        let flags = state.program.flags
        guard flags.contains(.global) else {
            let index = object.map { plainLastIndex($0) } ?? 0
            return try withRegExpInput(text) { workspace, input in
                guard try findNext(object, state, text, input, from: index, workspace) else { return .null }
                return .object(try makeMatch(state.program, text, input, workspace.registers))
            }
        }
        if let object { setPlainLastIndex(object, 0) }
        var matches: [JSValue] = []
        try withRegExpInput(text) { workspace, input in
            try forEachMatch(state, text, input, workspace) { captures in
                matches.append(.string(input.substring(captures[0], captures[1])))
            }
        }
        return matches.isEmpty ? .null : .object(makeArray(matches))
    }

    /// Calls `body` with the captures of every match of a global pattern.
    @inline(__always)
    private func forEachMatch(
        _ state: JSRegExpState,
        _ text: JSString,
        _ input: JSTextView,
        _ workspace: JSRegExpWorkspace,
        _ body: (UnsafeMutablePointer<Int>) throws -> Void
    ) throws {
        let program = state.program
        let isSticky = program.flags.contains(.sticky)
        var index = 0
        while try find(program, input, from: index, sticky: isSticky, workspace) {
            let captures = workspace.registers
            noteMatch(state, text, workspace)
            try body(captures)
            index = captures[1]
            if index == captures[0] { index = input.index(after: index, isUnicode: program.isUnicode) }
        }
    }

    /// The iterator of `RegExp.prototype[Symbol.matchAll]`, which matches with a copy of the object.
    func matchAll(
        _ object: JSObject,
        _ state: JSRegExpState,
        _ text: JSString,
        _ prototype: JSObject
    ) -> JSObject {
        let matcher = makeRegExp(state.recordingLegacyMatch)
        let raw = object.cachedStorage(at: 0).number
        let clamped = raw > 0 ? min(raw.rounded(.towardZero), 9_007_199_254_740_991.0) : 0
        matcher.cachedStorage(at: 0).initialize(to: .number(clamped))
        let iterator = makeObject(prototype: prototype)
        iterator.regExpIteration = JSRegExpIteration(
            matcher: matcher,
            text: text,
            isGlobal: state.program.flags.contains(.global),
            isUnicode: state.program.isUnicode
        )
        return iterator
    }

    /// The next match of an iterator whose pattern object is plain, optionally reusing a uniquely
    /// owned single-capture match result array in place.
    func nextMatch(
        _ iteration: JSRegExpIteration,
        _ state: JSRegExpState,
        reusing reuse: UnsafeMutablePointer<JSValue>? = nil
    ) throws -> JSIterationStep {
        let object = iteration.matcher
        let index = plainLastIndex(object)
        return try withRegExpInput(iteration.text) { workspace, input -> JSIterationStep in
            guard try findNext(object, state, iteration.text, input, from: index, workspace) else {
                return .done
            }
            let captures = workspace.registers
            if iteration.isGlobal, captures[0] == captures[1] {
                let next = input.index(after: captures[1], isUnicode: iteration.isUnicode)
                setPlainLastIndex(object, next)
            }
            let program = state.program
            if let reuse, program.groupCount == 0, program.namedGroups.isEmpty,
                !program.flags.contains(.hasIndices), let reusable = reusableMatchResult(reuse)
            {
                reusable.cachedStorage(at: 0).store(.number(Double(captures[0])))
                let inputSlot = reusable.cachedStorage(at: 1)
                var textValue = JSValue.string(iteration.text)
                let sameText = withUnsafePointer(to: &textValue) { ptr in
                    let a = inputSlot.words.pointee
                    let b = ptr.words.pointee
                    return a.tag == b.tag && a.high == b.high && a.upper == b.upper
                        && a.payload.bitPattern == b.payload.bitPattern
                }
                if !sameText { inputSlot.store(textValue) }
                reusable.elements.mutableBuffer.baseAddress.unsafelyUnwrapped.store(
                    capture(0, input, captures)
                )
                return .reused
            }
            return .value(.object(try makeMatch(program, iteration.text, input, captures)))
        }
    }

    @inline(__always)
    private func reusableMatchResult(_ reuse: UnsafeMutablePointer<JSValue>) -> JSObject? {
        guard reuse.isObject else { return nil }
        let ref = reuse.knownObject
        guard ref.isOnlyReference else { return nil }
        let expectedShape = regExpIntrinsics.matchResultShapeID
        guard expectedShape != 0 else { return nil }
        return ref._withUnsafeGuaranteedRef { object in
            guard object.kind == .array, !object.isProxy, !object.isWeakKey,
                object.shapeID == expectedShape,
                object.prototypeRef?.toOpaque() == Unmanaged.passUnretained(arrayPrototype).toOpaque(),
                object.elements.isComplete, object.elements.count == 1,
                object.arrayLength == 1
            else { return nil }
            return object
        }
    }

    /// `RegExp.prototype[Symbol.search]`.
    func search(_ state: JSRegExpState, _ text: JSString) throws -> JSValue {
        try withRegExpInput(text) { workspace, input in
            let isSticky = state.program.flags.contains(.sticky)
            guard try find(state.program, input, from: 0, sticky: isSticky, workspace) else {
                return .number(-1)
            }
            noteMatch(state, text, workspace)
            return .number(Double(workspace.registers[0]))
        }
    }

    /// `RegExp.prototype[Symbol.split]`.
    ///
    /// The specification tries a sticky copy of the pattern at one index after the other, which finds the
    /// same matches as a search.
    func split(_ state: JSRegExpState, _ text: JSString, limit: UInt32) throws -> JSValue {
        guard limit > 0 else { return .object(makeArray()) }
        let state = state.recordingLegacyMatch
        let program = state.program
        var parts: [JSValue] = []
        try withRegExpInput(text) { workspace, input in
            guard input.count > 0 else {
                if try find(program, input, from: 0, sticky: true, workspace) {
                    noteMatch(state, text, workspace)
                } else {
                    parts.append(.string(text))
                }
                return
            }
            var start = 0
            var index = 0
            while index < input.count, try find(program, input, from: index, sticky: false, workspace) {
                let captures = workspace.registers
                guard captures[0] < input.count else { break }
                noteMatch(state, text, workspace)
                guard captures[1] != start else {
                    index = input.index(after: captures[0], isUnicode: program.isUnicode)
                    continue
                }
                parts.append(.string(input.substring(start, captures[0])))
                if parts.count == limit { return }
                start = captures[1]
                index = start
                if program.groupCount > 0 {
                    for group in 1...program.groupCount {
                        parts.append(capture(group, input, captures))
                        if parts.count == limit { return }
                    }
                }
            }
            parts.append(.string(input.substring(start, input.count)))
        }
        return .object(makeArray(parts))
    }

    /// `RegExp.prototype[Symbol.replace]` with a function or a string.
    func replace(
        _ object: JSObject,
        _ state: JSRegExpState,
        _ text: JSString,
        with replacement: JSValue
    ) throws -> JSValue {
        let program = state.program
        let isGlobal = program.flags.contains(.global)
        let index = plainLastIndex(object)
        return try withRegExpInput(text) { workspace, input in
            var output = JSTextBuffer()
            var end = 0
            if case .string(let template) = replacement {
                let template = JSReplacementTemplate(template)
                func append(_ captures: UnsafePointer<Int>) throws {
                    output.append(input, from: end, to: captures[0])
                    guard template.append(to: &output, input, captures, program) else {
                        throw JSError.range("invalid string length")
                    }
                    try checkLength(output.byteCount)
                    end = captures[1]
                }
                if isGlobal {
                    try forEachMatch(state, text, input, workspace) { try append($0) }
                    setPlainLastIndex(object, 0)
                } else if try findNext(object, state, text, input, from: index, workspace) {
                    try append(workspace.registers)
                }
            } else {
                // The function runs after every match has been found, and it can use the pattern.
                let stride = (program.groupCount + 1) * 2
                var offsets: [Int] = []
                swap(&offsets, &workspace.offsets)
                defer {
                    offsets.removeAll(keepingCapacity: true)
                    swap(&offsets, &workspace.offsets)
                }
                if isGlobal {
                    try forEachMatch(state, text, input, workspace) {
                        offsets.append(contentsOf: UnsafeBufferPointer(start: $0, count: stride))
                    }
                    setPlainLastIndex(object, 0)
                } else if try findNext(object, state, text, input, from: index, workspace) {
                    offsets.append(contentsOf: UnsafeBufferPointer(start: workspace.registers, count: stride))
                }
                var match = 0
                while match < offsets.count {
                    try step(count: program.groupCount + 1)
                    let value = try offsets.withUnsafeBufferPointer { offsets in
                        let captures = offsets.baseAddress.unsafelyUnwrapped + match
                        return try callReplacer(replacement, program, text, input, captures)
                    }
                    let (start, next) = (offsets[match], offsets[match + 1])
                    output.append(input, from: end, to: start)
                    output.append(contentsOf: try toJSString(value))
                    try checkLength(output.byteCount)
                    end = next
                    match += stride
                }
                if offsets.isEmpty { return .string(text) }
            }
            if end == 0, output.count == 0 {
                // Without a match the text stays the same. An empty match can also leave nothing behind.
                return .string(text)
            }
            output.append(input, from: end, to: input.count)
            return .string(output.string)
        }
    }

    private func callReplacer(
        _ function: JSValue,
        _ program: JSRegExpProgram,
        _ text: JSString,
        _ input: JSTextView,
        _ captures: UnsafePointer<Int>
    ) throws -> JSValue {
        let groups = program.groupCount
        let named: JSValue =
            program.namedGroups.isEmpty
            ? .undefined : .object(try makeGroups(program) { capture($0, input, captures) })
        return try callBack(
            function,
            this: .undefined,
            count: groups + (program.namedGroups.isEmpty ? 3 : 4)
        ) { position in
            switch position - groups {
            case ...0: capture(position, input, captures)
            case 1: .number(Double(captures[0]))
            case 2: .string(text)
            default: named
            }
        }
    }

    private func checkLength(_ byteCount: Int) throws {
        guard byteCount <= Self.maximumMaterializedBytes else {
            throw JSError.range("invalid string length")
        }
    }
}

/// The replacement text of `replace`, whose `$` patterns stand for parts of a match.
struct JSReplacementTemplate {
    private let text: JSString
    /// Empty if the text has no `$`.
    private var units: [UInt16] = []

    init(_ text: JSString) {
        self.text = text
        let hasPatterns = text.isASCII ? text.withUTF8 { $0.contains(0x24) } : true
        if hasPatterns { units = text.utf16 }
    }

    /// `GetSubstitution` for the match of an intact pattern, or of a string, which has no groups.
    /// Returns false if the output would exceed `maximumMaterializedBytes`.
    @discardableResult
    func append(
        to output: inout JSTextBuffer,
        _ input: JSTextView,
        _ captures: UnsafePointer<Int>,
        _ program: JSRegExpProgram?
    ) -> Bool {
        let limit = JSInterpreter.maximumMaterializedBytes
        let groupCount = program?.groupCount ?? 0
        guard !units.isEmpty else {
            output.append(contentsOf: text)
            return output.byteCount <= limit
        }
        func append(group: Int) -> Bool {
            guard captures[group * 2] >= 0, captures[group * 2 + 1] >= 0 else { return false }
            output.append(input, from: captures[group * 2], to: captures[group * 2 + 1])
            return true
        }
        return units.withUnsafeBufferPointer { units in
            /// The start of the text that stands for itself.
            var plain = 0
            var index = 0
            func flush() {
                output.append(units: UnsafeBufferPointer(rebasing: units[plain..<index]))
            }
            while index + 1 < units.count {
                guard units[index] == 0x24 else {
                    index += 1
                    continue
                }
                var length = 2
                switch units[index + 1] {
                case 0x24:
                    // The first of the two stands for itself.
                    index += 1
                    flush()
                    index -= 1
                case 0x26:
                    flush()
                    _ = append(group: 0)
                case 0x60:
                    flush()
                    output.append(input, from: 0, to: captures[0])
                case 0x27:
                    flush()
                    output.append(input, from: captures[1], to: input.count)
                case let digit where (0x30...0x39).contains(digit):
                    var group = Int(digit - 0x30)
                    if index + 2 < units.count, (0x30...0x39).contains(units[index + 2]) {
                        let two = group * 10 + Int(units[index + 2] - 0x30)
                        if two >= 1, two <= groupCount {
                            group = two
                            length = 3
                        }
                    }
                    guard group >= 1, group <= groupCount else {
                        index += 1
                        continue
                    }
                    flush()
                    _ = append(group: group)
                case 0x3C where program?.namedGroups.isEmpty == false:
                    guard let close = units[(index + 2)...].firstIndex(of: 0x3E) else {
                        index += 1
                        continue
                    }
                    flush()
                    let name = JSString(units: UnsafeBufferPointer(rebasing: units[(index + 2)..<close]))
                    if let named = program?.namedGroups.first(where: { $0.name == name }) {
                        for group in named.groups where append(group: group) { break }
                    }
                    length = close + 1 - index
                default:
                    index += 1
                    continue
                }
                guard output.byteCount <= limit else { return false }
                index += length
                plain = index
            }
            index = units.count
            flush()
            return output.byteCount <= limit
        }
    }
}
