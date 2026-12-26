import Foundation
import Platform

final class JSParser {
    enum Goal { case script, module }
    let goal: Goal
    let sourceReferrer: JSDynamicImportReferrer?

    /// Declaration and control-flow state of the function, or script, that is being parsed.
    final class FunctionState {
        var strict: Bool
        let isFunction: Bool
        var isAsync = false
        var allowsAwait = false
        var hasTopLevelAwait = false
        var isGenerator = false
        var allowsYield = false
        var usesArguments = false
        var usesDirectEval = false
        var usesThis = false
        var usesFunctionObject = false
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
        var varNames: [String] = []
        var varSet: Set<JSString> = []
        /// The names in `varSet` that a `var` statement declares.
        var declaredVars: Set<JSString> = []
        /// How many functions in blocks declare each name as a variable too.
        var hoistedCounts: [JSString: Int] = [:]
        var parameters: Set<JSString> = []
        var labels: [(name: JSString, isLoop: Bool)] = []
        var loopDepth = 0
        var switchDepth = 0
        var blocks: [BlockState] = []

        init(strict: Bool, isFunction: Bool) {
            self.strict = strict
            self.isFunction = isFunction
        }
    }

    final class BlockState {
        let isFunctionTop: Bool
        let catchParameters: Set<JSString>
        /// Annex B lets a `var` redeclare a catch parameter that is a plain identifier.
        let catchIsSimple: Bool
        var declarations = JSDeclarations()
        var lexicalNames: Set<JSString> = []
        var functionNames: Set<JSString> = []
        /// Async and generator functions stay lexical even in sloppy blocks.
        /// Ordinary functions can use the Annex B block-declaration extension instead.
        var lexicalFunctionNames: Set<JSString> = []
        /// `var` names declared in this block or in a block nested inside it.
        var varNames: Set<JSString> = []
        /// The functions of blocks nested inside this one that also declare a variable of the function.
        var hoistedFunctions: [JSString: [JSFunctionNode]] = [:]

        init(isFunctionTop: Bool = false, catchParameters: [String] = [], catchIsSimple: Bool = true) {
            self.isFunctionTop = isFunctionTop
            self.catchParameters = Set(catchParameters.lazy.map { JSString($0) })
            self.catchIsSimple = catchIsSimple
        }
    }

    /// The private names of the classes being parsed, innermost last.
    final class PrivateNames {
        struct Declared {
            var isStatic: Bool
            var hasGetter = false
            var hasSetter = false
            var isAccessorOnly = true
        }

        struct Frame {
            var declared: [JSString: Declared] = [:]
            /// Names referred to, which may be declared later in this class or by an enclosing one.
            var used: [String] = []
        }

        var frames: [Frame] = []
        /// Names the code around a direct `eval` declares.
        var outer: Set<JSString> = []

