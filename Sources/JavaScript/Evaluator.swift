import Foundation

/// The completion record of a statement. A JavaScript `throw` travels as a Swift error instead.
enum JSCompletion {
    case normal(JSValue?)
    case breakTo(JSString?, JSValue?)
    case continueTo(JSString?, JSValue?)
    case returned(JSValue)
}

/// Raised inside an optional chain when its base is `undefined` or `null`.
struct JSOptionalChainExit: Error {}

private enum JSLoopStep {
    case proceed
    case exit(JSCompletion)
}

/// Case tests run in order. A default is only a fallback, even when it precedes another case.
struct JSSwitchSearch {
    private let cases: [JSSwitchCase]
    private var index = 0
    private(set) var start: Int?

    init(_ cases: [JSSwitchCase]) { self.cases = cases }

    mutating func nextTest() -> JSExpression? {
        while index < cases.count {
            defer { index += 1 }
            if let test = cases[index].test { return test }
            start = index
        }
        return nil
    }

    mutating func matches(_ value: JSValue, subject: JSValue) -> Bool {
        guard JSInterpreter.isStrictlyEqual(subject, value) else { return false }
        start = index - 1
        return true
    }
}

/// A for-in loop enumerates one prototype at a time. Snapshot each holder's keys
/// when it is reached, then check existence and enumerability at each step.
final class JSPropertyEnumeration: JSReferenceHolder {
    private var holder: JSObject?
    private var keys: ArraySlice<JSString> = []
    private var visited: Set<JSString> = []

    init(_ subject: JSValue, using interpreter: JSInterpreter) throws {
        guard !JSInterpreter.isNullish(subject) else { return }
        holder = try interpreter.toObject(subject)
        if let holder { keys = try interpreter.ownStringKeys(holder)[...] }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(holder) }

    func next(using interpreter: JSInterpreter) throws -> JSValue? {
        while let current = holder {
            while let key = keys.popFirst() {
                try interpreter.step()
                guard let property = try interpreter.getOwnProperty(current, .string(key)),
                    visited.insert(key).inserted, property.enumerable
                else { continue }
                return .string(key)
            }
            holder = try interpreter.getPrototypeOf(current)
            if let holder { keys = try interpreter.ownStringKeys(holder)[...] }
        }
        return nil
    }
}

enum JSIterationSource {
    case keys(JSPropertyEnumeration)
    case values(JSIteratorRecord)

    init(_ subject: JSValue, isOf: Bool, using interpreter: JSInterpreter) throws {
        if isOf {
            self = .values(try interpreter.getIterator(subject))
        } else {
            self = .keys(try JSPropertyEnumeration(subject, using: interpreter))
        }
    }

    func next(using interpreter: JSInterpreter) throws -> JSValue? {
        switch self {
        case .keys(let keys): return try keys.next(using: interpreter)
        case .values(let record): return try interpreter.iteratorStep(record)
        }
    }
}

/// The right-hand side of a for-in/of loop sees uninitialized lexical names.
/// Each iteration binds the same pattern in a fresh environment.
struct JSIterationBinding {
    let target: JSPattern
    let mode: JSBindingMode
    let resource: JSVariableKind?
    private let names: [String]

    init(_ kind: JSVariableKind?, _ target: JSPattern) {
        self.target = target
        mode = JSBindingMode(kind)
        resource = kind?.isResource == true ? kind : nil
        names = kind == .let || kind?.isConstant == true ? target.boundNames : []
    }

    func makeScope(_ interpreter: JSInterpreter, in parent: JSScope) -> JSScope {
        guard case .lexical = mode else { return parent }
        let scope = interpreter.makeScope(parent: parent)
        for name in names {
            scope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false, lexical: true)
        }
        return scope
    }

    func bind(_ item: JSValue, using interpreter: JSInterpreter, in parent: JSScope) throws -> JSScope {
        let scope = makeScope(interpreter, in: parent)
        if let resource { try interpreter.addDisposableResource(item, kind: resource, in: scope) }
        try interpreter.bind(target, to: item, mode: mode, in: scope)
        return scope
    }
}

extension JSInterpreter {
    // MARK: Statements

    func executeList(_ statements: [JSStatement], in scope: JSScope) throws -> JSCompletion {
        let result = Result { try executeStatements(statements, in: scope) }
        return try disposeResources(in: scope, after: result)
    }

