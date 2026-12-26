extension JSParser {
    // MARK: Expressions

    func expression(allowIn: Bool = true) throws -> JSExpression {
        let first = try assignment(allowIn: allowIn)
        guard kind == .comma else { return first }
        var expressions = [first]
        while consume(.comma) { expressions.append(try assignment(allowIn: allowIn)) }
        return .sequence(expressions)
    }

    func assignment(allowIn: Bool = true) throws -> JSExpression {
        try recursing {
            if current.isWord(.yield), state.allowsYield {
                advance()
                if current.newlineBefore { return .yield(nil) }
                if consume(.star) { return .yieldStar(try assignment(allowIn: allowIn)) }
                if kind.endsExpression { return .yield(nil) }
                return .yield(try assignment(allowIn: allowIn))
            }
            // A lone value in a list needs the usual strict-mode and binding
            // checks, but cannot start a call, member chain or operator.
            switch kind {
            case .identifier:
                let name = current.name
                let next = peek().kind
                if name != .await, next.endsExpression { return try primaryValue() }
                if name == .async || next == .arrow,
                    let arrow = try arrowFunction(allowIn: allowIn)
                {
                    return arrow
                }
            case .leftParenthesis:
                if let arrow = try arrowFunction(allowIn: allowIn) { return arrow }
            case .number, .string, .bigInt, .true, .false, .null,
                .this:
                if peek().kind.endsExpression { return try primaryValue() }
            default: break
            }
            let start = current
            // Parse the first operand before entering any operator tails. Nested literals
            // and call arguments need no suspended binary or conditional parser frames.
            let first = try binaryOperand(minimumPrecedence: 1, allowIn: allowIn)
            // A delimiter after a single operand closes all three operator tails.
            if kind.endsExpression { return first }
            let condition = try binaryTail(first, from: start, minimumPrecedence: 1, allowIn: allowIn)
            let left = try conditionalTail(condition, allowIn: allowIn)
            return try assignmentTail(left, from: start, allowIn: allowIn)
        }
    }

    private func assignmentTail(
        _ left: JSExpression,
        from start: JSToken,
        allowIn: Bool
    ) throws -> JSExpression {
        if kind == .arrow { throw JSSyntaxFailure("invalid arrow function parameter list") }
        guard let operation = kind.assignmentOperator else { return left }
        if operation == .assign {
            switch left {
            case .array, .object:
                let pattern = try assignmentPattern(left, from: start.range.lowerBound)
                advance()
                return .destructure(pattern, try assignment(allowIn: allowIn))
            default: break
            }
        }
        try checkTarget(left, isLogical: operation.isLogical)
        advance()
        let right = try assignment(allowIn: allowIn)
        // Parenthesized targets give no name to an anonymous function assigned to them.
        if start.kind == .identifier, case .identifier(let identifier) = left,
            operation == .assign || operation.isLogical
        {
            right.inferName(identifier.name)
        }
        return .assignment(left, operation, right)
    }

    /// Checks the target of an assignment or update. `isLogical` tells the logical assignments apart.
    func checkTarget(_ target: JSExpression, isLogical: Bool = false) throws {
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
            if state.strict || isLogical {
                throw JSSyntaxFailure("invalid assignment target")
            }
        default: throw JSSyntaxFailure("invalid assignment target")
        }
    }

    private func conditionalTail(_ condition: JSExpression, allowIn: Bool) throws -> JSExpression {
        guard consume(.question) else { return condition }
        let consequent = try assignment(allowIn: true)
        try expect(.colon)
        return .conditional(condition, consequent, try assignment(allowIn: allowIn))
    }

    /// Whether the last expression, which began at the offset `start`, was in parentheses.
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
        let start = current
        let first = try binaryOperand(minimumPrecedence: minimumPrecedence, allowIn: allowIn)
        return try binaryTail(first, from: start, minimumPrecedence: minimumPrecedence, allowIn: allowIn)
    }

    private func binaryTail(
        _ first: JSExpression,
        from start: JSToken,
        minimumPrecedence: Int,
        allowIn: Bool
    ) throws -> JSExpression {
        var left = first
        var leftParenthesized = isParenthesized(from: start.range.lowerBound)
        if kind == .starStar, !leftParenthesized {
            if start.kind.unaryOperator != nil {
                throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            }
            switch left {
            case .unary, .await: throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
            default: break
            }
        }
        while let (operation, precedence) = kind.binaryOperator, precedence >= minimumPrecedence,
            allowIn || operation != .inOperator
        {
            advance()
            let rightStart = current.range.lowerBound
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
        if kind == .privateName {
            let name = current.name
            guard allowIn, peek().kind == .in, minimumPrecedence <= 8 else {
                throw JSSyntaxFailure("unexpected private name '#\(names[name])'")
            }
            try privateNames.use(name)
            advance()
            advance()
            return .privateIn(
                names[name],
                try recursing { try binary(minimumPrecedence: 9, allowIn: allowIn) }
            )
        }
        return try unary()
    }

    private func unary() throws -> JSExpression {
        if let value = try prefixExpression() { return value }
        return try postfix(leftHandSide())
    }

    func consumeAwait() -> Bool {
        guard current.isWord(.await), state.allowsAwait else {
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
        if kind == .increment || kind == .decrement {
            let delta: Double = kind == .increment ? 1 : -1
            advance()
            let operand = try recursing { try unary() }
            try checkTarget(operand)
            return .update(operand, delta: delta, prefix: true)
        }
        if let operation = kind.unaryOperator {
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
        guard kind == .increment || kind == .decrement, !current.newlineBefore else { return value }
        try checkTarget(value)
        let delta: Double = kind == .increment ? 1 : -1
        advance()
        return .update(value, delta: delta, prefix: false)
    }

    private func arguments() throws -> [JSExpression] {
        var values: [JSExpression] = []
        while !consume(.rightParenthesis) {
            values.append(consume(.ellipsis) ? .spread(try assignment()) : try assignment())
            if kind != .rightParenthesis { try expect(.comma) }
        }
        return values
    }

    private func newExpression() throws -> JSExpression {
        advance()
        if consume(.dot) {
            guard current.isWord(.target) else {
                throw JSSyntaxFailure("expected 'target' after 'new.'")
            }
            guard state.allowsNewTarget else { throw JSSyntaxFailure("'new.target' outside a function") }
            state.usesFunctionObject = true
            advance()
            return .newTarget
        }
        return try recursing {
            var callee = kind == .new ? try newExpression() : try primary()
            while true {
                if consume(.dot) {
                    callee = try member(of: callee)
                } else if consume(.leftBracket) {
                    let key = try expression()
                    try expect(.rightBracket)
                    callee = .member(callee, key)
                } else if kind == .optionalChain {
                    throw JSSyntaxFailure("an optional chain cannot be the callee of 'new'")
                } else if kind == .template {
                    let (parts, expressions) = try templateParts(tagged: true)
                    callee = .taggedTemplate(
                        callee,
                        JSTemplateSite(cooked: parts.strings, raw: parts.raw),
                        expressions
                    )
                } else {
                    break
                }
            }
            return .new(callee, consume(.leftParenthesis) ? try arguments() : [])
        }
    }

    /// Parses the name after `.` or `?.`.
    private func member(of object: JSExpression, optional: Bool = false) throws -> JSExpression {
        if kind == .privateName {
            try privateNames.use(current.name)
            let name = names[current.name]
            advance()
            return optional ? .optionalPrivateMember(object, name) : .privateMember(object, name)
        }
        let name = try propertyName()
        let key = JSExpression.literal(.string(names[name]))
        return optional ? .optionalMember(object, key) : .member(object, key, packed: names.packed(name))
    }

    func leftHandSide() throws -> JSExpression {
        let start = current.range.lowerBound
        let base: JSExpression
        if kind == .new {
            base = try newExpression()
        } else if kind == .super, peek().kind == .leftParenthesis {
            // SuperCall and ImportCall start call chains. Only their property
            // and meta-property forms can start a constructor target.
            guard state.allowsSuperCall else {
                throw JSSyntaxFailure("'super' call outside a derived constructor")
            }
            state.usesFunctionObject = true
            advance()
            advance()
            base = .superCall(try arguments())
        } else if kind == .import, peek().kind == .leftParenthesis {
            advance()
            advance()
            let specifier = try assignment()
            var options: JSExpression?
            if consume(.comma), kind != .rightParenthesis {
                options = try assignment()
                _ = consume(.comma)
            }
            try expect(.rightParenthesis)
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
            switch kind {
            case .dot:
                advance()
                value = try member(of: value)
            case .optionalChain:
                advance()
                isOptionalChain = true
                if consume(.leftParenthesis) {
                    value = .optionalCall(value, try arguments(), sourcePositions?[start])
                } else if consume(.leftBracket) {
                    let key = try expression()
                    try expect(.rightBracket)
                    value = .optionalMember(value, key)
                } else if kind == .template {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                } else {
                    value = try member(of: value, optional: true)
                }
            case .leftBracket:
                advance()
                let key = try expression()
                try expect(.rightBracket)
                value = .member(value, key)
            case .leftParenthesis:
                advance()
                value = .call(value, JSCallArguments(try arguments()), sourcePositions?[start])
            case .template:
                guard !isOptionalChain else {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                }
                let (parts, expressions) = try templateParts(tagged: true)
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
        switch kind {
        case .function: return try functionExpression()
        case .identifier where startsAsyncFunction:
            return try functionExpression(isAsync: true)
        case .class: return try classExpression()
        case .super: return try superProperty()
        case .import:
            advance()
            guard consume(.dot) else { throw JSSyntaxFailure("expected 'import.meta'") }
            guard goal == .module else {
                throw JSSyntaxFailure("'import.meta' is only valid in modules")
            }
            guard current.isWord(.meta) else {
                throw JSSyntaxFailure("expected 'meta' after 'import.'")
            }
            advance()
            return .importMeta
        case .leftParenthesis:
            let start = current.range.lowerBound
            advance()
            return try recursing {
                let value = try expression()
                try expect(.rightParenthesis)
                lastParenthesized = (start, index)
                return value
            }
        case .leftBracket:
            advance()
            return try arrayLiteral()
        case .leftBrace:
            advance()
            return try objectLiteral()
        default: return try primaryValue()
        }
    }

    var startsAsyncFunction: Bool {
        current.isWord(.async) && peek().kind == .function && !peek().newlineBefore
    }

    private func functionExpression(isAsync: Bool = false) throws -> JSExpression {
        let start = current.range.lowerBound
        if isAsync { advance() }
        advance()
        let isGenerator = consume(.star)
        var name: JSName?
        if kind == .identifier {
            try checkIdentifierSpelling(current)
            if (isAsync && current.name == .await) || (isGenerator && current.name == .yield) {
                throw JSSyntaxFailure("invalid function expression name")
            }
            name = current.name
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
        let start = current.range.lowerBound
        advance()
        let name = kind == .identifier ? try classBindingName() : nil
        return .class(try classDefinition(start: start, name: name))
    }

    private func superProperty() throws -> JSExpression {
        advance()
        guard state.allowsSuperProperty else { throw JSSyntaxFailure("'super' outside a method") }
        state.usesFunctionObject = true
        if consume(.dot) { return .superMember(.literal(.string(names[try propertyName()]))) }
        guard consume(.leftBracket) else { throw JSSyntaxFailure("expected a property after 'super'") }
        let key = try expression()
        try expect(.rightBracket)
        return .superMember(key)
    }

    private func identifierReference(_ token: JSToken) throws -> JSExpression {
        try checkIdentifier(token)
        if token.name.isRestricted {
            if token.name == .arguments, state.forbidsArguments {
                throw JSSyntaxFailure(
                    "'arguments' is not allowed in a class field initializer or static block"
                )
            }
            state.usesArguments = true
            if token.name == .eval {
                state.usesDirectEval = true
                state.usesFunctionObject = true
            }
        }
        return identifierExpression(token.name)
    }

    private func primaryValue() throws -> JSExpression {
        let token = current
        switch token.kind {
        case .number:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            return .literal(.number(token.number))
        case .bigInt:
            advance()
            return .literal(lexer.value(token))
        case .string:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            return .literal(.string(lexer.string(token)))
        case .template:
            let (parts, expressions) = try templateParts(tagged: false)
            return .template(parts.strings.map { $0 ?? "" }, expressions)
        case .slash, .slashAssign:
            do {
                let (pattern, flags) = try lexer.regularExpression(at: token)
                var literal = token
                literal.range = token.range.lowerBound..<lexer.offset
                replaceCurrent(literal)
                advance()
                let source = JSString(pattern)
                let program = try JSInterpreter.compileRegExp(source, flags)
                return .regExp(JSRegExpState(source: source, program: program))
            } catch var failure as JSSyntaxFailure {
                failure.sourceOffset = token.range.lowerBound
                throw failure
            }
        case .identifier:
            let reference = try identifierReference(token)
            advance()
            return reference
        case .true:
            advance()
            return .literal(.boolean(true))
        case .false:
            advance()
            return .literal(.boolean(false))
        case .null:
            advance()
            return .literal(.null)
        case .this:
            state.usesThis = true
            advance()
            return .this
        default: throw JSSyntaxFailure("expected expression")
        }
    }

    /// Only a direct element or property value can become a nested pattern.
    /// Computed keys, initializers and member bases keep their expression errors.
    private func literalElement(_ errors: inout LiteralErrors, spread: Bool = false) throws -> JSExpression {
        let start = current.range.lowerBound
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
        if spread, kind == .comma, errors.pattern == nil { errors.pattern = "a rest element must be last" }
        return value
    }

    private func arrayLiteral() throws -> JSExpression {
        var errors = LiteralErrors(start: previous.range.lowerBound)
        var values: [JSExpression?] = []
        while !consume(.rightBracket) {
            if consume(.comma) {
                values.append(nil)
                continue
            }
            if consume(.ellipsis) {
                values.append(.spread(try literalElement(&errors, spread: true)))
            } else {
                values.append(try literalElement(&errors))
            }
            if kind != .rightBracket { try expect(.comma) }
        }
        deferErrors(errors)
        return .array(values)
    }

    private func objectLiteral() throws -> JSExpression {
        var errors = LiteralErrors(start: previous.range.lowerBound)
        var properties: [JSPropertyNode] = []
        var hasPrototype = false
        while !consume(.rightBrace) {
            if consume(.ellipsis) {
                let value = try literalElement(&errors, spread: true)
                properties.append(JSPropertyNode(key: .fixed(""), kind: .spread, value: value))
                if kind != .rightBrace { try expect(.comma) }
                continue
            }
            let methodStart = current.range.lowerBound
            let isAsync = consumeAsyncMethodPrefix()
            let isGenerator = consume(.star)
            var propertyKind = JSPropertyNode.Kind.value
            let keyToken = current
            if !isAsync, !isGenerator, keyToken.isWord(.get) || keyToken.isWord(.set) {
                switch peek().kind {
                case .colon, .leftParenthesis, .comma, .rightBrace, .assign:
                    break
                default:
                    propertyKind = keyToken.name == .get ? .getter : .setter
                    advance()
                }
            }
            let (key, fixedName) = try propertyKey()
            if (isAsync || isGenerator) && kind != .leftParenthesis {
                throw JSSyntaxFailure("expected '(' after a method name")
            }
            if propertyKind != .value {
                let node = try function(start: methodStart, name: nil, isMethod: true)
                node.inferredName = fixedName.map { (propertyKind == .getter ? "get " : "set ") + $0 }
                let count = node.formals?.count ?? node.parameters.count
                guard count == (propertyKind == .getter ? 0 : 1),
                    node.formals?.contains(where: \.isRest) != true
                else {
                    throw JSSyntaxFailure("wrong number of accessor parameters")
                }
                properties.append(JSPropertyNode(key: key, kind: propertyKind, value: .function(node)))
            } else if kind == .leftParenthesis {
                let node = try function(
                    start: methodStart,
                    name: nil,
                    isMethod: true,
                    isAsync: isAsync,
                    isGenerator: isGenerator
                )
                node.inferredName = fixedName
                properties.append(JSPropertyNode(key: key, kind: .value, value: .function(node)))
            } else if consume(.colon) {
                let value = try literalElement(&errors)
                if case .fixed("__proto__") = key {
                    if hasPrototype, errors.expression == nil {
                        errors.expression = (previous.range.lowerBound, "duplicate __proto__ property")
                    }
                    hasPrototype = true
                    properties.append(JSPropertyNode(key: key, kind: .prototype, value: value))
                } else {
                    value.inferName(fixedName)
                    properties.append(JSPropertyNode(key: key, kind: .value, value: value))
                }
            } else {
                guard keyToken.kind == .identifier else { throw JSSyntaxFailure("expected ':'") }
                var value = try identifierReference(keyToken)
                if kind == .assign {
                    // Only valid if the literal is reinterpreted as an assignment pattern.
                    if errors.expression == nil {
                        errors.expression = (
                            current.range.lowerBound, "invalid shorthand property initializer"
                        )
                    }
                    advance()
                    let initializer = try assignment()
                    initializer.inferName(names[keyToken.name])
                    value = .assignment(value, .assign, initializer)
                }
                properties.append(JSPropertyNode(key: key, kind: .value, value: value))
            }
            if kind != .rightBrace { try expect(.comma) }
        }
        deferErrors(errors)
        return .object(properties)
    }

    /// Consumes the contextual `async` prefix of a method, leaving an ordinary property named `async` alone.
    func consumeAsyncMethodPrefix() -> Bool {
        guard current.isWord(.async), !peek().newlineBefore else { return false }
        switch peek().kind {
        case .colon, .leftParenthesis, .comma, .rightBrace, .assign,
            .semicolon:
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
        case _ where token.kind == .identifier || token.kind.isKeyword:
            advance()
            let name = names[token.name]
            return (.fixed(JSString(name)), name)
        case .string:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            let value = lexer.string(token)
            return (.fixed(value), value.text)
        case .number:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            let name = JSNumber.string(from: token.number)
            return (.fixed(JSString(name)), name)
        case .bigInt:
            advance()
            let name = lexer.value(token).description
            return (.fixed(JSString(name)), name)
        case .leftBracket:
            advance()
            let value = try assignment()
            try expect(.rightBracket)
            return (.computed(value), nil)
        default: throw JSSyntaxFailure("expected property name")
        }
    }

    private func templateParts(tagged: Bool) throws -> (
        (strings: [JSString?], raw: [String]), [JSExpression]
    ) {
        var strings: [JSString?] = []
        var raw: [String] = []
        var expressions: [JSExpression] = []
        while true {
            let part = current
            let segment = try lexer.templateSegment(part, tagged: tagged)
            strings.append(segment.cooked)
            raw.append(segment.raw)
            advance()
            if part.flags.contains(.endsTemplate) { break }
            expressions.append(try expression())
            guard kind == .rightBrace else {
                throw JSSyntaxFailure("expected '}' in template interpolation")
            }
            replaceCurrent(try lexer.templateContinuation(at: current))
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
