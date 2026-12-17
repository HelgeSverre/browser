extension JSParser {
    // MARK: Functions

    /// Parses the parameter list and body of a function. The `function` keyword and name are consumed.
    func function(
        name: String?,
        isMethod: Bool,
        kind: JSFunctionNode.Kind = .normal,
        isAsync: Bool = false,
        isGenerator: Bool = false,
        bodyStart: Int? = nil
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
            if let bodyStart, index != bodyStart {
                throw JSSyntaxFailure("invalid dynamic function parameters")
            }
            inner.parameters = Set(node.parameters)
            inner.allowsAwait = isAsync
            inner.allowsYield = isGenerator
            guard consume("{") else { throw JSSyntaxFailure("expected function body") }
            try finish(node, state: inner)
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

    func classDeclaration() throws -> JSStatement {
        advance()
        guard case .identifier(let name) = current.kind else {
            throw JSSyntaxFailure("expected class name")
        }
        let node = try classDefinition(name: try classBindingName(name))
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
    func classDefinition(name: String?) throws -> JSClassNode {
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
                let isGenerator = consume("*")
                var kind = JSClassMember.Kind.method
                let isAsync = try consumeAsyncMethodPrefix()
                if isGenerator, isAsync { throw JSSyntaxFailure.unsupported("an async generator method") }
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
                let node = try function(name: nil, isMethod: true, isAsync: isAsync, isGenerator: isGenerator)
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

    enum ArrowHead {
        case identifier(String)
        case list
        case asyncIdentifier(String)
        case asyncList
    }

    /// Recognises `name =>` and `(...) =>` without consuming anything.
    func arrowHead() throws -> ArrowHead? {
        if case .identifier("async") = current.kind, !tokens[min(index + 1, tokens.count - 1)].newlineBefore {
            if case .identifier(let name) = peek(), peek(2) == .punctuator("=>") {
                try checkIdentifier(name, token: tokens[index + 1])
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

    func arrowFunction(_ head: ArrowHead, allowIn: Bool) throws -> JSExpression {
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
            node.dynamicImportReferrer = sourceReferrer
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
}
