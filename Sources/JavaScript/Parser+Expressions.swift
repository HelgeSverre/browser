extension JSParser {
    // MARK: Expressions

    func expression(allowIn: Bool = true) throws -> JSExpression {
        let first = try assignment(allowIn: allowIn)
        guard isPunctuator(",") else { return first }
        var expressions = [first]
        while consume(",") { expressions.append(try assignment(allowIn: allowIn)) }
        return .sequence(expressions)
    }

    func assignment(allowIn: Bool = true) throws -> JSExpression {
        try recursing {
            if case .identifier("yield") = current.kind, !current.escaped, state.allowsYield {
                advance()
                if current.newlineBefore { return .yield(nil) }
                if consume("*") { throw JSSyntaxFailure.unsupported("yield delegation") }
                if case .punctuator(let token) = current.kind, [";", "}", ")", "]", ",", ":"].contains(token)
                {
                    return .yield(nil)
                }
                return .yield(try assignment(allowIn: allowIn))
            }
            if let head = try arrowHead() { return try arrowFunction(head, allowIn: allowIn) }
            let start = index
            // Parse the first operand before entering any operator tails. Nested literals
            // and call arguments need no suspended binary or conditional parser frames.
            let first = try binaryOperand(minimumPrecedence: 1, allowIn: allowIn)
            let condition = try binaryTail(first, from: start, minimumPrecedence: 1, allowIn: allowIn)
            let left = try conditionalTail(condition, allowIn: allowIn)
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

    func checkTarget(_ target: JSExpression, operation: String) throws {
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

    private func conditionalTail(_ condition: JSExpression, allowIn: Bool) throws -> JSExpression {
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

    func isParenthesized(from start: Int) -> Bool {
        lastParenthesized.start == start && lastParenthesized.end == index
    }

    private static func isLogical(_ expression: JSExpression) -> Bool {
        if case .binary(_, let operation, _) = expression { return operation == "||" || operation == "&&" }
        return false
    }

    private func binary(minimumPrecedence: Int, allowIn: Bool) throws -> JSExpression {
        let start = index
        let first = try binaryOperand(minimumPrecedence: minimumPrecedence, allowIn: allowIn)
        return try binaryTail(first, from: start, minimumPrecedence: minimumPrecedence, allowIn: allowIn)
    }

    private func binaryTail(
        _ first: JSExpression,
        from start: Int,
        minimumPrecedence: Int,
        allowIn: Bool
    ) throws -> JSExpression {
        var left = first
        var leftParenthesized = isParenthesized(from: start)
        if isPunctuator("**"), !leftParenthesized {
            switch left {
            case .unary, .await: throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            default: break
            }
        }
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
        if let value = try prefixExpression() { return value }
        return try postfix(leftHandSide())
    }

    func consumeAwait() -> Bool {
        guard case .identifier("await") = current.kind, !current.escaped,
            state.allowsAwait || (goal == .module && !state.isFunction)
        else { return false }
        // Finish validating module syntax before reporting that execution is unsupported.
        if !state.allowsAwait, topLevelAwaitTokenIndex == nil { topLevelAwaitTokenIndex = index }
        advance()
        return true
    }

    private func prefixExpression() throws -> JSExpression? {
        if consumeAwait() {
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
        return nil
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

    func leftHandSide() throws -> JSExpression {
        let start = index
        let base = isKeyword("new") ? try newExpression() : try primary()
        return try memberAndCallChain(base, start: start)
    }

    private func memberAndCallChain(_ base: JSExpression, start: Int) throws -> JSExpression {
        var value = base
        var isOptionalChain = false
        while true {
            if consume(".") {
                value = try member(of: value)
            } else if consume("?.") {
                isOptionalChain = true
                if consume("(") {
                    value = .optionalCall(value, try arguments(), sourcePositions?[start])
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
                value = .call(value, try arguments(), sourcePositions?[start])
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
        case .keyword("import"):
            advance()
            if consume("(") {
                let specifier = try assignment()
                var options: JSExpression?
                if consume(","), !isPunctuator(")") { options = try assignment() }
                try expect(")")
                return .dynamicImport(specifier, options)
            }
            guard goal == .module else {
                throw JSSyntaxFailure("'import.meta' is only valid in modules")
            }
            guard consume("."), case .identifier("meta") = current.kind, !current.escaped else {
                throw JSSyntaxFailure.unsupported("module declarations")
            }
            advance()
            return .importMeta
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
            return try arrayLiteral()
        case .punctuator("{"):
            advance()
            return try objectLiteral()
        default: return try primaryValue()
        }
    }

    private func functionExpression(isAsync: Bool = false) throws -> JSExpression {
        advance()
        let isGenerator = consume("*")
        if isAsync, isGenerator { throw JSSyntaxFailure.unsupported("an async generator function") }
        var name: String?
        if case .identifier(let value) = current.kind {
            try checkIdentifier(value, token: current)
            name = value
            advance()
        }
        let node = try function(name: name, isMethod: false, isAsync: isAsync, isGenerator: isGenerator)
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
        case .bigInt(let value):
            advance()
            return .literal(.bigInt(value))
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

    // Like call arguments, literal elements and property values recurse through
    // assignment(), which checks the recursion and native stack limits on entry.
    private func arrayLiteral() throws -> JSExpression {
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
            let isGenerator = consume("*")
            var kind = JSPropertyNode.Kind.value
            let isAsync = try consumeAsyncMethodPrefix()
            if isGenerator, isAsync { throw JSSyntaxFailure.unsupported("an async generator method") }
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
            if isGenerator && !isPunctuator("(") {
                throw JSSyntaxFailure("expected '(' after a generator method name")
            }
            if isAsync {
                guard isPunctuator("(") else {
                    throw JSSyntaxFailure("expected '(' after an async method name")
                }
                let node = try function(name: nil, isMethod: true, isAsync: true)
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if kind != .value {
                if isGenerator { throw JSSyntaxFailure("a generator cannot be an accessor") }
                let node = try function(name: nil, isMethod: true)
                node.inferredName = fixedName.map { (kind == .getter ? "get " : "set ") + $0 }
                let count = node.formals?.count ?? node.parameters.count
                guard count == (kind == .getter ? 0 : 1), node.formals?.contains(where: \.isRest) != true
                else {
                    throw JSSyntaxFailure("wrong number of accessor parameters")
                }
                properties.append(JSPropertyNode(key: key, kind: kind, value: .function(node)))
            } else if isPunctuator("(") {
                let node = try function(name: nil, isMethod: true, isGenerator: isGenerator)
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
    func consumeAsyncMethodPrefix() throws -> Bool {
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
    func propertyKey() throws -> (JSPropertyNode.Key, String?) {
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
        case .bigInt(let value):
            advance()
            let name = value.description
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
        let templateIndex = index - 1
        var expressions: [JSExpression] = []
        for source in parts.expressions {
            let tokens = try JSLexer(source: source, maximumTokens: maximumTokens, isModule: goal == .module)
                .lex()
            let parser = JSParser(tokens: tokens, parent: self)
            let value = try parser.expression()
            guard parser.current.kind == .eof else {
                throw JSSyntaxFailure("unexpected token in a template interpolation")
            }
            try parser.checkDeferredErrors()
            if parser.topLevelAwaitTokenIndex != nil, topLevelAwaitTokenIndex == nil {
                topLevelAwaitTokenIndex = templateIndex
            }
            expressions.append(value)
        }
        return (parts, expressions)
    }
}

extension JSExpression {
    func inferName(_ name: String?) {
        switch self {
        case .function(let node) where node.name == nil: node.inferredName = name
        case .class(let node) where node.name == nil: node.inferredName = name
        default: break
        }
    }
}