        func declare(_ name: String, _ kind: JSClassMember.Kind, isStatic: Bool) throws {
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
                    throw JSSyntaxFailure("private name '#\(name)' has already been declared")
                }
                entry.isAccessorOnly = false
            }
            frames[frames.count - 1].declared[name] = entry
        }

        func use(_ name: String) throws {
            if frames.isEmpty {
                guard outer.contains(JSString(name)) else {
                    throw JSSyntaxFailure("private name '#\(name)' is not declared")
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

    static let strictReservedWords: Set<String> = [
        "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield",
    ]

    static let binaryOperators: [String: (operation: JSBinaryOperator, precedence: Int)] = {
        let levels: [[JSBinaryOperator]] = [
            [.nullishCoalescing], [.logicalOr], [.logicalAnd], [.bitwiseOr], [.bitwiseXor], [.bitwiseAnd],
            [.looselyEqual, .looselyNotEqual, .strictlyEqual, .strictlyNotEqual],
            [.lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .instanceOf, .inOperator],
            [.leftShift, .rightShift, .unsignedRightShift], [.add, .subtract],
            [.multiply, .divide, .remainder], [.power],
        ]
        var result: [String: (JSBinaryOperator, Int)] = [:]
        for (level, operators) in levels.enumerated() {
            for op in operators { result[op.rawValue] = (op, level + 1) }
        }
        return result
    }()

    var tokens: JSLexer {
        didSet { cachedCurrent = nil }
    }
    func makeIdentifier(_ name: String) -> JSIdentifier {
        JSIdentifier(name)
    }

    func identifierExpression(_ name: String) -> JSExpression {
        .identifier(JSIdentifier(name))
    }
    var sourcePositions: JSParseLocations?
    var index = 0 {
        didSet { if index != oldValue { cachedCurrent = nil } }
    }
    private var cachedCurrent: JSToken?
    var state: FunctionState
    private let stackLimit: NativeStackLimit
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
        var expression: (index: Int, message: String)?
        var pattern: String?
    }
    var deferredErrors: [LiteralErrors] = []
    var moduleImports: [JSImportEntry] = []
    var moduleExports: [JSExportEntry] = []
    var moduleRequests: [JSModuleRequest] = []
    let privateNames: PrivateNames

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
        tokens: JSLexer,
        strict: Bool = false,
        goal: Goal = .script,
        sourceName: String? = nil,
        context: EvalContext? = nil
    ) {
        self.stackLimit = NativeStackLimit()
        self.tokens = tokens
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
        self.privateNames = PrivateNames()
        self.privateNames.outer = context.privateNames
    }

    /// Parses a script, a module or the source given to `eval`.
    func parseProgram() throws -> JSProgramNode {
        // Module-level functions have the lexical redeclaration rules of a strict block.
        let top = BlockState(isFunctionTop: goal == .script)
        state.blocks = [top]
        let program = JSProgramNode()
        program.dynamicImportReferrer = sourceReferrer
        do {
            program.body = try statementList(directives: true) { $0 == .eof }
        } catch var failure as JSSyntaxFailure {
            try tokens.checkFailure(at: index)
            if failure.tokenIndex == nil { failure.tokenIndex = index }
            if current.kind == .eof && !failure.unsupported { failure.atEndOfInput = true }
            throw failure
        }
        try tokens.checkFailure(at: index)
        try checkDeferredErrors()
        program.strict = state.strict
        program.usesDirectEval = state.usesDirectEval
        program.varNames = state.varNames
        program.declarations = top.declarations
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
            try validateModule(program, top: top)
        }
        return program
    }

    private func validateModule(_ program: JSProgramNode, top: BlockState) throws {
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
            let key = JSString(localName)
            if top.lexicalNames.contains(key) || top.functionNames.contains(key) || top.varNames.contains(key)
            {
                continue
            }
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
        let head = "(\(parameters)\n)"
        let block = " {\n\(body)\n}"
        guard head.utf8.count + block.utf8.count <= limits.maximumSourceLength else {
            throw JSError.budgetExceeded("source is larger than maximumSourceLength")
        }
        var context = EvalContext()
        context.dynamicImportReferrer = referrer
        let parser = JSParser(
            tokens: JSLexer(source: head, maximumTokens: limits.maximumTokens),
            context: context
        )
        do {
            let node = try parser.function(
                name: "anonymous",
                isMethod: false,
                isAsync: isAsync,
                isGenerator: isGenerator,
                dynamicBody: block
            )
            guard parser.current.kind == .eof else {
                throw JSSyntaxFailure("unexpected token after function body")
            }
            try parser.tokens.checkFailure(at: parser.index)
            try parser.checkDeferredErrors()
            node.source = .dynamic(head: head, block: block)
            return node
        } catch {
            try parser.tokens.checkFailure(at: parser.index)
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
            failure.tokenIndex = first.index
            throw failure
        }
    }

    // MARK: Cursor

    /// Read on demand so an error after an advance cannot mask an earlier syntax error.
    /// Rescanning a slash or template brace only discards lookahead beyond this token.
    @inline(__always)
    var current: JSToken {
        if let cachedCurrent { return cachedCurrent }
        return loadCurrent()
    }

    private func loadCurrent() -> JSToken {
        let token = tokens[index]
        cachedCurrent = token
        return token
    }

    func peek(_ offset: Int = 1) -> JSToken.Kind {
        tokens[index + offset].kind
    }

    func advance() {
        if case .eof = current.kind { return }
        index += 1
    }

    func isPunctuator(_ value: String) -> Bool {
        guard case .punctuator(let text) = current.kind else { return false }
        return text == value
    }

    func isKeyword(_ value: String) -> Bool {
        guard case .keyword(let text) = current.kind else { return false }
        return text == value
    }

    func consume(_ value: String) -> Bool {
        guard isPunctuator(value) else { return false }
        index += 1
        return true
    }

    func consumeKeyword(_ value: String) -> Bool {
        guard isKeyword(value) else { return false }
        index += 1
        return true
    }

    func expect(_ value: String) throws {
        guard consume(value) else { throw JSSyntaxFailure("expected '\(value)'") }
    }

    /// Applies automatic semicolon insertion at the end of a statement.
    func consumeSemicolon() throws {
        if consume(";") { return }
        if current.kind == .eof || isPunctuator("}") || current.newlineBefore { return }
        throw JSSyntaxFailure("expected ';'")
    }

    func recursing<T>(_ operation: () throws -> T) throws -> T {
        guard stackLimit.hasSpace else { throw JSError.range("parser nesting is too deep") }
        return try operation()
    }

    // MARK: Identifiers and declarations

    func checkIdentifierSpelling(_ name: String, token: JSToken) throws {
        if token.escaped, JSLexer.keywords.contains(name) {
            throw JSSyntaxFailure("the reserved word '\(name)' cannot be spelled with an escape")
        }
        if goal == .module, name == "await" {
            throw JSSyntaxFailure("'await' is reserved in modules")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
    }

    func checkIdentifier(_ name: String, token: JSToken) throws {
        try checkIdentifierSpelling(name, token: token)
        if state.isAsync, name == "await" {
            throw JSSyntaxFailure("'await' cannot be used in an async function")
        }
        if state.isGenerator, name == "yield" {
            throw JSSyntaxFailure("'yield' is reserved in generator functions")
        }
        if name == "await", state.isStaticBlock {
            throw JSSyntaxFailure("'await' is reserved in a class static block")
        }
    }

    func checkBindingName(_ name: String) throws {
        if state.isAsync, name == "await" {
            throw JSSyntaxFailure("'await' cannot be bound in an async function")
        }
        if state.isGenerator, name == "yield" {
            throw JSSyntaxFailure("'yield' cannot be bound in a generator function")
        }
        if state.strict, name == "eval" || name == "arguments" {
            throw JSSyntaxFailure("'\(name)' cannot be bound in strict mode code")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
    }

    func bindingIdentifier() throws -> String {
        guard case .identifier(let name) = current.kind else { throw JSSyntaxFailure("expected identifier") }
        try checkIdentifier(name, token: current)
        try checkBindingName(name)
        advance()
        return name
    }

    func propertyName() throws -> String {
        switch current.kind {
        case .identifier(let name), .keyword(let name):
            advance()
            return name
        default: throw JSSyntaxFailure("expected property name")
        }
    }

    func declareVar(_ name: String) throws {
        let key = JSString(name)
        for block in state.blocks.reversed() {
            if block.lexicalNames.contains(key)
                || (!block.isFunctionTop && block.functionNames.contains(key))
            {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            if !block.catchIsSimple, block.catchParameters.contains(key) {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.varNames.insert(key)
        }
        state.declaredVars.insert(key)
        if state.varSet.insert(key).inserted { state.varNames.append(name) }
    }

    func declareLexical(_ name: String, isConstant: Bool) throws {
        guard name != "let" else { throw JSSyntaxFailure("'let' cannot be a lexically bound name") }
        guard let block = state.blocks.last else { return }
        let key = JSString(name)
        if block.lexicalNames.contains(key) || block.functionNames.contains(key)
            || block.varNames.contains(key) || block.catchParameters.contains(key)
            || (block.isFunctionTop && state.isFunction && state.parameters.contains(key))
        {
            throw JSSyntaxFailure("'\(name)' has already been declared")
        }
        // A function in a block inside this one declares no variable that this name would collide with.
        if !block.hoistedFunctions.isEmpty, let nodes = block.hoistedFunctions.removeValue(forKey: key) {
            for node in nodes where node.hoistsToVarScope {
                node.hoistsToVarScope = false
                state.hoistedCounts[key, default: 1] -= 1
            }
            if state.hoistedCounts[key] == 0, !state.declaredVars.contains(key),
                state.varSet.remove(key) != nil
            {
                state.hoistedCounts[key] = nil
                state.varNames.removeAll { $0 == name }
            }
        }
        block.lexicalNames.insert(key)
        block.declarations.lexicals.append(
            JSLexicalName(name: name, isConstant: isConstant, layout: block.declarations.layout)
        )
    }

    func declareFunction(_ node: JSFunctionNode) throws {
        guard let block = state.blocks.last else { return }
        let name = node.declarationName
        let key = JSString(name)
        if block.isFunctionTop {
            guard !block.lexicalNames.contains(key) else {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.varNames.insert(key)
            block.functionNames.insert(key)
        } else {
            let isLexical = state.strict || node.isAsync || node.isGenerator
            if block.lexicalNames.contains(key) || block.varNames.contains(key)
                || block.catchParameters.contains(key)
                || ((isLexical || block.lexicalFunctionNames.contains(key))
                    && block.functionNames.contains(key))
            {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.functionNames.insert(key)
            if isLexical { block.lexicalFunctionNames.insert(key) }
            // Annex B.3.3 only applies to ordinary block-level function declarations.
            // A variable can have the name of a catch parameter that is a plain identifier.
            let conflicts = state.blocks.dropLast().contains {
                $0.lexicalNames.contains(key) || !$0.catchIsSimple && $0.catchParameters.contains(key)
            }
            if !isLexical, !conflicts, !state.parameters.contains(key) {
                node.hoistsToVarScope = true
                state.hoistedCounts[key, default: 0] += 1
                for outer in state.blocks.dropLast() { outer.hoistedFunctions[key, default: []].append(node) }
                if state.varSet.insert(key).inserted { state.varNames.append(name) }
            }
        }
        block.declarations.functions.append(node)
    }

    func isLetDeclaration() -> Bool {
        guard case .identifier("let") = current.kind, !current.escaped else { return false }
        switch peek() {
        case .identifier, .punctuator("["), .punctuator("{"): return true
        default: return false
        }
    }
}
