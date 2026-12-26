extension JSParser {
    // MARK: Functions

    /// Parses the parameter list and body of a function. The `function` keyword and name are consumed.
    func function(
        start: Int? = nil,
        name: String?,
        isMethod: Bool,
        kind: JSFunctionNode.Kind = .normal,
        isAsync: Bool = false,
        isGenerator: Bool = false,
        dynamicBody: String? = nil
    ) throws
        -> JSFunctionNode
    {
        try recursing {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            inner.isAsync = isAsync
            inner.isGenerator = isGenerator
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
            node.isGenerator = isGenerator
            node.dynamicImportReferrer = sourceReferrer
            try expect("(")
            try formalParameters(of: node)
            if let dynamicBody {
                // A parameter comment or literal must never consume part of the body.
                guard current.kind == .eof else {
                    throw JSSyntaxFailure("invalid dynamic function parameters")
                }
                try tokens.checkFailure(at: index)
                try checkDeferredErrors()
                tokens = JSLexer(source: dynamicBody, maximumTokens: tokens.maximumTokens - index)
                index = 0
                deferredErrors.removeAll()
                nonArrowStarts.removeAll()
                lastParenthesized = (-1, -1)
            }
            inner.parameters = Set(node.parameters.lazy.map { JSString($0) })
            inner.allowsAwait = isAsync
            inner.allowsYield = isGenerator
            guard consume("{") else { throw JSSyntaxFailure("expected function body") }
            try finish(node, state: inner)
            if let start { node.source = .script(tokens.source(in: start..<index)) }
            return node
        }
    }

    /// Parses a parameter list after its opening parenthesis, up to and including the closing one.
    func formalParameters(of node: JSFunctionNode) throws {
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
    func finish(_ node: JSFunctionNode, state inner: FunctionState) throws {
        let top = BlockState(isFunctionTop: true)
        inner.blocks = [top]
        node.body = try statementList(directives: true) { $0 == .punctuator("}") }
        advance()
        if node.formals != nil, inner.hasStrictDirective {
            throw JSSyntaxFailure("a function with non-simple parameters cannot declare 'use strict'")
        }
        try finishDeclarations(of: node, state: inner, top: top)
    }

    func finishDeclarations(of node: JSFunctionNode, state inner: FunctionState, top: BlockState)
        throws
    {
        node.strict = inner.strict
        node.usesArguments = inner.usesArguments
        node.usesDirectEval = inner.usesDirectEval
        node.usesThis = inner.usesThis
        node.usesFunctionObject = inner.usesFunctionObject
        node.isDirectCallable =
            node.kind == .normal && node.formals == nil && !node.usesArguments
            && !node.isGenerator && !node.isAsync
        node.isReceiverIndependent = node.isDirectCallable && !node.usesThis && !node.usesFunctionObject
        node.varNames = inner.varNames
        node.parameterIdentifiers = node.parameters.map(makeIdentifier)
        node.varIdentifiers = node.varNames.map(makeIdentifier)
        node.declarations = top.declarations
        if inner.parameters.count != node.parameters.count,
            inner.strict || node.formals != nil || node.isArrow || node.isMethod
        {
            var seen: Set<JSString> = []
            for name in node.parameters where !seen.insert(JSString(name)).inserted {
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

    func classDeclaration() throws -> JSStatement {
        let start = index
        advance()
        guard case .identifier(let name) = current.kind else {
            throw JSSyntaxFailure("expected class name")
        }
        let node = try classDefinition(start: start, name: try classBindingName(name))
        try declareLexical(name, isConstant: false)
        return .classDeclaration(node)
    }

    func classBindingName(_ name: String) throws -> String {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        try checkIdentifier(name, token: current)
        try checkBindingName(name)
        advance()
        return name
    }

    /// Parses a class after its optional name. All of a class definition is strict mode code.
    func classDefinition(start: Int, name: String?) throws -> JSClassNode {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        return try recursing {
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
                let methodStart = index
                let isAsync = consumeAsyncMethodPrefix()
                let isGenerator = consume("*")
                var kind = JSClassMember.Kind.method
                let keyToken = current
                if !isAsync, !isGenerator, case .identifier(let word) = keyToken.kind, !keyToken.escaped,
                    ["get", "set"].contains(word)
                {
                    switch peek() {
                    case .punctuator("("), .punctuator("="), .punctuator(";"), .punctuator("}"),
                        .punctuator("*"):
                        break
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
                    guard !isAsync, !isGenerator else {
                        throw JSSyntaxFailure("expected '(' after a method name")
                    }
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
                            privateName: privateName.map(JSIdentifier.init(privateName:)),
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
                    guard !isGenerator else {
                        throw JSSyntaxFailure("a class constructor cannot be a generator")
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
                let node = try function(
                    start: methodStart,
                    name: nil,
                    isMethod: true,
                    isAsync: isAsync,
                    isGenerator: isGenerator
                )
                let count = node.formals?.count ?? node.parameters.count
                if kind != .method {
                    guard count == (kind == .getter ? 0 : 1), node.formals?.contains(where: \.isRest) != true
                    else { throw JSSyntaxFailure("wrong number of accessor parameters") }
                }
                if let privateName { try privateNames.declare(privateName, kind, isStatic: isStatic) }
                if let name = privateName.map({ "#" + $0 }) ?? fixedName {
                    node.memberName = (kind == .getter ? "get " : kind == .setter ? "set " : "") + name
                }
                members.append(
                    JSClassMember(
                        key: key,
                        privateName: privateName.map(JSIdentifier.init(privateName:)),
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
            node.constructor.source = .script(tokens.source(in: start..<index))
            node.name = name
            node.heritage = heritage
            node.members = members
            node.privateNames = frame.declared.keys.map(\.text).sorted()
            return node
        }
    }

    /// Parses a field initializer or the statements of a static block as the body of a method.
    private func classElementFunction(isStaticBlock: Bool, _ body: () throws -> [JSStatement]) throws
        -> JSFunctionNode
    {
        try recursing {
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
            node.dynamicImportReferrer = sourceReferrer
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
        node.dynamicImportReferrer = sourceReferrer
        return node
    }

    /// A parenthesized assignment and an arrow parameter list share a prefix.
    /// Parse the binding grammar so a ')' inside a template or pattern is never
    /// mistaken for the end of the list. Commit only on the following arrow.
    private func arrowParameters(of node: JSFunctionNode) throws -> Bool {
        let start = index
        let candidate = ArrowCandidate(
            offset: tokens.tokenRanges[start].lowerBound,
            awaitReserved: state.isAsync,
            yieldReserved: state.isGenerator,
            strict: state.strict
        )
        guard !nonArrowStarts.contains(candidate) else { return false }
        let previousGroup = lastParenthesized
        let errors = deferredErrors.count
        let uses = privateNames.frames.last?.used.count
        advance()
        do {
            try formalParameters(of: node)
            if isPunctuator("=>") { return true }
        } catch is JSSyntaxFailure {
            // The same prefix may still form a grouping expression or call.
        }
        index = start
        nonArrowStarts.insert(candidate)
        lastParenthesized = previousGroup
        deferredErrors.removeSubrange(errors...)
        if let uses { privateNames.frames[privateNames.frames.count - 1].used.removeSubrange(uses...) }
        return false
    }

    func arrowFunction(allowIn: Bool) throws -> JSExpression? {
        let start = index
        var isAsync = false
        if case .identifier("async") = current.kind, !current.escaped, !tokens[index + 1].newlineBefore,
            peek() != .punctuator("=>")
        {
            isAsync = true
            advance()
        }
        let parameter: String?
        switch current.kind {
        case .identifier(let name) where peek() == .punctuator("=>"):
            try checkIdentifier(name, token: current)
            parameter = name
        case .punctuator("("):
            switch peek() {
            case .identifier where peek(2) == .punctuator(")") && peek(3) == .punctuator("=>"),
                .identifier where peek(2) == .punctuator("=") || peek(2) == .punctuator(","),
                .punctuator("{"), .punctuator("["), .punctuator("..."), .punctuator(")"):
                parameter = nil
            default:
                index = start
                return nil
            }
        default:
            index = start
            return nil
        }
        return try recursing {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true)
            inner.allowsSuperProperty = outer.allowsSuperProperty
            inner.allowsSuperCall = outer.allowsSuperCall
            inner.allowsNewTarget = outer.allowsNewTarget
            inner.forbidsArguments = outer.forbidsArguments
            // The parameter list inherits the enclosing Yield and Await grammar
            // parameters. The concise body starts a new function context.
            inner.isAsync = isAsync || outer.isAsync || outer.isStaticBlock
            inner.isGenerator = outer.isGenerator
            state = inner
            defer { state = outer }
            let node = JSFunctionNode()
            node.isArrow = true
            node.dynamicImportReferrer = sourceReferrer
            node.isAsync = isAsync
            if let parameter {
                advance()
                node.parameters = [parameter]
                node.length = 1
            } else if try !arrowParameters(of: node) {
                index = start
                return nil
            }
            defer {
                if inner.usesArguments { outer.usesArguments = true }
                if inner.usesDirectEval { outer.usesDirectEval = true }
                if inner.usesThis { outer.usesThis = true }
                if inner.usesFunctionObject { outer.usesFunctionObject = true }
            }
            guard isPunctuator("=>"), !current.newlineBefore else {
                throw JSSyntaxFailure("expected '=>' after arrow parameters")
            }
            advance()
            inner.parameters = Set(node.parameters.lazy.map { JSString($0) })
            for name in node.parameters { try checkBindingName(name) }
            inner.isGenerator = false
            inner.isAsync = isAsync
            inner.allowsAwait = isAsync
            if consume("{") {
                try finish(node, state: inner)
            } else {
                let top = BlockState(isFunctionTop: true)
                inner.blocks = [top]
                let position = sourcePositions?[index]
                let result = JSStatement.return(try assignment(allowIn: allowIn))
                node.body = [position.map { .located($0, result) } ?? result]
                try finishDeclarations(of: node, state: inner, top: top)
            }
            node.source = .script(tokens.source(in: start..<index))
            return .function(node)
        }
    }
}
