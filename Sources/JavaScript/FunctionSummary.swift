/// What the parser learned from a function that it checked without keeping a tree.
///
/// Nested functions come right behind the function around them, in the order of the source.
struct JSFunctionSummary {
    struct Flags: OptionSet {
        let rawValue: UInt8
        static let strict = Flags(rawValue: 1)
        static let usesArguments = Flags(rawValue: 2)
        static let usesDirectEval = Flags(rawValue: 4)
        static let usesThis = Flags(rawValue: 8)
        static let usesFunctionObject = Flags(rawValue: 16)
        /// The parameter list has nothing but names.
        static let hasSimpleParameters = Flags(rawValue: 32)
        /// The arrow function is in the head of a loop, where `in` ends its body.
        static let forbidsIn = Flags(rawValue: 64)
        /// The function or one nested in it calls `eval` directly, which can reach every name.
        static let isOpen = Flags(rawValue: 128)
    }

    /// The offsets of the parameters and behind the body.
    let start: Int
    var end = 0
    /// The number of the first function behind this one that is not nested in it.
    var next = 0
    var flags: Flags = []
    /// The value of the `length` property.
    var length = 0
    /// Which of the free names of the source the function uses without declaring them.
    var freeNames = 0..<0
}

/// A function whose tree the parser has not built.
struct JSUnparsedFunction {
    let source: JSSourceText
    /// The number of its summary.
    let index: Int

    var summary: JSFunctionSummary { source.functions[index] }

    /// The names that the function uses, for the analysis of the code around it.
    var names: JSFunctionNames {
        let summary = summary
        return JSFunctionNames(
            free: Set(source.freeNames[summary.freeNames].lazy.map { source.names.string($0) }),
            isOpen: summary.flags.contains(.isOpen)
        )
    }
}

extension JSParser {
    /// What the parser is for.
    enum Purpose {
        /// Checks every function. Builds the trees only of those that certainly run.
        case check
        /// Builds the body of a function in source text that has been checked. The summaries stand for the
        /// functions inside.
        case build(nextFunction: Int)
    }

    /// The number of the summary for the function whose parameters start at the current token, if the
    /// parser has checked the source before.
    func checkedFunction() -> Int? {
        guard case .build(let next) = purpose, next < lexer.source.functions.count,
            lexer.source.functions[next].start == current.range.lowerBound
        else { return nil }
        return next
    }

    /// Passes a function that has a summary, up to its end.
    func skip(_ node: JSFunctionNode, summary index: Int) {
        let source = lexer.source
        note(index, in: node)
        purpose = .build(nextFunction: source.functions[index].next)
        goOn(behind: source.functions[index].end)
    }

    /// Lets a function that was only checked know its summary.
    func note(_ index: Int, in node: JSFunctionNode) {
        let source = lexer.source
        node.unparsed = JSUnparsedFunction(source: source, index: index)
        node.length = source.functions[index].length
        apply(source.functions[index].flags, to: node)
    }

    func apply(_ flags: JSFunctionSummary.Flags, to node: JSFunctionNode) {
        node.strict = flags.contains(.strict)
        node.usesArguments = flags.contains(.usesArguments)
        node.usesDirectEval = flags.contains(.usesDirectEval)
        node.usesThis = flags.contains(.usesThis)
        node.usesFunctionObject = flags.contains(.usesFunctionObject)
        node.isDirectCallable =
            node.kind == .normal && flags.contains(.hasSimpleParameters) && !node.usesArguments
            && !node.isGenerator && !node.isAsync
        node.isReceiverIndependent = node.isDirectCallable && !node.usesThis && !node.usesFunctionObject
    }

    /// Begins to check the function of the current state, whose parameters start at the current token.
    /// Returns the number of its summary.
    func beginSummary() -> Int {
        let source = lexer.source
        source.functions.append(JSFunctionSummary(start: current.range.lowerBound))
        // The expressions of a parameter list do not see what the body declares.
        beginBlock(isFunctionTop: true)
        return source.functions.count - 1
    }

    /// Completes the summary of the function of the current state, which has been checked to its end.
    func endSummary(_ index: Int, isArrow: Bool, allowIn: Bool = true) {
        let source = lexer.source
        for name in state.parameters { blockNames.declare(name, as: .catchParameter, in: blocks.count - 1) }
        let first = source.freeNames.count
        for entry in blockNames.entries[blocks[blocks.count - 1].firstName...]
        where entry.uses == .mentioned && (isArrow || entry.name != .arguments) {
            source.freeNames.append(entry.name)
        }
        endBlock()
        source.functions[index].end = previous.range.upperBound
        source.functions[index].next = source.functions.count
        source.functions[index].flags = allowIn ? state.flags : state.flags.union(.forbidsIn)
        source.functions[index].length = state.length
        source.functions[index].freeNames = first..<source.freeNames.count
    }

    /// Mentions what a checked function uses from outside in the checked function around it.
    func mentionNames(ofSummary index: Int, except ownName: JSName? = nil) {
        guard !isBuilding else { return }
        let source = lexer.source
        if source.functions[index].flags.contains(.isOpen) { state.isOpen = true }
        for position in source.functions[index].freeNames {
            let name = source.freeNames[position]
            if name != ownName { mention(name) }
        }
    }
}

extension JSFunctionNode {
    /// Builds the tree of a function that has only been checked. That fails only without room on the
    /// native stack.
    func parse(_ function: JSUnparsedFunction) throws {
        let parser = JSParser(building: self, function)
        try parser.buildBody(of: self, allowIn: !function.summary.flags.contains(.forbidsIn))
        parser.returnScopes()
        unparsed = nil
    }
}
