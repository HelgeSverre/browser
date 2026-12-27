/// The names that the open scopes of one kind declare, with what the grammar knows about each.
///
/// Only the innermost scope can get another name. So the names of all scopes lie on one stack, and the
/// innermost declaration of a name is at an index that no lookup has to search for.
struct JSDeclaredNames<Use: OptionSet> {
    struct Entry {
        let name: JSName
        let scope: Int32
        /// The entry of the same name in a scope around this one, or -1.
        let outer: Int32
        var uses: Use
    }

    private(set) var entries: [Entry] = []
    /// The innermost entry of each name plus one, by the number of the name.
    private var innermost: [Int32] = []

    var count: Int { entries.count }
    var innermostCount: Int { innermost.count }

    /// The index of the innermost entry of a name, or -1.
    @inline(__always)
    func index(of name: JSName) -> Int {
        let number = Int(name.number)
        return number < innermost.count ? Int(innermost[number]) - 1 : -1
    }

    /// What `scope` declares a name as, which has to be the innermost one.
    @inline(__always)
    func uses(of name: JSName, in scope: Int) -> Use {
        let index = index(of: name)
        return index >= 0 && entries[index].scope == Int32(scope) ? entries[index].uses : []
    }

    /// Adds to the uses of a name in the innermost scope and returns those that it had.
    @discardableResult
    mutating func declare(_ name: JSName, as uses: Use, in scope: Int) -> Use {
        let index = index(of: name)
        if index >= 0, entries[index].scope == Int32(scope) {
            let old = entries[index].uses
            entries[index].uses.formUnion(uses)
            return old
        }
        entries.append(Entry(name: name, scope: Int32(scope), outer: Int32(index), uses: uses))
        setInnermost(name, to: entries.count - 1)
        return []
    }

    mutating func remove(_ uses: Use, from name: JSName, in scope: Int) {
        let index = index(of: name)
        if index >= 0, entries[index].scope == Int32(scope) { entries[index].uses.subtract(uses) }
    }

    /// Ends the scope whose first entry is at `start`. `passedOn` tells which uses of a name the scope
    /// around it takes over.
    @inline(__always)
    mutating func endScope(from start: Int, passedOn: (Use) -> Use) {
        var end = start
        for index in start..<entries.count {
            let entry = entries[index]
            let uses = passedOn(entry.uses)
            let scope = entry.scope - 1
            if uses.isEmpty {
                setInnermost(entry.name, to: Int(entry.outer))
            } else if entry.outer >= 0, entries[Int(entry.outer)].scope == scope {
                entries[Int(entry.outer)].uses.formUnion(uses)
                setInnermost(entry.name, to: Int(entry.outer))
            } else {
                entries[end] = Entry(name: entry.name, scope: scope, outer: entry.outer, uses: uses)
                setInnermost(entry.name, to: end)
                end += 1
            }
        }
        entries.removeLast(entries.count - end)
    }

    /// Forgets the scopes whose first entry is at `start`, after an attempt that failed inside of them.
    mutating func removeScopes(from start: Int) {
        for entry in entries[start...].reversed() { setInnermost(entry.name, to: Int(entry.outer)) }
        entries.removeLast(entries.count - start)
    }

    /// Clears all open entries while keeping the backing buffers for reuse.
    mutating func clear() {
        for entry in entries {
            let number = Int(entry.name.number)
            if number < innermost.count { innermost[number] = 0 }
        }
        entries.removeAll(keepingCapacity: true)
    }

    private mutating func setInnermost(_ name: JSName, to index: Int) {
        let number = Int(name.number)
        if number >= innermost.count {
            guard index >= 0 else { return }
            innermost.append(
                contentsOf: repeatElement(
                    0,
                    count: max(128, number + 1, innermost.count * 2) - innermost.count
                )
            )
        }
        innermost[number] = Int32(index + 1)
    }
}

