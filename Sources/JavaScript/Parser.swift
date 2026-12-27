import Foundation
import Platform

final class JSParser {
    enum Goal { case script, module }
    let goal: Goal
    let sourceReferrer: JSDynamicImportReferrer?

    /// The private names of the classes being parsed, innermost last.
    struct PrivateNames {
        struct Declared {
            var isStatic: Bool
            var hasGetter = false
            var hasSetter = false
            var isAccessorOnly = true
        }

        struct Frame {
            var declared: [JSName: Declared] = [:]
            /// Names referred to, which may be declared later in this class or by an enclosing one.
            var used: [JSName] = []
        }

        var frames: [Frame] = []
        /// Names the code around a direct `eval` declares.
        var outer: Set<JSString> = []
        /// Every name is known to be declared.
        var areChecked = false

        private unowned let names: JSNameTable

        init(_ names: JSNameTable) { self.names = names }

        mutating func declare(_ name: JSName, _ kind: JSClassMember.Kind, isStatic: Bool) throws {
            var entry = frames[frames.count - 1].declared[name] ?? Declared(isStatic: isStatic)
            let isNew = frames[frames.count - 1].declared[name] == nil
            switch kind {
            case .getter
            where isNew || (entry.isAccessorOnly && !entry.hasGetter && entry.isStatic == isStatic):
                entry.hasGetter = true
            case .setter
            where isNew || (entry.isAccessorOnly && !entry.hasSetter && entry.isStatic == isStatic):
                entry.hasSetter = true
            default:
                guard isNew else {
                    throw JSSyntaxFailure("private name '#\(names[name])' has already been declared")
                }
                entry.isAccessorOnly = false
            }
            frames[frames.count - 1].declared[name] = entry
        }

        mutating func use(_ name: JSName) throws {
            if frames.isEmpty {
                guard areChecked || outer.contains(JSString(names[name])) else {
                    throw JSSyntaxFailure("private name '#\(names[name])' is not declared")
                }
            } else {
                frames[frames.count - 1].used.append(name)
            }
        }
    }

    enum Position {
        /// A statement list item. Declarations are allowed.
        case list
        /// The item of a label in a statement list. Sloppy code may declare a function here.
        case labelledItem
        /// A branch of an `if` statement. Annex B lets sloppy code declare a function here.
        case ifBody
        /// Any other single statement: a loop or `with` body, or a labelled statement inside one.
        case body
    }

    private(set) var lexer: JSLexer
    /// The source of the lexer with what the parser learned from the functions that it checked.
    private(set) var checked: JSCheckedSource
    let names: JSNameTable
    private let maximumTokens: Int
    var sourcePositions: JSParseLocations?
    /// How many tokens the parser has consumed.
    private(set) var index = 0
    /// The last token that the parser consumed.
    private(set) var previous = JSToken()
    /// The next tokens as far as something has asked for them, the current one first.
    private var lookahead = Lookahead()
    var purpose = Purpose.check
    /// Whether to keep the trees of what is parsed.
    var isBuilding = true
    /// Where a function would start that runs as soon as the code around it. Its tree is built at once.
    var immediateOffset = -1
    var state: FunctionState
    var blocks: [Block] = []
    var scopes = Scopes()
    var blockNames: JSDeclaredNames<BlockUse> {
        @inline(__always) _read { yield scopes.blocks }
        @inline(__always) _modify { yield &scopes.blocks }
    }
    var functionNames: JSDeclaredNames<FunctionUse> {
        @inline(__always) _read { yield scopes.functions }
        @inline(__always) _modify { yield &scopes.functions }
    }
    var mentions: JSOpenMentions {
        @inline(__always) _read { yield scopes.mentions }
        @inline(__always) _modify { yield &scopes.mentions }
    }
    /// Set when the parsed source contains any tagged template literal (including
    /// inside unparsed functions), preventing template-map identity sharing.
    var hasTaggedTemplate = false
    private let stackLimit: NativeStackLimit
    /// Where the last expression in parentheses starts, and how many tokens end with it.
    var lastParenthesized = (start: -1, end: -1)
    /// Nested initializers can revisit a tentative parameter list in different
    /// grammar contexts. Cache failed attempts by source position and context.
    struct ArrowCandidate: Hashable {
        let offset: Int
        let awaitReserved: Bool
        let yieldReserved: Bool
        let strict: Bool
    }
    var nonArrowStarts: Set<ArrowCandidate> = []
    /// A literal can still become an assignment pattern. Keep the first error for
    /// each interpretation until the enclosing production decides which applies.
    struct LiteralErrors {
        let start: Int
        var expression: (offset: Int, message: String)?
        var pattern: String?
    }
    var deferredErrors: [LiteralErrors] = []
    /// What keeps the last array or object literal from being an assignment pattern.
    var literalTargetError: String?
    var moduleImports: [JSImportEntry] = []
    var moduleExports: [JSExportEntry] = []
    var moduleRequests: [JSModuleRequest] = []
    var privateNames: PrivateNames

