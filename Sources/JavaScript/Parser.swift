import Foundation

final class JSParser {
    /// Declaration and control-flow state of the function, or script, that is being parsed.
    final class FunctionState {
        var strict: Bool
        let isFunction: Bool
        var usesArguments = false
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
        let catchParameter: String?
        var declarations = JSDeclarations()
        var lexicalNames: Set<String> = []
        var functionNames: Set<String> = []
        /// `var` names declared in this block or in a block nested inside it.
        var varNames: Set<String> = []

        init(isFunctionTop: Bool = false, catchParameter: String? = nil) {
            self.isFunctionTop = isFunctionTop
            self.catchParameter = catchParameter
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
    // This recursive-descent parser rejects deep nesting before it can exhaust the small stacks used by
    // parallel Swift Testing jobs. Replace it with an explicit parser stack before increasing these limits.
    private var nesting: Int
    private let maximumNesting = 16
    private var recursion: Int
    private let maximumRecursion = 96
    private var lastParenthesized = (start: -1, end: -1)

    init(tokens: [JSToken], maximumTokens: Int, strict: Bool = false) {
        self.tokens = tokens
        self.maximumTokens = maximumTokens
        self.state = FunctionState(strict: strict, isFunction: false)
        self.nesting = 0
        self.recursion = 0
    }

    private init(tokens: [JSToken], parent: JSParser) {
        self.tokens = tokens
        self.maximumTokens = parent.maximumTokens
        self.state = parent.state
        self.nesting = parent.nesting
        self.recursion = parent.recursion
    }

    /// Parses a script or the source given to `eval`.
    func parseProgram() throws -> JSProgramNode {
        let top = BlockState(isFunctionTop: true)
        state.blocks = [top]
        let program = JSProgramNode()
        program.body = try statementList(directives: true) { $0 == .eof }
        program.strict = state.strict
        program.varNames = state.varNames
        program.declarations = top.declarations
        return program
    }

    /// Parses the parameters and body given to the `Function` constructor.
    func parseFunctionConstructorBody(name: String) throws -> JSFunctionNode {
        let node = try function(name: name, isMethod: false)
        guard current.kind == .eof else { throw JSSyntaxFailure("unexpected token after function body") }
        return node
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

    private func nested<T>(_ operation: () throws -> T) throws -> T {
        guard nesting < maximumNesting else { throw JSError.range("parser nesting is too deep") }
        nesting += 1
        defer { nesting -= 1 }
        return try operation()
    }

    private func recursing<T>(_ operation: () throws -> T) throws -> T {
        guard recursion < maximumRecursion else { throw JSError.range("parser nesting is too deep") }
        recursion += 1
        defer { recursion -= 1 }
        return try operation()
    }

    // MARK: Identifiers and declarations

    private func checkIdentifier(_ name: String, token: JSToken) throws {
        if token.escaped, JSLexer.keywords.contains(name) {
            throw JSSyntaxFailure("the reserved word '\(name)' cannot be spelled with an escape")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
    }

    private func checkBindingName(_ name: String) throws {
        if state.strict, name == "eval" || name == "arguments" {
            throw JSSyntaxFailure("'\(name)' cannot be bound in strict mode code")
        }
        if state.strict, JSParser.strictReservedWords.contains(name) {
            throw JSSyntaxFailure("'\(name)' is reserved in strict mode code")
        }
    }

    private func bindingIdentifier() throws -> String {
        guard case .identifier(let name) = current.kind else {
            if isPunctuator("[") || isPunctuator("{") { throw JSSyntaxFailure.unsupported("destructuring") }
            throw JSSyntaxFailure("expected identifier")
        }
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
            block.varNames.insert(name)
        }
        if state.varSet.insert(name).inserted { state.varNames.append(name) }
    }

    private func declareLexical(_ name: String, isConstant: Bool) throws {
        guard name != "let" else { throw JSSyntaxFailure("'let' cannot be a lexically bound name") }
        guard let block = state.blocks.last else { return }
        if block.lexicalNames.contains(name) || block.functionNames.contains(name)
            || block.varNames.contains(name) || block.catchParameter == name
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
                || block.catchParameter == name || (state.strict && block.functionNames.contains(name))
            {
                throw JSSyntaxFailure("'\(name)' has already been declared")
            }
            block.functionNames.insert(name)
            // Annex B.3.3: in sloppy code a block-level function is also a `var` of the function.
            let conflicts = state.blocks.dropLast().contains {
                $0.lexicalNames.contains(name) || $0.catchParameter == name
            }
            if !state.strict, !conflicts, !state.parameters.contains(name) {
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
        case .keyword("var"):
            advance()
            let declarators = try variableDeclarations(.var, allowIn: true)
            try consumeSemicolon()
            return .variable(.var, declarators)
        case .keyword("const"):
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            advance()
            let declarators = try variableDeclarations(.const, allowIn: true)
            try consumeSemicolon()
            return .variable(.const, declarators)
        case .identifier("let") where position == .list && isLetDeclaration():
            advance()
            let declarators = try variableDeclarations(.let, allowIn: true)
            try consumeSemicolon()
            return .variable(.let, declarators)
        case .identifier("let") where peek() == .punctuator("["):
            // An expression statement cannot start with `let [`.
            throw JSSyntaxFailure("a declaration cannot be a statement body")
        case .keyword("function"): return try functionDeclaration(position)
        case .keyword("class"): throw JSSyntaxFailure.unsupported("a class declaration")
        case .keyword("import"), .keyword("export"): throw JSSyntaxFailure.unsupported("module syntax")
        case .identifier("async") where peek() == .keyword("function") && !tokens[index + 1].newlineBefore:
            throw JSSyntaxFailure.unsupported("an async function")
        case .keyword("return"):
            guard state.isFunction else { throw JSSyntaxFailure("'return' outside a function") }
            advance()
            var value: JSExpression?
            if !isPunctuator(";"), !isPunctuator("}"), current.kind != .eof, !current.newlineBefore {
                value = try expression()
            }
            try consumeSemicolon()
            return .return(value)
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

    private func block(catchParameter: String? = nil) throws -> JSBlockNode {
        try nested {
            let scope = BlockState(catchParameter: catchParameter)
            state.blocks.append(scope)
            defer { state.blocks.removeLast() }
            let statements = try statementList(directives: false) { $0 == .punctuator("}") }
            advance()
            return JSBlockNode(statements: statements, declarations: scope.declarations)
        }
    }

    private func variableDeclarations(_ kind: JSVariableKind, allowIn: Bool, inForHead: Bool = false) throws
        -> [JSVariableDeclarator]
    {
        var declarators: [JSVariableDeclarator] = []
        repeat {
            let name = try bindingIdentifier()
            if kind == .var {
                try declareVar(name)
            } else {
                try declareLexical(name, isConstant: kind == .const)
            }
            var initializer: JSExpression?
            if consume("=") {
                initializer = try assignment(allowIn: allowIn)
                if case .function(let node) = initializer, node.name == nil { node.inferredName = name }
            } else if kind == .const, !inForHead {
                throw JSSyntaxFailure("missing initializer in a const declaration")
            }
            declarators.append(JSVariableDeclarator(name: name, initializer: initializer))
        } while consume(",")
        return declarators
    }

    private func functionDeclaration(_ position: Position) throws -> JSStatement {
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
            let node = try function(name: name, isMethod: false)
            try declareFunction(node)
            return .function(node)
        case .ifBody:
            guard !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be a statement body in strict mode code")
            }
            let scope = BlockState()
            state.blocks.append(scope)
            defer { state.blocks.removeLast() }
            let node = try function(name: name, isMethod: false)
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
            if isKeyword("in") {
                guard declarators.count == 1 else {
                    throw JSSyntaxFailure("a for-in head declares exactly one binding")
                }
                let hasInitializer = declarators[0].initializer != nil
                guard !hasInitializer || (kind == .var && !state.strict) else {
                    throw JSSyntaxFailure("a for-in declaration cannot have an initializer")
                }
                advance()
                let object = try expression()
                try expect(")")
                let loop = JSStatement.forIn(
                    kind: kind, target: .identifier(declarators[0].name), object: object, body: try loopBody()
                )
                guard hasInitializer else { return loop }
                return .block(JSBlockNode(statements: [.variable(.var, declarators), loop]))
            }
            if case .identifier("of") = current.kind { throw JSSyntaxFailure.unsupported("for-of") }
            if kind == .const, declarators.contains(where: { $0.initializer == nil }) {
                throw JSSyntaxFailure("missing initializer in a const declaration")
            }
            try expect(";")
            initializer = .variable(kind, declarators)
            if kind != .var { perIteration = head.declarations.lexicals }
        } else {
            let value = try expression(allowIn: false)
            if isKeyword("in") {
                try checkTarget(value, operation: "=")
                advance()
                let object = try expression()
                try expect(")")
                return .forIn(kind: nil, target: value, object: object, body: try loopBody())
            }
            if case .identifier("of") = current.kind { throw JSSyntaxFailure.unsupported("for-of") }
            try expect(";")
            initializer = .expression(value)
        }
        let test = isPunctuator(";") ? nil : try expression()
        try expect(";")
        let update = isPunctuator(")") ? nil : try expression()
        try expect(")")
        return .for(
            initializer: initializer, test: test, update: update, body: try loopBody(),
            perIteration: perIteration)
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
            name, try statement(position == .list || position == .labelledItem ? .labelledItem : .body))
    }

    private func tryStatement() throws -> JSStatement {
        advance()
        try expect("{")
        let body = try block()
        var parameter: String?
        var handler: JSBlockNode?
        var finalizer: JSBlockNode?
        if consumeKeyword("catch") {
            if consume("(") {
                parameter = try bindingIdentifier()
                try expect(")")
            }
            try expect("{")
            handler = try block(catchParameter: parameter)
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
    private func function(name: String?, isMethod: Bool) throws -> JSFunctionNode {
        try nested {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            state = inner
            defer { state = outer }

            let node = JSFunctionNode()
            node.name = name
            node.isMethod = isMethod
            try expect("(")
            if !consume(")") {
                repeat {
                    if isPunctuator(")") { break }
                    if isPunctuator("...") { throw JSSyntaxFailure.unsupported("a rest parameter") }
                    node.parameters.append(try bindingIdentifier())
                    if isPunctuator("=") { throw JSSyntaxFailure.unsupported("a default parameter value") }
                } while consume(",")
                try expect(")")
            }
            inner.parameters = Set(node.parameters)
            guard consume("{") else { throw JSSyntaxFailure("expected function body") }
            try finish(node, state: inner)
            return node
        }
    }

    /// Parses a function body up to its closing brace and applies the checks that depend on strictness.
    private func finish(_ node: JSFunctionNode, state inner: FunctionState) throws {
        let top = BlockState(isFunctionTop: true)
        inner.blocks = [top]
        node.body = try statementList(directives: true) { $0 == .punctuator("}") }
        advance()
        try finishDeclarations(of: node, state: inner, top: top)
    }

    private func finishDeclarations(of node: JSFunctionNode, state inner: FunctionState, top: BlockState)
        throws
    {
        node.strict = inner.strict
        node.usesArguments = inner.usesArguments
        node.varNames = inner.varNames
        node.declarations = top.declarations
        guard inner.strict else { return }
        var seen: Set<String> = []
        for name in node.parameters + (node.name.map { [$0] } ?? []) {
            if name == "eval" || name == "arguments" || JSParser.strictReservedWords.contains(name) {
                throw JSSyntaxFailure("'\(name)' cannot be bound in strict mode code")
            }
        }
        for name in node.parameters where !seen.insert(name).inserted {
            throw JSSyntaxFailure("duplicate parameter name '\(name)' in strict mode code")
        }
    }

    private func arrowFunction(parameters: [String], allowIn: Bool) throws -> JSExpression {
        guard isPunctuator("=>"), !current.newlineBefore else {
            throw JSSyntaxFailure("expected '=>' after arrow parameters")
        }
        advance()
        return try nested {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            inner.parameters = Set(parameters)
            state = inner
            defer {
                state = outer
                if inner.usesArguments { outer.usesArguments = true }
            }
            let node = JSFunctionNode()
            node.isArrow = true
            node.parameters = parameters
            guard Set(parameters).count == parameters.count else {
                throw JSSyntaxFailure("duplicate arrow function parameter")
            }
            for name in parameters { try checkBindingName(name) }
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

    /// Recognises `name =>` and `(a, b) =>` and consumes the parameter list.
    private func arrowParameters() throws -> [String]? {
        if case .identifier(let name) = current.kind, peek() == .punctuator("=>") {
            try checkIdentifier(name, token: current)
            advance()
            return [name]
        }
        guard isPunctuator("(") else { return nil }
        var cursor = index + 1
        var parameters: [String] = []
        if tokens[cursor].kind == .punctuator(")") {
            cursor += 1
        } else {
            while true {
                guard case .identifier(let name) = tokens[cursor].kind else { return nil }
                parameters.append(name)
                cursor += 1
                if tokens[cursor].kind == .punctuator(",") {
                    cursor += 1
                    if tokens[cursor].kind == .punctuator(")") {
                        cursor += 1
                        break
                    }
                } else if tokens[cursor].kind == .punctuator(")") {
                    cursor += 1
                    break
                } else {
                    return nil
                }
            }
        }
        guard cursor < tokens.count, tokens[cursor].kind == .punctuator("=>") else { return nil }
        for position in (index + 1)..<cursor {
            if case .identifier(let name) = tokens[position].kind {
                try checkIdentifier(name, token: tokens[position])
            }
        }
        index = cursor
        return parameters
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
            if case .identifier("async") = current.kind,
                !tokens[min(index + 1, tokens.count - 1)].newlineBefore
            {
                if peek() == .keyword("function") { throw JSSyntaxFailure.unsupported("an async function") }
                if case .identifier = peek(), peek(2) == .punctuator("=>") {
                    throw JSSyntaxFailure.unsupported("an async arrow function")
                }
            }
            if let parameters = try arrowParameters() {
                return try arrowFunction(parameters: parameters, allowIn: allowIn)
            }
            // A parenthesized target gives no name to an anonymous function assigned to it.
            let namesFunction = !isPunctuator("(")
            let left = try conditional(allowIn: allowIn)
            if isPunctuator("=>") { throw JSSyntaxFailure.unsupported("this arrow function parameter list") }
            guard case .punctuator(let operation) = current.kind,
                JSParser.assignmentOperators.contains(operation)
            else { return left }
            try checkTarget(left, operation: operation)
            advance()
            let right = try assignment(allowIn: allowIn)
            if namesFunction, case .function(let node) = right, node.name == nil,
                case .identifier(let name) = left, ["=", "&&=", "||=", "??="].contains(operation)
            {
                node.inferredName = name
            }
            return .assignment(left, operation, right)
        }
    }

    private func checkTarget(_ target: JSExpression, operation: String) throws {
        switch target {
        case .identifier(let name):
            if state.strict, name == "eval" || name == "arguments" {
                throw JSSyntaxFailure("'\(name)' cannot be assigned in strict mode code")
            }
        case .member: break
        case .call:
            // Web-compatible behaviour: sloppy code reports this as a ReferenceError when it runs.
            // Logical assignment postdates that allowance and always rejects a call.
            if state.strict || ["&&=", "||=", "??="].contains(operation) {
                throw JSSyntaxFailure("invalid assignment target")
            }
        case .array, .object:
            guard operation == "=" else { throw JSSyntaxFailure("invalid assignment target") }
            throw JSSyntaxFailure.unsupported("destructuring assignment")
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
        let leftStart = index
        let startsWithUnaryOperator: Bool
        switch current.kind {
        case .punctuator(let text): startsWithUnaryOperator = ["+", "-", "~", "!"].contains(text)
        case .keyword(let text): startsWithUnaryOperator = ["delete", "void", "typeof"].contains(text)
        default: startsWithUnaryOperator = false
        }
        var left = try unary()
        var leftIsBare = true
        var leftParenthesized = isParenthesized(from: leftStart)
        while let operation = binaryOperator(allowIn: allowIn),
            let precedence = JSParser.binaryPrecedence[operation], precedence >= minimumPrecedence
        {
            if operation == "**", leftIsBare, startsWithUnaryOperator {
                throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            }
            advance()
            let rightStart = index
            let right = try recursing {
                try binary(
                    minimumPrecedence: operation == "**" ? precedence : precedence + 1, allowIn: allowIn)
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
            leftIsBare = false
            leftParenthesized = false
        }
        return left
    }

    private func unary() throws -> JSExpression {
        switch current.kind {
        case .punctuator("++"), .punctuator("--"):
            let delta: Double = isPunctuator("++") ? 1 : -1
            advance()
            let operand = try recursing { try unary() }
            try checkTarget(operand, operation: "++")
            return .update(operand, delta: delta, prefix: true)
        case .punctuator(let operation) where ["!", "-", "+", "~"].contains(operation):
            advance()
            return .unary(operation, try recursing { try unary() })
        case .keyword(let operation) where ["typeof", "void", "delete"].contains(operation):
            advance()
            let operand = try recursing { try unary() }
            if operation == "delete", state.strict, case .identifier = operand {
                throw JSSyntaxFailure("an unqualified name cannot be deleted in strict mode code")
            }
            return .unary(operation, operand)
        default: return try postfix()
        }
    }

    private func postfix() throws -> JSExpression {
        let value = try leftHandSide()
        guard isPunctuator("++") || isPunctuator("--"), !current.newlineBefore else { return value }
        try checkTarget(value, operation: "++")
        let delta: Double = isPunctuator("++") ? 1 : -1
        advance()
        return .update(value, delta: delta, prefix: false)
    }

    private func arguments() throws -> [JSExpression] {
        var values: [JSExpression] = []
        while !consume(")") {
            if isPunctuator("...") { throw JSSyntaxFailure.unsupported("spread arguments") }
            values.append(try assignment())
            if !isPunctuator(")") { try expect(",") }
        }
        return values
    }

    private func newExpression() throws -> JSExpression {
        advance()
        if isPunctuator(".") { throw JSSyntaxFailure.unsupported("new.target") }
        return try recursing {
            var callee = isKeyword("new") ? try newExpression() : try primary()
            while true {
                if consume(".") {
                    callee = .member(callee, .literal(.string(try propertyName())))
                } else if consume("[") {
                    let key = try expression()
                    try expect("]")
                    callee = .member(callee, key)
                } else if isPunctuator("?.") {
                    throw JSSyntaxFailure("an optional chain cannot be the callee of 'new'")
                } else {
                    break
                }
            }
            return .new(callee, consume("(") ? try arguments() : [])
        }
    }

    private func leftHandSide() throws -> JSExpression {
        var value = isKeyword("new") ? try newExpression() : try primary()
        var isOptionalChain = false
        while true {
            if consume(".") {
                value = .member(value, .literal(.string(try propertyName())))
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
                    value = .optionalMember(value, .literal(.string(try propertyName())))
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
                throw JSSyntaxFailure.unsupported("a tagged template")
            } else {
                break
            }
        }
        return isOptionalChain ? .optionalChain(value) : value
    }

    private func primary() throws -> JSExpression {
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
            advance()
            return try template(raw)
        case .identifier(let name):
            try checkIdentifier(name, token: token)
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
        case .keyword("function"):
            advance()
            if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator function") }
            var name: String?
            if case .identifier(let value) = current.kind {
                try checkIdentifier(value, token: current)
                name = value
                advance()
            }
            let node = try function(name: name, isMethod: false)
            node.bindsOwnName = name != nil
            return .function(node)
        case .keyword("class"): throw JSSyntaxFailure.unsupported("a class expression")
        case .keyword("super"): throw JSSyntaxFailure.unsupported("super")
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
                    if isPunctuator("...") { throw JSSyntaxFailure.unsupported("spread elements") }
                    values.append(try assignment())
                    if !isPunctuator("]") { try expect(",") }
                }
                return .array(values)
            }
        case .punctuator("{"):
            advance()
            return try nested { try objectLiteral() }
        default: throw JSSyntaxFailure("expected expression")
        }
    }

    private func objectLiteral() throws -> JSExpression {
        var properties: [JSPropertyNode] = []
        var hasPrototype = false
        while !consume("}") {
            if isPunctuator("...") { throw JSSyntaxFailure.unsupported("object spread") }
            if isPunctuator("*") { throw JSSyntaxFailure.unsupported("a generator method") }
            let keyToken = current
            var kind = JSPropertyNode.Kind.value
            if case .identifier(let word) = keyToken.kind, !keyToken.escaped,
                ["get", "set", "async"].contains(word)
            {
                switch peek() {
                case .punctuator(":"), .punctuator("("), .punctuator(","), .punctuator("}"), .punctuator("="):
                    break
                default:
                    if word == "async" { throw JSSyntaxFailure.unsupported("an async method") }
                    kind = word == "get" ? .getter : .setter
                    advance()
                }
            }
            let (key, fixedName) = try propertyKey()
            if kind != .value {
                let node = try function(name: nil, isMethod: true)
                node.inferredName = fixedName.map { (kind == .getter ? "get " : "set ") + $0 }
                guard node.parameters.count == (kind == .getter ? 0 : 1) else {
                    throw JSSyntaxFailure("wrong number of accessor parameters")
                }
                properties.append(JSPropertyNode(key: key, kind: kind, value: .function(node)))
            } else if isPunctuator("(") {
                let node = try function(name: nil, isMethod: true)
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if consume(":") {
                let value = try assignment()
                if case .function(let node) = value, node.name == nil { node.inferredName = fixedName }
                if fixedName == "__proto__", case .fixed = key {
                    guard !hasPrototype else { throw JSSyntaxFailure("duplicate __proto__ property") }
                    hasPrototype = true
                    properties.append(JSPropertyNode(key: key, kind: .prototype, value: value))
                } else {
                    properties.append(JSPropertyNode(key: key, kind: .value, value: value))
                }
            } else {
                guard case .identifier(let name) = keyToken.kind else {
                    throw JSSyntaxFailure("expected ':'")
                }
                if isPunctuator("=") { throw JSSyntaxFailure.unsupported("destructuring") }
                try checkIdentifier(name, token: keyToken)
                if name == "arguments" || name == "eval" { state.usesArguments = true }
                properties.append(JSPropertyNode(key: key, kind: .value, value: .identifier(name)))
            }
            if !isPunctuator("}") { try expect(",") }
        }
        return .object(properties)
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

    private func template(_ raw: String) throws -> JSExpression {
        let parts = try JSLexer.templateParts(of: raw)
        var expressions: [JSExpression] = []
        for source in parts.expressions {
            let tokens = try JSLexer(source: source, maximumTokens: maximumTokens).lex()
            let parser = JSParser(tokens: tokens, parent: self)
            let value = try parser.expression()
            guard parser.current.kind == .eof else {
                throw JSSyntaxFailure("unexpected token in a template interpolation")
            }
            expressions.append(value)
        }
        return .template(parts.strings, expressions)
    }
}
