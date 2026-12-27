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
                let result = try statement(.list)
                if isBuilding { statements.append(result) }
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
            let result = try statement(.list)
            if isBuilding { statements.append(result) }
        }
        return statements
    }

    private func statement(_ position: Position) throws -> JSStatement {
        let start = current.range.lowerBound
        let result = try recursing { try unguardedStatement(position) }
        guard isBuilding, let sourcePositions else { return result }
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
            return try block().map { .block($0) } ?? .empty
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
            return made(.expression(value.tree))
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
            let body = try loopBody()
            return made(.while(condition.tree, body))
        case .do:
            advance()
            let body = try loopBody()
            guard consume(.while) else { throw JSSyntaxFailure("expected 'while'") }
            try expect(.leftParenthesis)
            let condition = try expression()
            try expect(.rightParenthesis)
            _ = consume(.semicolon)
            return made(.doWhile(body, condition.tree))
        case .for: return try forStatement()
        case .break, .continue: return try jumpStatement()
        case .throw:
            advance()
            guard !current.newlineBefore else { throw JSSyntaxFailure("line break after 'throw'") }
            let value = try expression()
            try consumeSemicolon()
            return made(.throw(value.tree))
        case .try: return try tryStatement()
        case .switch: return try switchStatement()
        case .with:
            guard !state.strict else { throw JSSyntaxFailure("'with' in strict mode code") }
            advance()
            try expect(.leftParenthesis)
            let object = try expression()
            try expect(.rightParenthesis)
            let body = try statement(.body)
            return made(.with(object.tree, body))
        case .debugger:
            advance()
            try consumeSemicolon()
            return .debugger
        case .identifier where peek().kind == .colon:
            return try labeledStatement(position)
        default:
            let value = try expression()
            try consumeSemicolon()
            return made(.expression(value.tree))
        }
    }

    /// The tree of a statement, if the parser builds one.
    @inline(__always)
    private func made(_ statement: @autoclosure () -> JSStatement) -> JSStatement {
        isBuilding ? statement() : .empty
    }

    func block(catchParameters: [JSName] = [], catchIsSimple: Bool = true) throws -> JSBlockNode? {
        try recursing {
            beginBlock(catchParameters: catchParameters, catchIsSimple: catchIsSimple)
            let statements = try statementList(directives: false, until: .brace)
            advance()
            guard let declarations = endBlock() else { return nil }
            return JSBlockNode(statements: statements, declarations: declarations)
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
            if isBuilding { value = state.isAsync && state.isGenerator ? .await(operand.tree) : operand.tree }
        }
        try consumeSemicolon()
        return made(.return(value))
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
        if kind.isResource { blocks[blocks.count - 1].declaresResource = true }
        let declarators = try variableDeclarations(kind, allowIn: true).trees
        try consumeSemicolon()
        return made(.variable(kind, declarators))
    }

    /// The bindings of one declaration.
    private struct Declarators {
        var trees: [JSVariableDeclarator] = []
        var count = 0
        var firstIsPattern = false
        var hasInitializer = false
        /// A pattern or a constant has none, which only the head of an iteration allows.
        var lacksInitializer = false
    }

    private func variableDeclarations(_ kind: JSVariableKind, allowIn: Bool, inForHead: Bool = false) throws
        -> Declarators
    {
        var declarators = Declarators()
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
            let name = pattern.name
            var initializer: Operand?
            if consume(.assign) {
                initializer = try assignment(allowIn: allowIn)
                declarators.hasInitializer = true
            } else if kind.isConstant || name == nil {
                guard inForHead else { throw JSSyntaxFailure("missing initializer in a declaration") }
                declarators.lacksInitializer = true
            }
            if declarators.count == 0 { declarators.firstIsPattern = name == nil }
            declarators.count += 1
            guard isBuilding else { continue }
            if let name { initializer?.tree.inferName(names[name]) }
            declarators.trees.append(
                JSVariableDeclarator(
                    name: name.map { names[$0] } ?? "",
                    packed: name.flatMap { names.packed($0) },
                    pattern: name == nil ? pattern.tree : nil,
                    initializer: initializer?.tree
                )
            )
        } while consume(.comma)
        return declarators
    }

    /// A pattern that has been read, or an element of one with its default.
    struct Binding<Tree> {
        /// The name that is all of the pattern.
        let name: JSName?
        var hasInitializer = false
        /// Without a meaning in functions that the parser only checks.
        let tree: Tree
    }

    nonisolated(unsafe) private static let noPattern = JSPattern.target(.this)

    private func binding(_ name: JSName? = nil, _ tree: @autoclosure () -> JSPattern) -> Binding<JSPattern> {
        Binding(name: name, tree: isBuilding ? tree() : Self.noPattern)
    }

    /// Parses a binding pattern and reports each name it binds to `declare`.
    func bindingPattern(_ declare: (JSName) throws -> Void) throws -> Binding<JSPattern> {
        try recursing {
            if consume(.leftBracket) {
                var elements: [JSPatternElement?] = []
                var rest: JSPattern?
                while !consume(.rightBracket) {
                    if consume(.comma) {
                        if isBuilding { elements.append(nil) }
                        continue
                    }
                    if consume(.ellipsis) {
                        rest = try bindingPattern(declare).tree
                        guard consume(.rightBracket) else {
                            throw JSSyntaxFailure("a rest element must be last")
                        }
                        break
                    }
                    let element = try bindingElement(declare)
                    if isBuilding { elements.append(element.tree) }
                    if kind != .rightBracket { try expect(.comma) }
                }
                return binding(nil, .array(elements, rest: rest))
            }
            if consume(.leftBrace) {
                var properties: [JSPatternProperty] = []
                var rest: JSPattern?
                while !consume(.rightBrace) {
                    if consume(.ellipsis) {
                        let name = try bindingIdentifier()
                        try declare(name)
                        if isBuilding { rest = .target(identifierExpression(name)) }
                        guard consume(.rightBrace) else {
                            throw JSSyntaxFailure("a rest element must be last")
                        }
                        break
                    }
                    let keyToken = current
                    let key = try propertyKey()
                    if consume(.colon) {
                        let element = try bindingElement(declare)
                        if isBuilding {
                            properties.append(JSPatternProperty(key: key.tree, element: element.tree))
                        }
                    } else {
                        guard keyToken.kind == .identifier else { throw JSSyntaxFailure("expected ':'") }
                        let name = keyToken.name
                        try checkIdentifier(keyToken)
                        try checkBindingName(name)
                        try declare(name)
                        let initializer = consume(.assign) ? try assignment() : nil
                        if isBuilding {
                            initializer?.tree.inferName(names[name])
                            let element = JSPatternElement(
                                pattern: .target(identifierExpression(name)),
                                initializer: initializer?.tree
                            )
                            properties.append(JSPatternProperty(key: key.tree, element: element))
                        }
                    }
                    if kind != .rightBrace { try expect(.comma) }
                }
                return binding(nil, .object(properties, rest: rest))
            }
            let name = try bindingIdentifier()
            try declare(name)
            return binding(name, .target(identifierExpression(name)))
        }
    }

    func bindingElement(_ declare: (JSName) throws -> Void) throws -> Binding<JSPatternElement> {
        let pattern = try bindingPattern(declare)
        let initializer = consume(.assign) ? try assignment() : nil
        if isBuilding, let name = pattern.name { initializer?.tree.inferName(names[name]) }
        return Binding(
            name: pattern.name,
            hasInitializer: initializer != nil,
            tree: JSPatternElement(pattern: pattern.tree, initializer: initializer?.tree)
        )
    }

    /// Reinterprets an array or object literal as an assignment pattern. The literal has been checked.
    private func toPattern(_ expression: JSExpression) throws -> JSPattern {
        try recursing { try unguardedPattern(expression) }
    }

    private func unguardedPattern(_ expression: JSExpression) throws -> JSPattern {
        switch expression {
        case .identifier, .member, .superMember, .privateMember: return .target(expression)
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
    func assignmentPattern(_ value: Operand, from start: Int) throws -> JSPattern {
        switch value.shape {
        case .array, .object:
            guard !isParenthesized(from: start) else { throw JSSyntaxFailure("invalid assignment target") }
            let error = takeLiteralErrors(from: start)?.pattern ?? literalTargetError
            if let error { throw JSSyntaxFailure(error) }
            return isBuilding ? try toPattern(value.tree) : Self.noPattern
        default:
            try checkTarget(value)
            return isBuilding ? .target(value.tree) : Self.noPattern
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
            if name == nil { node?.inferredName = "default" }
            try declareFunction(
                node,
                name: name ?? names.intern("*default*"),
                isPlain: !isAsync && !isGenerator
            )
            return node.map { .function($0) } ?? .empty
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
            if let name { try declareFunction(node, name: name, isPlain: true) }
            let declarations = endBlock()
            guard let node, let declarations else { return .empty }
            return .block(JSBlockNode(statements: [.function(node)], declarations: declarations))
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
            let consequent = try statement(.ifBody)
            if isBuilding { arms.append((condition.tree, consequent)) }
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
            let body = try loopBody()
            guard let layout = blocks[head].declarations?.layout else { return .empty }
            return .forIn(
                kind: kind,
                target: target,
                object: object.tree,
                body: body,
                iteration: iteration,
                layout: layout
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
                guard
                    !declarators.hasInitializer
                        || (iteration == .in && kind == .var && !state.strict && !declarators.firstIsPattern)
                else { throw JSSyntaxFailure("a for-in or for-of declaration cannot have an initializer") }
                let first = declarators.trees.first
                let target =
                    first.map { $0.pattern ?? .target(.identifier(JSIdentifier($0.name))) } ?? Self.noPattern
                let loop = try iterationLoop(iteration, kind: kind, target: target)
                guard isBuilding, declarators.hasInitializer else { return loop }
                return .block(JSBlockNode(statements: [.variable(.var, declarators.trees), loop]))
            }
            if declarators.lacksInitializer {
                throw JSSyntaxFailure("missing initializer in a declaration")
            }
            try expect(.semicolon)
            initializer = made(.variable(kind, declarators.trees))
            if kind != .var { perIteration = blocks[head].declarations?.lexicals ?? [] }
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
            initializer = made(.expression(value.tree))
        }
        let test = kind == .semicolon ? nil : try expression().tree
        try expect(.semicolon)
        let update = kind == .rightParenthesis ? nil : try expression().tree
        try expect(.rightParenthesis)
        let body = try loopBody()
        guard isBuilding else { return .empty }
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
        var label: JSName?
        if kind == .identifier, !current.newlineBefore {
            let name = current.name
            guard let target = state.labels.last(where: { $0.name == name }) else {
                throw JSSyntaxFailure("undefined label '\(names[name])'")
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
        let target = label.map { names.string($0) }
        return isBreak ? made(.break(target)) : made(.continue(target))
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
        guard isBuilding else { return .empty }
        return state.labels[first...].reversed().reduce(result) { .labeled(names.string($1.name), $0) }
    }

    private func tryStatement() throws -> JSStatement {
        advance()
        try expect(.leftBrace)
        let body = try block()
        var parameter: Binding<JSPattern>?
        var handler: JSBlockNode?
        var finalizer: JSBlockNode?
        guard kind == .catch || kind == .finally else {
            throw JSSyntaxFailure("expected 'catch' or 'finally'")
        }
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
            handler = try block(
                catchParameters: names,
                catchIsSimple: parameter == nil || parameter?.name != nil
            )
        }
        if consume(.finally) {
            try expect(.leftBrace)
            finalizer = try block()
        }
        guard let body else { return .empty }
        return .try(body, parameter: parameter?.tree, handler: handler, finalizer: finalizer)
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
                var test: Operand?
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
                guard !blocks[blocks.count - 1].declaresResource else {
                    throw JSSyntaxFailure("a switch clause must enclose resource declarations in a block")
                }
                if isBuilding { cases.append(JSSwitchCase(test: test?.tree, body: body)) }
            }
            guard let declarations = endBlock() else { return .empty }
            return .switch(discriminant.tree, cases, declarations, JSSwitchCache())
        }
    }
}
