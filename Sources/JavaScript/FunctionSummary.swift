/// What the parser learned from a function that it checked without keeping a tree.
///
/// Nested functions come right behind the function around them, in the order of the source.
struct JSFunctionSummary {
    struct Flags: OptionSet {
        let rawValue: UInt16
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
        /// The function or an arrow function nested in it calls `super()`.
        static let callsSuper = Flags(rawValue: 256)
    }

    /// The offsets of the parameters and behind the body.
    let start: Int
    var end = 0
    /// The number of the first function behind this one that is not nested in it.
    var next: Int32 = 0
    /// The value of the `length` property.
    var length: Int32 = 0
    /// How many functions are around this one.
    let depth: Int32
    /// Which of the mentions of the source are in the function or in one nested in it.
    var mentions: Range<Int32>
    var flags: Flags = []
}

/// A name that an expression of a checked function mentions. A function has one for all places with the
/// name, unless a block declares it.
struct JSMention {
    let name: JSName
    /// The function whose scopes declare the name, as the number of functions around it. It is -1 for a
    /// name from outside of all checked functions.
    var declaredDepth: Int32 = -1
}

/// What the parser keeps of a source for the functions whose trees it did not build. It goes away with the
/// last of them.
final class JSCheckedSource {
    let text: JSSourceText
    let names: JSNameTable
    let isModule: Bool
    /// The functions in the order of the source.
    var functions: [JSFunctionSummary] = []
    /// The names that those functions mention, in the same order.
    var mentions: [JSMention] = []
    /// The regular expressions of those functions, by their offsets.
    var regularExpressions: [Int: JSRegExpState] = [:]
    /// Finds the positions that trees of the source hold. Nil when nothing needs them.
    var locations: JSParseLocations?

    init(_ text: JSSourceText, names: JSNameTable = JSNameTable(), isModule: Bool = false) {
        self.text = text
        self.names = names
        self.isModule = isModule
    }
}

/// A function whose tree the parser has not built.
struct JSUnparsedFunction {
    let source: JSCheckedSource
    /// The number of its summary.
    let index: Int

    var summary: JSFunctionSummary { source.functions[index] }

    /// The names that the function uses, for the analysis of the code around it.
    var names: JSFunctionNames {
        let summary = summary
        let mentions = source.mentions[Int(summary.mentions.lowerBound)..<Int(summary.mentions.upperBound)]
        // Nested functions repeat names. A list of all names is worth its memory only for many mentions.
        var isNew =
            mentions.count > source.names.count / 16
            ? [Bool](repeating: true, count: source.names.count) : []
        var free: Set<JSString> = []
        for mention in mentions where mention.declaredDepth < summary.depth {
            let number = Int(mention.name.number)
            if !isNew.isEmpty {
                guard isNew[number] else { continue }
                isNew[number] = false
            }
            free.insert(source.names.string(mention.name))
        }
        return JSFunctionNames(
            free: free,
            isOpen: summary.flags.contains(.isOpen),
            callsSuper: summary.flags.contains(.callsSuper),
            assigned: free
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
        guard case .build(let next) = purpose, next < checked.functions.count,
            checked.functions[next].start == current.range.lowerBound
        else { return nil }
        return next
    }

    /// Passes a function that has a summary, up to its end.
    func skip(_ node: JSFunctionNode, summary index: Int) {
        note(index, in: node)
        purpose = .build(nextFunction: Int(checked.functions[index].next))
        goOn(behind: checked.functions[index].end)
    }

    /// Lets a function that was only checked know its summary.
    func note(_ index: Int, in node: JSFunctionNode) {
        node.unparsed = JSUnparsedFunction(source: checked, index: index)
        node.length = Int(checked.functions[index].length)
        apply(checked.functions[index].flags, to: node)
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
        let mentions = checked.mentions.count
        state.firstMention = mentions
        checked.functions.append(
            JSFunctionSummary(
                start: current.range.lowerBound,
                depth: Int32(state.depth),
                mentions: Int32(mentions)..<Int32(mentions)
            )
        )
        // The expressions of a parameter list do not see what the body declares.
        beginBlock(isFunctionTop: true)
        return checked.functions.count - 1
    }

    /// Completes the summary of the function of the current state, which has been checked to its end.
    /// `ownName` is the name that a function expression binds around itself.
    func endSummary(_ index: Int, isArrow: Bool, ownName: JSName? = nil, allowIn: Bool = true) {
        let start = state.firstMention
        for name in state.parameters { blockNames.declare(name, as: .catchParameter, in: blocks.count - 1) }
        endBlock()
        if !isArrow {
            mentions.resolve(JSName(.arguments), from: start, at: state.depth, in: checked)
        }
        if let ownName { mentions.resolve(ownName, from: start, at: state.depth - 1, in: checked) }
        checked.functions[index].end = previous.range.upperBound
        checked.functions[index].next = Int32(checked.functions.count)
        checked.functions[index].flags = allowIn ? state.flags : state.flags.union(.forbidsIn)
        checked.functions[index].length = Int32(state.length)
        checked.functions[index].mentions = Int32(start)..<Int32(checked.mentions.count)
    }
}

extension JSFunctionNode {
    /// Builds the tree of a function that has only been checked. That fails only without room on the
    /// native stack. `scopes` has the empty tables that the last such call left.
    func parse(_ function: JSUnparsedFunction, reusing scopes: inout JSParser.Scopes) throws {
        let parser = JSParser(building: self, function)
        swap(&parser.scopes, &scopes)
        try parser.buildBody(of: self, allowIn: !function.summary.flags.contains(.forbidsIn))
        swap(&parser.scopes, &scopes)
        unparsed = nil
    }
}
