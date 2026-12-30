import Platform

/// An interned integer identifier for a variable, parameter, label, or private name within a
/// single analysis or compilation pass.
typealias JSNameID = Int32

/// Maps short ASCII keys and long ECMAScript strings to compact integer IDs without retaining
/// text inside the hash table slots.
struct JSLocalNameTable {
    static let argumentsID: JSNameID = 0
    static let argumentsPacked: PackedASCII = "arguments".packedASCII!

    /// `PackedASCII` is 18 bytes padded to 24, so `id` occupies trailing padding at zero extra size.
    private struct Slot {
        var packed = PackedASCII()
        var id: JSNameID = 0
    }

    private var slots: [Slot]
    private var slotCount = 1
    /// Indexed by `JSNameID`. `state == 0` marks a long/non-ASCII entry whose index into `longStrings`
    /// is stored in `word0`.
    private var packedByID: [PackedASCII] = []
    private var longIDs: [JSString: JSNameID] = [:]
    private var longStrings: [JSString] = []

    init() {
        var initialSlots = [Slot](repeating: Slot(), count: 16)
        initialSlots[Self.argumentsPacked.hash & 15] = Slot(
            packed: Self.argumentsPacked,
            id: Self.argumentsID
        )
        slots = initialSlots
        packedByID.reserveCapacity(16)
        packedByID.append(Self.argumentsPacked)
    }

    var count: Int { packedByID.count }

    @inline(__always)
    func packed(of id: JSNameID) -> PackedASCII? {
        let packed = packedByID[Int(id)]
        return packed.state != 0 ? packed : nil
    }

    @inline(__always)
    func string(of id: JSNameID) -> JSString {
        let packed = packedByID[Int(id)]
        if packed.state != 0 { return JSString.unpackPackedASCII(packed) }
        return longStrings[Int(packed.word0)]
    }

    @inline(__always)
    func lookup(_ name: String) -> JSNameID? {
        if let packed = name.packedASCII { return findSlot(packed) }
        return longIDs[JSString(name)]
    }

    @inline(__always)
    mutating func intern(_ identifier: JSIdentifier) -> JSNameID {
        if let packed = identifier.packed { return intern(packed: packed) }
        return intern(long: identifier.longKey ?? JSString(identifier.name))
    }

    @inline(__always)
    mutating func intern(_ name: String) -> JSNameID {
        if let packed = name.packedASCII { return intern(packed: packed) }
        return intern(long: JSString(name))
    }

    @inline(__always)
    mutating func intern(_ text: JSString) -> JSNameID {
        if let packed = text.packedASCII { return intern(packed: packed) }
        return intern(long: text)
    }

    @inline(__always)
    mutating func intern(_ name: JSName, from table: JSNameTable) -> JSNameID {
        if let packed = table.packed(name) { return intern(packed: packed) }
        return intern(long: table.string(name))
    }

    @inline(__always)
    mutating func intern(packed: PackedASCII) -> JSNameID {
        var key = packed
        key.state = 1
        let capacity = slots.count
        let mask = capacity - 1
        let hash = key.hash
        var index = hash & mask
        while true {
            let slot = slots[index]
            if slot.packed.state == 0 { break }
            if slot.packed.length == key.length, slot.packed.word0 == key.word0,
                slot.packed.word1 == key.word1
            {
                return slot.id
            }
            index = (index + 1) & mask
        }
        let id = JSNameID(packedByID.count)
        packedByID.append(key)
        if (slotCount + 1) * 4 > capacity * 3 {
            rehash(to: capacity << 1)
            let newMask = slots.count - 1
            index = hash & newMask
            while slots[index].packed.state != 0 { index = (index + 1) & newMask }
        }
        slots[index] = Slot(packed: key, id: id)
        slotCount += 1
        return id
    }

    mutating func intern(long text: JSString) -> JSNameID {
        if let existing = longIDs[text] { return existing }
        let id = JSNameID(packedByID.count)
        let longIndex = longStrings.count
        longStrings.append(text)
        var entry = PackedASCII()
        entry.word0 = UInt64(longIndex)
        packedByID.append(entry)
        longIDs[text] = id
        return id
    }

    @inline(__always)
    private func findSlot(_ packed: PackedASCII) -> JSNameID? {
        let mask = slots.count - 1
        var index = packed.hash & mask
        while true {
            let slot = slots[index]
            if slot.packed.state == 0 { return nil }
            if slot.packed.length == packed.length, slot.packed.word0 == packed.word0,
                slot.packed.word1 == packed.word1
            {
                return slot.id
            }
            index = (index + 1) & mask
        }
    }

