import Foundation

final class JSParser {
    /// Declaration and control-flow state of the function, or script, that is being parsed.
    final class FunctionState {
        var strict: Bool
        let isFunction: Bool
        var isAsync = false
        var allowsAwait = false
        var usesArguments = false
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
        var varSet: Set<String> = []
        var parameters: Set<String> = []
        var labels: [(name: String, isLoop: Bool)] = []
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
        let catchParameters: Set<String>
        /// Annex B lets a `var` redeclare a catch parameter that is a plain identifier.
        let catchIsSimple: Bool
        var declarations = JSDeclarations()
        var lexicalNames: Set<String> = []
        var functionNames: Set<String> = []
        /// Async function declarations are lexical declarations even in sloppy blocks.
        /// Ordinary functions can use the Annex B block-declaration extension instead.
        var asyncFunctionNames: Set<String> = []
        /// `var` names declared in this block or in a block nested inside it.
        var varNames: Set<String> = []

        init(isFunctionTop: Bool = false, catchParameters: [String] = [], catchIsSimple: Bool = true) {
            self.isFunctionTop = isFunctionTop
            self.catchParameters = Set(catchParameters)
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
            var declared: [String: Declared] = [:]
            /// Names referred to, which may be declared later in this class or by an enclosing one.
            var used: [String] = []
        }

