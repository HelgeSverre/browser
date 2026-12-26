extension JSParser {
    // MARK: Statements

    /// What follows a list of statements.
    enum ListEnd {
        case endOfSource, brace, clause

        func contains(_ kind: JSTokenKind) -> Bool {
            switch kind {
            case .eof: self == .endOfSource
            case .rightBrace: self != .endOfSource
            case .case, .default: self == .clause
            default: false
            }
        }
    }

    func statementList(directives: Bool, until end: ListEnd) throws -> [JSStatement] {
        var statements: [JSStatement] = []
        var inPrologue = directives
        var hasLegacyOctal = false
        while !end.contains(kind) {
            guard kind != .eof else { throw JSSyntaxFailure("unexpected end of input") }
            if inPrologue, kind == .string {
                let start = index
                let token = current
                statements.append(try statement(.list))
                let endsStatement =
                    index == start + 1 || (index == start + 2 && previous.kind == .semicolon)
                if endsStatement {
                    if token.legacyOctal { hasLegacyOctal = true }
                    if !token.escaped, lexer.string(token) == "use strict" {
                        state.strict = true
                        state.hasStrictDirective = true
                        if hasLegacyOctal {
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
        let start = current.range.lowerBound
        let result = try recursing { try unguardedStatement(position) }
        guard let sourcePositions else { return result }
        switch result {
        case .throw, .expression, .return, .variable, .classDeclaration, .while, .doWhile, .for, .forIn:
            return .located(sourcePositions[start], result)
        default: return result
        }
    }

    private func unguardedStatement(_ position: Position) throws -> JSStatement {
        if position == .list, let kind = prepareResourceDeclaration() {
            guard goal == .module || state.isFunction || !isAtTopLevel else {
                throw JSSyntaxFailure("a resource declaration cannot appear at the top level of a script")
            }
            return try variableStatement(kind)
        }
        switch kind {
        case .semicolon:
            advance()
            return .empty
        case .leftBrace:
            advance()
            return .block(try block())
        case .var: return try variableStatement(.var)
        case .const:
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            return try variableStatement(.const)
        case .identifier where position == .list && isLetDeclaration():
            return try variableStatement(.let)
        case .identifier where current.isWord(.let) && peek().kind == .leftBracket:
            // An expression statement cannot start with `let [`.
            throw JSSyntaxFailure("a declaration cannot be a statement body")
        case .function: return try functionDeclaration(position)
        case .class:
            guard position == .list else { throw JSSyntaxFailure("a declaration cannot be a statement body") }
            return try classDeclaration()
        case .import where peek().kind == .leftParenthesis || peek().kind == .dot:
            let value = try expression()
            try consumeSemicolon()
            return .expression(value)
        case .import, .export:
            guard goal == .module, !state.isFunction, position == .list, isAtTopLevel else {
                throw JSSyntaxFailure("module declarations must be at the top level of a module")
            }
            return try moduleDeclaration()
        case .identifier where startsAsyncFunction:
            return try functionDeclaration(position, isAsync: true)
        case .return: return try returnStatement()
        case .if: return try ifStatement()
        case .while:
            advance()
            try expect(.leftParenthesis)
            let condition = try expression()
            try expect(.rightParenthesis)
            return .while(condition, try loopBody())
        case .do:
            advance()
            let body = try loopBody()
            guard consume(.while) else { throw JSSyntaxFailure("expected 'while'") }
            try expect(.leftParenthesis)
            let condition = try expression()
            try expect(.rightParenthesis)
            _ = consume(.semicolon)
            return .doWhile(body, condition)
        case .for: return try forStatement()
        case .break, .continue: return try jumpStatement()
        case .throw:
            advance()
            guard !current.newlineBefore else { throw JSSyntaxFailure("line break after 'throw'") }
            let value = try expression()
            try consumeSemicolon()
            return .throw(value)
        case .try: return try tryStatement()
        case .switch: return try switchStatement()
        case .with:
            guard !state.strict else { throw JSSyntaxFailure("'with' in strict mode code") }
            advance()
            try expect(.leftParenthesis)
            let object = try expression()
            try expect(.rightParenthesis)
            return .with(object, try statement(.body))
        case .debugger:
            advance()
            try consumeSemicolon()
            return .debugger
        case .identifier where peek().kind == .colon:
            return try labeledStatement(position)
        default:
            let value = try expression()
            try consumeSemicolon()
            return .expression(value)
        }
    }

    func block(catchParameters: [JSName] = [], catchIsSimple: Bool = true) throws -> JSBlockNode {
        try recursing {
            beginBlock(catchParameters: catchParameters, catchIsSimple: catchIsSimple)
            let statements = try statementList(directives: false, until: .brace)
            advance()
            return JSBlockNode(statements: statements, declarations: endBlock())
        }
    }

    private func returnStatement() throws -> JSStatement {
        guard state.isFunction, !state.isStaticBlock else {
            throw JSSyntaxFailure("'return' outside a function")
        }
        advance()
        var value: JSExpression?
        if kind != .semicolon, kind != .rightBrace, kind != .eof, !current.newlineBefore {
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
        let isAsync = current.isWord(.await)
        guard isAsync || current.isWord(.using) else { return nil }
        let offset = isAsync ? 1 : 0
        let name = peek(offset + 1)
        guard peek(offset).isWord(.using), name.kind == .identifier, !name.newlineBefore else { return nil }
        if isAsync {
            guard !peek().newlineBefore, consumeAwait() else { return nil }
            return .awaitUsing
        }
        if inForHead, name.isWord(.of), peek(2).kind != .assign {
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
            if kind.isResource, self.kind == .leftBrace || self.kind == .leftBracket {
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
            if consume(.assign) {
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
        } while consume(.comma)
        return declarators
    }

    /// Parses a binding pattern and reports each name it binds to `declare`.
    func bindingPattern(_ declare: (JSName) throws -> Void) throws -> JSPattern {
        try recursing {
            if consume(.leftBracket) {
                var elements: [JSPatternElement?] = []
                var rest: JSPattern?
                while !consume(.rightBracket) {
                    if consume(.comma) {
                        elements.append(nil)
                        continue
                    }
                    if consume(.ellipsis) {
                        rest = try bindingPattern(declare)
                        guard consume(.rightBracket) else {
                            throw JSSyntaxFailure("a rest element must be last")
                        }
                        break
                    }
                    elements.append(try bindingElement(declare))
                    if kind != .rightBracket { try expect(.comma) }
                }
                return .array(elements, rest: rest)
            }
            if consume(.leftBrace) {
                var properties: [JSPatternProperty] = []
                var rest: JSPattern?
                while !consume(.rightBrace) {
                    if consume(.ellipsis) {
                        let name = try bindingIdentifier()
                        try declare(name)
                        rest = .target(identifierExpression(name))
                        guard consume(.rightBrace) else {
                            throw JSSyntaxFailure("a rest element must be last")
                        }
                        break
                    }
                    let keyToken = current
                    let (key, _) = try propertyKey()
                    if consume(.colon) {
                        properties.append(JSPatternProperty(key: key, element: try bindingElement(declare)))
                    } else {
                        guard keyToken.kind == .identifier else { throw JSSyntaxFailure("expected ':'") }
                        let name = keyToken.name
                        try checkIdentifier(keyToken)
                        try checkBindingName(name)
                        try declare(name)
                        var initializer: JSExpression?
                        if consume(.assign) {
                            initializer = try assignment()
                            initializer?.inferName(names[name])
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
                    if kind != .rightBrace { try expect(.comma) }
                }
                return .object(properties, rest: rest)
            }
            let name = try bindingIdentifier()
            try declare(name)
            return .target(identifierExpression(name))
        }
    }

    func bindingElement(_ declare: (JSName) throws -> Void) throws -> JSPatternElement {
        let pattern = try bindingPattern(declare)
        var initializer: JSExpression?
        if consume(.assign) {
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
            try checkTarget(expression)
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

    /// The target of an assignment or of a `for-in` or `for-of` head that began at the offset `start`.
    func assignmentPattern(_ expression: JSExpression, from start: Int) throws -> JSPattern {
        switch expression {
        case .array, .object:
            guard !isParenthesized(from: start) else { throw JSSyntaxFailure("invalid assignment target") }
            if let error = takeLiteralErrors(from: start)?.pattern { throw JSSyntaxFailure(error) }
            return try toPattern(expression)
        default:
            try checkTarget(expression)
            return .target(expression)
        }
    }

    func functionDeclaration(_ position: Position, isAsync: Bool = false, isDefault: Bool = false) throws
        -> JSStatement
    {
        let start = current.range.lowerBound
        if isAsync { advance() }
        advance()
        let isGenerator = consume(.star)
        guard position == .list || (!isAsync && !isGenerator) else {
            throw JSSyntaxFailure("this function declaration requires a statement list")
        }
        let name: JSName?
        if kind == .identifier {
            try checkIdentifier(current)
            name = current.name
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
            try declareFunction(node, name: name ?? names.intern(node.declarationName))
            return .function(node)
        case .ifBody:
            guard !state.strict else {
                throw JSSyntaxFailure("a function declaration cannot be a statement body in strict mode code")
            }
            beginBlock()
            let node = try function(
                start: start,
                name: name,
                isMethod: false,
                isAsync: isAsync,
                isGenerator: isGenerator
            )
            if let name { try declareFunction(node, name: name) }
            return .block(JSBlockNode(statements: [.function(node)], declarations: endBlock()))
        case .body: throw JSSyntaxFailure("a function declaration cannot be a statement body")
        }
    }

    private func ifStatement() throws -> JSStatement {
        // An `else if` chain is parsed iteratively so that its length does not consume parser depth.
        var arms: [(JSExpression, JSStatement)] = []
        var alternative: JSStatement?
        while true {
            advance()
            try expect(.leftParenthesis)
            let condition = try expression()
            try expect(.rightParenthesis)
            arms.append((condition, try statement(.ifBody)))
            guard consume(.else) else { break }
            if kind == .if { continue }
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
        try expect(.leftParenthesis)
        beginBlock()
        let head = blocks.count - 1
        defer { endBlock() }

        func iterationKind() throws -> JSIterationKind? {
            if current.isWord(.of) { return isAwait ? .awaitOf : .of }
            if isAwait { throw JSSyntaxFailure("expected 'of' in a for-await-of head") }
            return kind == .in ? .in : nil
        }

        func iterationLoop(_ iteration: JSIterationKind, kind: JSVariableKind?, target: JSPattern) throws
            -> JSStatement
        {
            advance()
            let object = iteration == .in ? try expression() : try assignment()
            try expect(.rightParenthesis)
            return .forIn(
                kind: kind,
                target: target,
                object: object,
                body: try loopBody(),
                iteration: iteration,
                layout: blocks[head].declarations.layout
            )
        }

        var initializer: JSStatement?
        var perIteration: [JSLexicalName] = []
        let resource = prepareResourceDeclaration(inForHead: true)
        if !isAwait && consume(.semicolon) {
            // No initializer.
        } else if resource != nil || kind == .var || kind == .const || isLetDeclaration() {
            let kind = resource ?? (self.kind == .var ? .var : (self.kind == .const ? .const : .let))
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
                let target = declarators[0].pattern ?? .target(.identifier(JSIdentifier(declarators[0].name)))
                let loop = try iterationLoop(iteration, kind: kind, target: target)
                guard hasInitializer else { return loop }
                return .block(JSBlockNode(statements: [.variable(.var, declarators), loop]))
            }
            if declarators.contains(where: { $0.initializer == nil && (kind.isConstant || $0.pattern != nil) }
            ) {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            try expect(.semicolon)
            initializer = .variable(kind, declarators)
            if kind != .var { perIteration = blocks[head].declarations.lexicals }
        } else {
            let start = current
            let startIndex = index
            let value = try expression(allowIn: false)
            if let iteration = try iterationKind() {
                if iteration != .in, start.isWord(.let) {
                    throw JSSyntaxFailure("a for-of head cannot start with 'let'")
                }
                if iteration == .of, start.isWord(.async), index == startIndex + 1 {
                    throw JSSyntaxFailure("a for-of head cannot start with 'async of'")
                }
                let target = try assignmentPattern(value, from: start.range.lowerBound)
                return try iterationLoop(iteration, kind: nil, target: target)
            }
            try expect(.semicolon)
            initializer = .expression(value)
        }
        let test = kind == .semicolon ? nil : try expression()
        try expect(.semicolon)
        let update = kind == .rightParenthesis ? nil : try expression()
        try expect(.rightParenthesis)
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
        let isBreak = kind == .break
        advance()
        var label: JSString?
        if kind == .identifier, !current.newlineBefore {
            let name = current.name
            guard let target = state.labels.last(where: { $0.name == name }) else {
                throw JSSyntaxFailure("undefined label '\(names[name])'")
            }
            guard isBreak || target.isLoop else {
                throw JSSyntaxFailure("'continue' must target an iteration statement")
            }
            label = JSString(names[name])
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

    /// Parses a statement with all of its labels, which share the kind of the statement.
    private func labeledStatement(_ position: Position) throws -> JSStatement {
        let first = state.labels.count
        defer { state.labels.removeLast(state.labels.count - first) }
        repeat {
            try checkIdentifier(current)
            let name = current.name
            guard !state.labels.contains(where: { $0.name == name }) else {
                throw JSSyntaxFailure("label '\(names[name])' has already been declared")
            }
            state.labels.append((name, false))
            advance()
            advance()
        } while kind == .identifier && peek().kind == .colon
        if kind == .for || kind == .while || kind == .do {
            for index in first..<state.labels.count { state.labels[index].isLoop = true }
        }
        // A label keeps the position of a statement list. Anywhere else its item is a plain statement,
        // so a labelled function cannot be the body of an `if`, a loop or a `with`.
        let isListItem = position == .list || position == .labelledItem
        let result = try statement(isListItem ? .labelledItem : .body)
        return state.labels[first...].reversed().reduce(result) { .labeled(JSString(names[$1.name]), $0) }
    }

    private func tryStatement() throws -> JSStatement {
        advance()
        try expect(.leftBrace)
        let body = try block()
        var parameter: JSPattern?
        var handler: JSBlockNode?
        var finalizer: JSBlockNode?
        if consume(.catch) {
            var names: [JSName] = []
            if consume(.leftParenthesis) {
                parameter = try bindingPattern { names.append($0) }
                guard Set(names).count == names.count else {
                    throw JSSyntaxFailure("duplicate name in a catch parameter")
                }
                try expect(.rightParenthesis)
            }
            try expect(.leftBrace)
            handler = try block(catchParameters: names, catchIsSimple: parameter?.isIdentifier ?? true)
        }
        if consume(.finally) {
            try expect(.leftBrace)
            finalizer = try block()
        }
        guard handler != nil || finalizer != nil else {
            throw JSSyntaxFailure("expected 'catch' or 'finally'")
        }
        return .try(body, parameter: parameter, handler: handler, finalizer: finalizer)
    }

    private func switchStatement() throws -> JSStatement {
        advance()
        try expect(.leftParenthesis)
        let discriminant = try expression()
        try expect(.rightParenthesis)
        try expect(.leftBrace)
        return try recursing {
            beginBlock()
            state.switchDepth += 1
            defer { state.switchDepth -= 1 }
            var cases: [JSSwitchCase] = []
            var hasDefault = false
            while !consume(.rightBrace) {
                var test: JSExpression?
                if consume(.case) {
                    test = try expression()
                } else if consume(.default) {
                    guard !hasDefault else { throw JSSyntaxFailure("more than one 'default' clause") }
                    hasDefault = true
                } else {
                    throw JSSyntaxFailure("expected 'case' or 'default'")
                }
                try expect(.colon)
                let body = try statementList(directives: false, until: .clause)
                guard !body.contains(where: \.isResourceDeclaration) else {
                    throw JSSyntaxFailure("a switch clause must enclose resource declarations in a block")
                }
                cases.append(JSSwitchCase(test: test, body: body))
            }
            return .switch(discriminant, cases, endBlock(), JSSwitchCache())
        }
    }
}