    private mutating func rehash(to capacity: Int) {
        var next = [Slot](repeating: Slot(), count: capacity)
        let mask = capacity - 1
        var remaining = slotCount
        next.withUnsafeMutableBufferPointer { dst in
            let dstBase = dst.baseAddress.unsafelyUnwrapped
            slots.withUnsafeBufferPointer { src in
                let srcBase = src.baseAddress.unsafelyUnwrapped
                for offset in 0..<src.count {
                    let slot = srcBase[offset]
                    guard slot.packed.state != 0 else { continue }
                    var index = slot.packed.hash & mask
                    while dstBase[index].packed.state != 0 { index = (index + 1) & mask }
                    dstBase[index] = slot
                    remaining -= 1
                    if remaining == 0 { break }
                }
            }
        }
        slots = next
    }
}

/// How a function's names relate to the code around and inside it.
///
/// Walking a function once finds the names it uses from outside, and those of its own
/// scopes that a nested function can reach. Scopes are identified by
/// the objects that already give them a layout.
final class JSFunctionNames {
    fileprivate static let freeFlag: UInt8 = 1
    fileprivate static let assignedFlag: UInt8 = 2

    /// Interned names for analyzed functions. Nil for summaries from `JSUnparsedFunction`.
    fileprivate(set) var localNames: JSLocalNameTable?
    fileprivate(set) var freeIDs: [JSNameID] = []
    fileprivate(set) var assignedIDs: [JSNameID] = []
    /// Bit flags indexed by `JSNameID` (`freeFlag`, `assignedFlag`).
    fileprivate var flags: [UInt8] = []
    /// Captured names for all scopes packed into one flat array indexed by `capturedRanges`.
    fileprivate var capturedRanges: [ObjectIdentifier: Range<Int>] = [:]
    fileprivate var capturedIDs: [JSNameID] = []

    private var freeStorage: Set<JSString>?
    private var assignedStorage: Set<JSString>?

    /// Names the function uses but does not declare.
    fileprivate(set) var free: Set<JSString> {
        get {
            if let freeStorage { return freeStorage }
            guard let localNames else { return [] }
            var set: Set<JSString> = []
            if !freeIDs.isEmpty { set.reserveCapacity(freeIDs.count) }
            for id in freeIDs { set.insert(localNames.string(of: id)) }
            freeStorage = set
            return set
        }
        set { freeStorage = newValue }
    }

    /// Direct `eval` in this function or a nested one can reach every name.
    fileprivate(set) var isOpen = false
    /// An arrow function reads `this` from the environment.
    fileprivate(set) var capturesThis = false
    /// The same for the function object or `new.target`.
    fileprivate(set) var capturesFunction = false
    /// The function itself reads `new.target`, which `super()` passes on.
    fileprivate(set) var usesNewTarget = false
    /// The function or an arrow function inside it calls `super()`.
    fileprivate(set) var callsSuper = false
    /// An arrow function inside it does, and can so give a constructor its `this` at any time.
    fileprivate(set) var arrowCallsSuper = false
    /// The body of a function with parameter expressions has a scope of its own, whose identity is the
    /// layout of the body. The list uses a name from outside that the body declares again, a function of
    /// the list holds a name that the body declares again, or the body declares `arguments` beside the
    /// object. Otherwise nothing can tell the names of the body from those of the list.
    fileprivate(set) var separatesBody = false
    /// The names that an assignment, an update or a pattern of the function stores to, and names from
    /// outside of a nested function to which that does.
    fileprivate(set) var assigned: Set<JSString> {
        get {
            if let assignedStorage { return assignedStorage }
            guard let localNames else { return [] }
            var set: Set<JSString> = []
            if !assignedIDs.isEmpty { set.reserveCapacity(assignedIDs.count) }
            for id in assignedIDs { set.insert(localNames.string(of: id)) }
            assignedStorage = set
            return set
        }
        set { assignedStorage = newValue }
    }
    /// The arguments object is more than the source of its own elements: something can store to it, or
    /// other code can get it.
    fileprivate(set) var exposesArguments = false

    fileprivate init() {}

