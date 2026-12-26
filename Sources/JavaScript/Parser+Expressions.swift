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
                if consume("*") { return .yieldStar(try assignment(allowIn: allowIn)) }
                if Self.isExpressionDelimiter(current.kind) { return .yield(nil) }
                return .yield(try assignment(allowIn: allowIn))
            }
            // A lone value in a list needs the usual strict-mode and binding
            // checks, but cannot start a call, member chain or operator.
            switch current.kind {
            case .identifier(let name):
                let next = peek()
                if name != "await", Self.isExpressionDelimiter(next) { return try primaryValue() }
                if name == "async" || next == .punctuator("=>"),
                    let arrow = try arrowFunction(allowIn: allowIn)
                {
                    return arrow
                }
            case .punctuator("("):
                if let arrow = try arrowFunction(allowIn: allowIn) { return arrow }
            case .number, .string, .bigInt, .keyword("true"), .keyword("false"), .keyword("null"),
                .keyword("this"):
                if Self.isExpressionDelimiter(peek()) { return try primaryValue() }
            default: break
            }
            let start = index
            // Parse the first operand before entering any operator tails. Nested literals
            // and call arguments need no suspended binary or conditional parser frames.
            let first = try binaryOperand(minimumPrecedence: 1, allowIn: allowIn)
            // A delimiter after a single operand closes all three operator tails.
            if Self.isExpressionDelimiter(current.kind) { return first }
            let condition = try binaryTail(first, from: start, minimumPrecedence: 1, allowIn: allowIn)
            let left = try conditionalTail(condition, allowIn: allowIn)
            return try assignmentTail(left, from: start, allowIn: allowIn)
        }
    }

    private static func isExpressionDelimiter(_ kind: JSToken.Kind) -> Bool {
        switch kind {
        case .punctuator(","), .punctuator(")"), .punctuator("]"), .punctuator("}"),
            .punctuator(";"), .punctuator(":"):
            return true
        default: return false
        }
    }

    private func assignmentTail(
        _ left: JSExpression,
        from start: Int,
        allowIn: Bool
    ) throws -> JSExpression {
        if isPunctuator("=>") { throw JSSyntaxFailure("invalid arrow function parameter list") }
        guard case .punctuator(let text) = current.kind,
            text.utf8.last == UInt8(ascii: "="), let operation = JSAssignmentOperator(text)
        else { return left }
        // Parenthesized targets give no name to an anonymous function assigned to them.
        let namesFunction = tokens[start].kind != .punctuator("(")
        if operation == .assign {
            switch left {
            case .array, .object:
                let pattern = try assignmentPattern(left, from: start)
                advance()
                return .destructure(pattern, try assignment(allowIn: allowIn))
            default: break
            }
        }
        try checkTarget(left, operation: text)
        advance()
        let right = try assignment(allowIn: allowIn)
        if namesFunction, case .identifier(let identifier) = left,
            [JSAssignmentOperator.assign, .logicalAndAssign, .logicalOrAssign, .nullishCoalescingAssign]
                .contains(operation)
        {
            right.inferName(identifier.name)
        }
        return .assignment(left, operation, right)
    }

    func checkTarget(_ target: JSExpression, operation: String) throws {
        switch target {
        case .identifier(let identifier):
            let name = identifier.name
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
        case .punctuator(let text): return text
        case .keyword("instanceof"): return "instanceof"
        case .keyword("in"): return allowIn ? "in" : nil
        default: return nil
        }
    }

    func isParenthesized(from start: Int) -> Bool {
        lastParenthesized.start == start && lastParenthesized.end == index
    }

    private static func isLogical(_ expression: JSExpression) -> Bool {
        if case .binary(_, let operation, _) = expression {
            return operation == .logicalAnd || operation == .logicalOr
        }
        return false
    }

    /// Folds operators whose operands are already constant primitives. These
    /// expressions have no observable evaluation steps or side effects, and
    /// obfuscated scripts contain many numeric masks and switch labels.
    private static func foldUnary(_ operation: JSUnaryOperator, _ operand: JSExpression) -> JSExpression {
        guard case .literal(let value) = operand else { return .unary(operation, operand) }
        switch operation {
        case .logicalNot:
            return .literal(.boolean(!JSInterpreter.toBoolean(value)))
        case .void:
            return .literal(.undefined)
        case .plus, .minus, .bitwiseNot:
            guard case .number(let number) = value else { return .unary(operation, operand) }
            switch operation {
            case .plus: return .literal(.number(number))
            case .minus: return .literal(.number(-number))
            default: return .literal(.number(Double(~JSNumber.toInt32(number))))
            }
        default:
            return .unary(operation, operand)
        }
    }

    private static func foldBinary(_ left: JSExpression, _ operation: JSBinaryOperator, _ right: JSExpression)
        -> JSExpression
    {
        if case .literal(.number(let x)) = left, case .literal(.number(let y)) = right {
            let folded: JSValue
            switch operation {
            case .add: folded = .number(x + y)
            case .subtract: folded = .number(x - y)
            case .multiply: folded = .number(x * y)
            case .divide: folded = .number(x / y)
            case .remainder: folded = .number(x.truncatingRemainder(dividingBy: y))
            case .power: folded = .number(JSNumber.power(x, y))
            case .bitwiseAnd: folded = .number(Double(JSNumber.toInt32(x) & JSNumber.toInt32(y)))
            case .bitwiseOr: folded = .number(Double(JSNumber.toInt32(x) | JSNumber.toInt32(y)))
            case .bitwiseXor: folded = .number(Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y)))
            case .leftShift: folded = .number(Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31)))
            case .rightShift: folded = .number(Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31)))
            case .unsignedRightShift:
                folded = .number(Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31)))
            case .lessThan: folded = .boolean(x < y)
            case .greaterThan: folded = .boolean(x > y)
            case .lessThanOrEqual: folded = .boolean(x <= y)
            case .greaterThanOrEqual: folded = .boolean(x >= y)
            case .looselyEqual, .strictlyEqual: folded = .boolean(x == y)
            case .looselyNotEqual, .strictlyNotEqual: folded = .boolean(x != y)
            default: return .binary(left, operation, right)
            }
            return .literal(folded)
        }
        if operation == .add, case .literal(.string(let x)) = left, case .literal(.string(let y)) = right,
            x.byteCount + y.byteCount <= JSInterpreter.maximumMaterializedBytes
        {
            return .literal(.string(x + y))
        }
        return .binary(left, operation, right)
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
            if Self.unaryOperator(tokens[start].kind) != nil {
                throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            }
            switch left {
            case .unary, .await: throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            default: break
            }
        }
        while let text = binaryOperator(allowIn: allowIn),
            let (operation, precedence) = JSParser.binaryOperators[text], precedence >= minimumPrecedence
        {
            advance()
            let rightStart = index
            let right = try recursing {
                try binary(
                    minimumPrecedence: operation == .power ? precedence : precedence + 1,
                    allowIn: allowIn
                )
            }
            if operation == .nullishCoalescing {
                let rightParenthesized = isParenthesized(from: rightStart)
                if (JSParser.isLogical(left) && !leftParenthesized)
                    || (JSParser.isLogical(right) && !rightParenthesized)
                {
                    throw JSSyntaxFailure("'??' cannot be mixed with '||' or '&&' without parentheses")
                }
            }
            left = JSParser.foldBinary(left, operation, right)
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
            return .privateIn(
                JSIdentifier(privateName: name),
                try recursing { try binary(minimumPrecedence: 9, allowIn: allowIn) }
            )
        }
        return try unary()
    }

    private static func unaryOperator(_ kind: JSToken.Kind) -> JSUnaryOperator? {
        switch kind {
        case .punctuator(let text): return JSUnaryOperator(text)
        case .keyword(let text): return JSUnaryOperator(text)
        default: return nil
        }
    }

    private func unary() throws -> JSExpression {
        if let value = try prefixExpression() { return value }
        return try postfix(leftHandSide())
    }

    func consumeAwait() -> Bool {
        guard case .identifier("await") = current.kind, !current.escaped, state.allowsAwait else {
            return false
        }
        if !state.isFunction { state.hasTopLevelAwait = true }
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
            if operation == .delete, state.strict, case .identifier = operand {
                throw JSSyntaxFailure("an unqualified name cannot be deleted in strict mode code")
            }
            if operation == .delete {
                var target = operand
                if case .optionalChain(let chain) = target { target = chain }
                switch target {
                case .privateMember, .optionalPrivateMember:
                    throw JSSyntaxFailure("a private member cannot be deleted")
                default: break
                }
            }
            return JSParser.foldUnary(operation, operand)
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
            state.usesFunctionObject = true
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
                } else if case .template(let head) = current.kind {
                    let (parts, expressions) = try templateParts(head, tagged: true)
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
            let identifier = JSIdentifier(privateName: name)
            return optional ? .optionalPrivateMember(object, identifier) : .privateMember(object, identifier)
        }
        let name = try propertyName()
        let key = JSExpression.literal(.string(name))
        return optional ? .optionalMember(object, key) : .member(object, key, packed: name.packedASCII)
    }

    func leftHandSide() throws -> JSExpression {
        let start = index
        let base: JSExpression
        if isKeyword("new") {
            base = try newExpression()
        } else if isKeyword("super"), peek() == .punctuator("(") {
            // SuperCall and ImportCall start call chains. Only their property
            // and meta-property forms can start a constructor target.
            guard state.allowsSuperCall else {
                throw JSSyntaxFailure("'super' call outside a derived constructor")
            }
            state.usesFunctionObject = true
            advance()
            advance()
            base = .superCall(try arguments())
        } else if isKeyword("import"), peek() == .punctuator("(") {
            advance()
            advance()
            let specifier = try assignment()
            var options: JSExpression?
            if consume(","), !isPunctuator(")") {
                options = try assignment()
                _ = consume(",")
            }
            try expect(")")
            base = .dynamicImport(specifier, options)
        } else {
            base = try primary()
        }
        return try memberAndCallChain(base, start: start)
    }

    private func memberAndCallChain(_ base: JSExpression, start: Int) throws -> JSExpression {
        var value = base
        var isOptionalChain = false
        while true {
            switch current.kind {
            case .punctuator("."):
                advance()
                value = try member(of: value)
            case .punctuator("?."):
                advance()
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
            case .punctuator("["):
                advance()
                let key = try expression()
                try expect("]")
                value = .member(value, key)
            case .punctuator("("):
                advance()
                value = .call(value, JSCallArguments(try arguments()), sourcePositions?[start])
            case .template(let head):
                guard !isOptionalChain else {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                }
                let (parts, expressions) = try templateParts(head, tagged: true)
                value = .taggedTemplate(
                    value,
                    JSTemplateSite(cooked: parts.strings, raw: parts.raw),
                    expressions
                )
            default:
                return isOptionalChain ? .optionalChain(value) : value
            }
        }
    }

    private func primary() throws -> JSExpression {
        switch current.kind {
        case .keyword("function"): return try functionExpression()
        case .identifier("async") where startsAsyncFunction:
            return try functionExpression(isAsync: true)
        case .keyword("class"): return try classExpression()
        case .keyword("super"): return try superProperty()
        case .keyword("import"):
            advance()
            guard consume(".") else { throw JSSyntaxFailure("expected 'import.meta'") }
            guard goal == .module else {
                throw JSSyntaxFailure("'import.meta' is only valid in modules")
            }
            guard case .identifier("meta") = current.kind, !current.escaped else {
                throw JSSyntaxFailure("expected 'meta' after 'import.'")
            }
            advance()
            return .importMeta
        case .punctuator("("):
            let start = index
            advance()
            return try recursing {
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

    var startsAsyncFunction: Bool {
        !current.escaped && peek() == .keyword("function") && !tokens[index + 1].newlineBefore
    }

    private func functionExpression(isAsync: Bool = false) throws -> JSExpression {
        let start = index
        if isAsync { advance() }
        advance()
        let isGenerator = consume("*")
        var name: String?
        if case .identifier(let value) = current.kind {
            try checkIdentifierSpelling(value, token: current)
            if (isAsync && value == "await") || (isGenerator && value == "yield") {
                throw JSSyntaxFailure("invalid function expression name")
            }
            name = value
            advance()
        }
        let node = try function(
            start: start,
            name: name,
            isMethod: false,
            isAsync: isAsync,
            isGenerator: isGenerator
        )
        node.bindsOwnName = name != nil
        return .function(node)
    }

    private func classExpression() throws -> JSExpression {
        let start = index
        advance()
        var name: String?
        if case .identifier(let value) = current.kind { name = try classBindingName(value) }
        return .class(try classDefinition(start: start, name: name))
    }

    private func superProperty() throws -> JSExpression {
        advance()
        guard state.allowsSuperProperty else { throw JSSyntaxFailure("'super' outside a method") }
        state.usesFunctionObject = true
        if consume(".") { return .superMember(.literal(.string(try propertyName()))) }
        guard consume("[") else { throw JSSyntaxFailure("expected a property after 'super'") }
        let key = try expression()
        try expect("]")
        return .superMember(key)
    }

    private func identifierReference(_ name: String, token: JSToken) throws -> JSExpression {
        try checkIdentifier(name, token: token)
        if name == "arguments", state.forbidsArguments {
            throw JSSyntaxFailure("'arguments' is not allowed in a class field initializer or static block")
        }
        if name == "arguments" || name == "eval" {
            state.usesArguments = true
        }
        if name == "eval" {
            state.usesDirectEval = true
            state.usesFunctionObject = true
        }
        return identifierExpression(name)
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
        case .template(let head):
            let (parts, expressions) = try templateParts(head, tagged: false)
            return .template(parts.strings.map { $0 ?? "" }, expressions)
        case .punctuator("/"), .punctuator("/="):
            let start = index
            do {
                let (pattern, flags) = try tokens.regularExpression(at: index)
                advance()
                let source = JSString(pattern)
                let program = try JSInterpreter.compileRegExp(source, flags)
                return .regExp(JSRegExpState(source: source, program: program))
            } catch var failure as JSSyntaxFailure {
                failure.tokenIndex = start
                throw failure
            }
        case .identifier(let name):
            let reference = try identifierReference(name, token: token)
            advance()
            return reference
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
            state.usesThis = true
            advance()
            return .this
        default: throw JSSyntaxFailure("expected expression")
        }
    }

    /// Only a direct element or property value can become a nested pattern.
    /// Computed keys, initializers and member bases keep their expression errors.
    private func literalElement(_ errors: inout LiteralErrors, spread: Bool = false) throws -> JSExpression {
        let start = index
        let value = try assignment()
        switch value {
        case .array, .object, .assignment, .destructure:
            if isParenthesized(from: start) {
                errors.pattern = errors.pattern ?? "invalid assignment target"
            } else if let inner = takeLiteralErrors(from: start) {
                errors.expression = errors.expression ?? inner.expression
                errors.pattern = errors.pattern ?? inner.pattern
            }
        default: break
        }
        if spread, isPunctuator(","), errors.pattern == nil { errors.pattern = "a rest element must be last" }
        return value
    }

    private func arrayLiteral() throws -> JSExpression {
        var errors = LiteralErrors(start: index - 1)
        var values: [JSExpression?] = []
        while !consume("]") {
            if consume(",") {
                values.append(nil)
                continue
            }
            if consume("...") {
                values.append(.spread(try literalElement(&errors, spread: true)))
            } else {
                values.append(try literalElement(&errors))
            }
            if !isPunctuator("]") { try expect(",") }
        }
        deferErrors(errors)
        return .array(values)
    }

    private func objectLiteral() throws -> JSExpression {
        var errors = LiteralErrors(start: index - 1)
        var properties: [JSPropertyNode] = []
        var hasPrototype = false
        while !consume("}") {
            if consume("...") {
                let value = try literalElement(&errors, spread: true)
                properties.append(JSPropertyNode(key: .fixed(""), kind: .spread, value: value))
                if !isPunctuator("}") { try expect(",") }
                continue
            }
            let methodStart = index
            let isAsync = consumeAsyncMethodPrefix()
            let isGenerator = consume("*")
            var kind = JSPropertyNode.Kind.value
            let keyToken = current
            if !isAsync, !isGenerator, case .identifier(let word) = keyToken.kind, !keyToken.escaped,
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
            if (isAsync || isGenerator) && !isPunctuator("(") {
                throw JSSyntaxFailure("expected '(' after a method name")
            }
            if kind != .value {
                let node = try function(start: methodStart, name: nil, isMethod: true)
                node.inferredName = fixedName.map { (kind == .getter ? "get " : "set ") + $0 }
                let count = node.formals?.count ?? node.parameters.count
                guard count == (kind == .getter ? 0 : 1), node.formals?.contains(where: \.isRest) != true
                else {
                    throw JSSyntaxFailure("wrong number of accessor parameters")
                }
                properties.append(JSPropertyNode(key: key, kind: kind, value: .function(node)))
            } else if isPunctuator("(") {
                let node = try function(
                    start: methodStart,
                    name: nil,
                    isMethod: true,
                    isAsync: isAsync,
                    isGenerator: isGenerator
                )
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if consume(":") {
                let value = try literalElement(&errors)
                if case .fixed("__proto__") = key {
                    if hasPrototype, errors.expression == nil {
                        errors.expression = (index - 1, "duplicate __proto__ property")
                    }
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
                var value = try identifierReference(name, token: keyToken)
                if isPunctuator("=") {
                    // Only valid if the literal is reinterpreted as an assignment pattern.
                    if errors.expression == nil {
                        errors.expression = (index, "invalid shorthand property initializer")
                    }
                    advance()
                    let initializer = try assignment()
                    initializer.inferName(name)
                    value = .assignment(value, .assign, initializer)
                }
                properties.append(JSPropertyNode(key: key, kind: .value, value: value))
            }
            if !isPunctuator("}") { try expect(",") }
        }
        deferErrors(errors)
        return .object(properties)
    }

    /// Consumes the contextual `async` prefix of a method, leaving an ordinary property named `async` alone.
    func consumeAsyncMethodPrefix() -> Bool {
        guard case .identifier("async") = current.kind, !current.escaped, !tokens[index + 1].newlineBefore
        else {
            return false
        }
        switch peek() {
        case .punctuator(":"), .punctuator("("), .punctuator(","), .punctuator("}"), .punctuator("="),
            .punctuator(";"):
            return false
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
            return (.fixed(JSString(name)), name)
        case .string(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            return (.fixed(value), value.text)
        case .number(let value):
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            let name = JSNumber.string(from: value)
            return (.fixed(JSString(name)), name)
        case .bigInt(let value):
            advance()
            let name = value.description
            return (.fixed(JSString(name)), name)
        case .punctuator("["):
            advance()
            let value = try assignment()
            try expect("]")
            return (.computed(value), nil)
        default: throw JSSyntaxFailure("expected property name")
        }
    }

    private func templateParts(_ head: JSTemplateSegment, tagged: Bool) throws -> (
        (strings: [JSString?], raw: [String]), [JSExpression]
    ) {
        var strings: [JSString?] = []
        var raw: [String] = []
        var expressions: [JSExpression] = []
        var part = head
        while true {
            let segment = try JSLexer.templateSegment(part.raw, tagged: tagged)
            strings.append(segment.cooked)
            raw.append(segment.raw)
            advance()
            if part.isTail { break }
            expressions.append(try expression())
            guard isPunctuator("}") else {
                throw JSSyntaxFailure("expected '}' in template interpolation")
            }
            part = try tokens.templateContinuation(at: index)
        }
        return ((strings, raw), expressions)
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