/// Finds the function that declares each name that checked functions mention.
///
/// The mentions of a name that no scope has declared yet form a chain, the last one first. A scope that ends
/// takes those that lie inside of it from the chains of the names that it declares. So each mention is
/// looked at once, however deep the functions nest.
struct JSOpenMentions {
    private struct Link {
        /// The function that has the mention, as the number of functions around it.
        let depth: Int32
        /// The number of the open mention of the same name before this one plus one, or zero.
        let outer: Int32
    }

    private var links: [Link] = []
    /// The number of the last open mention of each name plus one, by the number of the name.
    private var last: [Int32] = []
    var lastCount: Int { last.count }

    /// Notes a mention of a name in a function at `depth`, whose mentions start at `start`, unless the
    /// function has an open one already.
    mutating func add(_ name: JSName, from start: Int, at depth: Int, in source: JSCheckedSource) {
        let number = Int(name.number)
        if number >= last.count {
            let count = max(64, number + 1, last.count * 2)
            last.append(contentsOf: repeatElement(0, count: count - last.count))
        }
        let outer = last[number]
        guard outer <= start || links[Int(outer) - 1].depth != depth else { return }
        source.mentions.append(JSMention(name: name))
        links.append(Link(depth: Int32(depth), outer: outer))
        last[number] = Int32(links.count)
    }

    /// Settles that a scope of the function at `depth`, whose mentions start at `start`, declares a name.
    mutating func resolve(_ name: JSName, from start: Int, at depth: Int, in source: JSCheckedSource) {
        let number = Int(name.number)
        guard number < last.count else { return }
        while last[number] > start {
            let index = Int(last[number]) - 1
            source.mentions[index].declaredDepth = Int32(depth)
            last[number] = links[index].outer
        }
    }

    /// Forgets the mentions from `start` on.
    mutating func remove(from start: Int, in source: JSCheckedSource) {
        guard start < source.mentions.count else { return }
        for index in (start..<links.count).reversed() {
            let number = Int(source.mentions[index].name.number)
            if last[number] == index + 1 { last[number] = links[index].outer }
        }
        links.removeSubrange(start...)
        source.mentions.removeSubrange(start...)
    }

    /// Clears open mention links while keeping the backing buffers for reuse.
    mutating func clear(in source: JSCheckedSource) {
        guard !links.isEmpty else { return }
        let count = min(links.count, source.mentions.count)
        for index in 0..<count {
            let number = Int(source.mentions[index].name.number)
            if number < last.count { last[number] = 0 }
        }
        links.removeAll(keepingCapacity: true)
    }
}

extension JSParser {
    /// What a block declares a name as.
    struct BlockUse: OptionSet {
        let rawValue: UInt8
        static let lexical = BlockUse(rawValue: 1)
        static let function = BlockUse(rawValue: 2)
        /// Async and generator functions stay lexical even in sloppy blocks.
        /// Ordinary functions can use the Annex B block-declaration extension instead.
        static let lexicalFunction = BlockUse(rawValue: 4)
        /// A `var` in this block or in a block nested inside it.
        static let variable = BlockUse(rawValue: 8)
        static let catchParameter = BlockUse(rawValue: 16)

        /// Whether the block has a binding of its own, and does not only contain the `var` of a function.
        func isDeclared(isFunctionTop: Bool) -> Bool {
            isFunctionTop || !isDisjoint(with: [.lexical, .function, .catchParameter])
        }
    }

    /// What a function declares a name as, apart from its blocks.
    struct FunctionUse: OptionSet {
        let rawValue: UInt8
        static let parameter = FunctionUse(rawValue: 1)
        /// The function has a variable with the name.
        static let variable = FunctionUse(rawValue: 2)
        /// A `var` statement declares it, and not only a function in a block.
        static let declaredVariable = FunctionUse(rawValue: 4)
    }

    /// A function in a block that also declares a variable of the function around it.
    struct HoistedFunction {
        let name: JSName
        /// The number of the block.
        let block: Int
        let node: JSFunctionNode?
    }