    private func executeStatements(_ statements: [JSStatement], in scope: JSScope) throws -> JSCompletion {
        var value: JSValue?
        for statement in statements {
            switch try execute(statement, in: scope) {
            case .normal(let result): value = result ?? value
            case .breakTo(let label, let result): return .breakTo(label, result ?? value)
            case .continueTo(let label, let result): return .continueTo(label, result ?? value)
            case .returned(let result): return .returned(result)
            }
        }
        return .normal(value)
    }

    func execute(_ statement: JSStatement, in scope: JSScope, labels: [JSString] = []) throws -> JSCompletion
    {
        // Keep the source wrapper out of the large statement dispatch frame.
        // A location is metadata and must not consume another evaluation level.
        if case .located(let position, let body) = statement {
            return try at(position) { try executeStatement(body, in: scope, labels: labels) }
        }
        return try executeStatement(statement, in: scope, labels: labels)
    }

    private func executeStatement(
        _ statement: JSStatement,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        try step()
        guard depth.statements < JSInterpreter.maximumStatementDepth else {
            throw JSError.range("statement nesting is too deep")
        }
        depth.statements += 1
        defer { depth.statements -= 1 }

        switch statement {
        case .located: preconditionFailure("location already handled")
        case .empty, .debugger, .function: break
        case .moduleDefault, .classDeclaration, .variable: try executeDeclaration(statement, in: scope)
        case .expression(let expression): return .normal(try evaluate(expression, in: scope))
        case .block(let block): return try executeBlock(block, in: scope)
        case .return(let expression):
            guard let expression else { return .returned(.undefined) }
            return .returned(try evaluate(expression, in: scope))
        case .throw(let expression): throw JSThrow(value: try evaluate(expression, in: scope))
        case .if: return try executeIf(statement, in: scope)
        case .while, .doWhile, .for, .forIn, .break, .continue, .try, .switch, .labeled, .with:
            return try executeControlFlow(statement, in: scope, labels: labels)
        }
        return .normal(nil)
    }

    private func executeDeclaration(_ statement: JSStatement, in scope: JSScope) throws {
        switch statement {
        case .moduleDefault(let expression):
            scope.bindings["*default*"] = JSScope.Binding(value: try evaluate(expression, in: scope))
        case .classDeclaration(let node):
            guard let name = node.name else { return }
            scope.bindings[name] = JSScope.Binding(value: try evaluateClass(node, in: scope), lexical: true)
        case .variable(let kind, let declarators):
            for declarator in declarators {
                try declare(kind, declarator, in: scope) {
                    try declarator.initializer.map { try evaluate($0, in: scope) } ?? .undefined
                }
            }
        default: preconditionFailure("statement classification changed")
        }
    }

    /// Keep the larger loop and switch dispatch frame off the stack while executing a branch.
    private func executeIf(_ statement: JSStatement, in scope: JSScope) throws -> JSCompletion {
        // An `else if` chain runs as a loop so that its length does not consume statement depth.
        var current = statement
        while case .if(let condition, let consequent, let alternative) = current {
            if JSInterpreter.toBoolean(try evaluate(condition, in: scope)) {
                return completionValue(try execute(consequent, in: scope))
            }
            guard let alternative else { return .normal(.undefined) }
            current = alternative
            if case .if = current { try step() }
        }
        return completionValue(try execute(current, in: scope))
    }

    private func executeControlFlow(
        _ statement: JSStatement,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        switch statement {
        case .while(let condition, let body):
            var value: JSValue = .undefined
            while JSInterpreter.toBoolean(try evaluate(condition, in: scope)) {
                if case .exit(let completion) = loopStep(try execute(body, in: scope), labels, &value) {
                    return completion
                }
            }
            return .normal(value)
        case .doWhile(let body, let condition):
            var value: JSValue = .undefined
            repeat {
                if case .exit(let completion) = loopStep(try execute(body, in: scope), labels, &value) {
                    return completion
                }
            } while JSInterpreter.toBoolean(try evaluate(condition, in: scope))
            return .normal(value)
        case .for(let initializer, let test, let update, let body, let perIteration):
            return try executeFor(initializer, test, update, body, perIteration, in: scope, labels: labels)
        case .forIn(let kind, let target, let object, let body, let iteration):
            guard iteration != .awaitOf else { throw JSError.syntax("for-await-of requires async execution") }
            return try executeForIn(
                kind,
                target,
                object,
                body,
                isOf: iteration == .of,
                in: scope,
                labels: labels
            )
        case .break(let label): return .breakTo(label, nil)
        case .continue(let label): return .continueTo(label, nil)
        case .try(let block, let parameter, let handler, let finalizer):
            return try executeTry(block, parameter, handler, finalizer, in: scope)
        case .switch(let discriminant, let cases, let declarations):
            return try executeSwitch(discriminant, cases, declarations, in: scope)
        case .labeled(let label, let body):
            let completion = try execute(body, in: scope, labels: labels + [label])
            if case .breakTo(let target, let value) = completion, target == label {
                return .normal(value ?? .undefined)
            }
            return completion
        case .with(let object, let body):
            let inner = try withScope(evaluate(object, in: scope), in: scope)
            return completionValue(try execute(body, in: inner))
        default: preconditionFailure("statement classification changed")
        }
    }