    /// What the parser knows of a function that has no tree yet.
    init(free: Set<JSString>, isOpen: Bool, callsSuper: Bool = false, assigned: Set<JSString> = []) {
        self.freeStorage = free
        self.isOpen = isOpen
        self.callsSuper = callsSuper
        self.assignedStorage = assigned
    }

    /// Whether `name` is referenced without a local declaration, without materializing `free`.
    func containsFree(_ name: String) -> Bool {
        if let localNames {
            guard let id = localNames.lookup(name) else { return false }
            return isFree(id)
        }
        return freeStorage?.contains(JSString(name)) ?? false
    }

    @inline(__always)
    func isFree(_ id: JSNameID) -> Bool {
        let index = Int(id)
        return index < flags.count && (flags[index] & Self.freeFlag) != 0
    }

    @inline(__always)
    func isAssigned(_ id: JSNameID) -> Bool {
        let index = Int(id)
        return index < flags.count && (flags[index] & Self.assignedFlag) != 0
    }

    @inline(__always)
    func hasAssigned(where predicate: (JSNameID) -> Bool) -> Bool {
        for id in assignedIDs where predicate(id) { return true }
        return false
    }

    @inline(__always)
    func hasCaptured(in identity: ObjectIdentifier) -> Bool {
        capturedRanges[identity] != nil
    }

    @inline(__always)
    func capturedSlice(for identity: ObjectIdentifier) -> ArraySlice<JSNameID> {
        guard let range = capturedRanges[identity] else { return [] }
        return capturedIDs[range]
    }

    /// The analysis of `node`, or nil when its nesting exhausts the native stack.
    static func names(of node: JSFunctionNode, stackLimit: NativeStackLimit) -> JSFunctionNames? {
        if let names = node.names { return names }
        guard stackLimit.hasSpace else { return nil }
        let analysis = JSNameAnalysis(stackLimit: stackLimit)
        guard analysis.visit(function: node) else { return nil }
        analysis.finish()
        node.names = analysis.names
        return analysis.names
    }
}

private final class JSNameAnalysis {
    private struct ScopeEntry {
        let name: JSNameID
        let scope: Int32
        let outer: Int32
        var isCaptured: Bool
    }

    let names = JSFunctionNames()
    private var localNames = JSLocalNameTable()
    private let stackLimit: NativeStackLimit
    private var entries: [ScopeEntry] = []
    /// Index + 1 into `entries` for each `JSNameID`, or 0 when not in any open scope.
    private var innermost: [Int32] = []
    private var scopeDepth: Int32 = 0
    private var isComplete = true
    /// A program has no name of its own in a register, except for those of its blocks. Its functions
    /// outside of these matter to it no more than the rest of the program does to them.
    private var isProgram = false
    /// Whether the function mentions `arguments` at all.
    private var usesArguments = false
    /// Reused deduplication stamp and `JSName` -> `JSNameID` cache for unparsed nested functions.
    private var cachedSource: JSCheckedSource?
    private var mentionSeen: [UInt32] = []
    private var mentionStamp: UInt32 = 0
    private var sourceNameMap: [JSNameID] = []

    init(stackLimit: NativeStackLimit) { self.stackLimit = stackLimit }

    func finish() { names.localNames = localNames }

    @inline(__always)
    private func intern(_ name: String) -> JSNameID { localNames.intern(name) }

    @inline(__always)
    private func intern(_ identifier: JSIdentifier) -> JSNameID { localNames.intern(identifier) }

    @inline(__always)
    private func isArguments(_ identifier: JSIdentifier) -> Bool {
        if let packed = identifier.packed {
            return packed.length == JSLocalNameTable.argumentsPacked.length
                && packed.word0 == JSLocalNameTable.argumentsPacked.word0
                && packed.word1 == JSLocalNameTable.argumentsPacked.word1
        }
        return false
    }

    @inline(__always)
    private func ensureFlags(for id: JSNameID) {
        let index = Int(id)
        if index >= names.flags.count {
            let newCount = max(64, index + 1, names.flags.count * 2)
            names.flags.append(contentsOf: repeatElement(0, count: newCount - names.flags.count))
        }
    }

    @inline(__always)
    private func markFree(_ id: JSNameID) {
        ensureFlags(for: id)
        let index = Int(id)
        if (names.flags[index] & JSFunctionNames.freeFlag) == 0 {
            names.flags[index] |= JSFunctionNames.freeFlag
            names.freeIDs.append(id)
        }
    }