    /// What the code around a source, such as that of a direct `eval`, allows it to refer to.
    struct EvalContext {
        var allowsSuperProperty = false
        var allowsSuperCall = false
        var allowsNewTarget = false
        var forbidsArguments = false
        var privateNames: Set<JSString> = []
        /// Nil when no script or module is active.
        var dynamicImportReferrer: JSDynamicImportReferrer?
    }

    init(
        _ source: JSCheckedSource,
        maximumTokens: Int,
        strict: Bool = false,
        goal: Goal = .script,
        sourceName: String? = nil,
        context: EvalContext? = nil
    ) {
        self.stackLimit = NativeStackLimit()
        self.checked = source
        self.lexer = JSLexer(source.text, names: source.names, isModule: goal == .module)
        self.names = source.names
        self.maximumTokens = maximumTokens
        self.goal = goal
        if let context {
            self.sourceReferrer = context.dynamicImportReferrer
        } else {
            self.sourceReferrer = goal == .module ? .module(sourceName) : .script(sourceName)
        }
        let context = context ?? EvalContext()
        self.state = FunctionState(strict: strict || goal == .module, isFunction: false)
        self.state.allowsAwait = goal == .module
        self.state.allowsSuperProperty = context.allowsSuperProperty
        self.state.allowsSuperCall = context.allowsSuperCall
        self.state.allowsNewTarget = context.allowsNewTarget
        self.state.forbidsArguments = context.forbidsArguments
        self.privateNames = PrivateNames(source.names)
        self.privateNames.outer = context.privateNames
    }

    /// The tables of scopes, which are too large to make for every function.
    struct Scopes {
        var blocks = JSDeclaredNames<BlockUse>()
        var functions = JSDeclaredNames<FunctionUse>()
        var mentions = JSOpenMentions()

        var isSmallEnoughToReuse: Bool {
            blocks.innermostCount <= 4096 && functions.innermostCount <= 4096 && mentions.lastCount <= 4096
        }

        mutating func clear(in source: JSCheckedSource) {
            blocks.clear()
            functions.clear()
            mentions.clear(in: source)
        }
    }

    /// Prepares to build the tree of `node`, a function that the parser has checked before.
    init(building node: JSFunctionNode, _ function: JSUnparsedFunction) {
        let source = function.source
        let summary = function.summary
        stackLimit = NativeStackLimit()
        checked = source
        lexer = JSLexer(source.text, names: source.names, isModule: source.isModule)
        lexer.seek(to: summary.start)
        names = source.names
        maximumTokens = .max
        goal = source.isModule ? .module : .script
        sourceReferrer = node.dynamicImportReferrer
        sourcePositions = source.locations
        purpose = .build(nextFunction: function.index + 1)
        // The first pass knew what the code around the function allows.
        state = FunctionState(strict: summary.flags.contains(.strict), isFunction: true)
        state.allowsSuperProperty = true
        state.allowsSuperCall = true
        state.allowsNewTarget = true
        privateNames = PrivateNames(source.names)
        privateNames.areChecked = true
    }

