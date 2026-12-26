extension JSParser {
    // MARK: Functions

    /// Parses the parameter list and body of a function. The `function` keyword and name are consumed.
    func function(
        start: Int? = nil,
        name: JSName?,
        isMethod: Bool,
        kind functionKind: JSFunctionNode.Kind = .normal,
        isAsync: Bool = false,
        isGenerator: Bool = false,
        dynamicBody: String? = nil
    ) throws
        -> JSFunctionNode
    {
        try recursing {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true, depth: outer.depth + 1)
            inner.isAsync = isAsync
            inner.isGenerator = isGenerator
            inner.allowsSuperProperty = isMethod
            inner.allowsSuperCall = functionKind == .derivedConstructor
            inner.allowsNewTarget = true
            state = inner
            defer { state = outer }

            let node = JSFunctionNode()
            node.kind = functionKind
            node.name = name.map { names[$0] }
            node.isMethod = isMethod
            node.isAsync = isAsync
            node.isGenerator = isGenerator
            node.dynamicImportReferrer = sourceReferrer
            try expect(.leftParenthesis)
            try formalParameters(of: node)
            if let dynamicBody {
                // A parameter comment or literal must never consume part of the body.
                guard kind == .eof else {
                    throw JSSyntaxFailure("invalid dynamic function parameters")
                }
                try checkLexer()
                try checkDeferredErrors()
                continueParsing(in: dynamicBody)
            }
            inner.allowsAwait = isAsync
            inner.allowsYield = isGenerator
            guard consume(.leftBrace) else { throw JSSyntaxFailure("expected function body") }
            try finish(node, name: name)
            if let start { node.source = source(from: start) }
            return node
        }
    }

    /// Parses a parameter list after its opening parenthesis, up to and including the closing one.
    func formalParameters(of node: JSFunctionNode) throws {
        func declare(_ name: JSName) {
            state.parameters.append(name)
            node.parameters.append(names[name])
        }

        var formals: [JSParameter] = []
        var isSimple = true
        var countsTowardsLength = true
        while !consume(.rightParenthesis) {
            if consume(.ellipsis) {
                let pattern = try bindingPattern(declare)
                formals.append(
                    JSParameter(element: JSPatternElement(pattern: pattern, initializer: nil), isRest: true)
                )
                isSimple = false
                guard consume(.rightParenthesis) else {
                    throw JSSyntaxFailure("a rest parameter must be last")
                }
                break
            }
            let element = try bindingElement(declare)
            if element.initializer != nil { countsTowardsLength = false }
            if countsTowardsLength { node.length += 1 }
            if !element.pattern.isIdentifier || element.initializer != nil { isSimple = false }
            formals.append(JSParameter(element: element, isRest: false))
            if kind != .rightParenthesis { try expect(.comma) }
        }
        node.formals = isSimple ? nil : formals
    }

    /// Parses a function body up to its closing brace and applies the checks that depend on strictness.
    func finish(_ node: JSFunctionNode, name: JSName? = nil) throws {
        beginBody()
        node.body = try statementList(directives: true, until: .brace)
        advance()
        if node.formals != nil, state.hasStrictDirective {
            throw JSSyntaxFailure("a function with non-simple parameters cannot declare 'use strict'")
        }
        try finishDeclarations(of: node, name: name)
    }

    /// Ends the body of the current function, whose tree is complete.
    func finishDeclarations(of node: JSFunctionNode, name: JSName? = nil) throws {
        let inner = state
        node.strict = inner.strict
        node.usesArguments = inner.usesArguments
        node.usesDirectEval = inner.usesDirectEval
        node.usesThis = inner.usesThis
        node.usesFunctionObject = inner.usesFunctionObject
        node.isDirectCallable =
            node.kind == .normal && node.formals == nil && !node.usesArguments
            && !node.isGenerator && !node.isAsync
        node.isReceiverIndependent = node.isDirectCallable && !node.usesThis && !node.usesFunctionObject
        node.varNames = inner.varNames.map { names[$0] }
        node.parameterIdentifiers = inner.parameters.map(makeIdentifier)
        node.varIdentifiers = inner.varNames.map(makeIdentifier)
        node.declarations = endBody()
        if let repeated = inner.repeatedParameter,
            inner.strict || node.formals != nil || node.isArrow || node.isMethod
        {
            throw JSSyntaxFailure("duplicate parameter name '\(names[repeated])'")
        }
        guard inner.strict else { return }
        for name in inner.parameters { try checkStrictBinding(name) }
        if let name { try checkStrictBinding(name) }
    }

    private func checkStrictBinding(_ name: JSName) throws {
        guard name.isRestricted || name.isStrictReserved else { return }
        throw JSSyntaxFailure("'\(names[name])' cannot be bound in strict mode code")
    }

    // MARK: Classes

    func classDeclaration() throws -> JSStatement {
        let start = current.range.lowerBound
        advance()
        guard kind == .identifier else { throw JSSyntaxFailure("expected class name") }
        let name = try classBindingName()
        let node = try classDefinition(start: start, name: name)
        try declareLexical(name, isConstant: false)
        return .classDeclaration(node)
    }

    func classBindingName() throws -> JSName {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        let token = current
        try checkIdentifier(token)
        try checkBindingName(token.name)
        advance()
        return token.name
    }

    /// Parses a class after its optional name. All of a class definition is strict mode code.
    func classDefinition(start: Int, name: JSName?) throws -> JSClassNode {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        return try recursing {
            var heritage: JSExpression?
            if consume(.extends) { heritage = try leftHandSide() }
            // The heritage is outside the scope of the private names the body declares.
            privateNames.frames.append(PrivateNames.Frame())
            var isOpen = true
            defer { if isOpen { privateNames.frames.removeLast() } }
            try expect(.leftBrace)
            var constructor: JSFunctionNode?
            var members: [JSClassMember] = []
            while !consume(.rightBrace) {
                if consume(.semicolon) { continue }
                var isStatic = false
                if current.isWord(.static) {
                    switch peek().kind {
                    case .leftParenthesis, .assign, .semicolon, .rightBrace: break
                    case .leftBrace:
                        advance()
                        advance()
                        let block = try classElementFunction(isStaticBlock: true) {
                            let body = try statementList(directives: false, until: .brace)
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
                let methodStart = current.range.lowerBound
                let isAsync = consumeAsyncMethodPrefix()
                let isGenerator = consume(.star)
                var memberKind = JSClassMember.Kind.method
                let keyToken = current
                if !isAsync, !isGenerator, keyToken.isWord(.get) || keyToken.isWord(.set) {
                    switch peek().kind {
                    case .leftParenthesis, .assign, .semicolon, .rightBrace,
                        .star:
                        break
                    default:
                        memberKind = keyToken.name == .get ? .getter : .setter
                        advance()
                    }
                }
                var key = JSPropertyNode.Key.fixed("")
                var fixedName: String?
                var privateName: JSName?
                if kind == .privateName {
                    guard current.name != .constructor else {
                        throw JSSyntaxFailure("a private name cannot be '#constructor'")
                    }
                    privateName = current.name
                    advance()
                } else {
                    (key, fixedName) = try propertyKey()
                }

                guard kind == .leftParenthesis else {
                    guard !isAsync, !isGenerator else {
                        throw JSSyntaxFailure("expected '(' after a method name")
                    }
                    guard memberKind == .method else {
                        throw JSSyntaxFailure("expected '(' after an accessor name")
                    }
                    if privateName == nil,
                        fixedName == "constructor" || (isStatic && fixedName == "prototype")
                    {
                        throw JSSyntaxFailure("a class field cannot be named '\(fixedName ?? "")'")
                    }
                    if let privateName { try privateNames.declare(privateName, .field, isStatic: isStatic) }
                    var initializer: JSFunctionNode?
                    if consume(.assign) {
                        let inferredName = privateName.map { "#" + names[$0] } ?? fixedName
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
                            privateName: privateName.map { names[$0] },
                            kind: .field,
                            isStatic: isStatic,
                            function: initializer
                        )
                    )
                    continue
                }

                if privateName == nil, !isStatic, fixedName == "constructor" {
                    guard memberKind == .method else {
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
                if memberKind != .method {
                    guard count == (memberKind == .getter ? 0 : 1),
                        node.formals?.contains(where: \.isRest) != true
                    else { throw JSSyntaxFailure("wrong number of accessor parameters") }
                }
                if let privateName { try privateNames.declare(privateName, memberKind, isStatic: isStatic) }
                members.append(
                    JSClassMember(
                        key: key,
                        privateName: privateName.map { names[$0] },
                        kind: memberKind,
                        isStatic: isStatic,
                        function: node
                    )
                )
            }
            let frame = privateNames.frames.removeLast()
            isOpen = false
            for name in frame.used where frame.declared[name] == nil { try privateNames.use(name) }
            let node = JSClassNode(
                constructor: constructor
                    ?? defaultConstructor(name.map { names[$0] }, derived: heritage != nil)
            )
            node.constructor.source = source(from: start)
            node.name = name.map { names[$0] }
            node.heritage = heritage
            node.members = members
            node.privateNames = frame.declared.keys.map { names[$0] }.sorted()
            return node
        }
    }

    /// Parses a field initializer or the statements of a static block as the body of a method.
    private func classElementFunction(isStaticBlock: Bool, _ body: () throws -> [JSStatement]) throws
        -> JSFunctionNode
    {
        try recursing {
            let outer = state
            let inner = FunctionState(strict: true, isFunction: true, depth: outer.depth + 1)
            inner.allowsSuperProperty = true
            inner.allowsNewTarget = true
            inner.forbidsArguments = true
            inner.isStaticBlock = isStaticBlock
            state = inner
            defer { state = outer }
            beginBody()
            let node = JSFunctionNode()
            node.isMethod = true
            node.forbidsArguments = true
            node.dynamicImportReferrer = sourceReferrer
            node.body = try body()
            try finishDeclarations(of: node)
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
        let start = place
        let candidate = ArrowCandidate(
            offset: current.range.lowerBound,
            awaitReserved: state.isAsync,
            yieldReserved: state.isGenerator,
            strict: state.strict
        )
        guard !nonArrowStarts.contains(candidate) else { return false }
        let previousGroup = lastParenthesized
        let errors = deferredErrors.count
        let uses = privateNames.frames.last?.used.count
        let scopes = openScopes
        advance()
        do {
            try formalParameters(of: node)
            if kind == .arrow { return true }
        } catch is JSSyntaxFailure {
            // The same prefix may still form a grouping expression or call.
        }
        goBack(to: start)
        closeScopes(to: scopes)
        nonArrowStarts.insert(candidate)
        lastParenthesized = previousGroup
        deferredErrors.removeSubrange(errors...)
        if let uses { privateNames.frames[privateNames.frames.count - 1].used.removeSubrange(uses...) }
        return false
    }

    func arrowFunction(allowIn: Bool) throws -> JSExpression? {
        let start = place
        var isAsync = false
        if current.isWord(.async), !peek().newlineBefore, peek().kind != .arrow {
            isAsync = true
            advance()
        }
        let parameter: JSName?
        switch kind {
        case .identifier where peek().kind == .arrow:
            try checkIdentifier(current)
            parameter = current.name
        case .leftParenthesis:
            switch peek().kind {
            case .identifier where peek(2).kind == .rightParenthesis && peek(3).kind == .arrow,
                .identifier where peek(2).kind == .assign || peek(2).kind == .comma,
                .leftBrace, .leftBracket, .ellipsis, .rightParenthesis:
                parameter = nil
            default:
                goBack(to: start)
                return nil
            }
        default:
            goBack(to: start)
            return nil
        }
        return try recursing {
            let outer = state
            let inner = FunctionState(strict: outer.strict, isFunction: true, depth: outer.depth + 1)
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
                inner.parameters = [parameter]
                node.parameters = [names[parameter]]
                node.length = 1
            } else if try !arrowParameters(of: node) {
                goBack(to: start)
                return nil
            }
            defer {
                if inner.usesArguments { outer.usesArguments = true }
                if inner.usesDirectEval { outer.usesDirectEval = true }
                if inner.usesThis { outer.usesThis = true }
                if inner.usesFunctionObject { outer.usesFunctionObject = true }
            }
            guard kind == .arrow, !current.newlineBefore else {
                throw JSSyntaxFailure("expected '=>' after arrow parameters")
            }
            advance()
            for name in inner.parameters { try checkBindingName(name) }
            inner.isGenerator = false
            inner.isAsync = isAsync
            inner.allowsAwait = isAsync
            if consume(.leftBrace) {
                try finish(node)
            } else {
                beginBody()
                let position = sourcePositions?[current.range.lowerBound]
                let result = JSStatement.return(try assignment(allowIn: allowIn))
                node.body = [position.map { .located($0, result) } ?? result]
                try finishDeclarations(of: node)
            }
            node.source = source(from: start.offset)
            return .function(node)
        }
    }
}