    /// A block that is being parsed. Its number is its index.
    struct Block {
        let isFunctionTop: Bool
        /// Annex B lets a `var` redeclare a catch parameter that is a plain identifier.
        let catchIsSimple: Bool
        /// How many names and hoisted functions there were before the block.
        let firstName: Int
        let firstHoisted: Int
        /// How many names checked functions had mentioned before the block.
        let firstMention: Int
        /// The declarations of the tree, if the parser builds one.
        var declarations: JSDeclarations?
        /// Whether a statement of the block itself declares a resource.
        var declaresResource = false
    }

    /// Declaration and control-flow state of the function, or script, that is being parsed.
    final class FunctionState {
        var strict: Bool
        let isFunction: Bool
        /// How many functions are around this one.
        let depth: Int
        var isAsync = false
        var allowsAwait = false
        var hasTopLevelAwait = false
        var isGenerator = false
        var allowsYield = false
        var usesArguments = false
        var usesDirectEval = false
        /// A checked function inside of this one, or code in a class, calls `eval` directly.
        var isOpen = false
        var usesThis = false
        var usesFunctionObject = false
        var callsSuper = false
        /// The body has its own `"use strict"` directive.
        var hasStrictDirective = false
        /// `super.name` is valid in methods and in arrow functions inside them.
        var allowsSuperProperty = false
        /// `super(...)` is valid in derived constructors and in arrow functions inside them.
        var allowsSuperCall = false
        var allowsNewTarget = false
        /// Set in a class field initializer or static block, and in arrow functions inside them.
        var forbidsArguments = false
        /// A static block allows neither `return` nor `await`.
        var isStaticBlock = false
        var varNames: [JSName] = []
        var hoisted: [HoistedFunction] = []
        var parameters: [JSName] = []
        var parameterCount = 0
        var hasRestParameter = false
        /// The parameter list has nothing but names.
        var hasSimpleParameters = true
        /// The value of the `length` property.
        var length = 0
        /// The grammar rejects equal names of parameters even in sloppy code.
        var needsDistinctParameters = false
        /// The first parameter with the name of one before it.
        var repeatedParameter: JSName?
        var labels: [(name: JSName, isLoop: Bool)] = []
        var loopDepth = 0
        var switchDepth = 0
        /// The number of the outermost block of the function.
        var firstBlock = 0
        var firstName = 0
        /// How many names checked functions had mentioned before this one.
        var firstMention = 0

        init(strict: Bool, isFunction: Bool, depth: Int = 0) {
            self.strict = strict
            self.isFunction = isFunction
            self.depth = depth
        }

        /// What the code around the function has to know.
        var flags: JSFunctionSummary.Flags {
            var flags: JSFunctionSummary.Flags = []
            if strict { flags.insert(.strict) }
            if usesArguments { flags.insert(.usesArguments) }
            if usesDirectEval { flags.insert(.usesDirectEval) }
            if usesDirectEval || isOpen { flags.insert(.isOpen) }
            if usesThis { flags.insert(.usesThis) }
            if usesFunctionObject { flags.insert(.usesFunctionObject) }
            if callsSuper { flags.insert(.callsSuper) }
            if hasSimpleParameters { flags.insert(.hasSimpleParameters) }
            return flags
        }

        /// An arrow function uses these of the function around it.
        func noteArrow(_ flags: JSFunctionSummary.Flags) {
            if flags.contains(.usesArguments) { usesArguments = true }
            if flags.contains(.usesDirectEval) { usesDirectEval = true }
            if flags.contains(.usesThis) { usesThis = true }
            if flags.contains(.usesFunctionObject) { usesFunctionObject = true }
            if flags.contains(.callsSuper) { callsSuper = true }
        }
    }

    // MARK: Blocks