    /// Parses a script, a module or the source given to `eval`.
    func parseProgram() throws -> JSProgramNode {
        // Module-level functions have the lexical redeclaration rules of a strict block.
        beginBody(isFunctionTop: goal == .script)
        let program = JSProgramNode()
        program.dynamicImportReferrer = sourceReferrer
        do {
            program.body = try statementList(directives: true, until: .endOfSource)
        } catch var failure as JSSyntaxFailure {
            try checkLexer()
            if failure.sourceOffset == nil { failure.sourceOffset = current.range.lowerBound }
            if current.kind == .eof && !failure.unsupported { failure.atEndOfInput = true }
            throw failure
        }
        try checkLexer()
        try checkDeferredErrors()
        program.strict = state.strict
        program.usesDirectEval = state.usesDirectEval
        program.varNames = state.varNames.map { names[$0] }
        program.declarations = blocks[0].declarations ?? JSDeclarations()
        if goal == .module {
            program.hasTopLevelAwait = state.hasTopLevelAwait
            program.moduleImports = moduleImports
            // Resolve exported imports directly at their original module. This
            // both preserves live identity and detects circular re-exports.
            var aliases: [JSString: (JSModuleRequest, String)] = [:]
            for entry in moduleImports {
                if case .named(let name) = entry.importedName {
                    aliases[entry.localName] = (entry.request, name)
                }
            }
            program.moduleExports = moduleExports.map { entry in
                guard case .local(let exported, let local) = entry, let (request, name) = aliases[local]
                else {
                    return entry
                }
                return .indirect(exportedName: exported, request: request, importedName: .named(name))
            }
            var seen = Set<JSModuleRequest>()
            program.moduleRequests = moduleRequests.filter { seen.insert($0).inserted }
            try validateModule(program)
        }
        return program
    }

    private func validateModule(_ program: JSProgramNode) throws {
        var exported: Set<JSString> = []
        for entry in program.moduleExports {
            let name: String? =
                switch entry {
                case .local(let exportedName, _), .indirect(let exportedName, _, _): exportedName
                case .all: nil
                }
            if let name, !exported.insert(JSString(name)).inserted {
                throw JSSyntaxFailure("duplicate export '\(name)'")
            }
        }
        for case .local(_, let localName) in program.moduleExports {
            guard blockNames.uses(of: names.intern(localName), in: 0).isEmpty else { continue }
            throw JSSyntaxFailure("exported binding '\(localName)' is not declared")
        }
    }

    /// Parse the two parts independently while applying early errors across the entire function.
    static func parseDynamicFunction(
        parameters: String,
        body: String,
        isAsync: Bool,
        isGenerator: Bool,
        referrer: JSDynamicImportReferrer?,
        limits: JSExecutionLimits
    ) throws -> JSFunctionNode {
        var scopes = Scopes()
        var hasTaggedTemplate = false
        return try parseDynamicFunction(
            parameters: parameters,
            body: body,
            isAsync: isAsync,
            isGenerator: isGenerator,
            referrer: referrer,
            limits: limits,
            reusing: &scopes,
            hasTaggedTemplate: &hasTaggedTemplate
        )
    }

    static func parseDynamicFunction(
        parameters: String,
        body: String,
        isAsync: Bool,
        isGenerator: Bool,
        referrer: JSDynamicImportReferrer?,
        limits: JSExecutionLimits,
        reusing scopes: inout Scopes,
        hasTaggedTemplate: inout Bool
    ) throws -> JSFunctionNode {
        let head = "(\(parameters)\n)"
        let block = " {\n\(body)\n}"
        guard head.utf8.count + block.utf8.count <= limits.maximumSourceLength else {
            throw JSError.budgetExceeded("source is larger than maximumSourceLength")
        }
        var context = EvalContext()
        context.dynamicImportReferrer = referrer
        let parser = JSParser(
            JSCheckedSource(JSSourceText(head)),
            maximumTokens: limits.maximumTokens,
            context: context
        )
        swap(&parser.scopes, &scopes)
        defer {
            parser.scopes.clear(in: parser.checked)
            if parser.scopes.isSmallEnoughToReuse { swap(&parser.scopes, &scopes) }
        }
        do {
            let node = try parser.function(
                name: parser.names.intern("anonymous"),
                isMethod: false,
                isAsync: isAsync,
                isGenerator: isGenerator,
                dynamicBody: block
            )
            guard let node, parser.current.kind == .eof else {
                throw JSSyntaxFailure("unexpected token after function body")
            }
            try parser.checkLexer()
            try parser.checkDeferredErrors()
            node.source = .dynamic(head: head, block: block)
            hasTaggedTemplate = parser.hasTaggedTemplate
            return node
        } catch {
            try parser.checkLexer()
            throw error
        }
    }

