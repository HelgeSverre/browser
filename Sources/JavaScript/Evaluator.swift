import Foundation

/// The completion record of a statement. A JavaScript `throw` travels as a Swift error instead.
enum JSCompletion {
    case normal(JSValue?)
    case breakTo(String?, JSValue?)
    case continueTo(String?, JSValue?)
    case returned(JSValue)
}

/// Raised inside an optional chain when its base is `undefined` or `null`.
struct JSOptionalChainExit: Error {}

private enum JSLoopStep {
    case proceed
    case exit(JSCompletion)
}

/// The right-hand side of a for-in/of loop sees uninitialized lexical names.
/// Each iteration binds the same pattern in a fresh environment.
struct JSIterationBinding {
    private let target: JSPattern
    private let mode: JSBindingMode
    private let names: [String]

    init(_ kind: JSVariableKind?, _ target: JSPattern) {
        self.target = target
        if kind == .let || kind == .const {
            mode = .lexical(mutable: kind == .let)
            names = target.boundNames
        } else {
            mode = kind == .var ? .variable : .assign
            names = []
        }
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
        try interpreter.bind(target, to: item, mode: mode, in: scope)
        return scope
    }
}

extension JSInterpreter {
    // MARK: Statements

    func executeList(_ statements: [JSStatement], in scope: JSScope) throws -> JSCompletion {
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

    func execute(_ statement: JSStatement, in scope: JSScope, labels: [String] = []) throws -> JSCompletion {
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
        labels: [String]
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
            try declare(kind, declarators, in: scope)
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
        labels: [String]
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
        case .forIn(let kind, let target, let object, let body, let isOf):
            return try executeForIn(kind, target, object, body, isOf: isOf, in: scope, labels: labels)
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
            let target = try toObject(try evaluate(object, in: scope))
            let inner = makeScope(parent: scope)
            inner.object = target
            inner.isWith = true
            return completionValue(try execute(body, in: inner))
        default: preconditionFailure("statement classification changed")
        }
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
    private func loopStep(_ completion: JSCompletion, _ labels: [String], _ value: inout JSValue)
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

    private func executeBlock(_ block: JSBlockNode, in scope: JSScope) throws -> JSCompletion {
        try executeList(block.statements, in: blockScope(block, parent: scope))
    }

    private func blockScope(_ block: JSBlockNode, parent scope: JSScope) throws -> JSScope {
        guard !block.declarations.isEmpty else { return scope }
        let inner = makeScope(parent: scope)
        instantiate(block.declarations, in: inner)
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

    private func declare(_ kind: JSVariableKind, _ declarators: [JSVariableDeclarator], in scope: JSScope)
        throws
    {
        for declarator in declarators {
            if let pattern = declarator.pattern {
                let value = try declarator.initializer.map { try evaluate($0, in: scope) } ?? .undefined
                try bind(
                    pattern,
                    to: value,
                    mode: kind == .var ? .variable : .lexical(mutable: kind == .let),
                    in: scope
                )
                continue
            }
            switch kind {
            case .var:
                guard let initializer = declarator.initializer else { continue }
                let holder = try lookup(declarator.name, in: scope)
                let value = try evaluate(initializer, in: scope)
                try writeBinding(declarator.name, value, in: holder)
            case .let, .const:
                let value = try declarator.initializer.map { try evaluate($0, in: scope) } ?? .undefined
                scope.bindings[declarator.name] = JSScope.Binding(
                    value: value,
                    mutable: kind == .let,
                    lexical: true
                )
            }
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
        labels: [String]
    ) throws -> JSCompletion {
        var loopScope = scope
        if !perIteration.isEmpty {
            loopScope = makeScope(parent: scope)
            instantiate(JSDeclarations(lexicals: perIteration), in: loopScope)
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
        labels: [String]
    ) throws -> JSCompletion {
        let binding = JSIterationBinding(kind, target)
        let subject = try evaluate(objectExpression, in: binding.makeScope(self, in: scope))
        var value: JSValue = .undefined

        func iteration(_ item: JSValue) throws -> JSCompletion {
            try execute(body, in: binding.bind(item, using: self, in: scope))
        }

        if isOf {
            let record = try getIterator(subject)
            while let item = try iteratorStep(record) {
                let result = Result { try iteration(item) }
                if let exit = try forOfExit(result, record, labels, &value) { return exit }
            }
            return .normal(value)
        }

        if JSInterpreter.isNullish(subject) { return .normal(.undefined) }
        var visited: Set<String> = []
        var current: JSObject? = try toObject(subject)
        while let holder = current {
            for key in try ownStringKeys(holder) {
                try step()
                // A key is visited once, and only if it still exists when its turn comes.
                guard let property = try getOwnProperty(holder, .string(key)),
                    visited.insert(key).inserted, property.enumerable
                else { continue }
                if case .exit(let exit) = loopStep(try iteration(.string(key)), labels, &value) {
                    return exit
                }
            }
            current = try getPrototypeOf(holder)
        }
        return .normal(value)
    }

    /// A normal completion or matching continue advances the iterator. All script
    /// exits close it, with an original throw taking precedence over a close error.
    func forOfExit(
        _ result: Result<JSCompletion, Error>,
        _ record: JSIteratorRecord,
        _ labels: [String],
        _ value: inout JSValue
    ) throws -> JSCompletion? {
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
        var inner = scope
        if !declarations.isEmpty {
            inner = makeScope(parent: scope)
            instantiate(declarations, in: inner)
        }
        var start = cases.firstIndex { $0.test == nil }
        for (index, clause) in cases.enumerated() {
            guard let test = clause.test else { continue }
            if JSInterpreter.isStrictlyEqual(subject, try evaluate(test, in: inner)) {
                start = index
                break
            }
        }
        guard let start else { return .normal(.undefined) }
        var value: JSValue = .undefined
        for clause in cases[start...] {
            switch try executeList(clause.body, in: inner) {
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
        case .array(let elements): return try evaluateArray(elements, in: scope)
        case .object(let properties): return try evaluateObject(properties, in: scope)
        case .template: return try evaluateTemplate(expression, in: scope)
        case .taggedTemplate: return try evaluateTaggedTemplate(expression, in: scope)
        case .conditional, .binary, .sequence:
            return try evaluateControlExpression(expression, in: scope)
        case .function, .await, .yield, .unary:
            return try evaluateFunctionExpression(expression, in: scope)
        case .dynamicImport(let specifier, let options):
            return try dynamicImport(
                try evaluate(specifier, in: scope),
                options: try options.map { try evaluate($0, in: scope) },
                in: scope
            )
        case .assignment(let target, let operation, let value):
            return try evaluateAssignment(target, operation, value, in: scope)
        case .update(let target, let delta, let prefix):
            return try evaluateUpdate(target, delta: delta, prefix: prefix, in: scope)
        case .member, .optionalMember, .optionalChain:
            return try evaluateMemberExpression(expression, in: scope)
        case .optionalCall, .call, .new:
            return try evaluateCallExpression(expression, in: scope)
        case .spread: throw JSError.syntax("unexpected spread element")
        case .destructure(let pattern, let source):
            let value = try evaluate(source, in: scope)
            try bind(pattern, to: value, mode: .assign, in: scope)
            return value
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
            result += try toString(try evaluate(expression, in: scope))
            result += strings[index + 1]
            guard result.utf8.count <= JSInterpreter.maximumStringLength else {
                throw JSError.range("invalid string length")
            }
        }
        return .string(result)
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
        case .yield: throw JSError.syntax("yield outside a generator function")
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
                if case .identifier("eval") = callee, case .object(let object) = function,
                    object === evalFunction
                {
                    return try performEval(values.at(0), callerScope: scope)
                }
                guard JSInterpreter.isCallable(function) else {
                    throw JSError.type("\(JSInterpreter.describe(callee)) is not a function")
                }
                return try call(function, this: receiver, values)
            }
        case .new(let callee, let arguments):
            let constructor = try evaluate(callee, in: scope)
            let values = try evaluateList(arguments, in: scope)
            guard case .object(let object) = constructor, JSInterpreter.isConstructor(object) else {
                throw JSError.type("\(JSInterpreter.describe(callee)) is not a constructor")
            }
            return try construct(object, values)
        default: preconditionFailure("expression classification changed")
        }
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
    private func evaluateCallee(_ callee: JSExpression, in scope: JSScope) throws -> (JSValue, JSValue) {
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

    private func evaluateArray(_ elements: [JSExpression?], in scope: JSScope) throws -> JSValue {
        let array = makeArray()
        var index = 0
        for element in elements {
            guard let element else {
                index += 1
                continue
            }
            if case .spread(let iterable) = element {
                for value in try iterate(try evaluate(iterable, in: scope)) {
                    array.defineOwn(String(index), JSProperty(slot: .data(value)))
                    index += 1
                }
            } else {
                array.defineOwn(String(index), JSProperty(slot: .data(try evaluate(element, in: scope))))
                index += 1
            }
        }
        array.arrayLength = index
        return .object(array)
    }

    private func evaluateObject(_ properties: [JSPropertyNode], in scope: JSScope) throws -> JSValue {
        let object = makeObject()
        for property in properties {
            if property.kind == .spread {
                try copyDataProperties(from: try evaluate(property.value, in: scope), to: object)
                continue
            }
            let key: JSPropertyKey
            var isComputed = false
            switch property.key {
            case .fixed(let name): key = .string(name)
            case .computed(let expression):
                key = try toPropertyKey(try evaluate(expression, in: scope))
                isComputed = true
            }
            let value = try evaluate(property.value, in: scope)
            if case .function(let node) = property.value, node.isMethod, case .object(let function) = value {
                function.homeObject = object
            }
            if isComputed, case .object(let function) = value, case .user(let node, _) = function.callable,
                node.name == nil, case .function = property.value
            {
                // `SetFunctionName` for a key that is only known when the literal is evaluated.
                let prefix = property.kind == .getter ? "get " : property.kind == .setter ? "set " : ""
                function.defineOwn(
                    "name",
                    JSProperty(
                        slot: .data(.string(prefix + key.functionName)),
                        writable: false,
                        enumerable: false
                    )
                )
            }
            switch property.kind {
            case .value: object.defineOwn(key, JSProperty(slot: .data(value)))
            case .prototype:
                switch value {
                case .object(let prototype): object.prototype = prototype
                case .null: object.prototype = nil
                default: break
                }
            case .spread: break
            case .getter, .setter:
                guard case .object(let function) = value else { continue }
                var getter: JSObject?
                var setter: JSObject?
                if case .accessor(let existingGetter, let existingSetter) = object.ownProperty(key)?.slot {
                    (getter, setter) = (existingGetter, existingSetter)
                }
                if property.kind == .getter { getter = function } else { setter = function }
                object.defineOwn(
                    key,
                    JSProperty(slot: .accessor(getter: getter, setter: setter), writable: false)
                )
            }
        }
        return .object(object)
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

    private func evaluateDelete(_ operand: JSExpression, in scope: JSScope) throws -> Bool {
        switch operand {
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            let name = try propertyKey(keyValue, of: base)
            let deleted = try deleteProperty(try toObject(base), name)
            if !deleted, strict { throw JSError.type("cannot delete property '\(name)'") }
            return deleted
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

    /// Computes the value a compound assignment stores, or nil when a logical assignment short-circuits.
    private func combine(
        _ existing: JSValue,
        _ operation: String,
        _ expression: JSExpression,
        in scope: JSScope
    ) throws -> JSValue? {
        switch operation {
        case "&&=": return JSInterpreter.toBoolean(existing) ? try evaluate(expression, in: scope) : nil
        case "||=": return JSInterpreter.toBoolean(existing) ? nil : try evaluate(expression, in: scope)
        case "??=": return JSInterpreter.isNullish(existing) ? try evaluate(expression, in: scope) : nil
        default:
            return try applyBinary(
                String(operation.dropLast()),
                existing,
                try evaluate(expression, in: scope)
            )
        }
    }

    func evaluateAssignment(
        _ target: JSExpression,
        _ operation: String,
        _ expression: JSExpression,
        in scope: JSScope
    ) throws -> JSValue {
        switch target {
        case .identifier(let name):
            let holder = try lookup(name, in: scope)
            if operation == "=" {
                let value = try evaluate(expression, in: scope)
                try writeBinding(name, value, in: holder)
                return value
            }
            guard let holder else { throw JSError.reference("'\(name)' is not defined") }
            let existing = try readBinding(name, in: holder)
            guard let value = try combine(existing, operation, expression, in: scope) else { return existing }
            try writeBinding(name, value, in: holder)
            return value
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            if operation == "=" {
                let value = try evaluate(expression, in: scope)
                try put(base, try propertyKey(keyValue, of: base), value)
                return value
            }
            let name = try propertyKey(keyValue, of: base)
            let existing = try getValue(base, name)
            guard let value = try combine(existing, operation, expression, in: scope) else { return existing }
            try put(base, name, value)
            return value
        case .privateMember(let object, let name):
            let base = try evaluate(object, in: scope)
            let key = try privateName(name, in: scope)
            if operation == "=" {
                let value = try evaluate(expression, in: scope)
                try privateSet(base, key, value)
                return value
            }
            let existing = try privateGet(base, key)
            guard let value = try combine(existing, operation, expression, in: scope) else { return existing }
            try privateSet(base, key, value)
            return value
        case .superMember(let key):
            let reference = try superReference(key, in: scope)
            if operation == "=" {
                let value = try evaluate(expression, in: scope)
                try putSuper(reference, try toPropertyKey(reference.key), value)
                return value
            }
            let name = try toPropertyKey(reference.key)
            let existing = try getSuper(reference, name)
            guard let value = try combine(existing, operation, expression, in: scope) else { return existing }
            try putSuper(reference, name, value)
            return value
        default:
            // Only a call expression in sloppy code reaches this point.
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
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