    func withScope(_ value: JSValue, in scope: JSScope) throws -> JSScope {
        let inner = makeScope(parent: scope)
        inner.object = try toObject(value)
        inner.isWith = true
        return inner
    }

    /// `UpdateEmpty(completion, undefined)`.
    private func completionValue(_ completion: JSCompletion) -> JSCompletion {
        switch completion {
        case .normal(let value): return .normal(value ?? .undefined)
        case .breakTo(let label, let value): return .breakTo(label, value ?? .undefined)
        case .continueTo(let label, let value): return .continueTo(label, value ?? .undefined)
        case .returned: return completion
        }
    }

    /// Applies the completion of a loop body. `value` is the completion value of the loop so far.
    private func loopStep(_ completion: JSCompletion, _ labels: [JSString], _ value: inout JSValue)
        -> JSLoopStep
    {
        switch completion {
        case .normal(let result):
            if let result { value = result }
            return .proceed
        case .continueTo(let label, let result):
            if let result { value = result }
            if let label, !labels.contains(label) { return .exit(.continueTo(label, value)) }
            return .proceed
        case .breakTo(let label, let result):
            if let result { value = result }
            return .exit(label == nil ? .normal(value) : .breakTo(label, value))
        case .returned: return .exit(completion)
        }
    }

    /// Async function and generator bodies discard normal statement values but honor loop labels.
    func loopExit(_ result: Result<JSCompletion, Error>, labels: [JSString]) -> Result<JSCompletion, Error>? {
        guard case .success(let completion) = result else { return result }
        var value: JSValue = .undefined
        guard case .exit(let exit) = loopStep(completion, labels, &value) else { return nil }
        return .success(exit)
    }

    private func executeBlock(_ block: JSBlockNode, in scope: JSScope) throws -> JSCompletion {
        if block.declarations.isEmpty { return try executeStatements(block.statements, in: scope) }
        return try executeList(block.statements, in: blockScope(block, parent: scope))
    }

    func lexicalScope(_ declarations: JSDeclarations, in scope: JSScope) -> JSScope {
        guard !declarations.isEmpty else { return scope }
        let inner = makeScope(parent: scope)
        instantiate(declarations, in: inner)
        return inner
    }

    private func blockScope(_ block: JSBlockNode, parent scope: JSScope) throws -> JSScope {
        let inner = lexicalScope(block.declarations, in: scope)
        for node in block.declarations.functions where node.hoistsToVarScope {
            // Annex B.3.3: the function also becomes the value of the enclosing `var`.
            guard let name = node.name, let value = inner.bindings[name]?.value else { continue }
            let variables = varScope(of: scope)
            if let object = variables.object {
                _ = try set(object, name, value, receiver: .object(object))
            } else {
                variables.declare(name, value)
            }
        }
        return inner
    }

    /// A simple var resolves its binding before evaluating the initializer.
    /// A pattern instead consumes the initializer's value before resolving its targets.
    func declare(
        _ kind: JSVariableKind,
        _ declarator: JSVariableDeclarator,
        in scope: JSScope,
        value: () throws -> JSValue
    ) throws {
        if let pattern = declarator.pattern {
            try bind(
                pattern,
                to: value(),
                mode: JSBindingMode(kind),
                in: scope
            )
        } else if kind == .var {
            guard declarator.initializer != nil else { return }
            let holder = try lookup(declarator.name, in: scope)
            try writeBinding(declarator.name, value(), in: holder)
        } else {
            let initialValue = try value()
            if kind.isResource { try addDisposableResource(initialValue, kind: kind, in: scope) }
            scope.bindings[declarator.name] = JSScope.Binding(
                value: initialValue,
                mutable: kind == .let,
                lexical: true
            )
        }
    }

    func copyBindings(of scope: JSScope) -> JSScope {
        let copy = makeScope(parent: scope.parent)
        copy.bindings = scope.bindings
        return copy
    }