    func deferErrors(_ errors: LiteralErrors) {
        if errors.expression != nil || errors.pattern != nil { deferredErrors.append(errors) }
    }

    func takeLiteralErrors(from start: Int) -> LiteralErrors? {
        guard deferredErrors.last?.start == start else { return nil }
        return deferredErrors.removeLast()
    }

    func checkDeferredErrors() throws {
        for errors in deferredErrors {
            guard let first = errors.expression else { continue }
            var failure = JSSyntaxFailure(first.message)
            failure.sourceOffset = first.offset
            throw failure
        }
    }

    // MARK: Cursor

    /// The current token and up to three behind it.
    private struct Lookahead {
        var count = 0
        private var tokens = (JSToken(), JSToken(), JSToken(), JSToken())

        subscript(position: Int) -> JSToken {
            switch position {
            case 0: tokens.0
            case 1: tokens.1
            case 2: tokens.2
            default: tokens.3
            }
        }

        var current: JSToken {
            @inline(__always) get { tokens.0 }
            set { tokens.0 = newValue }
        }

        mutating func append(_ token: JSToken) {
            switch count {
            case 0: tokens.0 = token
            case 1: tokens.1 = token
            case 2: tokens.2 = token
            default: tokens.3 = token
            }
            count += 1
        }

        @inline(__always)
        mutating func removeFirst() {
            count -= 1
            if count > 0 { shift() }
        }

        private mutating func shift() { tokens = (tokens.1, tokens.2, tokens.3, tokens.3) }
    }

    /// Read on demand so an error after an advance cannot mask an earlier syntax error.
    @inline(__always)
    var current: JSToken {
        if lookahead.count == 0 { read() }
        return lookahead.current
    }

    /// The kind of the current token.
    @inline(__always)
    var kind: JSTokenKind {
        if lookahead.count == 0 { read() }
        return lookahead.current.kind
    }

    @inline(never)
    private func read() {
        guard index + lookahead.count < maximumTokens || lexer.failure != nil else {
            let error = JSError.budgetExceeded("token count is larger than maximumTokens")
            return lookahead.append(lexer.fail(error, at: lexer.offset))
        }
        lookahead.append(lexer.next())
    }

    /// The token `offset` places behind the current one, at most three.
    func peek(_ offset: Int = 1) -> JSToken {
        while lookahead.count <= offset { read() }
        return lookahead[offset]
    }

    func advance() {
        guard kind != .eof else { return }
        consumeCurrent()
    }

    @inline(__always)
    private func consumeCurrent() {
        previous = lookahead.current
        index += 1
        lookahead.removeFirst()
    }

    /// Replaces the current token, and forgets any lookahead beyond it, after the lexer read the source
    /// again for a different lexical goal.
    func replaceCurrent(_ token: JSToken) {
        lookahead.count = 1
        lookahead.current = token
    }

    /// A token to return to.
    struct Place {
        fileprivate let index: Int
        fileprivate let previous: JSToken
        fileprivate let current: JSToken

        /// Where the token starts in the source.
        var offset: Int { current.range.lowerBound }
    }

    var place: Place { Place(index: index, previous: previous, current: current) }

    func goBack(to place: Place) {
        guard index != place.index else { return }
        index = place.index
        previous = place.previous
        lexer.seek(to: place.current.range.upperBound)
        replaceCurrent(place.current)
    }

    /// Goes on behind a function that ends at `offset`.
    func goOn(behind offset: Int) {
        previous = JSToken(kind: .rightBrace, range: offset..<offset)
        index += 1
        lookahead = Lookahead()
        lexer.seek(to: offset)
    }

