extension JSParser {
    // MARK: Statements

    func statementList(directives: Bool, until isEnd: (JSToken.Kind) -> Bool) throws -> [JSStatement] {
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
        let start = index
        let result = try recursing { try unguardedStatement(position) }
        guard let sourcePositions else { return result }
        switch result {
        case .throw, .expression, .return, .variable, .classDeclaration, .while, .doWhile, .for, .forIn:
            return .located(sourcePositions[start], result)
        default: return result
        }
    }

    private func unguardedStatement(_ position: Position) throws -> JSStatement {
        if position == .list, case .identifier = current.kind, let kind = prepareResourceDeclaration() {
            guard goal == .module || state.isFunction || state.blocks.count > 1 else {
                throw JSSyntaxFailure("a resource declaration cannot appear at the top level of a script")
            }
            return try variableStatement(kind)
        }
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
        case .identifier("let") where !current.escaped && peek() == .punctuator("["):
            // An expression statement cannot start with `let [`.
            throw JSSyntaxFailure("a declaration cannot be a statement body")
        case .keyword("function"): return try functionDeclaration(position)
        case .keyword("class"):
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            return try classDeclaration()
        case .keyword("import") where peek() == .punctuator("(") || peek() == .punctuator("."):
            let value = try expression()
            try consumeSemicolon()
            return .expression(value)
        case .keyword("import"), .keyword("export"):
            guard goal == .module, !state.isFunction, position == .list, state.blocks.count == 1 else {
                throw JSSyntaxFailure("module declarations must be at the top level of a module")
            }
            return try moduleDeclaration()
        case .identifier("async") where startsAsyncFunction:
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

    func block(catchParameters: [String] = [], catchIsSimple: Bool = true) throws -> JSBlockNode {
        try recursing {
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
            let operand = try expression()
            // Async generator return expressions await inside the enclosing try/finally.
            value = state.isAsync && state.isGenerator ? .await(operand) : operand
        }
        try consumeSemicolon()
        return .return(value)
    }

    /// Both words remain identifiers in expressions. In a for-of head, `using of`
    /// assigns to `using`, but a classic loop can declare a variable named `of`.
    /// Consume only the optional await, leaving the declaration keyword for the caller.
    private func prepareResourceDeclaration(inForHead: Bool = false) -> JSVariableKind? {
        let isAsync = current.kind == .identifier("await")
        let offset = isAsync ? 1 : 0
        guard peek(offset) == .identifier("using"), !tokens[index + offset].escaped,
            case .identifier(let name) = peek(offset + 1),
            !tokens[index + offset + 1].newlineBefore
        else { return nil }
        if isAsync {
            guard !tokens[index + 1].newlineBefore, consumeAwait() else { return nil }
            return .awaitUsing
        }
        if inForHead, name == "of", !tokens[index + 1].escaped, peek(2) != .punctuator("=") {
            return nil
        }
        return .using
    }

    func variableStatement(_ kind: JSVariableKind) throws -> JSStatement {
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
            if kind.isResource, isPunctuator("{") || isPunctuator("[") {
                throw JSSyntaxFailure("a resource binding must be an identifier")
            }
            let pattern = try bindingPattern { name in
                if kind == .var {
                    try self.declareVar(name)
                } else {
                    try self.declareLexical(name, isConstant: kind.isConstant)
                }
            }
            var name = ""
            if case .target(.identifier(let identifier)) = pattern { name = identifier.name }
            var initializer: JSExpression?
            if consume("=") {
                initializer = try assignment(allowIn: allowIn)
                if !name.isEmpty { initializer?.inferName(name) }
            } else if kind.isConstant || name.isEmpty, !inForHead {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            declarators.append(
                JSVariableDeclarator(
                    name: name,
                    packed: name.isEmpty ? nil : name.packedASCII,
                    pattern: name.isEmpty ? pattern : nil,
                    initializer: initializer
                )
            )
        } while consume(",")
        return declarators
    }

    /// Parses a binding pattern and reports each name it binds to `declare`.
    func bindingPattern(_ declare: (String) throws -> Void) throws -> JSPattern {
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
                        rest = .target(identifierExpression(name))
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
                                    pattern: .target(identifierExpression(name)),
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
            return .target(identifierExpression(name))
        }
    }

    func bindingElement(_ declare: (String) throws -> Void) throws -> JSPatternElement {
        let pattern = try bindingPattern(declare)
        var initializer: JSExpression?
        if consume("=") {
            initializer = try assignment()
            if case .target(.identifier(let identifier)) = pattern { initializer?.inferName(identifier.name) }
        }
        return JSPatternElement(pattern: pattern, initializer: initializer)
    }