    private func executeFor(
        _ initializer: JSStatement?,
        _ test: JSExpression?,
        _ update: JSExpression?,
        _ body: JSStatement,
        _ perIteration: [JSLexicalName],
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        var loopScope = scope
        if !perIteration.isEmpty {
            loopScope = makeScope(parent: scope)
            instantiate(JSDeclarations(lexicals: perIteration), in: loopScope)
        }
        if let initializer, initializer.isResourceDeclaration {
            let result = Result {
                _ = try execute(initializer, in: loopScope)
                return try executeFor(nil, test, update, body, [], in: loopScope, labels: labels)
            }
            return try disposeResources(in: loopScope, after: result)
        }
        if let initializer { _ = try execute(initializer, in: loopScope) }
        // Each iteration gets a fresh copy of the loop's lexical bindings for closures to capture.
        if !perIteration.isEmpty { loopScope = copyBindings(of: loopScope) }
        var value: JSValue = .undefined
        while try test.map({ JSInterpreter.toBoolean(try evaluate($0, in: loopScope)) }) ?? true {
            if case .exit(let completion) = loopStep(try execute(body, in: loopScope), labels, &value) {
                return completion
            }
            if !perIteration.isEmpty { loopScope = copyBindings(of: loopScope) }
            if let update { _ = try evaluate(update, in: loopScope) }
        }
        return .normal(value)
    }

    private func executeForIn(
        _ kind: JSVariableKind?,
        _ target: JSPattern,
        _ objectExpression: JSExpression,
        _ body: JSStatement,
        isOf: Bool,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        let binding = JSIterationBinding(kind, target)
        let subject = try evaluate(objectExpression, in: binding.makeScope(self, in: scope))
        var value: JSValue = .undefined

        func iteration(_ item: JSValue) throws -> JSCompletion {
            let inner = try binding.bind(item, using: self, in: scope)
            guard binding.resource != nil else { return try execute(body, in: inner) }
            return try disposeResources(in: inner, after: Result { try execute(body, in: inner) })
        }

        let source = try JSIterationSource(subject, isOf: isOf, using: self)
        while let item = try source.next(using: self) {
            let result = Result { try iteration(item) }
            if let exit = try iterationExit(result, source, labels, &value) { return exit }
        }
        return .normal(value)
    }

    /// A normal completion or matching continue advances the iterator. All script
    /// exits close it, with an original throw taking precedence over a close error.
    func iterationExit(
        _ result: Result<JSCompletion, Error>,
        _ source: JSIterationSource,
        _ labels: [JSString],
        _ value: inout JSValue
    ) throws -> JSCompletion? {
        guard case .values(let record) = source else {
            if case .exit(let exit) = loopStep(try result.get(), labels, &value) { return exit }
            return nil
        }
        if case .failure(let abrupt as JSGeneratorReturn) = result {
            try iteratorClose(record)
            throw abrupt
        }
        let completion = try closingOnThrow(record) { try result.get() }
        guard case .exit(let exit) = loopStep(completion, labels, &value) else { return nil }
        try iteratorClose(record)
        return exit
    }

    private func executeTry(
        _ block: JSBlockNode,
        _ parameter: JSPattern?,
        _ handler: JSBlockNode?,
        _ finalizer: JSBlockNode?,
        in scope: JSScope
    ) throws -> JSCompletion {
        var completion = JSCompletion.normal(nil)
        var pending: Error?
        do {
            completion = try executeBlock(block, in: scope)
        } catch {
            // Exhausted budgets and host failures are not observable by the script.
            guard let thrown = catchValue(for: error) else { throw error }
            if let handler {
                let handlerScope = makeScope(parent: scope)
                do {
                    if let parameter {
                        handlerScope.isCatchParameter = parameter.isIdentifier
                        for name in parameter.boundNames {
                            handlerScope.bindings[name] = JSScope.Binding(
                                value: .undefined,
                                initialized: false
                            )
                        }
                        try bind(parameter, to: thrown, mode: .parameter, in: handlerScope)
                    }
                    completion = try executeBlock(handler, in: handlerScope)
                } catch { pending = error }
            } else {
                pending = error
            }
        }
        if let finalizer {
            if let pending, catchValue(for: pending) == nil { throw pending }
            let unwinding = sourceStack?.unwinding
            let final = try executeBlock(finalizer, in: scope)
            sourceStack?.unwinding = unwinding
            if case .normal = final {} else { return completionValue(final) }
        }
        if let pending { throw pending }
        return completionValue(completion)
    }