    /// Goes on with another source at the end of this one.
    func continueParsing(in source: String) {
        mentions.clear(in: checked)
        checked = JSCheckedSource(JSSourceText(source), names: names)
        lexer = JSLexer(checked.text, names: names)
        lookahead = Lookahead()
        deferredErrors.removeAll()
        nonArrowStarts.removeAll()
        lastParenthesized = (-1, -1)
    }

    /// Reports what stopped the lexer once the parser has reached that place.
    func checkLexer() throws {
        if lookahead.count > 0, lookahead.current.flags.contains(.failed), let failure = lexer.failure {
            throw failure
        }
    }

    /// Consumes the current token if it has the kind `kind`.
    @inline(__always)
    func consume(_ kind: JSTokenKind) -> Bool {
        guard self.kind == kind else { return false }
        consumeCurrent()
        return true
    }

    func expect(_ kind: JSTokenKind) throws {
        guard consume(kind) else { throw JSSyntaxFailure("expected '\(kind.spelling)'") }
    }

    /// Applies automatic semicolon insertion at the end of a statement.
    func consumeSemicolon() throws {
        if consume(.semicolon) { return }
        if kind == .eof || kind == .rightBrace || current.newlineBefore { return }
        throw JSSyntaxFailure("expected ';'")
    }

    /// Gives back the source text of the current function from `start` to the last token.
    func source(from start: Int) -> JSFunctionNode.Source {
        .script(lexer.source, start..<previous.range.upperBound)
    }

    func recursing<T>(_ operation: () throws -> T) throws -> T {
        guard stackLimit.hasSpace else { throw JSError.range("parser nesting is too deep") }
        return try operation()
    }

    // MARK: Identifiers

    func makeIdentifier(_ name: JSName) -> JSIdentifier {
        JSIdentifier(names[name], packed: names.packed(name))
    }

    func identifierExpression(_ name: JSName) -> JSExpression { .identifier(makeIdentifier(name)) }

    func checkIdentifierSpelling(_ token: JSToken) throws {
        let name = token.name
        if token.escaped, name.isKeyword {
            throw JSSyntaxFailure("the reserved word '\(names[name])' cannot be spelled with an escape")
        }
        if goal == .module, name == .await {
            throw JSSyntaxFailure("'await' is reserved in modules")
        }
        if state.strict, name.isStrictReserved {
            throw JSSyntaxFailure("'\(names[name])' is reserved in strict mode code")
        }
    }

    func checkIdentifier(_ token: JSToken) throws {
        try checkIdentifierSpelling(token)
        if state.isAsync, token.name == .await {
            throw JSSyntaxFailure("'await' cannot be used in an async function")
        }
        if state.isGenerator, token.name == .yield {
            throw JSSyntaxFailure("'yield' is reserved in generator functions")
        }
        if token.name == .await, state.isStaticBlock {
            throw JSSyntaxFailure("'await' is reserved in a class static block")
        }
    }

    func checkBindingName(_ name: JSName) throws {
        if state.isAsync, name == .await {
            throw JSSyntaxFailure("'await' cannot be bound in an async function")
        }
        if state.isGenerator, name == .yield {
            throw JSSyntaxFailure("'yield' cannot be bound in a generator function")
        }
        if state.strict, name.isRestricted {
            throw JSSyntaxFailure("'\(names[name])' cannot be bound in strict mode code")
        }
        if state.strict, name.isStrictReserved {
            throw JSSyntaxFailure("'\(names[name])' is reserved in strict mode code")
        }
    }

    func bindingIdentifier() throws -> JSName {
        guard kind == .identifier else { throw JSSyntaxFailure("expected identifier") }
        let token = current
        try checkIdentifier(token)
        try checkBindingName(token.name)
        advance()
        return token.name
    }

    func propertyName() throws -> JSName {
        guard kind == .identifier || kind.isKeyword else { throw JSSyntaxFailure("expected property name") }
        advance()
        return previous.name
    }

    func isLetDeclaration() -> Bool {
        guard current.isWord(.let) else { return false }
        switch peek().kind {
        case .identifier, .leftBracket, .leftBrace: return true
        default: return false
        }
    }
}