    @inline(__always)
    private func markAssigned(_ id: JSNameID) {
        ensureFlags(for: id)
        let index = Int(id)
        if (names.flags[index] & JSFunctionNames.assignedFlag) == 0 {
            names.flags[index] |= JSFunctionNames.assignedFlag
            names.assignedIDs.append(id)
        }
    }

    @inline(__always)
    private func scopeIndex(of name: JSNameID) -> Int {
        let number = Int(name)
        return number < innermost.count ? Int(innermost[number]) - 1 : -1
    }

    @inline(__always)
    private func setInnermost(_ name: JSNameID, to index: Int) {
        let number = Int(name)
        if number >= innermost.count {
            guard index >= 0 else { return }
            let count = max(64, number + 1, innermost.count * 2)
            innermost.append(contentsOf: repeatElement(0, count: count - innermost.count))
        }
        innermost[number] = Int32(index + 1)
    }

    @inline(__always)
    private func pushScope() -> Int {
        scopeDepth += 1
        return entries.count
    }

    private func declare(_ name: JSNameID, captured: Bool = false) {
        let existing = scopeIndex(of: name)
        if existing >= 0, entries[existing].scope == scopeDepth {
            if captured { entries[existing].isCaptured = true }
            return
        }
        entries.append(
            ScopeEntry(name: name, scope: scopeDepth, outer: Int32(existing), isCaptured: captured)
        )
        setInnermost(name, to: entries.count - 1)
    }

    private func declare(_ declarations: JSDeclarations, captured: Bool = false) {
        for lexical in declarations.lexicals { declare(intern(lexical.name), captured: captured) }
        for function in declarations.functions {
            declare(intern(function.declarationName), captured: captured)
        }
    }

    private func popScope(identity: ObjectIdentifier, from start: Int) {
        let capturedStart = names.capturedIDs.count
        for index in (start..<entries.count).reversed() {
            let entry = entries[index]
            if entry.isCaptured { names.capturedIDs.append(entry.name) }
            setInnermost(entry.name, to: Int(entry.outer))
        }
        entries.removeLast(entries.count - start)
        scopeDepth -= 1
        if names.capturedIDs.count > capturedStart {
            names.capturedRanges[identity] = capturedStart..<names.capturedIDs.count
        }
    }

    /// Returns false when the walk ran out of native stack.
    func visit(function node: JSFunctionNode) -> Bool {
        usesArguments = node.usesArguments
        isProgram = node.program != nil
        if node.usesDirectEval { names.isOpen = true }
        let paramStart = pushScope()
        for name in node.parameters { declare(intern(name)) }
        if node.usesArguments, !node.isArrow { declare(JSLocalNameTable.argumentsID) }
        if let formals = node.formals {
            // The expressions of a parameter list do not see what the body declares.
            for formal in formals { visit(formal.element) }
            names.separatesBody = bodyNeedsSeparation(node, paramStart: paramStart)
        }
        if names.separatesBody {
            let bodyStart = pushScope()
            for name in node.varNames { declare(intern(name)) }
            declare(node.declarations)
            for function in node.declarations.functions { visit(nested: function) }
            visit(node.body)
            popScope(identity: ObjectIdentifier(node.bodyScopeLayout()), from: bodyStart)
            popScope(identity: ObjectIdentifier(node), from: paramStart)
            return isComplete
        }
        for name in node.varNames { declare(intern(name)) }
        declare(node.declarations)
        for function in node.declarations.functions { visit(nested: function) }
        for function in node.program?.functions ?? [] { visit(nested: function) }
        visit(node.body)
        popScope(identity: ObjectIdentifier(node), from: paramStart)
        return isComplete
    }

    /// Whether the body declares a name that the parameter list reads from outside, captures, or
    /// shares with a lexical declaration.
    private func bodyNeedsSeparation(_ node: JSFunctionNode, paramStart: Int) -> Bool {
        func isFreeOrHeld(_ id: JSNameID) -> Bool {
            if names.isFree(id) { return true }
            let index = scopeIndex(of: id)
            return index >= paramStart && entries[index].isCaptured
        }
        for name in node.varNames where isFreeOrHeld(intern(name)) { return true }
        for lexical in node.declarations.lexicals {
            let id = intern(lexical.name)
            if isFreeOrHeld(id) || scopeIndex(of: id) >= paramStart { return true }
        }
        for function in node.declarations.functions where isFreeOrHeld(intern(function.declarationName)) {
            return true
        }
        return false
    }