        var frames: [Frame] = []
        /// Names the code around a direct `eval` declares.
        var outer: Set<String> = []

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
                guard outer.contains(name) else {
                    throw JSSyntaxFailure("private name '#\(name)' is not declared")
                }
            } else {
                frames[frames.count - 1].used.append(name)
            }
        }
    }

    private enum Position {
        /// A statement list item. Declarations are allowed.
        case list
        /// The item of a label in a statement list. Sloppy code may declare a function here.
        case labelledItem
        /// A branch of an `if` statement. Annex B lets sloppy code declare a function here.
        case ifBody
        /// Any other single statement: a loop or `with` body, or a labelled statement inside one.
        case body
    }

    private static let strictReservedWords: Set<String> = [
        "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield",
    ]

    private static let binaryPrecedence: [String: Int] = [
        "??": 1, "||": 2, "&&": 3, "|": 4, "^": 5, "&": 6, "==": 7, "!=": 7, "===": 7, "!==": 7, "<": 8,
        "<=": 8, ">": 8, ">=": 8, "instanceof": 8, "in": 8, "<<": 9, ">>": 9, ">>>": 9, "+": 10, "-": 10,
        "*": 11, "/": 11, "%": 11, "**": 12,
    ]

    private static let assignmentOperators: Set<String> = [
        "=", "+=", "-=", "*=", "/=", "%=", "**=", "<<=", ">>=", ">>>=", "&=", "|=", "^=", "&&=", "||=", "??=",
    ]

    private let tokens: [JSToken]
    private let maximumTokens: Int
    private var index = 0
    private var state: FunctionState
    // Depth limits bound the grammar independently of the native stack.
    private var nesting: Int
    private let maximumNesting = 32
    private var recursion: Int
    private let maximumRecursion = 96
    private let stackLimit: JSStackLimit
    private var lastParenthesized = (start: -1, end: -1)
    /// Errors in an object literal that do not apply if the literal turns out to be an assignment pattern.
    private var deferredErrors: [(index: Int, message: String)] = []
    /// Positions of spread elements followed by a comma, which an assignment pattern does not allow.
    private var spreadsBeforeComma: [Int] = []
    private let privateNames: PrivateNames

    /// What the code around a direct `eval` allows the evaluated source to refer to.
    struct EvalContext {
        var allowsSuperProperty = false
        var allowsSuperCall = false
        var allowsNewTarget = false
        var forbidsArguments = false
        var privateNames: Set<String> = []
    }

    init(tokens: [JSToken], maximumTokens: Int, strict: Bool = false, context: EvalContext = EvalContext()) {
        self.stackLimit = JSStackLimit()
        self.tokens = tokens
        self.maximumTokens = maximumTokens
        self.state = FunctionState(strict: strict, isFunction: false)
        self.state.allowsSuperProperty = context.allowsSuperProperty
        self.state.allowsSuperCall = context.allowsSuperCall
        self.state.allowsNewTarget = context.allowsNewTarget
        self.state.forbidsArguments = context.forbidsArguments
        self.privateNames = PrivateNames()
        self.privateNames.outer = context.privateNames
        self.nesting = 0
        self.recursion = 0
    }

    private init(tokens: [JSToken], parent: JSParser) {
        self.tokens = tokens
        self.maximumTokens = parent.maximumTokens
        self.stackLimit = parent.stackLimit
        self.state = parent.state
        self.privateNames = parent.privateNames
        self.nesting = parent.nesting
        self.recursion = parent.recursion
    }

    /// Parses a script or the source given to `eval`.
    func parseProgram() throws -> JSProgramNode {
        let top = BlockState(isFunctionTop: true)
        state.blocks = [top]
        let program = JSProgramNode()
        do {
            program.body = try statementList(directives: true) { $0 == .eof }
        } catch var failure as JSSyntaxFailure {
            if failure.tokenIndex == nil { failure.tokenIndex = index }
            if current.kind == .eof && !failure.unsupported { failure.atEndOfInput = true }
            throw failure
        }
        try checkDeferredErrors()
        program.strict = state.strict
        program.varNames = state.varNames
        program.declarations = top.declarations
        return program
    }

    /// Parses the parameters and body given to the `Function` constructor.
    func parseFunctionConstructorBody(name: String) throws -> JSFunctionNode {
        let node = try function(name: name, isMethod: false)
        guard current.kind == .eof else { throw JSSyntaxFailure("unexpected token after function body") }
        try checkDeferredErrors()
        return node
    }

    private func checkDeferredErrors() throws {
        if let first = deferredErrors.first {
            var failure = JSSyntaxFailure(first.message)
            failure.tokenIndex = first.index
            throw failure
        }
    }

    // MARK: Cursor

    private var current: JSToken { tokens[index] }

    private func peek(_ offset: Int = 1) -> JSToken.Kind {
        tokens[min(index + offset, tokens.count - 1)].kind
    }

    private func advance() { if index < tokens.count - 1 { index += 1 } }

    private func isPunctuator(_ value: String) -> Bool { current.kind == .punctuator(value) }
    private func isKeyword(_ value: String) -> Bool { current.kind == .keyword(value) }

    private func consume(_ value: String) -> Bool {
        guard isPunctuator(value) else { return false }
        advance()
        return true
    }

    private func consumeKeyword(_ value: String) -> Bool {
        guard isKeyword(value) else { return false }
        advance()
        return true
    }

    private func expect(_ value: String) throws {
        guard consume(value) else { throw JSSyntaxFailure("expected '\(value)'") }
    }

    /// Applies automatic semicolon insertion at the end of a statement.
    private func consumeSemicolon() throws {
        if consume(";") { return }
        if current.kind == .eof || isPunctuator("}") || current.newlineBefore { return }
        throw JSSyntaxFailure("expected ';'")
    }

    private func checkDepth(_ depth: Int, limit: Int) throws {
        guard depth < limit, stackLimit.hasSpace else {
            throw JSError.range("parser nesting is too deep")
        }
    }

    private func nested<T>(_ operation: () throws -> T) throws -> T {
        try checkDepth(nesting, limit: maximumNesting)
        nesting += 1
        defer { nesting -= 1 }
        return try operation()
    }

    private func recursing<T>(_ operation: () throws -> T) throws -> T {
        try checkDepth(recursion, limit: maximumRecursion)
        recursion += 1
        defer { recursion -= 1 }
        return try operation()
    }

    // MARK: Identifiers and declarations

    private func checkIdentifier(_ name: String, token: JSToken) throws {
        if token.escaped, JSLexer.keywords.contains(name) {
            throw JSSyntaxFailure("the reserved word '\(name)' cannot be spelled with an escape")
        }
        if state.isAsync, name == "await" {
            throw JSSyntaxFailure("'await' cannot be used in an async function")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
        if name == "await", state.isStaticBlock {
            throw JSSyntaxFailure("'await' is reserved in a class static block")
        }
    }

    private func checkBindingName(_ name: String) throws {
        if state.isAsync, name == "await" {
            throw JSSyntaxFailure("'await' cannot be bound in an async function")
        }
        if state.strict, name == "eval" || name == "arguments" {
            throw JSSyntaxFailure("'\(name)' cannot be bound in strict mode code")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
    }

    private func bindingIdentifier() throws -> String {
        guard case .identifier(let name) = current.kind else { throw JSSyntaxFailure("expected identifier") }
        try checkIdentifier(name, token: current)
        try checkBindingName(name)
        advance()
        return name
    }

    private func propertyName() throws -> String {
        switch current.kind {
        case .identifier(let name), .keyword(let name):
            advance()
            return name
        default: throw JSSyntaxFailure("expected property name")
        }
    }

    private func declareVar(_ name: String) throws {
        for block in state.blocks.reversed() {
            if block.lexicalNames.contains(name)
                || (!block.isFunctionTop && block.functionNames.contains(name))
            {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            if !block.catchIsSimple, block.catchParameters.contains(name) {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.varNames.insert(name)
        }
        if state.varSet.insert(name).inserted { state.varNames.append(name) }
    }

    private func declareLexical(_ name: String, isConstant: Bool) throws {
        guard name != "let" else { throw JSSyntaxFailure("'let' cannot be a lexically bound name") }
        guard let block = state.blocks.last else { return }
        if block.lexicalNames.contains(name) || block.functionNames.contains(name)
            || block.varNames.contains(name) || block.catchParameters.contains(name)
            || (block.isFunctionTop && state.isFunction && state.parameters.contains(name))
        {
            throw JSSyntaxFailure("'\(name)' has already been declared")
        }
        block.lexicalNames.insert(name)
        block.declarations.lexicals.append(JSLexicalName(name: name, isConstant: isConstant))
    }

    private func declareFunction(_ node: JSFunctionNode) throws {
        guard let name = node.name, let block = state.blocks.last else { return }
        if block.isFunctionTop {
            guard !block.lexicalNames.contains(name) else {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.varNames.insert(name)
            block.functionNames.insert(name)
        } else {
            if block.lexicalNames.contains(name) || block.varNames.contains(name)
                || block.catchParameters.contains(name)
                || ((state.strict || node.isAsync || block.asyncFunctionNames.contains(name))
                    && block.functionNames.contains(name))
            {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.functionNames.insert(name)
            if node.isAsync { block.asyncFunctionNames.insert(name) }
            // Annex B.3.3 only applies to ordinary block-level function declarations.
            let conflicts = state.blocks.dropLast().contains {
                $0.lexicalNames.contains(name) || $0.catchParameters.contains(name)
            }
            if !state.strict, !node.isAsync, !conflicts, !state.parameters.contains(name) {
                node.hoistsToVarScope = true
                if state.varSet.insert(name).inserted { state.varNames.append(name) }
            }
        }
        block.declarations.functions.append(node)
    }

    private func isLetDeclaration() -> Bool {
        guard case .identifier("let") = current.kind, !current.escaped else { return false }
        switch peek() {
        case .identifier, .punctuator("["), .punctuator("{"): return true
        default: return false
        }
    }

    // MARK: Statements

    private func statementList(directives: Bool, until isEnd: (JSToken.Kind) -> Bool) throws -> [JSStatement]
    {
        var statements: [JSStatement] = []
        var inPrologue = directives
        var directiveTokens: [Int] = []
        while !isEnd(current.kind) {
            guard current.kind != .eof else { throw JSSyntaxFailure("unexpected end of input") }
            let start = index
            if inPrologue, case .string(let text) = current.kind {
                let token = current
                statements.append(try statement(.list))
                let endsStatement =
                    index == start + 1 || (index == start + 2 && tokens[start + 1].kind == .punctuator(";"))
                if endsStatement {
                    directiveTokens.append(start)
                    if text == "use strict", !token.escaped {
                        state.strict = true
                        state.hasStrictDirective = true
                        if directiveTokens.contains(where: { tokens[$0].legacyOctal }) {
                            throw JSSyntaxFailure("octal escape in strict mode code")
                        }
                    }
                } else {
                    inPrologue = false
                }
                continue
            }
            inPrologue = false
            statements.append(try statement(.list))
        }
        return statements
    }

    private func statement(_ position: Position) throws -> JSStatement {
        try recursing { try unguardedStatement(position) }
    }

    private func unguardedStatement(_ position: Position) throws -> JSStatement {
        switch current.kind {
        case .punctuator(";"):
            advance()
            return .empty
        case .punctuator("{"):
            advance()
            return .block(try block())
        case .keyword("var"): return try variableStatement(.var)
        case .keyword("const"):
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            return try variableStatement(.const)
        case .identifier("let") where position == .list && isLetDeclaration():
            return try variableStatement(.let)
        case .identifier("let") where peek() == .punctuator("["):
            // An expression statement cannot start with `let [`.
            throw JSSyntaxFailure("a declaration cannot be a statement body")
        case .keyword("function"): return try functionDeclaration(position)
        case .keyword("class"):
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            return try classDeclaration()
        case .keyword("import"), .keyword("export"): throw JSSyntaxFailure.unsupported("module syntax")
        case .identifier("async") where peek() == .keyword("function") && !tokens[index + 1].newlineBefore:
            advance()
            return try functionDeclaration(position, isAsync: true)
        case .keyword("return"): return try returnStatement()
        case .keyword("if"): return try ifStatement()
        case .keyword("while"):
            advance()
            try expect("(")
            let condition = try expression()
            try expect(")")
            return .while(condition, try loopBody())
        case .keyword("do"):
            advance()
            let body = try loopBody()
            guard consumeKeyword("while") else { throw JSSyntaxFailure("expected 'while'") }
            try expect("(")
            let condition = try expression()
            try expect(")")
            _ = consume(";")
            return .doWhile(body, condition)
        case .keyword("for"): return try forStatement()
        case .keyword("break"), .keyword("continue"): return try jumpStatement()
        case .keyword("throw"):
            advance()
            guard !current.newlineBefore else { throw JSSyntaxFailure("line break after 'throw'") }
            let value = try expression()
            try consumeSemicolon()
            return .throw(value)
        case .keyword("try"): return try tryStatement()
        case .keyword("switch"): return try switchStatement()
        case .keyword("with"):
            guard !state.strict else { throw JSSyntaxFailure("'with' in strict mode code") }
            advance()
            try expect("(")
            let object = try expression()
            try expect(")")
            return .with(object, try statement(.body))
        case .keyword("debugger"):
            advance()
            try consumeSemicolon()
            return .debugger
        case .identifier(let name) where peek() == .punctuator(":"):
            return try labeledStatement(name, position: position)
        default:
            let value = try expression()
            try consumeSemicolon()
            return .expression(value)
        }
    }

    private func block(catchParameters: [String] = [], catchIsSimple: Bool = true) throws -> JSBlockNode {
        try nested {
            let scope = BlockState(catchParameters: catchParameters, catchIsSimple: catchIsSimple)
            state.blocks.append(scope)
            defer { state.blocks.removeLast() }
            let statements = try statementList(directives: false) { $0 == .punctuator("}") }
            advance()
            return JSBlockNode(statements: statements, declarations: scope.declarations)
        }
    }

    private func returnStatement() throws -> JSStatement {
        guard state.isFunction, !state.isStaticBlock else {
            throw JSSyntaxFailure("'return' outside a function")
        }
        advance()
        var value: JSExpression?
        if !isPunctuator(";"), !isPunctuator("}"), current.kind != .eof, !current.newlineBefore {
            value = try expression()
        }
        try consumeSemicolon()
        return .return(value)
    }

    private func variableStatement(_ kind: JSVariableKind) throws -> JSStatement {
        advance()
        let declarators = try variableDeclarations(kind, allowIn: true)
        try consumeSemicolon()
        return .variable(kind, declarators)
    }

    private func variableDeclarations(_ kind: JSVariableKind, allowIn: Bool, inForHead: Bool = false) throws
        -> [JSVariableDeclarator]
    {
        var declarators: [JSVariableDeclarator] = []
        repeat {
            let pattern = try bindingPattern { name in
                if kind == .var {
                    try self.declareVar(name)
                } else {
                    try self.declareLexical(name, isConstant: kind == .const)
                }
            }
            var name = ""
            if case .target(.identifier(let identifier)) = pattern { name = identifier }
            var initializer: JSExpression?
            if consume("=") {
                initializer = try assignment(allowIn: allowIn)
                if !name.isEmpty { initializer?.inferName(name) }
            } else if kind == .const || name.isEmpty, !inForHead {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            declarators.append(
                JSVariableDeclarator(
                    name: name,
                    pattern: name.isEmpty ? pattern : nil,
                    initializer: initializer
                )
            )
        } while consume(",")
        return declarators
    }

    /// Parses a binding pattern and reports each name it binds to `declare`.
    private func bindingPattern(_ declare: (String) throws -> Void) throws -> JSPattern {
        try recursing {
            if consume("[") {
                var elements: [JSPatternElement?] = []
                var rest: JSPattern?
                while !consume("]") {
                    if consume(",") {
                        elements.append(nil)
                        continue
                    }
                    if consume("...") {
                        rest = try bindingPattern(declare)
                        guard consume("]") else { throw JSSyntaxFailure("a rest element must be last") }
                        break
                    }
                    elements.append(try bindingElement(declare))
                    if !isPunctuator("]") { try expect(",") }
                }
                return .array(elements, rest: rest)
            }
            if consume("{") {
                var properties: [JSPatternProperty] = []
                var rest: JSPattern?
                while !consume("}") {
                    if consume("...") {
                        let name = try bindingIdentifier()
                        try declare(name)
                        rest = .target(.identifier(name))
                        guard consume("}") else { throw JSSyntaxFailure("a rest element must be last") }
                        break
                    }
                    let keyToken = current
                    let (key, _) = try propertyKey()
                    if consume(":") {
                        properties.append(JSPatternProperty(key: key, element: try bindingElement(declare)))
                    } else {
                        guard case .identifier(let name) = keyToken.kind else {
                            throw JSSyntaxFailure("expected ':'")
                        }
                        try checkIdentifier(name, token: keyToken)
                        try checkBindingName(name)
                        try declare(name)
                        var initializer: JSExpression?
                        if consume("=") {
                            initializer = try assignment()
                            initializer?.inferName(name)
                        }
                        properties.append(
                            JSPatternProperty(
                                key: key,
                                element: JSPatternElement(
                                    pattern: .target(.identifier(name)),
                                    initializer: initializer
                                )
                            )
                        )
                    }
                    if !isPunctuator("}") { try expect(",") }
                }
                return .object(properties, rest: rest)
            }
            let name = try bindingIdentifier()
            try declare(name)
            return .target(.identifier(name))
        }
    }

    private func bindingElement(_ declare: (String) throws -> Void) throws -> JSPatternElement {
        let pattern = try bindingPattern(declare)
        var initializer: JSExpression?
        if consume("=") {
            initializer = try assignment()
            if case .target(.identifier(let name)) = pattern { initializer?.inferName(name) }
        }
        return JSPatternElement(pattern: pattern, initializer: initializer)
    }

    /// Reinterprets an array or object literal as an assignment pattern.
    private func toPattern(_ expression: JSExpression) throws -> JSPattern {
        switch expression {
        case .identifier, .member, .privateMember:
            try checkTarget(expression, operation: "=")
            return .target(expression)
        case .array(let values):
            var elements: [JSPatternElement?] = []
            var rest: JSPattern?
            for (position, value) in values.enumerated() {
                guard let value else {
                    elements.append(nil)
                    continue
                }
                if case .spread(let inner) = value {
                    guard position == values.count - 1 else {
                        throw JSSyntaxFailure("a rest element must be last")
                    }
                    rest = try toPattern(inner)
                } else {
                    elements.append(try toPatternElement(value))
                }
            }
            return .array(elements, rest: rest)
        case .object(let properties):
            var members: [JSPatternProperty] = []
            var rest: JSPattern?
            for (position, property) in properties.enumerated() {
                switch property.kind {
                case .value, .prototype:
                    if case .function(let node) = property.value, node.isMethod {
                        throw JSSyntaxFailure("invalid assignment target")
                    }
                    members.append(
                        JSPatternProperty(key: property.key, element: try toPatternElement(property.value))
                    )
                case .spread:
                    guard position == properties.count - 1 else {
                        throw JSSyntaxFailure("a rest element must be last")
                    }
                    switch property.value {
                    case .identifier, .member, .privateMember: rest = try toPattern(property.value)
                    default: throw JSSyntaxFailure("invalid rest target")
                    }
                case .getter, .setter: throw JSSyntaxFailure("invalid assignment target")
                }
            }
            return .object(members, rest: rest)
        default: throw JSSyntaxFailure("invalid assignment target")
        }
    }

    private func toPatternElement(_ expression: JSExpression) throws -> JSPatternElement {
        switch expression {
        case .assignment(let target, "=", let initializer):
            return JSPatternElement(pattern: try toPattern(target), initializer: initializer)
        case .destructure(let pattern, let initializer):
            return JSPatternElement(pattern: pattern, initializer: initializer)
        default: return JSPatternElement(pattern: try toPattern(expression), initializer: nil)
        }
    }

    /// The target of an assignment or of a `for-in` or `for-of` head that began at token `start`.
    private func assignmentPattern(_ expression: JSExpression, from start: Int) throws -> JSPattern {
        switch expression {
        case .array, .object:
            guard !isParenthesized(from: start) else { throw JSSyntaxFailure("invalid assignment target") }
            let pattern = try toPattern(expression)
            guard !spreadsBeforeComma.contains(where: { $0 >= start && $0 < index }) else {
                throw JSSyntaxFailure("a rest element must be last")
            }
            deferredErrors.removeAll { $0.index >= start && $0.index < index }
            return pattern
        default:
            try checkTarget(expression, operation: "=")
            return .target(expression)
        }
    }

    private var isContextualOf: Bool {
        if case .identifier("of") = current.kind { return !current.escaped }
        return false
    }

    private func functionDeclaration(_ position: Position, isAsync: Bool = false) throws -> JSStatement {
        guard !isAsync || position == .list else {
            throw JSSyntaxFailure("an async function declaration must be in a statement list")
        }
        advance()
        if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator function") }
        guard case .identifier(let name) = current.kind else {
            throw JSSyntaxFailure("expected function name")
        }
        try checkIdentifier(name, token: current)
        advance()
        switch position {
        case .list, .labelledItem:
            guard position == .list || !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be labelled in strict mode code")
            }
            let node = try function(name: name, isMethod: false, isAsync: isAsync)
            try declareFunction(node)
            return .function(node)
        case .ifBody:
            guard !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be a statement body in strict mode code")
            }
            let scope = BlockState()
            state.blocks.append(scope)
            defer { state.blocks.removeLast() }
            let node = try function(name: name, isMethod: false, isAsync: isAsync)
            try declareFunction(node)
            return .block(JSBlockNode(statements: [.function(node)], declarations: scope.declarations))
        case .body: throw JSSyntaxFailure("a function declaration cannot be a statement body")
        }
    }

    private func ifStatement() throws -> JSStatement {
        // An `else if` chain is parsed iteratively so that its length does not consume parser depth.
        var arms: [(JSExpression, JSStatement)] = []
        var alternative: JSStatement?
        while true {
            advance()
            try expect("(")
            let condition = try expression()
            try expect(")")
            arms.append((condition, try statement(.ifBody)))
            guard consumeKeyword("else") else { break }
            if isKeyword("if") { continue }
            alternative = try statement(.ifBody)
            break
        }
        var result = alternative
        for (condition, consequent) in arms.reversed() { result = .if(condition, consequent, result) }
        return result ?? .empty
    }

    private func loopBody() throws -> JSStatement {
        state.loopDepth += 1
        defer { state.loopDepth -= 1 }
        return try statement(.body)
    }

    private func forStatement() throws -> JSStatement {
        advance()
        if case .identifier("await") = current.kind { throw JSSyntaxFailure.unsupported("for-await-of") }
        try expect("(")
        let head = BlockState()
        state.blocks.append(head)
        defer { state.blocks.removeLast() }

        var initializer: JSStatement?
        var perIteration: [JSLexicalName] = []
        if consume(";") {
            // No initializer.
        } else if isKeyword("var") || isKeyword("const") || isLetDeclaration() {
            let kind: JSVariableKind = isKeyword("var") ? .var : (isKeyword("const") ? .const : .let)
            advance()
            let declarators = try variableDeclarations(kind, allowIn: false, inForHead: true)
            if isKeyword("in") || isContextualOf {
                let isOf = isContextualOf
                guard declarators.count == 1 else {
                    throw JSSyntaxFailure("a for-in or for-of head declares exactly one binding")
                }
                let hasInitializer = declarators[0].initializer != nil
                guard
                    !hasInitializer
                        || (!isOf && kind == .var && !state.strict && declarators[0].pattern == nil)
                else { throw JSSyntaxFailure("a for-in or for-of declaration cannot have an initializer") }
                advance()
                let object = isOf ? try assignment() : try expression()
                try expect(")")
                let loop = JSStatement.forIn(
                    kind: kind,
                    target: declarators[0].pattern ?? .target(.identifier(declarators[0].name)),
                    object: object,
                    body: try loopBody(),
                    isOf: isOf
                )
                guard hasInitializer else { return loop }
                return .block(JSBlockNode(statements: [.variable(.var, declarators), loop]))
            }
            if declarators.contains(where: { $0.initializer == nil && (kind == .const || $0.pattern != nil) })
            {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            try expect(";")
            initializer = .variable(kind, declarators)
            if kind != .var { perIteration = head.declarations.lexicals }
        } else {
            let start = index
            let startsWithLet = current.kind == .identifier("let")
            let value = try expression(allowIn: false)
            if isKeyword("in") || isContextualOf {
                let isOf = isContextualOf
                if isOf, startsWithLet { throw JSSyntaxFailure("a for-of head cannot start with 'let'") }
                if isOf, case .identifier("async") = value, !tokens[start].escaped, index == start + 1 {
                    throw JSSyntaxFailure("a for-of head cannot start with 'async of'")
                }
                let target = try assignmentPattern(value, from: start)
                advance()
                let object = isOf ? try assignment() : try expression()
                try expect(")")
                return .forIn(kind: nil, target: target, object: object, body: try loopBody(), isOf: isOf)
            }
            try expect(";")
            initializer = .expression(value)
        }
        let test = isPunctuator(";") ? nil : try expression()
        try expect(";")
        let update = isPunctuator(")") ? nil : try expression()
        try expect(")")
        return .for(
            initializer: initializer,
            test: test,
            update: update,
            body: try loopBody(),
            perIteration: perIteration
        )
    }

    private func jumpStatement() throws -> JSStatement {
        let isBreak = isKeyword("break")
        advance()
        var label: String?
        if case .identifier(let name) = current.kind, !current.newlineBefore {
            guard let target = state.labels.last(where: { $0.name == name }) else {
                throw JSSyntaxFailure("undefined label '\(name)'")
            }
            guard isBreak || target.isLoop else {
                throw JSSyntaxFailure("'continue' must target an iteration statement")
            }
            label = name
            advance()
        } else if isBreak {
            guard state.loopDepth + state.switchDepth > 0 else {
                throw JSSyntaxFailure("'break' outside a loop or switch")
            }
        } else {
            guard state.loopDepth > 0 else { throw JSSyntaxFailure("'continue' outside a loop") }
        }
        try consumeSemicolon()
        return isBreak ? .break(label) : .continue(label)
    }

    private func labeledStatement(_ name: String, position: Position) throws -> JSStatement {
        try checkIdentifier(name, token: current)
        guard !state.labels.contains(where: { $0.name == name }) else {
            throw JSSyntaxFailure("label '\(name)' has already been declared")
        }
        advance()
        advance()
        var cursor = index
        while case .identifier = tokens[cursor].kind, cursor + 1 < tokens.count,
            tokens[cursor + 1].kind == .punctuator(":")
        {
            cursor += 2
        }
        let isLoop = [.keyword("for"), .keyword("while"), .keyword("do")].contains(tokens[cursor].kind)
        state.labels.append((name, isLoop))
        defer { state.labels.removeLast() }
        // A label keeps the position of a statement list. Anywhere else its item is a plain statement,
        // so a labelled function cannot be the body of an `if`, a loop or a `with`.
        return .labeled(
            name,
            try statement(position == .list || position == .labelledItem ? .labelledItem : .body)
        )
    }

    private func tryStatement() throws -> JSStatement {
        advance()
        try expect("{")
        let body = try block()
        var parameter: JSPattern?
        var handler: JSBlockNode?
        var finalizer: JSBlockNode?
        if consumeKeyword("catch") {
            var names: [String] = []
            if consume("(") {
                parameter = try bindingPattern { names.append($0) }
                guard Set(names).count == names.count else {
                    throw JSSyntaxFailure("duplicate name in a catch parameter")
                }
                try expect(")")
            }
            try expect("{")
            handler = try block(catchParameters: names, catchIsSimple: parameter?.isIdentifier ?? true)
        }
        if consumeKeyword("finally") {
            try expect("{")
            finalizer = try block()
        }
        guard handler != nil || finalizer != nil else {
            throw JSSyntaxFailure("expected 'catch' or 'finally'")
        }
        return .try(body, parameter: parameter, handler: handler, finalizer: finalizer)
    }

    private func switchStatement() throws -> JSStatement {
        advance()
        try expect("(")
        let discriminant = try expression()
        try expect(")")
        try expect("{")
        return try nested {
            let scope = BlockState()
            state.blocks.append(scope)
            state.switchDepth += 1
            defer {
                state.blocks.removeLast()
                state.switchDepth -= 1
            }
            var cases: [JSSwitchCase] = []
            var hasDefault = false
            while !consume("}") {
                var test: JSExpression?
                if consumeKeyword("case") {
                    test = try expression()
                } else if consumeKeyword("default") {
                    guard !hasDefault else { throw JSSyntaxFailure("more than one 'default' clause") }
                    hasDefault = true
                } else {
                    throw JSSyntaxFailure("expected 'case' or 'default'")
                }
                try expect(":")
                let body = try statementList(directives: false) {
                    $0 == .punctuator("}") || $0 == .keyword("case") || $0 == .keyword("default")
                }
                cases.append(JSSwitchCase(test: test, body: body))
            }
            return .switch(discriminant, cases, scope.declarations)
        }
    }

    // MARK: Functions

    /// Parses the parameter list and body of a function. The `function` keyword and name are consumed.
    private func function(
        name: String?,
        isMethod: Bool,
        kind: JSFunctionNode.Kind = .normal,
        isAsync: Bool = false
    ) throws
        -> JSFunctionNode
    {
        try nested {
            if isAsync, name == "await" {
                throw JSSyntaxFailure("'await' cannot be bound in an async function")
            }
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            inner.isAsync = isAsync
            inner.allowsSuperProperty = isMethod
            inner.allowsSuperCall = kind == .derivedConstructor
            inner.allowsNewTarget = true
            state = inner
            defer { state = outer }

            let node = JSFunctionNode()
            node.kind = kind
            node.name = name
            node.isMethod = isMethod
            node.isAsync = isAsync
            try expect("(")
            try formalParameters(of: node)
            inner.parameters = Set(node.parameters)
            inner.allowsAwait = isAsync
            guard consume("{") else { throw JSSyntaxFailure("expected function body") }
            try finish(node, state: inner)
            return node
        }
    }

    /// Parses a parameter list after its opening parenthesis, up to and including the closing one.
    private func formalParameters(of node: JSFunctionNode) throws {
        var formals: [JSParameter] = []
        var isSimple = true
        var countsTowardsLength = true
        while !consume(")") {
            if consume("...") {
                let pattern = try bindingPattern { node.parameters.append($0) }
                formals.append(
                    JSParameter(element: JSPatternElement(pattern: pattern, initializer: nil), isRest: true)
                )
                isSimple = false
                guard consume(")") else { throw JSSyntaxFailure("a rest parameter must be last") }
                break
            }
            let element = try bindingElement { node.parameters.append($0) }
            if element.initializer != nil { countsTowardsLength = false }
            if countsTowardsLength { node.length += 1 }
            if !element.pattern.isIdentifier || element.initializer != nil { isSimple = false }
            formals.append(JSParameter(element: element, isRest: false))
            if !isPunctuator(")") { try expect(",") }
        }
        node.formals = isSimple ? nil : formals
    }

    /// Parses a function body up to its closing brace and applies the checks that depend on strictness.
    private func finish(_ node: JSFunctionNode, state inner: FunctionState) throws {
        let top = BlockState(isFunctionTop: true)
        inner.blocks = [top]
        node.body = try statementList(directives: true) { $0 == .punctuator("}") }
        advance()
        if node.formals != nil, inner.hasStrictDirective {
            throw JSSyntaxFailure("a function with non-simple parameters cannot declare 'use strict'")
        }
        try finishDeclarations(of: node, state: inner, top: top)
    }

    private func finishDeclarations(of node: JSFunctionNode, state inner: FunctionState, top: BlockState)
        throws
    {
        node.strict = inner.strict
        node.usesArguments = inner.usesArguments
        node.varNames = inner.varNames
        node.declarations = top.declarations
        if inner.strict || node.formals != nil || node.isArrow || node.isMethod {
            var seen: Set<String> = []
            for name in node.parameters where !seen.insert(name).inserted {
                throw JSSyntaxFailure("duplicate parameter name '\(name)'")
            }
        }
        guard inner.strict else { return }
        for name in node.parameters + (node.name.map { [$0] } ?? []) {
            if name == "eval" || name == "arguments" || JSParser.strictReservedWords.contains(name) {
                throw JSSyntaxFailure("'\(name)' cannot be bound in strict mode code")
            }
        }
    }

    // MARK: Classes

    private func classDeclaration() throws -> JSStatement {
        advance()
        guard case .identifier(let name) = current.kind else {
            throw JSSyntaxFailure("expected class name")
        }
        let node = try classDefinition(name: try classBindingName(name))
        try declareLexical(name, isConstant: false)
        return .classDeclaration(node)
    }

    private func classBindingName(_ name: String) throws -> String {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        try checkIdentifier(name, token: current)
        try checkBindingName(name)
        advance()
        return name
    }

    /// Parses a class after its optional name. All of a class definition is strict mode code.
    private func classDefinition(name: String?) throws -> JSClassNode {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        return try nested {
            var heritage: JSExpression?
            if consumeKeyword("extends") { heritage = try leftHandSide() }
            // The heritage is outside the scope of the private names the body declares.
            privateNames.frames.append(PrivateNames.Frame())
            var isOpen = true
            defer { if isOpen { privateNames.frames.removeLast() } }
            try expect("{")
            var constructor: JSFunctionNode?
            var members: [JSClassMember] = []
            while !consume("}") {
                if consume(";") { continue }
                var isStatic = false
                if case .identifier("static") = current.kind, !current.escaped {
                    switch peek() {
                    case .punctuator("("), .punctuator("="), .punctuator(";"), .punctuator("}"): break
                    case .punctuator("{"):
                        advance()
                        advance()
                        let block = try classElementFunction(isStaticBlock: true) {
                            let body = try statementList(directives: false) { $0 == .punctuator("}") }
                            advance()
                            return body
                        }
                        members.append(
                            JSClassMember(
                                key: .fixed(""),
                                privateName: nil,
                                kind: .staticBlock,
                                isStatic: true,
                                function: block
                            )
                        )
                        continue
                    default:
                        isStatic = true
                        advance()
                    }
                }
                if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator method") }
                var kind = JSClassMember.Kind.method
                let isAsync = try consumeAsyncMethodPrefix()
                let keyToken = current
                if !isAsync, case .identifier(let word) = keyToken.kind, !keyToken.escaped,
                    ["get", "set"].contains(word)
                {
                    switch peek() {
                    case .punctuator("("), .punctuator("="), .punctuator(";"), .punctuator("}"): break
                    default:
                        kind = word == "get" ? .getter : .setter
                        advance()
                    }
                }
                var key = JSPropertyNode.Key.fixed("")
                var fixedName: String?
                var privateName: String?
                if case .privateName(let text) = current.kind {
                    guard text != "constructor" else {
                        throw JSSyntaxFailure("a private name cannot be '#constructor'")
                    }
                    advance()
                    privateName = text
                } else {
                    (key, fixedName) = try propertyKey()
                }

                guard isPunctuator("(") else {
                    guard !isAsync else { throw JSSyntaxFailure("expected '(' after an async method name") }
                    guard kind == .method else {
                        throw JSSyntaxFailure("expected '(' after an accessor name")
                    }
                    if privateName == nil,
                        fixedName == "constructor" || (isStatic && fixedName == "prototype")
                    {
                        throw JSSyntaxFailure("a class field cannot be named '\(fixedName ?? "")'")
                    }
                    if let privateName { try privateNames.declare(privateName, .field, isStatic: isStatic) }
                    var initializer: JSFunctionNode?
                    if consume("=") {
                        let inferredName = privateName.map { "#" + $0 } ?? fixedName
                        initializer = try classElementFunction(isStaticBlock: false) {
                            let value = try assignment()
                            value.inferName(inferredName)
                            return [.return(value)]
                        }
                    }
                    try consumeSemicolon()
                    members.append(
                        JSClassMember(
                            key: key,
                            privateName: privateName,
                            kind: .field,
                            isStatic: isStatic,
                            function: initializer
                        )
                    )
                    continue
                }

                if privateName == nil, !isStatic, fixedName == "constructor" {
                    guard kind == .method else {
                        throw JSSyntaxFailure("a class constructor cannot be an accessor")
                    }
                    guard !isAsync else {
                        throw JSSyntaxFailure("a class constructor cannot be an async method")
                    }
                    guard constructor == nil else { throw JSSyntaxFailure("duplicate class constructor") }
                    constructor = try function(
                        name: name,
                        isMethod: true,
                        kind: heritage == nil ? .baseConstructor : .derivedConstructor
                    )
                    continue
                }
                if privateName == nil, isStatic, fixedName == "prototype" {
                    throw JSSyntaxFailure("a class cannot have a static member named 'prototype'")
                }
                let node = try function(name: nil, isMethod: true, isAsync: isAsync)
                let count = node.formals?.count ?? node.parameters.count
                if kind != .method {
                    guard count == (kind == .getter ? 0 : 1), node.formals?.contains(where: \.isRest) != true
                    else { throw JSSyntaxFailure("wrong number of accessor parameters") }
                }
                if let privateName { try privateNames.declare(privateName, kind, isStatic: isStatic) }
                members.append(
                    JSClassMember(
                        key: key,
                        privateName: privateName,
                        kind: kind,
                        isStatic: isStatic,
                        function: node
                    )
                )
            }
            let frame = privateNames.frames.removeLast()
            isOpen = false
            for name in frame.used where frame.declared[name] == nil { try privateNames.use(name) }
            let node = JSClassNode(
                constructor: constructor ?? defaultConstructor(name, derived: heritage != nil)
            )
            node.name = name
            node.heritage = heritage
            node.members = members
            node.privateNames = frame.declared.keys.sorted()
            return node
        }
    }

    /// Parses a field initializer or the statements of a static block as the body of a method.
    private func classElementFunction(isStaticBlock: Bool, _ body: () throws -> [JSStatement]) throws
        -> JSFunctionNode
    {
        try nested {
            let outer = state
            let inner = FunctionState(strict: true, isFunction: true)
            inner.allowsSuperProperty = true
            inner.allowsNewTarget = true
            inner.forbidsArguments = true
            inner.isStaticBlock = isStaticBlock
            state = inner
            defer { state = outer }
            let top = BlockState(isFunctionTop: true)
            inner.blocks = [top]
            let node = JSFunctionNode()
            node.isMethod = true
            node.forbidsArguments = true
            node.body = try body()
            try finishDeclarations(of: node, state: inner, top: top)
            return node
        }
    }

    private func defaultConstructor(_ name: String?, derived: Bool) -> JSFunctionNode {
        let node = JSFunctionNode()
        node.kind = derived ? .derivedConstructor : .baseConstructor
        node.isDefaultConstructor = true
        node.name = name
        node.isMethod = true
        node.strict = true
        return node
    }

    private enum ArrowHead {
        case identifier(String)
        case list
        case asyncIdentifier(String)
        case asyncList
    }

    /// Recognises `name =>` and `(...) =>` without consuming anything.
    private func arrowHead() throws -> ArrowHead? {
        if case .identifier("async") = current.kind, !tokens[min(index + 1, tokens.count - 1)].newlineBefore {
            if case .identifier(let name) = peek(), peek(2) == .punctuator("=>") {
                return .asyncIdentifier(name)
            }
            if peek() == .punctuator("(") {
                let saved = index
                index += 1
                defer { index = saved }
                guard let head = try arrowHead() else { return nil }
                if case .list = head { return .asyncList }
            }
        }
        if case .identifier(let name) = current.kind, peek() == .punctuator("=>") {
            try checkIdentifier(name, token: current)
            return .identifier(name)
        }
        guard isPunctuator("(") else { return nil }
        var depth = 0
        var cursor = index
        scan: while cursor < tokens.count {
            switch tokens[cursor].kind {
            case .punctuator("("), .punctuator("["), .punctuator("{"): depth += 1
            case .punctuator(")"), .punctuator("]"), .punctuator("}"): depth -= 1
            case .eof: return nil
            default: break
            }
            cursor += 1
            if depth == 0 { break scan }
        }
        guard cursor < tokens.count, tokens[cursor].kind == .punctuator("=>") else { return nil }
        return .list
    }

    private func arrowFunction(_ head: ArrowHead, allowIn: Bool) throws -> JSExpression {
        try nested {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            inner.allowsSuperProperty = outer.allowsSuperProperty
            inner.allowsSuperCall = outer.allowsSuperCall
            inner.allowsNewTarget = outer.allowsNewTarget
            inner.forbidsArguments = outer.forbidsArguments
            state = inner
            defer {
                state = outer
                if inner.usesArguments { outer.usesArguments = true }
            }
            let node = JSFunctionNode()
            node.isArrow = true
            let isAsync: Bool =
                switch head {
                case .asyncIdentifier, .asyncList: true
                case .identifier, .list: false
                }
            node.isAsync = isAsync
            inner.isAsync = isAsync
            switch head {
            case .identifier(let name):
                advance()
                node.parameters = [name]
                node.length = 1
            case .list:
                advance()
                try formalParameters(of: node)
            case .asyncIdentifier(let name):
                advance()
                advance()
                node.parameters = [name]
                node.length = 1
            case .asyncList:
                advance()
                guard isPunctuator("(") else { throw JSSyntaxFailure("expected async arrow parameters") }
                advance()
                try formalParameters(of: node)
            }
            guard isPunctuator("=>"), !current.newlineBefore else {
                throw JSSyntaxFailure("expected '=>' after arrow parameters")
            }
            advance()
            inner.parameters = Set(node.parameters)
            for name in node.parameters { try checkBindingName(name) }
            inner.allowsAwait = isAsync
            if consume("{") {
                try finish(node, state: inner)
            } else {
                let top = BlockState(isFunctionTop: true)
                inner.blocks = [top]
                node.body = [.return(try assignment(allowIn: allowIn))]
                try finishDeclarations(of: node, state: inner, top: top)
            }
            return .function(node)
        }
    }

    // MARK: Expressions

    private func expression(allowIn: Bool = true) throws -> JSExpression {
        let first = try assignment(allowIn: allowIn)
        guard isPunctuator(",") else { return first }
        var expressions = [first]
        while consume(",") { expressions.append(try assignment(allowIn: allowIn)) }
        return .sequence(expressions)
    }

    private func assignment(allowIn: Bool = true) throws -> JSExpression {
        try recursing {
            if let head = try arrowHead() { return try arrowFunction(head, allowIn: allowIn) }
            let start = index
            let left = try conditional(allowIn: allowIn)
            return try assignmentTail(left, from: start, allowIn: allowIn)
        }
    }

    private func assignmentTail(
        _ left: JSExpression,
        from start: Int,
        allowIn: Bool
    ) throws -> JSExpression {
        if isPunctuator("=>") { throw JSSyntaxFailure("invalid arrow function parameter list") }
        guard case .punctuator(let operation) = current.kind,
            JSParser.assignmentOperators.contains(operation)
        else { return left }
        // Parenthesized targets give no name to an anonymous function assigned to them.
        let namesFunction = tokens[start].kind != .punctuator("(")
        if operation == "=" {
            switch left {
            case .array, .object:
                let pattern = try assignmentPattern(left, from: start)
                advance()
                return .destructure(pattern, try assignment(allowIn: allowIn))
            default: break
            }
        }
        try checkTarget(left, operation: operation)
        advance()
        let right = try assignment(allowIn: allowIn)
        if namesFunction, case .identifier(let name) = left, ["=", "&&=", "||=", "??="].contains(operation) {
            right.inferName(name)
        }
        return .assignment(left, operation, right)
    }

    private func checkTarget(_ target: JSExpression, operation: String) throws {
        switch target {
        case .identifier(let name):
            if state.strict, name == "eval" || name == "arguments" {
                throw JSSyntaxFailure("'\(name)' cannot be assigned in strict mode code")
            }
        case .member, .superMember, .privateMember: break
        case .call:
            // Web-compatible behaviour: sloppy code reports this as a ReferenceError when it runs.
            // Logical assignment postdates that allowance and always rejects a call.
            if state.strict || ["&&=", "||=", "??="].contains(operation) {
                throw JSSyntaxFailure("invalid assignment target")
            }
        default: throw JSSyntaxFailure("invalid assignment target")
        }
    }

    private func conditional(allowIn: Bool) throws -> JSExpression {
        let condition = try binary(minimumPrecedence: 1, allowIn: allowIn)
        guard consume("?") else { return condition }
        let consequent = try assignment(allowIn: true)
        try expect(":")
        return .conditional(condition, consequent, try assignment(allowIn: allowIn))
    }

    private func binaryOperator(allowIn: Bool) -> String? {
        switch current.kind {
        case .punctuator(let text): return JSParser.binaryPrecedence[text] == nil ? nil : text
        case .keyword("instanceof"): return "instanceof"
        case .keyword("in"): return allowIn ? "in" : nil
        default: return nil
        }
    }

    private func isParenthesized(from start: Int) -> Bool {
        lastParenthesized.start == start && lastParenthesized.end == index
    }

    private static func isLogical(_ expression: JSExpression) -> Bool {
        if case .binary(_, let operation, _) = expression { return operation == "||" || operation == "&&" }
        return false
    }

    private func binary(minimumPrecedence: Int, allowIn: Bool) throws -> JSExpression {
        let start = index
        var left = try binaryOperand(minimumPrecedence: minimumPrecedence, allowIn: allowIn)
        if isPunctuator("**"), Self.unaryOperator(tokens[start].kind) != nil {
            throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
        }
        var leftParenthesized = isParenthesized(from: start)
        while let operation = binaryOperator(allowIn: allowIn),
            let precedence = JSParser.binaryPrecedence[operation], precedence >= minimumPrecedence
        {
            advance()
            let rightStart = index
            let right = try recursing {
                try binary(
                    minimumPrecedence: operation == "**" ? precedence : precedence + 1,
                    allowIn: allowIn
                )
            }
            if operation == "??" {
                let rightParenthesized = isParenthesized(from: rightStart)
                if (JSParser.isLogical(left) && !leftParenthesized)
                    || (JSParser.isLogical(right) && !rightParenthesized)
                {
                    throw JSSyntaxFailure("'??' cannot be mixed with '||' or '&&' without parentheses")
                }
            }
            left = .binary(left, operation, right)
            leftParenthesized = false
        }
        return left
    }

    private func binaryOperand(minimumPrecedence: Int, allowIn: Bool) throws -> JSExpression {
        if case .privateName(let name) = current.kind {
            guard allowIn, peek() == .keyword("in"), minimumPrecedence <= 8 else {
                throw JSSyntaxFailure("unexpected private name '#\(name)'")
            }
            try privateNames.use(name)
            advance()
            advance()
            return .privateIn(name, try recursing { try binary(minimumPrecedence: 9, allowIn: allowIn) })
        }
        return try unary()
    }

    private static func unaryOperator(_ kind: JSToken.Kind) -> String? {
        switch kind {
        case .punctuator(let text) where ["+", "-", "~", "!"].contains(text): text
        case .keyword(let text) where ["delete", "void", "typeof"].contains(text): text
        default: nil
        }
    }

    private func unary() throws -> JSExpression {
        if case .identifier("await") = current.kind, state.allowsAwait {
            advance()
            return .await(try recursing { try unary() })
        }
        if isPunctuator("++") || isPunctuator("--") {
            let delta: Double = isPunctuator("++") ? 1 : -1
            advance()
            let operand = try recursing { try unary() }
            try checkTarget(operand, operation: "++")
            return .update(operand, delta: delta, prefix: true)
        }
        if let operation = Self.unaryOperator(current.kind) {
            advance()
            let operand = try recursing { try unary() }
            if operation == "delete", state.strict, case .identifier = operand {
                throw JSSyntaxFailure("an unqualified name cannot be deleted in strict mode code")
            }
            if operation == "delete" {
                var target = operand
                if case .optionalChain(let chain) = target { target = chain }
                switch target {
                case .privateMember, .optionalPrivateMember:
                    throw JSSyntaxFailure("a private member cannot be deleted")
                default: break
                }
            }
            return .unary(operation, operand)
        }
        return try postfix(leftHandSide())
    }

    private func postfix(_ value: JSExpression) throws -> JSExpression {
        guard isPunctuator("++") || isPunctuator("--"), !current.newlineBefore else { return value }
        try checkTarget(value, operation: "++")
        let delta: Double = isPunctuator("++") ? 1 : -1
        advance()
        return .update(value, delta: delta, prefix: false)
    }

    private func arguments() throws -> [JSExpression] {
        var values: [JSExpression] = []
        while !consume(")") {
            values.append(consume("...") ? .spread(try assignment()) : try assignment())
            if !isPunctuator(")") { try expect(",") }
        }
        return values
    }

    private func newExpression() throws -> JSExpression {
        advance()
        if consume(".") {
            guard case .identifier("target") = current.kind, !current.escaped else {
                throw JSSyntaxFailure("expected 'target' after 'new.'")
            }
            guard state.allowsNewTarget else { throw JSSyntaxFailure("'new.target' outside a function") }
            advance()
            return .newTarget
        }
        return try recursing {
            var callee = isKeyword("new") ? try newExpression() : try primary()
            while true {
                if consume(".") {
                    callee = try member(of: callee)
                } else if consume("[") {
                    let key = try expression()
                    try expect("]")
                    callee = .member(callee, key)
                } else if isPunctuator("?.") {
                    throw JSSyntaxFailure("an optional chain cannot be the callee of 'new'")
                } else if case .template(let raw) = current.kind {
                    let (parts, expressions) = try consumeLiteral { try templateParts(raw, tagged: true) }
                    callee = .taggedTemplate(
                        callee,
                        JSTemplateSite(cooked: parts.strings, raw: parts.raw),
                        expressions
                    )
                } else {
                    break
                }
            }
            return .new(callee, consume("(") ? try arguments() : [])
        }
    }

    /// Parses the name after `.` or `?.`.
    private func member(of object: JSExpression, optional: Bool = false) throws -> JSExpression {
        if case .privateName(let name) = current.kind {
            try privateNames.use(name)
            advance()
            return optional ? .optionalPrivateMember(object, name) : .privateMember(object, name)
        }
        let key = JSExpression.literal(.string(try propertyName()))
        return optional ? .optionalMember(object, key) : .member(object, key)
    }

    private func leftHandSide() throws -> JSExpression {
        let base = isKeyword("new") ? try newExpression() : try primary()
        return try memberAndCallChain(base)
    }

    private func memberAndCallChain(_ base: JSExpression) throws -> JSExpression {
        var value = base
        var isOptionalChain = false
        while true {
            if consume(".") {
                value = try member(of: value)
            } else if consume("?.") {
                isOptionalChain = true
                if consume("(") {
                    value = .optionalCall(value, try arguments())
                } else if consume("[") {
                    let key = try expression()
                    try expect("]")
                    value = .optionalMember(value, key)
                } else if case .template = current.kind {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                } else {
                    value = try member(of: value, optional: true)
                }
            } else if consume("[") {
                let key = try expression()
                try expect("]")
                value = .member(value, key)
            } else if consume("(") {
                value = .call(value, try arguments())
            } else if case .template = current.kind {
                guard !isOptionalChain else {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                }
                guard case .template(let raw) = current.kind else { break }
                let (parts, expressions) = try consumeLiteral { try templateParts(raw, tagged: true) }
                value = .taggedTemplate(
                    value,
                    JSTemplateSite(cooked: parts.strings, raw: parts.raw),
                    expressions
                )
            } else {
                break
            }
        }
        return isOptionalChain ? .optionalChain(value) : value
    }

    private func primary() throws -> JSExpression {
        switch current.kind {
        case .keyword("function"): return try functionExpression()
        case .identifier("async") where peek() == .keyword("function") && !tokens[index + 1].newlineBefore:
            advance()
            return try functionExpression(isAsync: true)
        case .keyword("class"): return try classExpression()
        case .keyword("super"): return try superExpression()
        case .keyword("import"): throw JSSyntaxFailure.unsupported("module syntax")
        case .punctuator("("):
            let start = index
            advance()
            return try nested {
                let value = try expression()
                try expect(")")
                lastParenthesized = (start, index)
                return value
            }
        case .punctuator("["):
            advance()
            return try nested {
                var values: [JSExpression?] = []
                while !consume("]") {
                    if consume(",") {
                        values.append(nil)
                        continue
                    }
                    if consume("...") {
                        values.append(.spread(try assignment()))
                        if isPunctuator(",") { spreadsBeforeComma.append(index) }
                    } else {
                        values.append(try assignment())
                    }
                    if !isPunctuator("]") { try expect(",") }
                }
                return .array(values)
            }
        case .punctuator("{"):
            advance()
            return try nested { try objectLiteral() }
        default: return try primaryValue()
        }
    }

    private func functionExpression(isAsync: Bool = false) throws -> JSExpression {
        advance()
        if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator function") }
        var name: String?
        if case .identifier(let value) = current.kind {
            try checkIdentifier(value, token: current)
            name = value
            advance()
        }
        let node = try function(name: name, isMethod: false, isAsync: isAsync)
        node.bindsOwnName = name != nil
        return .function(node)
    }

    private func classExpression() throws -> JSExpression {
        advance()
        var name: String?
        if case .identifier(let value) = current.kind { name = try classBindingName(value) }
        return .class(try classDefinition(name: name))
    }

    private func superExpression() throws -> JSExpression {
        advance()
        if consume("(") {
            guard state.allowsSuperCall else {
                throw JSSyntaxFailure("'super' call outside a derived constructor")
            }
            return .superCall(try arguments())
        }
        guard state.allowsSuperProperty else { throw JSSyntaxFailure("'super' outside a method") }
        if consume(".") { return .superMember(.literal(.string(try propertyName()))) }
        guard consume("[") else { throw JSSyntaxFailure("expected a property after 'super'") }
        let key = try expression()
        try expect("]")
        return .superMember(key)
    }

    private func primaryValue() throws -> JSExpression {
        let token = current
        switch token.kind {
        case .number(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            return .literal(.number(value))
        case .string(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            return .literal(.string(value))
        case .template(let raw):
            return try consumeLiteral { try template(raw) }
        case .regularExpression(let pattern, let flags):
            return try consumeLiteral { .regExp(pattern, try JSInterpreter.compileRegExp(pattern, flags)) }
        case .identifier(let name):
            try checkIdentifier(name, token: token)
            if name == "arguments", state.forbidsArguments {
                throw JSSyntaxFailure(
                    "'arguments' is not allowed in a class field initializer or static block"
                )
            }
            if name == "arguments" || name == "eval" { state.usesArguments = true }
            advance()
            return .identifier(name)
        case .keyword("true"):
            advance()
            return .literal(.boolean(true))
        case .keyword("false"):
            advance()
            return .literal(.boolean(false))
        case .keyword("null"):
            advance()
            return .literal(.null)
        case .keyword("this"):
            advance()
            return .this
        default: throw JSSyntaxFailure("expected expression")
        }
    }

    private func objectLiteral() throws -> JSExpression {
        var properties: [JSPropertyNode] = []
        var hasPrototype = false
        while !consume("}") {
            if consume("...") {
                properties.append(JSPropertyNode(key: .fixed(""), kind: .spread, value: try assignment()))
                if isPunctuator(",") { spreadsBeforeComma.append(index) }
                if !isPunctuator("}") { try expect(",") }
                continue
            }
            if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator method") }
            var kind = JSPropertyNode.Kind.value
            let isAsync = try consumeAsyncMethodPrefix()
            let keyToken = current
            if !isAsync, case .identifier(let word) = keyToken.kind, !keyToken.escaped,
                ["get", "set"].contains(word)
            {
                switch peek() {
                case .punctuator(":"), .punctuator("("), .punctuator(","), .punctuator("}"), .punctuator("="):
                    break
                default:
                    kind = word == "get" ? .getter : .setter
                    advance()
                }
            }
            let (key, fixedName) = try propertyKey()
            if isAsync {
                guard isPunctuator("(") else {
                    throw JSSyntaxFailure("expected '(' after an async method name")
                }
                let node = try function(name: nil, isMethod: true, isAsync: true)
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if kind != .value {
                let node = try function(name: nil, isMethod: true)
                node.inferredName = fixedName.map { (kind == .getter ? "get " : "set ") + $0 }
                let count = node.formals?.count ?? node.parameters.count
                guard count == (kind == .getter ? 0 : 1), node.formals?.contains(where: \.isRest) != true
                else {
                    throw JSSyntaxFailure("wrong number of accessor parameters")
                }
                properties.append(JSPropertyNode(key: key, kind: kind, value: .function(node)))
            } else if isPunctuator("(") {
                let node = try function(name: nil, isMethod: true)
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if consume(":") {
                let value = try assignment()
                if case .fixed("__proto__") = key {
                    if hasPrototype { deferredErrors.append((index - 1, "duplicate __proto__ property")) }
                    hasPrototype = true
                    properties.append(JSPropertyNode(key: key, kind: .prototype, value: value))
                } else {
                    value.inferName(fixedName)
                    properties.append(JSPropertyNode(key: key, kind: .value, value: value))
                }
            } else {
                guard case .identifier(let name) = keyToken.kind else {
                    throw JSSyntaxFailure("expected ':'")
                }
                try checkIdentifier(name, token: keyToken)
                if name == "arguments" || name == "eval" { state.usesArguments = true }
                var value = JSExpression.identifier(name)
                if isPunctuator("=") {
                    // Only valid if the literal is reinterpreted as an assignment pattern.
                    deferredErrors.append((index, "invalid shorthand property initializer"))
                    advance()
                    let initializer = try assignment()
                    initializer.inferName(name)
                    value = .assignment(value, "=", initializer)
                }
                properties.append(JSPropertyNode(key: key, kind: .value, value: value))
            }
            if !isPunctuator("}") { try expect(",") }
        }
        return .object(properties)
    }

    /// Consumes the contextual `async` prefix of a method, leaving an ordinary property named `async` alone.
    private func consumeAsyncMethodPrefix() throws -> Bool {
        guard case .identifier("async") = current.kind, !current.escaped, !tokens[index + 1].newlineBefore
        else {
            return false
        }
        switch peek() {
        case .punctuator(":"), .punctuator("("), .punctuator(","), .punctuator("}"), .punctuator("="),
            .punctuator(";"):
            return false
        case .punctuator("*"):
            throw JSSyntaxFailure.unsupported("an async generator method")
        default:
            advance()
            return true
        }
    }

    /// Parses a property key. The second result is the key when it is known before evaluation.
    private func propertyKey() throws -> (JSPropertyNode.Key, String?) {
        let token = current
        switch token.kind {
        case .identifier(let name), .keyword(let name):
            advance()
            return (.fixed(name), name)
        case .string(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            return (.fixed(value), value)
        case .number(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            let name = JSNumber.string(from: value)
            return (.fixed(name), name)
        case .punctuator("["):
            advance()
            let value = try assignment()
            try expect("]")
            return (.computed(value), nil)
        default: throw JSSyntaxFailure("expected property name")
        }
    }

    /// Nested parsers work on fragments. Anchor their failures to the literal in this script,
    /// keeping the outer cursor after the token for incomplete-input detection.
    private func consumeLiteral<T>(_ operation: () throws -> T) throws -> T {
        let start = index
        advance()
        do { return try operation() } catch var failure as JSSyntaxFailure {
            failure.tokenIndex = start
            throw failure
        }
    }

    private func template(_ raw: String) throws -> JSExpression {
        let (parts, expressions) = try templateParts(raw, tagged: false)
        return .template(parts.strings.map { $0 ?? "" }, expressions)
    }

    private func templateParts(_ raw: String, tagged: Bool) throws -> (
        (strings: [String?], raw: [String], expressions: [String]), [JSExpression]
    ) {
        let parts = try JSLexer.templateParts(of: raw, tagged: tagged)
        var expressions: [JSExpression] = []
        for source in parts.expressions {
            let tokens = try JSLexer(source: source, maximumTokens: maximumTokens).lex()
            let parser = JSParser(tokens: tokens, parent: self)
            let value = try parser.expression()
            guard parser.current.kind == .eof else {
                throw JSSyntaxFailure("unexpected token in a template interpolation")
            }
            try parser.checkDeferredErrors()
            expressions.append(value)
        }
        return (parts, expressions)
    }
}

extension JSExpression {
    fileprivate func inferName(_ name: String?) {
        switch self {
        case .function(let node) where node.name == nil: node.inferredName = name
        case .class(let node) where node.name == nil: node.inferredName = name
        default: break
        }
    }
}
