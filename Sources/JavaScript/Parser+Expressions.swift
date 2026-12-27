extension JSParser {
    /// An expression that has been read: what the grammar around it asks about it, and its tree if the
    /// parser builds one.
    struct Operand {
        enum Shape {
            case identifier, member, privateMember, call
            case array, object, destructure
            /// `=` with a target that a pattern allows too.
            case assignment
            /// `&&` or `||`.
            case logical
            case unary
            /// An optional chain that ends with a private name.
            case optionalPrivateMember
            case other
        }

        let shape: Shape
        /// The name of an identifier.
        var name = JSName(.constructor)
        /// Without a meaning in functions that the parser only checks.
        let tree: JSExpression
    }

    @inline(__always)
    private func operand(_ tree: @autoclosure () -> JSExpression) -> Operand {
        Operand(shape: .other, tree: isBuilding ? tree() : .this)
    }

    @inline(__always)
    private func operand(_ shape: Operand.Shape, _ tree: @autoclosure () -> JSExpression) -> Operand {
        Operand(shape: shape, tree: isBuilding ? tree() : .this)
    }

    // MARK: Expressions

    func expression(allowIn: Bool = true) throws -> Operand {
        let first = try assignment(allowIn: allowIn)
        guard kind == .comma else { return first }
        var expressions = isBuilding ? [first.tree] : []
        while consume(.comma) {
            let value = try assignment(allowIn: allowIn)
            if isBuilding { expressions.append(value.tree) }
        }
        return operand(.sequence(expressions))
    }

    func assignment(allowIn: Bool = true) throws -> Operand {
        try recursing {
            if current.isWord(.yield), state.allowsYield {
                advance()
                if current.newlineBefore { return operand(.yield(nil)) }
                if consume(.star) {
                    let value = try assignment(allowIn: allowIn)
                    return operand(.yieldStar(value.tree))
                }
                if kind.endsExpression { return operand(.yield(nil)) }
                let value = try assignment(allowIn: allowIn)
                return operand(.yield(value.tree))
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
        _ left: Operand,
        from start: JSToken,
        allowIn: Bool
    ) throws -> Operand {
        if kind == .arrow { throw JSSyntaxFailure("invalid arrow function parameter list") }
        guard let operation = kind.assignmentOperator else { return left }
        if operation == .assign, left.shape == .array || left.shape == .object {
            let pattern = try assignmentPattern(left, from: start.range.lowerBound)
            advance()
            let value = try assignment(allowIn: allowIn)
            return operand(.destructure, .destructure(pattern, value.tree))
        }
        try checkTarget(left, isLogical: operation.isLogical)
        advance()
        let right = try assignment(allowIn: allowIn)
        // Parenthesized targets give no name to an anonymous function assigned to them.
        if isBuilding, start.kind == .identifier, left.shape == .identifier,
            operation == .assign || operation.isLogical
        {
            right.tree.inferName(names[left.name])
        }
        return operand(
            operation == .assign && left.shape != .call ? .assignment : .other,
            .assignment(left.tree, operation, right.tree)
        )
    }

    /// Checks the target of an assignment or update. `isLogical` tells the logical assignments apart.
    func checkTarget(_ target: Operand, isLogical: Bool = false) throws {
        switch target.shape {
        case .identifier:
            if state.strict, target.name.isRestricted {
                throw JSSyntaxFailure("'\(names[target.name])' cannot be assigned in strict mode code")
            }
        case .member, .privateMember: break
        case .call:
            // Web-compatible behaviour: sloppy code reports this as a ReferenceError when it runs.
            // Logical assignment postdates that allowance and always rejects a call.
            if state.strict || isLogical {
                throw JSSyntaxFailure("invalid assignment target")
            }
        default: throw JSSyntaxFailure("invalid assignment target")
        }
    }

    private func conditionalTail(_ condition: Operand, allowIn: Bool) throws -> Operand {
        guard consume(.question) else { return condition }
        let consequent = try assignment(allowIn: true)
        try expect(.colon)
        let alternative = try assignment(allowIn: allowIn)
        return operand(.conditional(condition.tree, consequent.tree, alternative.tree))
    }

    /// Whether the last expression, which began at the offset `start`, was in parentheses.
    func isParenthesized(from start: Int) -> Bool {
        lastParenthesized.start == start && lastParenthesized.end == index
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

    private func binary(minimumPrecedence: Int, allowIn: Bool) throws -> Operand {
        let start = current
        let first = try binaryOperand(minimumPrecedence: minimumPrecedence, allowIn: allowIn)
        return try binaryTail(first, from: start, minimumPrecedence: minimumPrecedence, allowIn: allowIn)
    }

    private func binaryTail(
        _ first: Operand,
        from start: JSToken,
        minimumPrecedence: Int,
        allowIn: Bool
    ) throws -> Operand {
        var left = first
        var leftParenthesized = isParenthesized(from: start.range.lowerBound)
        if kind == .starStar, !leftParenthesized {
            if start.kind.unaryOperator != nil || left.shape == .unary {
                throw JSSyntaxFailure("a unary expression cannot be the base of '**'")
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
                if (left.shape == .logical && !leftParenthesized)
                    || (right.shape == .logical && !rightParenthesized)
                {
                    throw JSSyntaxFailure("'??' cannot be mixed with '||' or '&&' without parentheses")
                }
            }
            let isLogical = operation == .logicalAnd || operation == .logicalOr
            left = operand(
                isLogical ? .logical : .other,
                JSParser.foldBinary(left.tree, operation, right.tree)
            )
            leftParenthesized = false
        }
        return left
    }

    private func binaryOperand(minimumPrecedence: Int, allowIn: Bool) throws -> Operand {
        if kind == .privateName {
            let name = current.name
            guard allowIn, peek().kind == .in, minimumPrecedence <= 8 else {
                throw JSSyntaxFailure("unexpected private name '#\(names[name])'")
            }
            try privateNames.use(name)
            advance()
            advance()
            let object = try recursing { try binary(minimumPrecedence: 9, allowIn: allowIn) }
            return operand(.privateIn(JSIdentifier(privateName: names[name]), object.tree))
        }
        return try unary()
    }

    private func unary() throws -> Operand {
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

    private func prefixExpression() throws -> Operand? {
        if consumeAwait() {
            let value = try recursing { try unary() }
            return operand(.unary, .await(value.tree))
        }
        if kind == .increment || kind == .decrement {
            let delta: Double = kind == .increment ? 1 : -1
            advance()
            let target = try recursing { try unary() }
            try checkTarget(target)
            return operand(.update(target.tree, delta: delta, prefix: true))
        }
        if let operation = kind.unaryOperator {
            advance()
            // A function behind an operator, such as `!function(){}()`, runs at once.
            immediateOffset = current.range.lowerBound
            let value = try recursing { try unary() }
            if operation == .delete {
                if state.strict, value.shape == .identifier {
                    throw JSSyntaxFailure("an unqualified name cannot be deleted in strict mode code")
                }
                if value.shape == .privateMember || value.shape == .optionalPrivateMember {
                    throw JSSyntaxFailure("a private member cannot be deleted")
                }
            }
            return operand(.unary, JSParser.foldUnary(operation, value.tree))
        }
        return nil
    }

    private func postfix(_ value: Operand) throws -> Operand {
        guard kind == .increment || kind == .decrement, !current.newlineBefore else { return value }
        try checkTarget(value)
        let delta: Double = kind == .increment ? 1 : -1
        advance()
        return operand(.update(value.tree, delta: delta, prefix: false))
    }

    private func arguments() throws -> [JSExpression] {
        var values: [JSExpression] = []
        while !consume(.rightParenthesis) {
            let isSpread = consume(.ellipsis)
            let value = try assignment()
            if isBuilding { values.append(isSpread ? .spread(value.tree) : value.tree) }
            if kind != .rightParenthesis { try expect(.comma) }
        }
        return values
    }

    private func newExpression() throws -> Operand {
        advance()
        if consume(.dot) {
            guard current.isWord(.target) else {
                throw JSSyntaxFailure("expected 'target' after 'new.'")
            }
            guard state.allowsNewTarget else { throw JSSyntaxFailure("'new.target' outside a function") }
            state.usesFunctionObject = true
            state.callsSuper = true
            advance()
            return operand(.newTarget)
        }
        return try recursing {
            var callee = kind == .new ? try newExpression() : try primary()
            while true {
                if consume(.dot) {
                    callee = try member(of: callee)
                } else if consume(.leftBracket) {
                    let key = try expression()
                    try expect(.rightBracket)
                    callee = operand(.member, .member(callee.tree, key.tree))
                } else if kind == .optionalChain {
                    throw JSSyntaxFailure("an optional chain cannot be the callee of 'new'")
                } else if kind == .template {
                    callee = try taggedTemplate(callee)
                } else {
                    break
                }
            }
            let values = consume(.leftParenthesis) ? try arguments() : []
            return operand(.new(callee.tree, values))
        }
    }

    /// Parses the name after `.` or `?.`.
    private func member(of object: Operand, optional: Bool = false) throws -> Operand {
        if kind == .privateName {
            let name = current.name
            try privateNames.use(name)
            advance()
            let identifier = isBuilding ? JSIdentifier(privateName: names[name]) : JSIdentifier("")
            return optional
                ? operand(.optionalPrivateMember, .optionalPrivateMember(object.tree, identifier))
                : operand(.privateMember, .privateMember(object.tree, identifier))
        }
        let name = try propertyName()
        guard isBuilding else { return Operand(shape: optional ? .other : .member, tree: .this) }
        let key = JSExpression.literal(.string(names.string(name)))
        return optional
            ? operand(.optionalMember(object.tree, key))
            : operand(.member, .member(object.tree, key, packed: names.packed(name)))
    }

    private func taggedTemplate(_ tag: Operand) throws -> Operand {
        hasTaggedTemplate = true
        let (parts, expressions) = try templateParts(tagged: true)
        return operand(
            .taggedTemplate(tag.tree, JSTemplateSite(cooked: parts.strings, raw: parts.raw), expressions)
        )
    }

    func leftHandSide() throws -> Operand {
        let start = current.range.lowerBound
        let base: Operand
        if kind == .new {
            base = try newExpression()
        } else if kind == .super, peek().kind == .leftParenthesis {
            // SuperCall and ImportCall start call chains. Only their property
            // and meta-property forms can start a constructor target.
            guard state.allowsSuperCall else {
                throw JSSyntaxFailure("'super' call outside a derived constructor")
            }
            state.usesFunctionObject = true
            state.callsSuper = true
            advance()
            advance()
            let values = try arguments()
            base = operand(.superCall(values))
        } else if kind == .import, peek().kind == .leftParenthesis {
            advance()
            advance()
            let specifier = try assignment()
            var options: Operand?
            if consume(.comma), kind != .rightParenthesis {
                options = try assignment()
                _ = consume(.comma)
            }
            try expect(.rightParenthesis)
            base = operand(.dynamicImport(specifier.tree, options?.tree))
        } else {
            base = try primary()
        }
        return try memberAndCallChain(base, start: start)
    }

    private func memberAndCallChain(_ base: Operand, start: Int) throws -> Operand {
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
                    let values = try arguments()
                    value = operand(.optionalCall(value.tree, values, sourcePositions?[start]))
                } else if consume(.leftBracket) {
                    let key = try expression()
                    try expect(.rightBracket)
                    value = operand(.optionalMember(value.tree, key.tree))
                } else if kind == .template {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                } else {
                    value = try member(of: value, optional: true)
                }
            case .leftBracket:
                advance()
                let key = try expression()
                try expect(.rightBracket)
                value = operand(.member, .member(value.tree, key.tree))
            case .leftParenthesis:
                advance()
                if value.shape == .identifier, value.name == .eval {
                    state.usesDirectEval = true
                    state.usesArguments = true
                    state.usesFunctionObject = true
                }
                let values = try arguments()
                value = operand(.call, .call(value.tree, JSCallArguments(values), sourcePositions?[start]))
            case .template:
                guard !isOptionalChain else {
                    throw JSSyntaxFailure("a template cannot follow an optional chain")
                }
                value = try taggedTemplate(value)
            default:
                guard isOptionalChain else { return value }
                let isPrivate = value.shape == .privateMember || value.shape == .optionalPrivateMember
                return operand(isPrivate ? .optionalPrivateMember : .other, .optionalChain(value.tree))
            }
        }
    }

    private func primary() throws -> Operand {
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
            return operand(.importMeta)
        case .leftParenthesis:
            let start = current.range.lowerBound
            advance()
            immediateOffset = current.range.lowerBound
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

    private func functionExpression(isAsync: Bool = false) throws -> Operand {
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
            isGenerator: isGenerator,
            bindsOwnName: true
        )
        node?.bindsOwnName = name != nil
        return operand(function: node)
    }

    private func classExpression() throws -> Operand {
        let start = current.range.lowerBound
        advance()
        let name = kind == .identifier ? try classBindingName() : nil
        let node = try classDefinition(start: start, name: name)
        return Operand(shape: .other, tree: node.map { .class($0) } ?? .this)
    }

    /// The expression for a function, whose tree is `node` if the parser builds one.
    func operand(function node: JSFunctionNode?) -> Operand {
        Operand(shape: .other, tree: node.map { .function($0) } ?? .this)
    }

    private func superProperty() throws -> Operand {
        advance()
        guard state.allowsSuperProperty else { throw JSSyntaxFailure("'super' outside a method") }
        state.usesFunctionObject = true
        if consume(.dot) {
            let name = try propertyName()
            return operand(.member, .superMember(.literal(.string(names.string(name)))))
        }
        guard consume(.leftBracket) else { throw JSSyntaxFailure("expected a property after 'super'") }
        let key = try expression()
        try expect(.rightBracket)
        return operand(.member, .superMember(key.tree))
    }

    private func identifierReference(_ token: JSToken) throws -> Operand {
        try checkIdentifier(token)
        if token.name == .arguments {
            if state.forbidsArguments {
                throw JSSyntaxFailure(
                    "'arguments' is not allowed in a class field initializer or static block"
                )
            }
            state.usesArguments = true
        }
        mention(token.name)
        return Operand(
            shape: .identifier,
            name: token.name,
            tree: isBuilding ? identifierExpression(token.name) : .this
        )
    }

    private func primaryValue() throws -> Operand {
        let token = current
        switch token.kind {
        case .number:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            return operand(.literal(.number(token.number)))
        case .bigInt:
            advance()
            return operand(.literal(lexer.value(token)))
        case .string:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            return operand(.literal(.string(lexer.string(token))))
        case .template:
            let (parts, expressions) = try templateParts(tagged: false)
            return operand(.template(parts.strings.map { $0 ?? "" }, expressions))
        case .slash, .slashAssign:
            do {
                let (pattern, flags) = try lexer.regularExpression(at: token)
                var literal = token
                literal.range = token.range.lowerBound..<lexer.offset
                replaceCurrent(literal)
                advance()
                let offset = token.range.lowerBound
                if let expression = checked.regularExpressions[offset] {
                    if isBuilding { checked.regularExpressions[offset] = nil }
                    return operand(.regExp(expression))
                }
                let source = JSString(pattern)
                let parsedFlags = try JSInterpreter.validateRegExpLiteral(source, flags)
                let expression = JSRegExpState(source: source, flags: parsedFlags)
                if !isBuilding { checked.regularExpressions[offset] = expression }
                return operand(.regExp(expression))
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
            return operand(.literal(.boolean(true)))
        case .false:
            advance()
            return operand(.literal(.boolean(false)))
        case .null:
            advance()
            return operand(.literal(.null))
        case .this:
            state.usesThis = true
            advance()
            return operand(.this)
        default: throw JSSyntaxFailure("expected expression")
        }
    }

    /// Only a direct element or property value can become a nested pattern.
    /// Computed keys, initializers and member bases keep their expression errors.
    private func literalElement(
        _ errors: inout LiteralErrors,
        _ targetError: inout String?,
        spread: JSPropertyNode.Kind? = nil
    ) throws -> Operand {
        let start = current.range.lowerBound
        let value = try assignment()
        if targetError == nil { targetError = self.targetError(of: value, spread: spread) }
        switch value.shape {
        case .array, .object, .assignment, .destructure:
            if isParenthesized(from: start) {
                errors.pattern = errors.pattern ?? "invalid assignment target"
            } else if let inner = takeLiteralErrors(from: start) {
                errors.expression = errors.expression ?? inner.expression
                errors.pattern = errors.pattern ?? inner.pattern
            }
        default: break
        }
        if spread != nil, kind == .comma, errors.pattern == nil {
            errors.pattern = "a rest element must be last"
        }
        return value
    }

    /// What keeps an element of a literal from being an element of an assignment pattern.
    private func targetError(of value: Operand, spread: JSPropertyNode.Kind?) -> String? {
        switch value.shape {
        case .assignment, .destructure: return spread == nil ? nil : "invalid assignment target"
        case .member, .privateMember: return nil
        case .identifier:
            guard state.strict, value.name.isRestricted else { return nil }
            return "'\(names[value.name])' cannot be assigned in strict mode code"
        case .array, .object: return literalTargetError ?? (spread == .spread ? "invalid rest target" : nil)
        default: return "invalid assignment target"
        }
    }

    private func arrayLiteral() throws -> Operand {
        var errors = LiteralErrors(start: previous.range.lowerBound)
        var targetError: String?
        var values: [JSExpression?] = []
        while !consume(.rightBracket) {
            if consume(.comma) {
                if isBuilding { values.append(nil) }
                continue
            }
            let isSpread = consume(.ellipsis)
            let value = try literalElement(&errors, &targetError, spread: isSpread ? .value : nil)
            if isBuilding { values.append(isSpread ? .spread(value.tree) : value.tree) }
            if kind != .rightBracket { try expect(.comma) }
        }
        deferErrors(errors)
        literalTargetError = targetError
        return operand(.array, .array(values))
    }

    private func objectLiteral() throws -> Operand {
        var errors = LiteralErrors(start: previous.range.lowerBound)
        var targetError: String?
        var properties: [JSPropertyNode] = []
        var hasPrototype = false
        while !consume(.rightBrace) {
            if consume(.ellipsis) {
                let value = try literalElement(&errors, &targetError, spread: .spread)
                if isBuilding {
                    properties.append(JSPropertyNode(key: .fixed(""), kind: .spread, value: value.tree))
                }
                if kind != .rightBrace { try expect(.comma) }
                continue
            }
            let property = try objectProperty(&errors, &targetError, hasPrototype: hasPrototype)
            hasPrototype = hasPrototype || property.setsPrototype
            if let tree = property.tree { properties.append(tree) }
            if kind != .rightBrace { try expect(.comma) }
        }
        deferErrors(errors)
        literalTargetError = targetError
        return operand(.object, .object(properties))
    }

    // The kinds of properties have functions of their own, to keep the stack frames of nested literals small.

    private func objectProperty(
        _ errors: inout LiteralErrors,
        _ targetError: inout String?,
        hasPrototype: Bool
    ) throws -> (tree: JSPropertyNode?, setsPrototype: Bool) {
        let start = current
        let isAsync = consumeAsyncMethodPrefix()
        let isGenerator = consume(.star)
        var propertyKind = JSPropertyNode.Kind.value
        let keyToken = current
        if !isAsync, !isGenerator, keyToken.isWord(.get) || keyToken.isWord(.set) {
            switch peek().kind {
            case .colon, .leftParenthesis, .comma, .rightBrace, .assign: break
            default:
                propertyKind = keyToken.name == .get ? .getter : .setter
                advance()
            }
        }
        let key = try propertyKey()
        if propertyKind != .value || kind == .leftParenthesis {
            targetError = targetError ?? "invalid assignment target"
            let node = try function(
                start: start.range.lowerBound,
                name: nil,
                isMethod: true,
                isAsync: isAsync,
                isGenerator: isGenerator,
                parameterCount: propertyKind == .value ? nil : (propertyKind == .getter ? 0 : 1)
            )
            return (node.map { method($0, key, propertyKind) }, false)
        }
        if isAsync || isGenerator { throw JSSyntaxFailure("expected '(' after a method name") }
        if consume(.colon) {
            return try propertyValue(key, &errors, &targetError, hasPrototype: hasPrototype)
        }
        guard keyToken.kind == .identifier else { throw JSSyntaxFailure("expected ':'") }
        return (try shorthandProperty(keyToken, key, &errors, &targetError), false)
    }

    @inline(never)
    private func method(_ node: JSFunctionNode, _ key: PropertyKey, _ kind: JSPropertyNode.Kind)
        -> JSPropertyNode
    {
        switch kind {
        case .getter: node.inferredName = key.text.map { "get " + $0 }
        case .setter: node.inferredName = key.text.map { "set " + $0 }
        default: node.inferredName = key.text
        }
        return JSPropertyNode(key: key.tree, kind: kind, value: .function(node))
    }

    private func propertyValue(
        _ key: PropertyKey,
        _ errors: inout LiteralErrors,
        _ targetError: inout String?,
        hasPrototype: Bool
    ) throws -> (tree: JSPropertyNode?, setsPrototype: Bool) {
        let value = try literalElement(&errors, &targetError)
        let isPrototype = key.name.map { $0 == .__proto__ } ?? false
        if isPrototype, hasPrototype, errors.expression == nil {
            errors.expression = (previous.range.lowerBound, "duplicate __proto__ property")
        }
        guard isBuilding else { return (nil, isPrototype) }
        if !isPrototype { value.tree.inferName(key.text) }
        let kind = isPrototype ? JSPropertyNode.Kind.prototype : .value
        return (JSPropertyNode(key: key.tree, kind: kind, value: value.tree), isPrototype)
    }

    private func shorthandProperty(
        _ token: JSToken,
        _ key: PropertyKey,
        _ errors: inout LiteralErrors,
        _ targetError: inout String?
    ) throws -> JSPropertyNode? {
        let value = try identifierReference(token)
        var tree = value.tree
        targetError = targetError ?? self.targetError(of: value, spread: nil)
        if kind == .assign {
            // Only valid if the literal is reinterpreted as an assignment pattern.
            if errors.expression == nil {
                errors.expression = (current.range.lowerBound, "invalid shorthand property initializer")
            }
            advance()
            let initializer = try assignment()
            if isBuilding {
                initializer.tree.inferName(key.text)
                tree = .assignment(tree, .assign, initializer.tree)
            }
        }
        return isBuilding ? JSPropertyNode(key: key.tree, kind: .value, value: tree) : nil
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

    struct PropertyKey {
        /// Without a meaning in functions that the parser only checks, like `text`.
        var tree = JSPropertyNode.Key.computed(.this)
        /// The key when it is known before evaluation.
        var text: String?
        /// The key when it is an identifier, a keyword or a string.
        var name: JSName?
    }

    func propertyKey() throws -> PropertyKey {
        let token = current
        switch token.kind {
        case _ where token.kind == .identifier || token.kind.isKeyword:
            advance()
            guard isBuilding else { return PropertyKey(name: token.name) }
            return PropertyKey(
                tree: .fixed(names.string(token.name)),
                text: names[token.name],
                name: token.name
            )
        case .string:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal escape in strict mode code") }
            advance()
            let value = lexer.string(token)
            let text = value.text
            return PropertyKey(tree: .fixed(value), text: text, name: names.intern(text))
        case .number:
            if token.legacyOctal, state.strict { throw JSSyntaxFailure("octal literal in strict mode code") }
            advance()
            guard isBuilding else { return PropertyKey() }
            let text = JSNumber.string(from: token.number)
            return PropertyKey(tree: .fixed(JSString(text)), text: text)
        case .bigInt:
            advance()
            let text = lexer.value(token).description
            return PropertyKey(tree: .fixed(JSString(text)), text: text)
        case .leftBracket:
            advance()
            let value = try assignment()
            try expect(.rightBracket)
            return PropertyKey(tree: .computed(value.tree))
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
            let segment = try isBuilding || !tagged ? lexer.templateSegment(part, tagged: tagged) : nil
            if isBuilding, let segment {
                strings.append(segment.cooked)
                raw.append(segment.raw)
            }
            advance()
            if part.flags.contains(.endsTemplate) { break }
            let value = try expression()
            if isBuilding { expressions.append(value.tree) }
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