    private func within(
        _ identity: ObjectIdentifier,
        _ declarations: JSDeclarations? = nil,
        _ body: () -> Void
    ) {
        let start = pushScope()
        if let declarations { declare(declarations) }
        for function in declarations?.functions ?? [] { visit(nested: function) }
        body()
        popScope(identity: identity, from: start)
    }

    @inline(__always)
    private func reference(_ name: JSNameID, captured: Bool) {
        let index = scopeIndex(of: name)
        if index >= 0 {
            if captured { entries[index].isCaptured = true }
            return
        }
        markFree(name)
    }

    private func prepareSourceCache(for source: JSCheckedSource) {
        let count = source.names.count
        if cachedSource !== source {
            cachedSource = source
            mentionSeen = [UInt32](repeating: 0, count: count)
            mentionStamp = 0
            sourceNameMap = [JSNameID](repeating: -1, count: count)
        } else if mentionSeen.count < count {
            let add = count - mentionSeen.count
            mentionSeen.append(contentsOf: repeatElement(0, count: add))
            sourceNameMap.append(contentsOf: repeatElement(-1, count: add))
        }
        mentionStamp &+= 1
        if mentionStamp == 0 {
            mentionSeen.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            mentionStamp = 1
        }
    }

    private func visit(nested node: JSFunctionNode) {
        if isProgram, entries.isEmpty { return }
        if let unparsed = node.unparsed {
            visit(unparsed: unparsed, node: node)
            return
        }
        guard let inner = JSFunctionNames.names(of: node, stackLimit: stackLimit) else {
            isComplete = false
            return
        }
        if inner.isOpen { names.isOpen = true }
        if node.isArrow, node.usesThis || node.usesFunctionObject { names.capturesThis = true }
        if node.isArrow, node.usesFunctionObject { names.capturesFunction = true }
        if node.isArrow, inner.callsSuper {
            names.callsSuper = true
            names.arrowCallsSuper = true
        }
        let ownName = node.bindsOwnName ? node.name.map { intern($0) } : nil
        if let innerNames = inner.localNames {
            for innerID in inner.freeIDs {
                let id: JSNameID
                if let packed = innerNames.packed(of: innerID) {
                    id = localNames.intern(packed: packed)
                } else {
                    id = localNames.intern(long: innerNames.string(of: innerID))
                }
                if id == ownName { continue }
                reference(id, captured: true)
                if inner.isAssigned(innerID) { markAssigned(id) }
                if usesArguments, id == JSLocalNameTable.argumentsID { names.exposesArguments = true }
            }
        } else {
            let assigned = inner.assigned
            for text in inner.free {
                let id =
                    if let packed = text.packedASCII {
                        localNames.intern(packed: packed)
                    } else {
                        localNames.intern(long: text)
                    }
                if id == ownName { continue }
                reference(id, captured: true)
                if !assigned.isEmpty, assigned.contains(text) { markAssigned(id) }
                if usesArguments, id == JSLocalNameTable.argumentsID { names.exposesArguments = true }
            }
        }
    }

    /// Walks `source.mentions` directly for an unparsed nested function, avoiding `JSFunctionNames`
    /// and `Set<JSString>` allocations.
    private func visit(unparsed: JSUnparsedFunction, node: JSFunctionNode) {
        let summary = unparsed.summary
        if summary.flags.contains(.isOpen) { names.isOpen = true }
        if node.isArrow, node.usesThis || node.usesFunctionObject { names.capturesThis = true }
        if node.isArrow, node.usesFunctionObject { names.capturesFunction = true }
        if node.isArrow, summary.flags.contains(.callsSuper) {
            names.callsSuper = true
            names.arrowCallsSuper = true
        }
        let lower = Int(summary.mentions.lowerBound)
        let upper = Int(summary.mentions.upperBound)
        guard lower < upper else { return }
        let source = unparsed.source
        prepareSourceCache(for: source)
        let stamp = mentionStamp
        let ownName = node.bindsOwnName ? node.name.map { intern($0) } : nil
        let depth = summary.depth
        for index in lower..<upper {
            let mention = source.mentions[index]
            guard mention.declaredDepth < depth else { continue }
            let number = Int(mention.name.number)
            if mentionSeen[number] == stamp { continue }
            mentionSeen[number] = stamp
            var id = sourceNameMap[number]
            if id < 0 {
                id = localNames.intern(mention.name, from: source.names)
                sourceNameMap[number] = id
            }
            if id == ownName { continue }
            reference(id, captured: true)
            // Safe fallback until exact assigned tracking lands in the parser.
            markAssigned(id)
            if usesArguments, id == JSLocalNameTable.argumentsID { names.exposesArguments = true }
        }
    }