    /// Reinterprets an array or object literal as an assignment pattern.
    private func toPattern(_ expression: JSExpression) throws -> JSPattern {
        try recursing { try unguardedPattern(expression) }
    }

    private func unguardedPattern(_ expression: JSExpression) throws -> JSPattern {
        switch expression {
        case .identifier, .member, .superMember, .privateMember:
            try checkTarget(expression, operation: "=")
            return .target(expression)
        case .array(let values):
            var elements: [JSPatternElement?] = []
            var rest: JSPattern?
            for value in values {
                guard let value else {
                    elements.append(nil)
                    continue
                }
                if case .spread(let inner) = value {
                    rest = try toPattern(inner)
                } else {
                    elements.append(try toPatternElement(value))
                }
            }
            return .array(elements, rest: rest)
        case .object(let properties):
            var members: [JSPatternProperty] = []
            var rest: JSPattern?
            for property in properties {
                switch property.kind {
                case .value, .prototype:
                    if case .function(let node) = property.value, node.isMethod {
                        throw JSSyntaxFailure("invalid assignment target")
                    }
                    members.append(
                        JSPatternProperty(key: property.key, element: try toPatternElement(property.value))
                    )
                case .spread:
                    let target = try toPattern(property.value)
                    guard case .target = target else { throw JSSyntaxFailure("invalid rest target") }
                    rest = target
                case .getter, .setter: throw JSSyntaxFailure("invalid assignment target")
                }
            }
            return .object(members, rest: rest)
        default: throw JSSyntaxFailure("invalid assignment target")
        }
    }

    private func toPatternElement(_ expression: JSExpression) throws -> JSPatternElement {
        switch expression {
        case .assignment(let target, .assign, let initializer):
            return JSPatternElement(pattern: try toPattern(target), initializer: initializer)
        case .destructure(let pattern, let initializer):
            return JSPatternElement(pattern: pattern, initializer: initializer)
        default: return JSPatternElement(pattern: try toPattern(expression), initializer: nil)
        }
    }

    /// The target of an assignment or of a `for-in` or `for-of` head that began at token `start`.
    func assignmentPattern(_ expression: JSExpression, from start: Int) throws -> JSPattern {
        switch expression {
        case .array, .object:
            guard !isParenthesized(from: start) else { throw JSSyntaxFailure("invalid assignment target") }
            if let error = takeLiteralErrors(from: start)?.pattern { throw JSSyntaxFailure(error) }
            return try toPattern(expression)
        default:
            try checkTarget(expression, operation: "=")
            return .target(expression)
        }
    }

    private var isContextualOf: Bool {
        if case .identifier("of") = current.kind { return !current.escaped }
        return false
    }

    func functionDeclaration(_ position: Position, isAsync: Bool = false, isDefault: Bool = false) throws
        -> JSStatement
    {
        let start = index
        if isAsync { advance() }
        advance()
        let isGenerator = consume("*")
        guard position == .list || (!isAsync && !isGenerator) else {
            throw JSSyntaxFailure("this function declaration requires a statement list")
        }
        let name: String?
        if case .identifier(let identifier) = current.kind {
            try checkIdentifier(identifier, token: current)
            name = identifier
            advance()
        } else if isDefault {
            name = nil
        } else {
            throw JSSyntaxFailure("expected function name")
        }
        switch position {
        case .list, .labelledItem:
            guard position == .list || !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be labelled in strict mode code")
            }
            let node = try function(
                start: start,
                name: name,
                isMethod: false,
                isAsync: isAsync,
                isGenerator: isGenerator
            )
            if name == nil { node.inferredName = "default" }
            try declareFunction(node)
            return .function(node)
        case .ifBody:
            guard !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be a statement body in strict mode code")
            }
            let scope = BlockState()
            state.blocks.append(scope)
            defer { state.blocks.removeLast() }
            let node = try function(
                start: start,
                name: name,
                isMethod: false,
                isAsync: isAsync,
                isGenerator: isGenerator
            )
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
        let isAwait = consumeAwait()
        try expect("(")
        let head = BlockState()
        state.blocks.append(head)
        defer { state.blocks.removeLast() }

        func iterationKind() throws -> JSIterationKind? {
            if isContextualOf { return isAwait ? .awaitOf : .of }
            if isAwait { throw JSSyntaxFailure("expected 'of' in a for-await-of head") }
            return isKeyword("in") ? .in : nil
        }

        func iterationLoop(_ iteration: JSIterationKind, kind: JSVariableKind?, target: JSPattern) throws
            -> JSStatement
        {
            advance()
            let object = iteration == .in ? try expression() : try assignment()
            try expect(")")
            return .forIn(
                kind: kind,
                target: target,
                object: object,
                body: try loopBody(),
                iteration: iteration,
                layout: head.declarations.layout
            )
        }