    func beginBlock(isFunctionTop: Bool = false, catchParameters: [JSName] = [], catchIsSimple: Bool = true) {
        blocks.append(
            Block(
                isFunctionTop: isFunctionTop,
                catchIsSimple: catchIsSimple,
                firstName: blockNames.count,
                firstHoisted: state.hoisted.count,
                firstMention: checked.mentions.count,
                declarations: isBuilding ? JSDeclarations() : nil
            )
        )
        for name in catchParameters {
            blockNames.declare(name, as: .catchParameter, in: blocks.count - 1)
        }
    }

    /// Ends the innermost block and returns what it declares.
    @discardableResult
    func endBlock() -> JSDeclarations? {
        let block = blocks.removeLast()
        if !isBuilding, checked.mentions.count > block.firstMention {
            for entry in blockNames.entries[block.firstName...]
            where entry.uses.isDeclared(isFunctionTop: block.isFunctionTop) {
                mentions.resolve(entry.name, from: block.firstMention, at: state.depth, in: checked)
            }
        }
        blockNames.endScope(from: block.firstName) {
            block.isFunctionTop ? [] : $0.intersection(.variable)
        }
        return block.declarations
    }

    /// Notes that an expression mentions a name, which can come from outside of a checked function.
    @inline(__always)
    func mention(_ name: JSName) {
        if !isBuilding { mentions.add(name, from: state.firstMention, at: state.depth, in: checked) }
    }

    /// Whether only one block of the function or program is open.
    var isAtTopLevel: Bool { blocks.count - 1 == state.firstBlock }

    /// Starts the outermost block of the current function, whose parameters are known.
    func beginBody(isFunctionTop: Bool = true) {
        state.firstBlock = blocks.count
        state.firstName = functionNames.count
        for name in state.parameters
        where functionNames.declare(name, as: .parameter, in: state.depth).contains(.parameter) {
            state.repeatedParameter = state.repeatedParameter ?? name
        }
        beginBlock(isFunctionTop: isFunctionTop)
    }

    func endBody() -> JSDeclarations? {
        if !isBuilding {
            // The body knows such a function only as a name of the block with its declaration.
            for hoisted in state.hoisted {
                blockNames.declare(hoisted.name, as: .variable, in: blocks.count - 1)
            }
        }
        functionNames.endScope(from: state.firstName) { _ in [] }
        return endBlock()
    }

    /// The sizes of the stacks of scopes and of what checked functions left.
    struct OpenScopes {
        let blocks: Int
        let blockNames: Int
        let functionNames: Int
        let mentions: Int
        let functions: Int
    }

    var openScopes: OpenScopes {
        OpenScopes(
            blocks: blocks.count,
            blockNames: blockNames.count,
            functionNames: functionNames.count,
            mentions: checked.mentions.count,
            functions: checked.functions.count
        )
    }

    /// Drops the scopes that an attempt left open when it failed, and the functions that it checked.
    func closeScopes(to sizes: OpenScopes) {
        blocks.removeLast(blocks.count - sizes.blocks)
        blockNames.removeScopes(from: sizes.blockNames)
        functionNames.removeScopes(from: sizes.functionNames)
        mentions.remove(from: sizes.mentions, in: checked)
        checked.functions.removeSubrange(sizes.functions...)
    }

    // MARK: Declarations

    func alreadyDeclared(_ name: JSName) -> JSSyntaxFailure {
        JSSyntaxFailure("'\(names[name])' has already been declared")
    }

    /// Whether a block from the innermost one to `block` declares a name in a way that fits no variable.
    private func conflictsWithVariable(_ name: JSName, from index: Int, functions: Bool) -> Bool {
        var index = index
        while index >= 0 {
            let entry = blockNames.entries[index]
            guard entry.scope >= state.firstBlock else { return false }
            let block = blocks[Int(entry.scope)]
            if entry.uses.contains(.lexical)
                || functions && !block.isFunctionTop && entry.uses.contains(.function)
                || !block.catchIsSimple && entry.uses.contains(.catchParameter)
            {
                return true
            }
            index = Int(entry.outer)
        }
        return false
    }