    private func visit(_ node: JSClassNode) {
        if isProgram, entries.isEmpty {
            // Finding out whether the members use the name of the class takes longer than a record for it.
            node.keepsNameInRecord = node.name != nil
            if let heritage = node.heritage { visit(heritage) }
            for member in node.members { visit(member.key) }
            return
        }
        let start = pushScope()
        if let name = node.name { declare(intern(name)) }
        if let heritage = node.heritage { visit(heritage) }
        visit(nested: node.constructor)
        for member in node.members {
            visit(member.key)
            if let function = member.function { visit(nested: function) }
        }
        popScope(identity: ObjectIdentifier(node.layout), from: start)
    }

    // MARK: Statements

    private func visit(_ statements: [JSStatement]) {
        for statement in statements { visit(statement) }
    }

    private func visit(_ block: JSBlockNode) {
        within(ObjectIdentifier(block.declarations.layout), block.declarations) {
            visit(block.statements)
        }
    }

    private func visit(_ statement: JSStatement) {
        guard isComplete, stackLimit.hasSpace else {
            isComplete = false
            return
        }
        switch statement {
        case .located(_, let body): visit(body)
        case .expression(let expression), .throw(let expression), .moduleDefault(let expression):
            visit(expression)
        case .block(let block): visit(block)
        case .variable(_, let declarators):
            for declarator in declarators {
                if let initializer = declarator.initializer { visit(initializer) }
                if let pattern = declarator.pattern {
                    visit(pattern)
                } else {
                    reference(intern(declarator.name), captured: false)
                }
            }
        case .classDeclaration(let node):
            if let name = node.name { reference(intern(name), captured: false) }
            visit(node)
        case .return(let expression):
            if let expression { visit(expression) }
        case .if(let condition, let consequent, let alternative):
            visit(condition)
            visit(consequent)
            if let alternative { visit(alternative) }
        case .while(let condition, let body), .doWhile(let body, let condition):
            visit(condition)
            visit(body)
        case .for(let initializer, let test, let update, let body, let perIteration, _):
            guard let first = perIteration.first else {
                visitLoop(initializer, test, update, body)
                return
            }
            let start = pushScope()
            for item in perIteration { declare(intern(item.name)) }
            visitLoop(initializer, test, update, body)
            popScope(identity: ObjectIdentifier(first.layout), from: start)
        case .forIn(let kind, let target, let object, let body, _, let layout):
            let isLexical = kind != nil && kind != .var
            let start = pushScope()
            if isLexical {
                for name in target.boundNames { declare(intern(name)) }
            }
            visit(object)
            visit(target)
            visit(body)
            popScope(identity: ObjectIdentifier(layout), from: start)
        case .try(let block, let parameter, let handler, let finalizer):
            visit(block)
            if let handler {
                let start = pushScope()
                if let parameter {
                    for name in parameter.boundNames { declare(intern(name)) }
                    visit(parameter)
                }
                visit(handler)
                popScope(identity: ObjectIdentifier(handler.catchLayout()), from: start)
            }
            if let finalizer { visit(finalizer) }
        case .switch(let subject, let cases, let declarations, _):
            visit(subject)
            // A jump can skip a declaration, so only the environment knows whether it has run.
            let start = pushScope()
            declare(declarations, captured: true)
            for function in declarations.functions { visit(nested: function) }
            for clause in cases {
                if let test = clause.test { visit(test) }
                visit(clause.body)
            }
            popScope(identity: ObjectIdentifier(declarations.layout), from: start)
        case .labeled(_, let body): visit(body)
        case .with(let object, let body):
            visit(object)
            visit(body)
        case .function, .break, .continue, .debugger, .empty: break
        }
    }

    private func visitLoop(
        _ initializer: JSStatement?,
        _ test: JSExpression?,
        _ update: JSExpression?,
        _ body: JSStatement
    ) {
        if let initializer { visit(initializer) }
        if let test { visit(test) }
        if let update { visit(update) }
        visit(body)
    }

    // MARK: Expressions

    private func visit(_ key: JSPropertyNode.Key) {
        if case .computed(let expression) = key { visit(expression) }
    }