        var initializer: JSStatement?
        var perIteration: [JSLexicalName] = []
        let resource = prepareResourceDeclaration(inForHead: true)
        if !isAwait && consume(";") {
            // No initializer.
        } else if resource != nil || isKeyword("var") || isKeyword("const") || isLetDeclaration() {
            let kind = resource ?? (isKeyword("var") ? .var : (isKeyword("const") ? .const : .let))
            advance()
            let declarators = try variableDeclarations(kind, allowIn: false, inForHead: true)
            if let iteration = try iterationKind() {
                if iteration == .in, kind.isResource {
                    throw JSSyntaxFailure("a for-in head cannot declare a resource")
                }
                guard declarators.count == 1 else {
                    throw JSSyntaxFailure("a for-in or for-of head declares exactly one binding")
                }
                let hasInitializer = declarators[0].initializer != nil
                guard
                    !hasInitializer
                        || (iteration == .in && kind == .var && !state.strict
                            && declarators[0].pattern == nil)
                else { throw JSSyntaxFailure("a for-in or for-of declaration cannot have an initializer") }
                let target = declarators[0].pattern ?? .target(identifierExpression(declarators[0].name))
                let loop = try iterationLoop(iteration, kind: kind, target: target)
                guard hasInitializer else { return loop }
                return .block(JSBlockNode(statements: [.variable(.var, declarators), loop]))
            }
            if declarators.contains(where: { $0.initializer == nil && (kind.isConstant || $0.pattern != nil) }
            ) {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            try expect(";")
            initializer = .variable(kind, declarators)
            if kind != .var { perIteration = head.declarations.lexicals }
        } else {
            let start = index
            let startsWithLet = current.kind == .identifier("let") && !current.escaped
            let value = try expression(allowIn: false)
            if let iteration = try iterationKind() {
                if iteration != .in, startsWithLet {
                    throw JSSyntaxFailure("a for-of head cannot start with 'let'")
                }
                if iteration == .of, case .identifier(let identifier) = value,
                    identifier.name == "async", !tokens[start].escaped, index == start + 1
                {
                    throw JSSyntaxFailure("a for-of head cannot start with 'async of'")
                }
                let target = try assignmentPattern(value, from: start)
                return try iterationLoop(iteration, kind: nil, target: target)
            }
            try expect(";")
            initializer = .expression(value)
        }
        let test = isPunctuator(";") ? nil : try expression()
        try expect(";")
        let update = isPunctuator(")") ? nil : try expression()
        try expect(")")
        let body = try loopBody()
        let capturesPerIteration =
            !perIteration.isEmpty
            && (initializer?.createsClosure == true || test?.createsClosure == true
                || update?.createsClosure == true || body.createsClosure)
        return .for(
            initializer: initializer,
            test: test,
            update: update,
            body: body,
            perIteration: perIteration,
            capturesPerIteration: capturesPerIteration
        )
    }

    private func jumpStatement() throws -> JSStatement {
        let isBreak = isKeyword("break")
        advance()
        var label: JSString?
        if case .identifier(let name) = current.kind, !current.newlineBefore {
            let key = JSString(name)
            guard let target = state.labels.last(where: { $0.name == key }) else {
                throw JSSyntaxFailure("undefined label '\(name)'")
            }
            guard isBreak || target.isLoop else {
                throw JSSyntaxFailure("'continue' must target an iteration statement")
            }
            label = key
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
        let key = JSString(name)
        guard !state.labels.contains(where: { $0.name == key }) else {
            throw JSSyntaxFailure("label '\(name)' has already been declared")
        }
        advance()
        advance()
        var cursor = index
        while case .identifier = tokens[cursor].kind,
            tokens[cursor + 1].kind == .punctuator(":")
        {
            cursor += 2
        }
        let isLoop = [.keyword("for"), .keyword("while"), .keyword("do")].contains(tokens[cursor].kind)
        state.labels.append((key, isLoop))
        defer { state.labels.removeLast() }
        // A label keeps the position of a statement list. Anywhere else its item is a plain statement,
        // so a labelled function cannot be the body of an `if`, a loop or a `with`.
        return .labeled(
            key,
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
                guard Set(names.lazy.map { JSString($0) }).count == names.count else {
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
        return try recursing {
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
                guard !body.contains(where: \.isResourceDeclaration) else {
                    throw JSSyntaxFailure("a switch clause must enclose resource declarations in a block")
                }
                cases.append(JSSwitchCase(test: test, body: body))
            }
            return .switch(discriminant, cases, scope.declarations, JSSwitchCache())
        }
    }
}