    func declareVar(_ name: JSName) throws {
        guard !conflictsWithVariable(name, from: blockNames.index(of: name), functions: true) else {
            throw alreadyDeclared(name)
        }
        blockNames.declare(name, as: .variable, in: blocks.count - 1)
        let old = functionNames.declare(name, as: [.variable, .declaredVariable], in: state.depth)
        if !old.contains(.variable) { state.varNames.append(name) }
    }

    func declareLexical(_ name: JSName, isConstant: Bool) throws {
        guard name != .let else { throw JSSyntaxFailure("'let' cannot be a lexically bound name") }
        let number = blocks.count - 1
        guard blockNames.uses(of: name, in: number).isEmpty,
            !blocks[number].isFunctionTop
                || !functionNames.uses(of: name, in: state.depth).contains(.parameter)
        else { throw alreadyDeclared(name) }
        if state.hoisted.count > blocks[number].firstHoisted { dropHoisted(name, in: number) }
        blockNames.declare(name, as: .lexical, in: number)
        guard let layout = blocks[number].declarations?.layout else { return }
        blocks[number].declarations?.lexicals.append(
            JSLexicalName(name: names[name], isConstant: isConstant, layout: layout)
        )
    }

    /// A function in a block inside `block` declares no variable that a lexical name of `block` would
    /// collide with.
    private func dropHoisted(_ name: JSName, in block: Int) {
        let first = blocks[block].firstHoisted
        for index in (first..<state.hoisted.count).reversed()
        where state.hoisted[index].name == name && state.hoisted[index].block > block {
            state.hoisted[index].node?.hoistsToVarScope = false
            state.hoisted.remove(at: index)
        }
        let uses = functionNames.uses(of: name, in: state.depth)
        if uses.contains(.variable), !uses.contains(.declaredVariable),
            !state.hoisted.contains(where: { $0.name == name })
        {
            functionNames.remove(.variable, from: name, in: state.depth)
            state.varNames.removeAll { $0 == name }
        }
    }

    /// Declares a function, whose tree is `node` if the parser builds one. `isPlain` tells it from async
    /// functions and generators.
    func declareFunction(_ node: JSFunctionNode?, name: JSName, isPlain: Bool) throws {
        let number = blocks.count - 1
        let uses = blockNames.uses(of: name, in: number)
        if blocks[number].isFunctionTop {
            guard !uses.contains(.lexical) else { throw alreadyDeclared(name) }
            blockNames.declare(name, as: [.variable, .function], in: number)
        } else {
            let isLexical = state.strict || !isPlain
            guard uses.isDisjoint(with: [.lexical, .variable, .catchParameter]),
                !uses.contains(.function) || !isLexical && !uses.contains(.lexicalFunction)
            else { throw alreadyDeclared(name) }
            let outer = uses.isEmpty ? blockNames.index(of: name) : outerIndex(of: name)
            blockNames.declare(name, as: isLexical ? [.function, .lexicalFunction] : .function, in: number)
            // Annex B.3.3 only applies to ordinary block-level function declarations.
            // A variable can have the name of a catch parameter that is a plain identifier.
            if !isLexical, !conflictsWithVariable(name, from: outer, functions: false),
                !functionNames.uses(of: name, in: state.depth).contains(.parameter)
            {
                node?.hoistsToVarScope = true
                state.hoisted.append(HoistedFunction(name: name, block: number, node: node))
                let old = functionNames.declare(name, as: .variable, in: state.depth)
                if !old.contains(.variable) { state.varNames.append(name) }
            }
        }
        if let node { blocks[number].declarations?.functions.append(node) }
    }

    private func outerIndex(of name: JSName) -> Int {
        Int(blockNames.entries[blockNames.index(of: name)].outer)
    }
}