    private func executeSwitch(
        _ discriminant: JSExpression,
        _ cases: [JSSwitchCase],
        _ declarations: JSDeclarations,
        in scope: JSScope
    ) throws -> JSCompletion {
        let subject = try evaluate(discriminant, in: scope)
        let inner = lexicalScope(declarations, in: scope)
        var search = JSSwitchSearch(cases)
        while let test = search.nextTest() {
            if search.matches(try evaluate(test, in: inner), subject: subject) { break }
        }
        guard let start = search.start else { return .normal(.undefined) }
        var value: JSValue = .undefined
        for clause in cases[start...] {
            switch try executeStatements(clause.body, in: inner) {
            case .normal(let result): value = result ?? value
            case .breakTo(let label, let result):
                return label == nil ? .normal(result ?? value) : .breakTo(label, result ?? value)
            case .continueTo(let label, let result): return .continueTo(label, result ?? value)
            case .returned(let result): return .returned(result)
            }
        }
        return .normal(value)
    }

    // MARK: Expressions

    func evaluate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        try step()
        guard depth.expressions < JSInterpreter.maximumExpressionDepth else {
            throw JSError.range("expression nesting is too deep")
        }
        depth.expressions += 1
        defer { depth.expressions -= 1 }

        switch expression {
        case .literal, .identifier, .this, .class, .superMember, .superCall, .newTarget, .importMeta, .regExp:
            return try evaluateTerminal(expression, in: scope)
        case .privateMember, .optionalPrivateMember, .privateIn:
            return try evaluatePrivate(expression, in: scope)
        case .array, .object: return try evaluateListExpression(expression, in: scope)
        case .template: return try evaluateTemplate(expression, in: scope)
        case .taggedTemplate: return try evaluateTaggedTemplate(expression, in: scope)
        case .conditional, .binary, .sequence:
            return try evaluateControlExpression(expression, in: scope)
        case .function, .await, .yield, .yieldStar, .unary:
            return try evaluateFunctionExpression(expression, in: scope)
        case .assignment, .update, .destructure:
            return try evaluateAssignmentExpression(expression, in: scope)
        case .member, .optionalMember, .optionalChain:
            return try evaluateMemberExpression(expression, in: scope)
        case .optionalCall, .call, .new, .dynamicImport:
            return try evaluateCallExpression(expression, in: scope)
        case .spread: throw JSError.syntax("unexpected spread element")
        }
    }

    private func evaluateAssignmentExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue
    {
        switch expression {
        case .assignment(let target, let operation, let value):
            return try evaluateAssignment(target, operation, value, in: scope)
        case .update(let target, let delta, let prefix):
            return try evaluateUpdate(target, delta: delta, prefix: prefix, in: scope)
        case .destructure(let pattern, let source):
            let value = try evaluate(source, in: scope)
            try bind(pattern, to: value, mode: .assign, in: scope)
            return value
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateTerminal(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .literal(let value): return value
        case .identifier(let name): return try readIdentifier(name, in: scope)
        case .this: return try thisValue(in: scope)
        case .importMeta: return try importMeta(in: scope)
        case .class(let node): return try evaluateClass(node, in: scope)
        case .superMember(let key):
            let reference = try superReference(key, in: scope)
            return try getSuper(reference, try toPropertyKey(reference.key))
        case .superCall(let arguments): return try callSuper(arguments, in: scope)
        case .newTarget: return functionScope(of: scope)?.newTarget.map(JSValue.object) ?? .undefined
        case .regExp(let source, let program): return .object(makeRegExp(source: source, program: program))
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluatePrivate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .privateMember(let object, let name):
            return try privateGet(try evaluate(object, in: scope), try privateName(name, in: scope))
        case .optionalPrivateMember(let object, let name):
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return try privateGet(base, try privateName(name, in: scope))
        case .privateIn(let name, let object):
            return try hasPrivate(name, in: evaluate(object, in: scope), scope: scope)
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateTemplate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        guard case .template(let strings, let expressions) = expression else {
            preconditionFailure("expression classification changed")
        }
        var result = strings.first ?? ""
        for (index, expression) in expressions.enumerated() {
            try appendSubstitution(evaluate(expression, in: scope), suffix: strings[index + 1], to: &result)
        }
        return .string(result)
    }

    func appendSubstitution(_ value: JSValue, suffix: JSString, to result: inout JSString) throws {
        result = result + (try toJSString(value)) + suffix
        guard result.byteCount <= JSInterpreter.maximumStringLength else {
            throw JSError.range("invalid string length")
        }
    }

    private func evaluateTaggedTemplate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        guard case .taggedTemplate(let tag, let site, let expressions) = expression else {
            preconditionFailure("expression classification changed")
        }
        let (function, receiver) = try evaluateCallee(tag, in: scope)
        let strings = templateObject(for: site)
        let values = try expressions.map { try evaluate($0, in: scope) }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(tag)) is not a function")
        }
        return try call(function, this: receiver, [.object(strings)] + values)
    }

    private func evaluateControlExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .conditional(let condition, let consequent, let alternative):
            return JSInterpreter.toBoolean(try evaluate(condition, in: scope))
                ? try evaluate(consequent, in: scope) : try evaluate(alternative, in: scope)
        case .binary(let left, let operation, let right):
            let leftValue = try evaluate(left, in: scope)
            switch operation {
            case "&&": return JSInterpreter.toBoolean(leftValue) ? try evaluate(right, in: scope) : leftValue
            case "||": return JSInterpreter.toBoolean(leftValue) ? leftValue : try evaluate(right, in: scope)
            case "??": return JSInterpreter.isNullish(leftValue) ? try evaluate(right, in: scope) : leftValue
            default: return try applyBinary(operation, leftValue, try evaluate(right, in: scope))
            }
        case .sequence(let expressions):
            var value: JSValue = .undefined
            for expression in expressions { value = try evaluate(expression, in: scope) }
            return value
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateFunctionExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .function(let node): return .object(makeFunction(node, scope: scope))
        case .await: throw JSError.syntax("await outside an async function")
        case .yield, .yieldStar: throw JSError.syntax("yield outside a generator function")
        case .unary(let operation, let operand): return try evaluateUnary(operation, operand, in: scope)
        default: preconditionFailure("expression classification changed")
        }
    }

    func dynamicImport(
        _ specifier: JSValue,
        options: JSValue?,
        in scope: JSScope
    ) throws -> JSValue {
        let capability = newPromiseCapability()
        do {
            let requested = try toString(specifier)
            if options != nil {
                throw JSError.type("dynamic import options are not supported")
            }
            guard let handler = dynamicImportHandler else {
                throw JSError.type("dynamic import is not supported by this host")
            }
            try resolvePromise(
                capability.promise,
                with: handler(
                    JSDynamicImportRequest(specifier: requested, referrer: dynamicImportReferrer(in: scope))
                )
            )
        } catch {
            let reason =
                catchValue(for: error)
                ?? .object(makeError("TypeError", "dynamic import failed: \(error)"))
            try rejectPromise(capability.promise, reason: reason)
        }
        return .object(capability.promise)
    }

    private func evaluateMemberExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            return try getValue(base, try propertyKey(keyValue, of: base))
        case .optionalMember(let object, let key):
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return try getValue(base, try toPropertyKey(try evaluate(key, in: scope)))
        case .optionalChain(let chain):
            do { return try evaluate(chain, in: scope) } catch is JSOptionalChainExit { return .undefined }
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateCallExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .dynamicImport(let specifier, let options):
            return try dynamicImport(
                try evaluate(specifier, in: scope),
                options: try options.map { try evaluate($0, in: scope) },
                in: scope
            )
        case .optionalCall(let callee, let arguments, let position):
            return try at(position) {
                let (function, receiver) = try evaluateCallee(callee, in: scope)
                if JSInterpreter.isNullish(function) { throw JSOptionalChainExit() }
                return try call(function, this: receiver, try evaluateList(arguments, in: scope))
            }
        case .call(let callee, let arguments, let position):
            return try at(position) {
                let (function, receiver) = try evaluateCallee(callee, in: scope)
                let values = try evaluateList(arguments, in: scope)
                return try invoke(callee, function: function, this: receiver, arguments: values, in: scope)
            }
        case .new(let callee, let arguments):
            let constructor = try evaluate(callee, in: scope)
            let values = try evaluateList(arguments, in: scope)
            return try construct(callee, constructor: constructor, arguments: values)
        default: preconditionFailure("expression classification changed")
        }
    }

    func construct(_ callee: JSExpression, constructor: JSValue, arguments: [JSValue]) throws -> JSValue {
        guard case .object(let object) = constructor, JSInterpreter.isConstructor(object) else {
            throw JSError.type("\(JSInterpreter.describe(callee)) is not a constructor")
        }
        return try construct(object, arguments)
    }

    func invoke(
        _ callee: JSExpression,
        function: JSValue,
        this receiver: JSValue,
        arguments values: [JSValue],
        in scope: JSScope
    ) throws -> JSValue {
        if case .identifier("eval") = callee, case .object(let object) = function, object === evalFunction {
            return try performEval(values.at(0), callerScope: scope)
        }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(callee)) is not a function")
        }
        return try call(function, this: receiver, values)
    }

    /// `GetTemplateObject`: the frozen strings array of a tagged template, created once per site.
    private func templateObject(for site: JSTemplateSite) -> JSObject {
        if let object = site.object { return object }
        let strings = makeArray(site.cooked.map { $0.map(JSValue.string) ?? .undefined })
        let raw = makeArray(site.raw.map(JSValue.string))
        for array in [raw, strings] {
            array.sparsify(from: 0)
            for key in array.storage.keys {
                array.storage[key]?.writable = false
                array.storage[key]?.configurable = false
            }
            array.lengthWritable = false
            array.extensible = false
        }
        strings.defineOwn("raw", .constant(.object(raw)))
        site.object = strings
        return strings
    }

    static func isNullish(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: true
        default: false
        }
    }

    /// A short source-like name for diagnostics.
    private static func describe(_ expression: JSExpression) -> String {
        switch expression {
        case .identifier(let name): return name
        case .member(let object, .literal(.string(let name))): return "\(describe(object)).\(name)"
        case .this: return "this"
        default: return "value"
        }
    }

    /// Converts a member key after checking that the base can have properties.
    func propertyKey(_ key: JSValue, of base: JSValue) throws -> JSPropertyKey {
        if JSInterpreter.isNullish(base) {
            let name = (try? toPropertyKey(key))?.description ?? "?"
            throw JSError.type("cannot read property '\(name)' of \(base.description)")
        }
        return try toPropertyKey(key)
    }

    /// Evaluates the callee of a call and the `this` value its reference provides.
    func evaluateCallee(_ callee: JSExpression, in scope: JSScope) throws -> (JSValue, JSValue) {
        switch callee {
        case .member(let object, let key):
            try step()
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            return (try getValue(base, try propertyKey(keyValue, of: base)), base)
        case .privateMember(let object, let name):
            try step()
            let base = try evaluate(object, in: scope)
            return (try privateGet(base, try privateName(name, in: scope)), base)
        case .optionalPrivateMember(let object, let name):
            try step()
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return (try privateGet(base, try privateName(name, in: scope)), base)
        case .superMember(let key):
            try step()
            let reference = try superReference(key, in: scope)
            return (try getSuper(reference, try toPropertyKey(reference.key)), reference.receiver)
        case .optionalMember(let object, let key):
            try step()
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return (try getValue(base, try toPropertyKey(try evaluate(key, in: scope))), base)
        case .identifier(let name):
            try step()
            guard let holder = try lookup(name, in: scope) else {
                throw JSError.reference("'\(name)' is not defined")
            }
            let value = try readBinding(name, in: holder)
            if holder.isWith, let object = holder.object { return (value, .object(object)) }
            return (value, .undefined)
        case .optionalChain(let chain):
            // A parenthesized optional chain still provides the `this` value of its last member access.
            do { return try evaluateCallee(chain, in: scope) } catch is JSOptionalChainExit {
                return (.undefined, .undefined)
            }
        default: return (try evaluate(callee, in: scope), .undefined)
        }
    }

    private func evaluateUnary(_ operation: String, _ operand: JSExpression, in scope: JSScope) throws
        -> JSValue
    {
        switch operation {
        case "typeof":
            if case .identifier(let name) = operand, try lookup(name, in: scope) == nil {
                return .string("undefined")
            }
            return .string(JSInterpreter.typeName(of: try evaluate(operand, in: scope)))
        case "delete": return .boolean(try evaluateDelete(operand, in: scope))
        default: break
        }
        let value = try evaluate(operand, in: scope)
        switch operation {
        case "!": return .boolean(!JSInterpreter.toBoolean(value))
        case "+": return .number(try toNumber(value))
        case "-", "~":
            let numeric = try toNumeric(value)
            if case .bigInt(let integer) = numeric {
                return .bigInt(operation == "-" ? -integer : try (-integer).adding(-.one))
            }
            if operation == "-" { return .number(-(try toNumber(numeric))) }
            return .number(Double(~(try toInt32(numeric))))
        case "void": return .undefined
        default: throw JSError.syntax("unsupported unary operator '\(operation)'")
        }
    }

    func deleteMember(_ base: JSValue, _ key: JSValue) throws -> Bool {
        let name = try propertyKey(key, of: base)
        let deleted = try deleteProperty(try toObject(base), name)
        if !deleted, strict { throw JSError.type("cannot delete property '\(name)'") }
        return deleted
    }

    private func evaluateDelete(_ operand: JSExpression, in scope: JSScope) throws -> Bool {
        switch operand {
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            return try deleteMember(base, keyValue)
        case .superMember(let key):
            _ = try thisValue(in: scope)
            _ = try evaluate(key, in: scope)
            throw JSError.reference("a 'super' property cannot be deleted")
        case .identifier(let name):
            guard let holder = try lookup(name, in: scope) else { return true }
            guard let object = holder.object else {
                guard holder.bindings[name]?.deletable == true else { return false }
                holder.bindings[name] = nil
                return true
            }
            return try deleteProperty(object, name)
        default:
            _ = try evaluate(operand, in: scope)
            return true
        }
    }

    func assignmentReference(_ target: JSExpression, in scope: JSScope) throws -> JSReference {
        switch target {
        case .identifier(let name): return .binding(name, try lookup(name, in: scope))
        case .member(let object, let key):
            return .property(try evaluate(object, in: scope), try evaluate(key, in: scope))
        case .privateMember(let object, let name):
            return .privateProperty(try evaluate(object, in: scope), try privateName(name, in: scope))
        case .superMember(let key):
            return .superProperty(try superReference(key, in: scope))
        default:
            // Only a call expression in sloppy code reaches this point.
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
        }
    }

    enum AssignmentStep {
        case shortCircuit(JSValue)
        /// Only arithmetic and bitwise assignments combine the previous value with the right side.
        case evaluate(previous: JSValue?)
    }

    func prepareAssignment(_ reference: inout JSReference, _ operation: String) throws -> AssignmentStep {
        if operation == "=" { return .evaluate(previous: nil) }
        let existing = try reference.read(using: self)
        let assign: Bool
        switch operation {
        case "&&=": assign = JSInterpreter.toBoolean(existing)
        case "||=": assign = !JSInterpreter.toBoolean(existing)
        case "??=": assign = JSInterpreter.isNullish(existing)
        default: return .evaluate(previous: existing)
        }
        return assign ? .evaluate(previous: nil) : .shortCircuit(existing)
    }

    func finishAssignment(
        _ reference: JSReference,
        _ operation: String,
        previous: JSValue?,
        right: JSValue
    ) throws -> JSValue {
        let value = try previous.map { try applyBinary(String(operation.dropLast()), $0, right) } ?? right
        try reference.write(value, using: self)
        return value
    }

    func evaluateAssignment(
        _ target: JSExpression,
        _ operation: String,
        _ expression: JSExpression,
        in scope: JSScope
    ) throws -> JSValue {
        var reference = try assignmentReference(target, in: scope)
        switch try prepareAssignment(&reference, operation) {
        case .shortCircuit(let value): return value
        case .evaluate(let previous):
            return try finishAssignment(
                reference,
                operation,
                previous: previous,
                right: evaluate(expression, in: scope)
            )
        }
    }

    private func evaluateUpdate(
        _ target: JSExpression,
        delta: Double,
        prefix: Bool,
        in scope: JSScope
    ) throws -> JSValue {
        func update(_ value: JSValue, store: (JSValue) throws -> Void) throws -> JSValue {
            let old = try toNumeric(value)
            let new: JSValue
            if case .bigInt(let integer) = old {
                new = .bigInt(try integer.adding(delta > 0 ? .one : -.one))
            } else {
                new = .number(try toNumber(old) + delta)
            }
            try store(new)
            return prefix ? new : old
        }
        switch target {
        case .identifier(let name):
            guard let holder = try lookup(name, in: scope) else {
                throw JSError.reference("'\(name)' is not defined")
            }
            return try update(readBinding(name, in: holder)) { try writeBinding(name, $0, in: holder) }
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            let name = try propertyKey(keyValue, of: base)
            return try update(getValue(base, name)) { try put(base, name, $0) }
        case .privateMember(let object, let name):
            let base = try evaluate(object, in: scope)
            let key = try privateName(name, in: scope)
            return try update(privateGet(base, key)) { try privateSet(base, key, $0) }
        case .superMember(let key):
            let reference = try superReference(key, in: scope)
            let name = try toPropertyKey(reference.key)
            return try update(getSuper(reference, name)) { try putSuper(reference, name, $0) }
        default:
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
        }
    }
}
