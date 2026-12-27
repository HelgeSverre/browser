extension JSParser {
    // MARK: Functions

    /// Parses the parameter list and body of a function. The `function` keyword and name are consumed.
    /// Returns nil inside of a function that the parser only checks.
    func function(
        start: Int? = nil,
        name: JSName?,
        isMethod: Bool,
        kind functionKind: JSFunctionNode.Kind = .normal,
        isAsync: Bool = false,
        isGenerator: Bool = false,
        bindsOwnName: Bool = false,
        parameterCount: Int? = nil,
        dynamicBody: String? = nil
    ) throws
        -> JSFunctionNode?
    {
        let node = isBuilding ? JSFunctionNode() : nil
        if let node {
            node.kind = functionKind
            node.name = name.map { names[$0] }
            node.isMethod = isMethod
            node.isAsync = isAsync
            node.isGenerator = isGenerator
            node.dynamicImportReferrer = sourceReferrer
        }
        let runsAtOnce = start == immediateOffset || dynamicBody != nil
        if let node, let index = checkedFunction() {
            if runsAtOnce {
                purpose = .build(nextFunction: index + 1)
            } else {
                skip(node, summary: index)
                if let start { node.source = source(from: start) }
                return node
            }
        }
        let summary: Int? = try recursing {
            let outer = state
            let builds = isBuilding
            let inner = FunctionState(strict: outer.strict, isFunction: true, depth: outer.depth + 1)
            inner.isAsync = isAsync
            inner.isGenerator = isGenerator
            inner.allowsSuperProperty = isMethod
            inner.allowsSuperCall = functionKind == .derivedConstructor
            inner.allowsNewTarget = true
            inner.needsDistinctParameters = isMethod
            state = inner
            if case .check = purpose, !runsAtOnce { isBuilding = false }
            defer {
                state = outer
                isBuilding = builds
            }

            let summary = isBuilding ? nil : beginSummary()
            try expect(.leftParenthesis)
            try formalParameters(of: isBuilding ? node : nil)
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
            try finish(isBuilding ? node : nil, name: name)
            if let summary {
                endSummary(summary, isArrow: false, ownName: bindsOwnName ? name : nil)
                outer.isOpen = outer.isOpen || inner.flags.contains(.isOpen)
            }
            if let parameterCount, inner.parameterCount != parameterCount || inner.hasRestParameter {
                throw JSSyntaxFailure("wrong number of accessor parameters")
            }
            return summary
        }
        if let node, let summary { note(summary, in: node) }
        if let node, let start { node.source = source(from: start) }
        return node
    }

    /// Parses a parameter list after its opening parenthesis, up to and including the closing one.
    func formalParameters(of node: JSFunctionNode?) throws {
        func declare(_ name: JSName) { state.parameters.append(name) }

        var formals: [JSParameter] = []
        var countsTowardsLength = true
        while !consume(.rightParenthesis) {
            if consume(.ellipsis) {
                let pattern = try bindingPattern(declare)
                if node != nil {
                    let element = JSPatternElement(pattern: pattern.tree, initializer: nil)
                    formals.append(JSParameter(element: element, isRest: true))
                }
                state.hasRestParameter = true
                state.hasSimpleParameters = false
                guard consume(.rightParenthesis) else {
                    throw JSSyntaxFailure("a rest parameter must be last")
                }
                break
            }
            let element = try bindingElement(declare)
            state.parameterCount += 1
            if element.hasInitializer { countsTowardsLength = false }
            if countsTowardsLength { state.length += 1 }
            if element.name == nil || element.hasInitializer { state.hasSimpleParameters = false }
            if node != nil { formals.append(JSParameter(element: element.tree, isRest: false)) }
            if kind != .rightParenthesis { try expect(.comma) }
        }
        node?.formals = state.hasSimpleParameters ? nil : formals
    }

    /// Parses a function body up to its closing brace and applies the checks that depend on strictness.
    func finish(_ node: JSFunctionNode?, name: JSName? = nil) throws {
        beginBody()
        let body = try statementList(directives: true, until: .brace)
        node?.body = body
        advance()
        if !state.hasSimpleParameters, state.hasStrictDirective {
            throw JSSyntaxFailure("a function with non-simple parameters cannot declare 'use strict'")
        }
        try finishDeclarations(of: node, name: name)
    }

    /// Ends the body of the current function, whose tree is complete.
    func finishDeclarations(of node: JSFunctionNode?, name: JSName? = nil) throws {
        let inner = state
        let declarations = endBody()
        if let node, let declarations {
            apply(inner.flags, to: node)
            node.length = inner.length
            node.parameters = inner.parameters.map { names[$0] }
            node.parameterIdentifiers = inner.parameters.map(makeIdentifier)
            node.varNames = inner.varNames.map { names[$0] }
            node.varIdentifiers = inner.varNames.map(makeIdentifier)
            node.declarations = declarations
        }
        if let repeated = inner.repeatedParameter,
            inner.strict || inner.needsDistinctParameters || !inner.hasSimpleParameters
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
        return node.map { .classDeclaration($0) } ?? .empty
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
    /// Returns nil inside of a function that the parser only checks.
    func classDefinition(start: Int, name: JSName?) throws -> JSClassNode? {
        let wasStrict = state.strict
        state.strict = true
        defer { state.strict = wasStrict }
        return try recursing {
            var heritage: Operand?
            if consume(.extends) { heritage = try leftHandSide() }
            // The heritage is outside the scope of the private names the body declares.
            privateNames.frames.append(PrivateNames.Frame())
            var isOpen = true
            defer { if isOpen { privateNames.frames.removeLast() } }
            try expect(.leftBrace)
            var constructor: JSFunctionNode?
            var hasConstructor = false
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
                        if let block {
                            members.append(
                                JSClassMember(
                                    key: .fixed(""),
                                    privateName: nil,
                                    kind: .staticBlock,
                                    isStatic: true,
                                    function: block
                                )
                            )
                        }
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
                var key = PropertyKey(tree: .fixed(""))
                var privateName: JSName?
                if kind == .privateName {
                    guard current.name != .constructor else {
                        throw JSSyntaxFailure("a private name cannot be '#constructor'")
                    }
                    privateName = current.name
                    advance()
                } else {
                    key = try propertyKey()
                }
                let isConstructor = key.name.map { $0 == .constructor } ?? false
                let isPrototype = key.name.map { $0 == .prototype } ?? false

                guard kind == .leftParenthesis else {
                    guard !isAsync, !isGenerator else {
                        throw JSSyntaxFailure("expected '(' after a method name")
                    }
                    guard memberKind == .method else {
                        throw JSSyntaxFailure("expected '(' after an accessor name")
                    }
                    if let name = key.name, isConstructor || (isStatic && isPrototype) {
                        throw JSSyntaxFailure("a class field cannot be named '\(names[name])'")
                    }
                    if let privateName { try privateNames.declare(privateName, .field, isStatic: isStatic) }
                    var initializer: JSFunctionNode?
                    if consume(.assign) {
                        initializer = try classElementFunction(isStaticBlock: false) {
                            let value = try assignment()
                            guard isBuilding else { return [] }
                            value.tree.inferName(privateName.map { "#" + names[$0] } ?? key.text)
                            return [.return(value.tree)]
                        }
                    }
                    try consumeSemicolon()
                    if isBuilding {
                        members.append(
                            JSClassMember(
                                key: key.tree,
                                privateName: privateName.map { JSIdentifier(privateName: names[$0]) },
                                kind: .field,
                                isStatic: isStatic,
                                function: initializer
                            )
                        )
                    }
                    continue
                }

                if !isStatic, isConstructor {
                    guard memberKind == .method else {
                        throw JSSyntaxFailure("a class constructor cannot be an accessor")
                    }
                    guard !isAsync else {
                        throw JSSyntaxFailure("a class constructor cannot be an async method")
                    }
                    guard !isGenerator else {
                        throw JSSyntaxFailure("a class constructor cannot be a generator")
                    }
                    guard !hasConstructor else { throw JSSyntaxFailure("duplicate class constructor") }
                    hasConstructor = true
                    constructor = try function(
                        name: name,
                        isMethod: true,
                        kind: heritage == nil ? .baseConstructor : .derivedConstructor
                    )
                    continue
                }
                if isStatic, isPrototype {
                    throw JSSyntaxFailure("a class cannot have a static member named 'prototype'")
                }
                let node = try function(
                    start: methodStart,
                    name: nil,
                    isMethod: true,
                    isAsync: isAsync,
                    isGenerator: isGenerator,
                    parameterCount: memberKind == .method ? nil : (memberKind == .getter ? 0 : 1)
                )
                if let privateName { try privateNames.declare(privateName, memberKind, isStatic: isStatic) }
                if let node {
                    if let name = privateName.map({ "#" + names[$0] }) ?? key.text {
                        node.memberName =
                            (memberKind == .getter ? "get " : memberKind == .setter ? "set " : "") + name
                    }
                    members.append(
                        JSClassMember(
                            key: key.tree,
                            privateName: privateName.map { JSIdentifier(privateName: names[$0]) },
                            kind: memberKind,
                            isStatic: isStatic,
                            function: node
                        )
                    )
                }
            }
            let frame = privateNames.frames.removeLast()
            isOpen = false
            for name in frame.used where frame.declared[name] == nil { try privateNames.use(name) }
            guard isBuilding else { return nil }
            let node = JSClassNode(
                constructor: constructor
                    ?? defaultConstructor(name.map { names[$0] }, derived: heritage != nil)
            )
            node.constructor.source = source(from: start)
            node.name = name.map { names[$0] }
            node.heritage = heritage?.tree
            node.members = members
            node.privateNames = frame.declared.keys.map { names[$0] }.sorted()
            return node
        }
    }

    /// Parses a field initializer or the statements of a static block as the body of a method.
    /// A new object runs it, so its tree is built with that of the class.
    private func classElementFunction(isStaticBlock: Bool, _ body: () throws -> [JSStatement]) throws
        -> JSFunctionNode?
    {
        try recursing {
            let outer = state
            let inner = FunctionState(strict: true, isFunction: true, depth: outer.depth + 1)
            inner.allowsSuperProperty = true
            inner.allowsNewTarget = true
            inner.forbidsArguments = true
            inner.isStaticBlock = isStaticBlock
            inner.firstMention = checked.mentions.count
            state = inner
            defer { state = outer }
            beginBody()
            let node = isBuilding ? JSFunctionNode() : nil
            node?.isMethod = true
            node?.forbidsArguments = true
            node?.dynamicImportReferrer = sourceReferrer
            let statements = try body()
            node?.body = statements
            try finishDeclarations(of: node)
            if inner.usesDirectEval || inner.isOpen { outer.isOpen = true }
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
    private func arrowParameters(of node: JSFunctionNode?) throws -> Bool {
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

    func arrowFunction(allowIn: Bool) throws -> Operand? {
        let start = place
        var isAsync = false
        if current.isWord(.async), !peek().newlineBefore, peek().kind != .arrow {
            isAsync = true
            advance()
        }
        switch kind {
        case .identifier where peek().kind == .arrow: try checkIdentifier(current)
        case .leftParenthesis:
            switch peek().kind {
            case .identifier where peek(2).kind == .rightParenthesis && peek(3).kind == .arrow,
                .identifier where peek(2).kind == .assign || peek(2).kind == .comma,
                .leftBrace, .leftBracket, .ellipsis, .rightParenthesis:
                break
            default:
                goBack(to: start)
                return nil
            }
        default:
            goBack(to: start)
            return nil
        }
        let runsAtOnce = start.offset == immediateOffset
        let summarized = checkedFunction()
        if case .build = purpose, summarized == nil {
            goBack(to: start)
            return nil
        }
        let node = isBuilding ? JSFunctionNode() : nil
        node?.isArrow = true
        node?.dynamicImportReferrer = sourceReferrer
        node?.isAsync = isAsync
        if let node, let summarized {
            if runsAtOnce {
                purpose = .build(nextFunction: summarized + 1)
            } else {
                skip(node, summary: summarized)
                state.noteArrow(checked.functions[summarized].flags)
                node.source = source(from: start.offset)
                return operand(function: node)
            }
        }
        var summary: Int?
        let isFunction = try recursing {
            let outer = state
            let builds = isBuilding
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
            if case .check = purpose, !runsAtOnce { isBuilding = false }
            defer {
                state = outer
                isBuilding = builds
            }
            summary = isBuilding ? nil : beginSummary()
            guard try arrowFunction(isBuilding ? node : nil, isAsync: isAsync, allowIn: allowIn) else {
                if let summary {
                    endBlock()
                    checked.functions.removeSubrange(summary...)
                }
                return false
            }
            if let summary {
                endSummary(summary, isArrow: true, allowIn: allowIn)
                outer.isOpen = outer.isOpen || inner.flags.contains(.isOpen)
            }
            outer.noteArrow(inner.flags)
            return true
        }
        guard isFunction else {
            goBack(to: start)
            return nil
        }
        if let node, let summary { note(summary, in: node) }
        node?.source = source(from: start.offset)
        return operand(function: node)
    }

    /// Parses the parameters and the body of an arrow function. Returns false when the current token
    /// starts an expression in parentheses instead.
    private func arrowFunction(_ node: JSFunctionNode?, isAsync: Bool, allowIn: Bool) throws -> Bool {
        if kind == .identifier {
            state.parameters = [current.name]
            state.parameterCount = 1
            state.length = 1
            advance()
        } else if try !arrowParameters(of: node) {
            return false
        }
        guard kind == .arrow, !current.newlineBefore else {
            throw JSSyntaxFailure("expected '=>' after arrow parameters")
        }
        advance()
        for name in state.parameters { try checkBindingName(name) }
        state.needsDistinctParameters = true
        state.isGenerator = false
        state.isAsync = isAsync
        state.allowsAwait = isAsync
        if consume(.leftBrace) {
            try finish(node)
            return true
        }
        beginBody()
        let position = isBuilding ? sourcePositions?[current.range.lowerBound] : nil
        let value = try assignment(allowIn: allowIn)
        if let node {
            let result = JSStatement.return(value.tree)
            node.body = [position.map { .located($0, result) } ?? result]
        }
        try finishDeclarations(of: node)
        return true
    }

    /// Parses the current function, which was checked before, from its parameters on.
    func buildBody(of node: JSFunctionNode, allowIn: Bool) throws {
        if node.isArrow {
            _ = try arrowFunction(node, isAsync: node.isAsync, allowIn: allowIn)
            return
        }
        try expect(.leftParenthesis)
        try formalParameters(of: node)
        state.isAsync = node.isAsync
        state.isGenerator = node.isGenerator
        state.allowsAwait = node.isAsync
        state.allowsYield = node.isGenerator
        try expect(.leftBrace)
        try finish(node)
    }
}