    private func visit(_ element: JSPatternElement) {
        visit(element.pattern)
        if let initializer = element.initializer { visit(initializer) }
    }

    private func visit(_ pattern: JSPattern) {
        switch pattern {
        case .target(let expression):
            noteAssignment(to: expression)
            visit(expression)
        case .object(let properties, let rest):
            for property in properties {
                visit(property.key)
                visit(property.element)
            }
            if let rest { visit(rest) }
        case .array(let elements, let rest):
            for case let element? in elements { visit(element) }
            if let rest { visit(rest) }
        }
    }

    private func visit(_ expressions: [JSExpression]) {
        for expression in expressions { visit(expression) }
    }

    private func visit(_ expression: JSExpression) {
        guard isComplete, stackLimit.hasSpace else {
            isComplete = false
            return
        }
        var next = Optional(expression)
        while let expression = next { next = visitParts(of: expression) }
    }

    /// Visits an expression except for the operand that it returns. Long chains nest there.
    private func visitParts(of expression: JSExpression) -> JSExpression? {
        switch expression {
        case .literal, .importMeta, .regExp, .this: break
        case .newTarget: names.usesNewTarget = true
        case .identifier(let identifier):
            let id = intern(identifier)
            reference(id, captured: false)
            if usesArguments, id == JSLocalNameTable.argumentsID { names.exposesArguments = true }
        case .array(let elements):
            for case let element? in elements {
                // The literal handles its own spread elements.
                if case .spread(let operand) = element {
                    visit(operand)
                } else {
                    visit(element)
                }
            }
        case .object(let properties):
            for property in properties {
                visit(property.key)
                visit(property.value)
            }
        case .template(_, let expressions), .sequence(let expressions):
            visit(expressions)
        case .taggedTemplate(let tag, _, let expressions):
            visit(expressions)
            noteReceiver(of: tag)
            return tag
        case .conditional(let condition, let consequent, let alternative):
            visit(condition)
            visit(consequent)
            return alternative
        case .function(let node): visit(nested: node)
        case .class(let node): visit(node)
        case .superMember(let operand):
            visit(operand)
        case .unary(_, let operand): return operand
        case .await(let operand), .yieldStar(let operand), .spread(let operand), .privateIn(_, let operand):
            visit(operand)
        // Long chains of members, calls and templates nest in the object and in the function.
        case .optionalChain(let operand), .privateMember(let operand, _),
            .optionalPrivateMember(let operand, _):
            return operand
        case .yield(let operand): if let operand { visit(operand) }
        case .dynamicImport(let specifier, let options):
            visit(specifier)
            if let options { visit(options) }
        case .binary(let left, _, let right):
            visit(right)
            return left
        case .assignment(let target, _, let value):
            noteAssignment(to: target)
            visit(target)
            return value
        case .member(let object, let key, _), .optionalMember(let object, let key):
            visit(key)
            if usesArguments, case .member = expression, case .identifier(let identifier) = object,
                isArguments(identifier)
            {
                reference(JSLocalNameTable.argumentsID, captured: false)
                return nil
            }
            return object
        case .call(let callee, let arguments, _):
            visitArguments(arguments.expressions)
            noteReceiver(of: callee)
            return callee
        case .optionalCall(let callee, let arguments, _), .new(let callee, let arguments):
            visitArguments(arguments)
            noteReceiver(of: callee)
            return callee
        case .update(let target, _, _):
            noteAssignment(to: target)
            visit(target)
        case .superCall(let arguments):
            names.usesNewTarget = true
            names.callsSuper = true
            visitArguments(arguments)
        case .destructure(let pattern, let source):
            visit(source)
            visit(pattern)
        }
        return nil
    }

    private func noteAssignment(to target: JSExpression) {
        if case .identifier(let identifier) = target { markAssigned(intern(identifier)) }
        noteReceiver(of: target)
    }

    /// Notes an arguments object whose member is called or assigned.
    private func noteReceiver(of member: JSExpression) {
        if usesArguments, case .member(.identifier(let identifier), _, _) = member,
            isArguments(identifier)
        {
            names.exposesArguments = true
        }
    }

    private func visitArguments(_ arguments: [JSExpression]) {
        for argument in arguments {
            // The call handles its own spread arguments.
            if case .spread(let operand) = argument {
                visit(operand)
            } else {
                visit(argument)
            }
        }
    }
}
