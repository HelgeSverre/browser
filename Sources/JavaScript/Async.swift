import Foundation

/// Drives an async or generator body through Promise reactions or iterator resumes.
final class JSAsyncExecution {
    private enum AssignmentReference {
        case binding(String, JSScope?)
        case property(JSValue, JSPropertyKey)
    }

    // Async jobs own their interpreter. A generator can only resume through its
    // originating interpreter, so a suspended iterator need not keep it alive.
    private unowned let interpreter: JSInterpreter
    private let asyncOwner: JSInterpreter?
    private let statements: [JSStatement]
    private let scope: JSScope

    /// Nested blocks can resume the same async call. A host failure must
    /// escape the current entry point, never become a catchable rejection.
    private final class AsyncCall {
        let promise: JSObject
        let functionName: String?
        var completed = false
        var failure: Error?

        init(_ promise: JSObject, functionName: String?) {
            self.promise = promise
            self.functionName = functionName
        }
    }

    private let call: AsyncCall?
    private let strict: Bool
    private weak var generator: JSGeneratorExecution?
    private let parent: JSAsyncExecution?
    private var index = 0

    init(
        interpreter: JSInterpreter,
        statements: [JSStatement],
        scope: JSScope,
        capability: JSPromiseCapability? = nil,
        strict: Bool,
        generator: JSGeneratorExecution? = nil,
        parent: JSAsyncExecution? = nil
    ) {
        self.interpreter = interpreter
        self.asyncOwner = generator == nil ? interpreter : nil
        self.statements = statements
        self.scope = scope
        self.call =
            parent?.call
            ?? capability.map {
                AsyncCall($0.promise, functionName: interpreter.sourceStack?.current.functionName)
            }
        self.strict = strict
        self.generator = generator
        self.parent = generator == nil ? nil : parent
    }

    /// The suspended iterator owns this chain of frames. Report each frame's
    /// stored scope once. Other values captured by continuations stay pinned.
    func visitGeneratorScopes(_ graph: inout JSReferenceGraph) {
        var frame: JSAsyncExecution? = self
        while let current = frame {
            graph.visit(current.scope)
            frame = current.parent
        }
    }

    func start() throws {
        run(finish)
        if let failure = call?.failure { throw failure }
    }

    func startGenerator(_ completion: @escaping (Result<JSCompletion, Error>) -> Void) { run(completion) }

    private func finish(_ result: Result<JSCompletion, Error>) {
        guard let call, !call.completed else { return }
        call.completed = true
        do {
            let value: JSValue
            switch try result.get() {
            case .returned(let result): value = result
            case .normal: value = .undefined
            default: throw JSError.syntax("abrupt async control flow")
            }
            try interpreter.resolvePromise(call.promise, with: value)
        } catch {
            guard let reason = interpreter.catchValue(for: error) else {
                call.failure = error
                return
            }
            do {
                try interpreter.rejectPromise(call.promise, reason: reason)
            } catch {
                call.failure = error
            }
        }
    }

    private func execute(
        _ statement: JSStatement,
        labels: [String] = [],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        if !Self.containsSuspension(statement) {
            completion(Result { try executeSynchronously(statement) })
            return
        }
        if case .located(_, let body) = statement {
            execute(body, labels: labels, completion: completion)
            return
        }
        do {
            try interpreter.step()
        } catch {
            completion(.failure(error))
            return
        }
        switch statement {
        case .expression(let expression):
            evaluate(expression) { completion($0.map { .normal($0) }) }
        case .return(let expression):
            guard let expression else {
                completion(.success(.returned(.undefined)))
                return
            }
            evaluate(expression) { completion($0.map(JSCompletion.returned)) }
        case .throw(let expression):
            evaluate(expression) { result in
                completion(result.flatMap { .failure(JSThrow(value: $0)) })
            }
        case .variable(let kind, let declarators):
            executeDeclarations(kind, declarators, completion: completion)
        case .block(let block):
            executeBlock(block, in: scope, completion: completion)
        case .if(let condition, let consequent, let alternative):
            evaluate(condition) { result in
                switch result {
                case .success(let value):
                    if JSInterpreter.toBoolean(value) {
                        self.execute(consequent, completion: completion)
                    } else if let alternative {
                        self.execute(alternative, completion: completion)
                    } else {
                        completion(.success(.normal(.undefined)))
                    }
                case .failure(let error): completion(.failure(error))
                }
            }
        case .try(let block, let parameter, let handler, let finalizer):
            executeTry(
                block,
                parameter: parameter,
                handler: handler,
                finalizer: finalizer,
                completion: completion
            )
        case .while(let condition, let body):
            executeWhile(condition, body: body, completion: completion)
        case .doWhile(let body, let condition):
            executeDoWhile(body, condition: condition, completion: completion)
        case .for(let initializer, let test, let update, let body, let perIteration):
            executeFor(
                initializer,
                test: test,
                update: update,
                body: body,
                perIteration: perIteration,
                completion: completion
            )
        case .forIn(let kind, let target, let subject, let body, true):
            executeForOf(
                JSIterationBinding(kind, target),
                subject: subject,
                body: body,
                labels: labels,
                completion: completion
            )
        case .labeled(let label, let body):
            execute(body, labels: labels + [label]) { result in
                if case .success(.breakTo(let target, let value)) = result, target == label {
                    completion(.success(.normal(value ?? .undefined)))
                } else {
                    completion(result)
                }
            }
        default:
            completion(.failure(JSError.syntax("await in this statement is not yet supported")))
        }
    }

    private func executeBlock(
        _ block: JSBlockNode,
        in parent: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let blockScope: JSScope
        if block.declarations.isEmpty {
            blockScope = parent
        } else {
            blockScope = interpreter.makeScope(parent: parent)
            interpreter.instantiate(block.declarations, in: blockScope)
        }
        run(block.statements, in: blockScope, completion: completion)
    }

    private func executeTry(
        _ block: JSBlockNode,
        parameter: JSPattern?,
        handler: JSBlockNode?,
        finalizer: JSBlockNode?,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        executeBlock(block, in: scope) { result in
            self.executeCatch(
                result,
                parameter: parameter,
                handler: handler,
                finalizer: finalizer,
                completion: completion
            )
        }
    }

    private func executeCatch(
        _ protected: Result<JSCompletion, Error>,
        parameter: JSPattern?,
        handler: JSBlockNode?,
        finalizer: JSBlockNode?,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        guard case .failure(let error) = protected else {
            executeFinally(finalizer, after: protected, completion: completion)
            return
        }
        if error is JSGeneratorReturn {
            executeFinally(finalizer, after: protected, completion: completion)
            return
        }
        guard let thrown = interpreter.catchValue(for: error) else {
            completion(protected)
            return
        }
        guard let handler else {
            executeFinally(finalizer, after: protected, completion: completion)
            return
        }

        let handlerScope = interpreter.makeScope(parent: scope)
        do {
            if let parameter {
                handlerScope.isCatchParameter = parameter.isIdentifier
                for name in parameter.boundNames {
                    handlerScope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false)
                }
                try interpreter.bind(parameter, to: thrown, mode: .parameter, in: handlerScope)
            }
            executeBlock(handler, in: handlerScope) { result in
                self.executeFinally(finalizer, after: result, completion: completion)
            }
        } catch {
            executeFinally(finalizer, after: .failure(error), completion: completion)
        }
    }

    private func executeFinally(
        _ finalizer: JSBlockNode?,
        after prior: Result<JSCompletion, Error>,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        guard let finalizer else {
            completion(prior)
            return
        }
        executeBlock(finalizer, in: scope) { result in
            switch result {
            case .success(.normal): completion(prior)
            case .success, .failure: completion(result)
            }
        }
    }

    private func executeWhile(
        _ condition: JSExpression,
        body: JSStatement,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        func resumeAfterBody(_ result: Result<JSCompletion, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(.normal), .success(.continueTo(nil, _)): drive()
            case .success(.breakTo(nil, let value)): completion(.success(.normal(value)))
            case .success: completion(result)
            }
        }

        func resumeAfterTest(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                guard JSInterpreter.toBoolean(value) else {
                    completion(.success(.normal(.undefined)))
                    return
                }
                if let result = immediate(
                    { self.run([body], in: self.scope, completion: $0) },
                    afterSuspension: resumeAfterBody
                ) {
                    resumeAfterBody(result)
                }
            }
        }

        func drive() {
            while true {
                guard
                    let test = immediate(
                        { self.evaluate(condition, completion: $0) },
                        afterSuspension: resumeAfterTest
                    )
                else {
                    return
                }
                switch test {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    guard JSInterpreter.toBoolean(value) else {
                        completion(.success(.normal(.undefined)))
                        return
                    }
                }
                guard
                    let result = immediate(
                        { self.run([body], in: self.scope, completion: $0) },
                        afterSuspension: resumeAfterBody
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(.normal), .success(.continueTo(nil, _)):
                    continue
                case .success(.breakTo(nil, let value)):
                    completion(.success(.normal(value)))
                    return
                case .success:
                    completion(result)
                    return
                }
            }
        }
        drive()
    }

    private func executeDoWhile(
        _ body: JSStatement,
        condition: JSExpression,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        func resumeAfterTest(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                if JSInterpreter.toBoolean(value) {
                    drive()
                } else {
                    completion(.success(.normal(.undefined)))
                }
            }
        }

        func resumeAfterBody(_ result: Result<JSCompletion, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(.breakTo(nil, let value)): completion(.success(.normal(value)))
            case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                completion(result)
            case .success:
                if let test = immediate(
                    { self.evaluate(condition, completion: $0) },
                    afterSuspension: resumeAfterTest
                ) {
                    resumeAfterTest(test)
                }
            }
        }

        func drive() {
            while true {
                guard
                    let bodyResult = immediate(
                        { self.run([body], in: self.scope, completion: $0) },
                        afterSuspension: resumeAfterBody
                    )
                else {
                    return
                }
                switch bodyResult {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(.breakTo(nil, let value)):
                    completion(.success(.normal(value)))
                    return
                case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                    completion(bodyResult)
                    return
                case .success:
                    break
                }
                guard
                    let test = immediate(
                        { self.evaluate(condition, completion: $0) },
                        afterSuspension: resumeAfterTest
                    )
                else {
                    return
                }
                switch test {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    if JSInterpreter.toBoolean(value) { continue }
                    completion(.success(.normal(.undefined)))
                    return
                }
            }
        }
        drive()
    }

    private func executeForOf(
        _ binding: JSIterationBinding,
        subject: JSExpression,
        body: JSStatement,
        labels: [String],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let head = nestedExecution(in: binding.makeScope(interpreter, in: scope))
        head.evaluate(subject) { result in
            let iterator = self.strictResult { try self.interpreter.getIterator(result.get()) }
            switch iterator {
            case .failure(let error): completion(.failure(error))
            case .success(let record):
                self.executeForOfBody(
                    record,
                    binding: binding,
                    body: body,
                    labels: labels,
                    completion: completion
                )
            }
        }
    }

    private func executeForOfBody(
        _ record: JSIteratorRecord,
        binding: JSIterationBinding,
        body: JSStatement,
        labels: [String],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        var value = JSValue.undefined

        // A synchronous iteration stays in this loop. Only a suspended body needs
        // to re-enter it, with the same iterator and the resumed completion.
        func drive(_ previous: Result<JSCompletion, Error>?) {
            let savedStrict = interpreter.strict
            interpreter.strict = strict
            defer { interpreter.strict = savedStrict }
            var result = previous
            do {
                while true {
                    if let result, let exit = try interpreter.forOfExit(result, record, labels, &value) {
                        completion(.success(exit))
                        return
                    }
                    guard let item = try interpreter.iteratorStep(record) else {
                        completion(.success(.normal(value)))
                        return
                    }
                    let bodyScope = try interpreter.closingOnThrow(record) {
                        try binding.bind(item, using: interpreter, in: scope)
                    }
                    result = immediate(
                        { self.run([body], in: bodyScope, completion: $0) },
                        afterSuspension: { drive($0) }
                    )
                    if result == nil { return }
                }
            } catch {
                completion(.failure(error))
            }
        }
        drive(nil)
    }

    private func executeFor(
        _ initializer: JSStatement?,
        test: JSExpression?,
        update: JSExpression?,
        body: JSStatement,
        perIteration: [JSLexicalName],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let initialScope: JSScope
        if perIteration.isEmpty {
            initialScope = scope
        } else {
            initialScope = interpreter.makeScope(parent: scope)
            interpreter.instantiate(JSDeclarations(lexicals: perIteration), in: initialScope)
        }
        run(initializer.map { [$0] } ?? [], in: initialScope) { result in
            guard case .success(.normal) = result else {
                completion(result)
                return
            }
            let firstScope =
                perIteration.isEmpty ? initialScope : self.interpreter.copyBindings(of: initialScope)
            self.executeForIteration(
                test,
                update: update,
                body: body,
                perIteration: perIteration,
                scope: firstScope,
                completion: completion
            )
        }
    }

    private func executeForIteration(
        _ test: JSExpression?,
        update: JSExpression?,
        body: JSStatement,
        perIteration: [JSLexicalName],
        scope iterationScope: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        func resumeAfterUpdate(_ result: Result<JSCompletion, Error>, scope: JSScope) {
            guard case .success(.normal) = result else {
                completion(result)
                return
            }
            self.executeForIteration(
                test,
                update: update,
                body: body,
                perIteration: perIteration,
                scope: scope,
                completion: completion
            )
        }

        func resumeAfterBody(_ result: Result<JSCompletion, Error>, scope: JSScope) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                completion(result)
            case .success(.breakTo(nil, let value)):
                completion(.success(.normal(value)))
            case .success:
                let updateScope = perIteration.isEmpty ? scope : self.interpreter.copyBindings(of: scope)
                if let result = immediate(
                    { self.run(update.map { [.expression($0)] } ?? [], in: updateScope, completion: $0) },
                    afterSuspension: { resumeAfterUpdate($0, scope: updateScope) }
                ) {
                    resumeAfterUpdate(result, scope: updateScope)
                }
            }
        }

        func resumeAfterTest(_ result: Result<JSValue, Error>, scope: JSScope) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                guard JSInterpreter.toBoolean(value) else {
                    completion(.success(.normal(.undefined)))
                    return
                }
                if let result = immediate(
                    { self.run([body], in: scope, completion: $0) },
                    afterSuspension: { resumeAfterBody($0, scope: scope) }
                ) {
                    resumeAfterBody(result, scope: scope)
                }
            }
        }

        var currentScope = iterationScope
        while true {
            if let test {
                let testExecution = nestedExecution(in: currentScope)
                guard
                    let result = immediate(
                        { testExecution.evaluate(test, completion: $0) },
                        afterSuspension: { resumeAfterTest($0, scope: currentScope) }
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    guard JSInterpreter.toBoolean(value) else {
                        completion(.success(.normal(.undefined)))
                        return
                    }
                }
            }
            guard
                let bodyResult = immediate(
                    { self.run([body], in: currentScope, completion: $0) },
                    afterSuspension: { resumeAfterBody($0, scope: currentScope) }
                )
            else {
                return
            }
            switch bodyResult {
            case .failure(let error):
                completion(.failure(error))
                return
            case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                completion(bodyResult)
                return
            case .success(.breakTo(nil, let value)):
                completion(.success(.normal(value)))
                return
            case .success:
                break
            }
            let updateScope = perIteration.isEmpty ? currentScope : interpreter.copyBindings(of: currentScope)
            guard
                let updateResult = immediate(
                    { self.run(update.map { [.expression($0)] } ?? [], in: updateScope, completion: $0) },
                    afterSuspension: { resumeAfterUpdate($0, scope: updateScope) }
                )
            else {
                return
            }
            guard case .success(.normal) = updateResult else {
                completion(updateResult)
                return
            }
            currentScope = updateScope
        }
    }

    private func nestedExecution(_ statements: [JSStatement] = [], in scope: JSScope) -> JSAsyncExecution {
        JSAsyncExecution(
            interpreter: interpreter,
            statements: statements,
            scope: scope,
            strict: strict,
            generator: generator,
            parent: self
        )
    }

    private func run(
        _ statements: [JSStatement],
        in scope: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        nestedExecution(statements, in: scope).run(completion)
    }

    private func run(_ completion: @escaping (Result<JSCompletion, Error>) -> Void) {
        while index < statements.count {
            let statement = statements[index]
            index += 1
            if !Self.containsSuspension(statement) {
                let result = Result { try executeSynchronously(statement) }
                guard case .success(.normal) = result else {
                    completion(result)
                    return
                }
                continue
            }
            guard
                let result = immediate(
                    { self.execute(statement, completion: $0) },
                    afterSuspension: { result in
                        if case .success(.normal) = result {
                            self.run(completion)
                        } else {
                            completion(result)
                        }
                    }
                )
            else {
                return
            }
            guard case .success(.normal) = result else {
                completion(result)
                return
            }
            continue
        }
        completion(.success(.normal(nil)))
    }

    /// Executes a continuation and reports whether it completed before its caller returned.
    /// Promise reactions call the callback later, so resuming those paths never grows the native stack.
    private func immediate<Value>(
        _ operation: (@escaping (Value) -> Void) -> Void,
        afterSuspension: @escaping (Value) -> Void
    ) -> Value? {
        var isSynchronous = true
        var result: Value?
        operation { value in
            if isSynchronous {
                result = value
            } else {
                afterSuspension(value)
            }
        }
        isSynchronous = false
        return result
    }

    private func executeDeclarations(
        _ kind: JSVariableKind,
        _ declarations: [JSVariableDeclarator],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        var index = 0

        func initialize(_ declaration: JSVariableDeclarator, with value: JSValue) -> Error? {
            do {
                switch kind {
                case .var:
                    let holder = try interpreter.lookup(declaration.name, in: scope)
                    try interpreter.writeBinding(declaration.name, value, in: holder)
                case .let, .const:
                    if scope.bindings[declaration.name] == nil {
                        scope.bindings[declaration.name] = JSScope.Binding(
                            value: value,
                            mutable: kind == .let,
                            lexical: true
                        )
                    } else {
                        scope.bindings[declaration.name]?.value = value
                        scope.bindings[declaration.name]?.initialized = true
                    }
                }
                return nil
            } catch {
                return error
            }
        }

        func resume(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                guard let error = initialize(declarations[index], with: value) else {
                    index += 1
                    drive()
                    return
                }
                completion(.failure(error))
            }
        }

        func drive() {
            while index < declarations.count {
                let declaration = declarations[index]
                guard declaration.pattern == nil, !declaration.name.isEmpty else {
                    completion(
                        .failure(JSError.syntax("await with destructuring declaration is not yet supported"))
                    )
                    return
                }
                guard let initializer = declaration.initializer else {
                    completion(.failure(JSError.syntax("missing initializer")))
                    return
                }
                guard
                    let result = immediate(
                        { self.evaluate(initializer, completion: $0) },
                        afterSuspension: resume
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    guard let error = initialize(declaration, with: value) else {
                        index += 1
                        continue
                    }
                    completion(.failure(error))
                    return
                }
            }
            completion(.success(.normal(nil)))
        }
        drive()
    }

    private func evaluate(_ expression: JSExpression, completion: @escaping (Result<JSValue, Error>) -> Void)
    {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        guard Self.containsSuspension(expression) else {
            completion(Result { try interpreter.evaluate(expression, in: scope) })
            return
        }
        do {
            try interpreter.step()
        } catch {
            completion(.failure(error))
            return
        }
        switch expression {
        case .await(let operand):
            evaluate(operand) { result in
                switch result {
                case .success(let value): self.awaitValue(value, completion: completion)
                case .failure(let error): completion(.failure(error))
                }
            }
        case .yield(let operand):
            guard let generator else {
                completion(.failure(JSError.syntax("yield outside a generator function")))
                return
            }
            if let operand {
                evaluate(operand) { [weak generator] result in
                    switch result {
                    case .failure(let error): completion(.failure(error))
                    case .success(let value):
                        generator?.suspend(self, value: value, continuation: completion)
                    }
                }
            } else {
                generator.suspend(self, value: .undefined, continuation: completion)
            }
        case .sequence(let expressions):
            evaluateSequence(expressions, completion: completion)
        case .conditional(let condition, let consequent, let alternative):
            evaluate(condition) { result in
                switch result {
                case .success(let value):
                    self.evaluate(
                        JSInterpreter.toBoolean(value) ? consequent : alternative,
                        completion: completion
                    )
                case .failure(let error): completion(.failure(error))
                }
            }
        case .privateIn(let name, let object):
            evaluate(object) { result in
                completion(
                    Result { try self.interpreter.hasPrivate(name, in: result.get(), scope: self.scope) }
                )
            }
        case .binary(let left, let operation, let right):
            evaluate(left) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let lhs):
                    switch operation {
                    case "&&":
                        if JSInterpreter.toBoolean(lhs) {
                            self.evaluate(right, completion: completion)
                        } else {
                            completion(.success(lhs))
                        }
                    case "||":
                        if JSInterpreter.toBoolean(lhs) {
                            completion(.success(lhs))
                        } else {
                            self.evaluate(right, completion: completion)
                        }
                    case "??":
                        if JSInterpreter.isNullish(lhs) {
                            self.evaluate(right, completion: completion)
                        } else {
                            completion(.success(lhs))
                        }
                    default:
                        self.evaluate(right) { result in
                            switch result {
                            case .success(let rhs):
                                completion(Result { try self.interpreter.applyBinary(operation, lhs, rhs) })
                            case .failure(let error): completion(.failure(error))
                            }
                        }
                    }
                }
            }
        case .unary(let operation, let operand):
            evaluate(operand) { result in
                switch result {
                case .success(let value):
                    completion(
                        Result {
                            try self.interpreter.evaluate(.unary(operation, .literal(value)), in: self.scope)
                        }
                    )
                case .failure(let error): completion(.failure(error))
                }
            }
        case .dynamicImport(let specifier, let options):
            evaluate(specifier) { specifierResult in
                switch specifierResult {
                case .failure(let error): completion(.failure(error))
                case .success(let specifier):
                    guard let options else {
                        completion(
                            self.strictResult {
                                try self.interpreter.dynamicImport(specifier, options: nil, in: self.scope)
                            }
                        )
                        return
                    }
                    self.evaluate(options) { optionsResult in
                        completion(
                            optionsResult.flatMap { options in
                                self.strictResult {
                                    try self.interpreter.dynamicImport(
                                        specifier,
                                        options: options,
                                        in: self.scope
                                    )
                                }
                            }
                        )
                    }
                }
            }
        case .assignment(let target, let operation, let value):
            captureAssignmentReference(target, operation: operation) { reference in
                switch reference {
                case .failure(let error): completion(.failure(error))
                case .success(let reference):
                    self.evaluateAssignment(
                        reference,
                        operation: operation,
                        value: value,
                        completion: completion
                    )
                }
            }
        case .call(let callee, let arguments, let position):
            evaluateCallee(callee) { target in
                switch target {
                case .failure(let error): completion(.failure(error))
                case .success(let target):
                    self.evaluateArguments(arguments) { result in
                        switch result {
                        case .success(let values):
                            completion(
                                Result {
                                    guard JSInterpreter.isCallable(target.0) else {
                                        throw JSError.type("value is not a function")
                                    }
                                    return try self.interpreter.at(position) {
                                        try self.interpreter.call(target.0, this: target.1, values)
                                    }
                                }
                            )
                        case .failure(let error): completion(.failure(error))
                        }
                    }
                }
            }
        case .member(let object, let key):
            evaluate(object) { objectResult in
                self.evaluate(key) { keyResult in
                    completion(
                        objectResult.flatMap { base in
                            keyResult.flatMap { key in
                                Result {
                                    try self.interpreter.getValue(
                                        base,
                                        self.interpreter.propertyKey(key, of: base)
                                    )
                                }
                            }
                        }
                    )
                }
            }
        case .optionalMember(let object, let key):
            evaluate(object) { objectResult in
                switch objectResult {
                case .failure(let error): completion(.failure(error))
                case .success(let base):
                    guard !JSInterpreter.isNullish(base) else {
                        completion(.failure(JSOptionalChainExit()))
                        return
                    }
                    self.evaluate(key) { keyResult in
                        completion(
                            keyResult.flatMap { key in
                                Result {
                                    try self.interpreter.getValue(
                                        base,
                                        self.interpreter.propertyKey(key, of: base)
                                    )
                                }
                            }
                        )
                    }
                }
            }
        case .optionalChain(let chain):
            evaluate(chain) { result in
                if case .failure(let error) = result, error is JSOptionalChainExit {
                    completion(.success(.undefined))
                } else {
                    completion(result)
                }
            }
        case .optionalCall(let callee, let arguments, let position):
            evaluateCallee(callee) { target in
                switch target {
                case .failure(let error): completion(.failure(error))
                case .success(let target):
                    guard !JSInterpreter.isNullish(target.0) else {
                        completion(.failure(JSOptionalChainExit()))
                        return
                    }
                    self.evaluateArguments(arguments) { result in
                        switch result {
                        case .failure(let error): completion(.failure(error))
                        case .success(let values):
                            completion(
                                self.strictResult {
                                    guard JSInterpreter.isCallable(target.0) else {
                                        throw JSError.type("value is not a function")
                                    }
                                    return try self.interpreter.at(position) {
                                        try self.interpreter.call(target.0, this: target.1, values)
                                    }
                                }
                            )
                        }
                    }
                }
            }
        case .array(let elements):
            evaluateArray(elements, completion: completion)
        case .template(let strings, let expressions):
            evaluateArguments(expressions) { result in
                completion(
                    result.flatMap { values in
                        Result {
                            var output = strings.first ?? ""
                            for (index, value) in values.enumerated() {
                                output += try self.interpreter.toString(value) + strings[index + 1]
                            }
                            return .string(output)
                        }
                    }
                )
            }
        default:
            completion(.failure(JSError.syntax("await in this expression is not yet supported")))
        }
    }

    private func executeSynchronously(_ statement: JSStatement) throws -> JSCompletion {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        return try interpreter.execute(statement, in: scope)
    }

    private func strictResult<Value>(_ operation: () throws -> Value) -> Result<Value, Error> {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        return Result(catching: operation)
    }

    private func evaluateSequence(
        _ expressions: [JSExpression],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        var index = 0
        var value = JSValue.undefined

        func resume(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let next):
                value = next
                index += 1
                drive()
            }
        }

        func drive() {
            while index < expressions.count {
                guard
                    let result = immediate(
                        { self.evaluate(expressions[index], completion: $0) },
                        afterSuspension: resume
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let next):
                    value = next
                    index += 1
                }
            }
            completion(.success(value))
        }
        drive()
    }

    private func evaluateCallee(
        _ expression: JSExpression,
        completion: @escaping (Result<(JSValue, JSValue), Error>) -> Void
    ) {
        switch expression {
        case .member(let object, let key):
            evaluate(object) { objectResult in
                switch objectResult {
                case .failure(let error): completion(.failure(error))
                case .success(let receiver):
                    self.evaluate(key) { keyResult in
                        switch keyResult {
                        case .failure(let error): completion(.failure(error))
                        case .success(let key):
                            completion(
                                Result {
                                    let property = try self.interpreter.propertyKey(key, of: receiver)
                                    return (try self.interpreter.getValue(receiver, property), receiver)
                                }
                            )
                        }
                    }
                }
            }
        case .optionalMember(let object, let key):
            evaluate(object) { objectResult in
                switch objectResult {
                case .failure(let error): completion(.failure(error))
                case .success(let receiver):
                    guard !JSInterpreter.isNullish(receiver) else {
                        completion(.failure(JSOptionalChainExit()))
                        return
                    }
                    self.evaluate(key) { keyResult in
                        switch keyResult {
                        case .failure(let error): completion(.failure(error))
                        case .success(let key):
                            completion(
                                self.strictResult {
                                    let property = try self.interpreter.propertyKey(key, of: receiver)
                                    return (try self.interpreter.getValue(receiver, property), receiver)
                                }
                            )
                        }
                    }
                }
            }
        case .optionalChain(let chain):
            evaluateCallee(chain) { result in
                if case .failure(let error) = result, error is JSOptionalChainExit {
                    completion(.success((.undefined, .undefined)))
                } else {
                    completion(result)
                }
            }
        default:
            evaluate(expression) { result in
                completion(result.map { ($0, .undefined) })
            }
        }
    }

    private func captureAssignmentReference(
        _ target: JSExpression,
        operation: String,
        completion: @escaping (Result<AssignmentReference, Error>) -> Void
    ) {
        switch target {
        case .identifier(let name):
            completion(Result { .binding(name, try interpreter.lookup(name, in: scope)) })
        case .member(let object, let key):
            evaluate(object) { objectResult in
                switch objectResult {
                case .failure(let error): completion(.failure(error))
                case .success(let base):
                    self.evaluate(key) { keyResult in
                        switch keyResult {
                        case .failure(let error): completion(.failure(error))
                        case .success(let key):
                            completion(
                                Result { .property(base, try self.interpreter.propertyKey(key, of: base)) }
                            )
                        }
                    }
                }
            }
        default:
            completion(.failure(JSError.reference("invalid assignment target")))
        }
    }

    private func evaluateAssignment(
        _ reference: AssignmentReference,
        operation: String,
        value: JSExpression,
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        let existing: Result<JSValue?, Error> = Result {
            guard operation != "=" else { return nil }
            switch reference {
            case .binding(let name, let holder):
                guard let holder else { throw JSError.reference("'\(name)' is not defined") }
                return try interpreter.readBinding(name, in: holder)
            case .property(let base, let key): return try interpreter.getValue(base, key)
            }
        }
        switch existing {
        case .failure(let error): completion(.failure(error))
        case .success(let existing):
            if operation == "&&=", let existing, !JSInterpreter.toBoolean(existing) {
                completion(.success(existing))
                return
            }
            if operation == "||=", let existing, JSInterpreter.toBoolean(existing) {
                completion(.success(existing))
                return
            }
            if operation == "??=", let existing, !JSInterpreter.isNullish(existing) {
                completion(.success(existing))
                return
            }
            evaluate(value) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let right):
                    let assigned = self.strictResult {
                        let result =
                            try existing.map {
                                try self.interpreter.applyBinary(String(operation.dropLast()), $0, right)
                            } ?? right
                        switch reference {
                        case .binding(let name, let holder):
                            try self.interpreter.writeBinding(name, result, in: holder)
                        case .property(let base, let key): try self.interpreter.put(base, key, result)
                        }
                        return result
                    }
                    completion(assigned)
                }
            }
        }
    }

    private func evaluateArguments(
        _ arguments: [JSExpression],
        completion: @escaping (Result<[JSValue], Error>) -> Void
    ) {
        var index = 0
        var values: [JSValue] = []
        values.reserveCapacity(arguments.count)

        func resume(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                values.append(value)
                index += 1
                drive()
            }
        }

        func drive() {
            while index < arguments.count {
                guard
                    let result = immediate(
                        { self.evaluate(arguments[index], completion: $0) },
                        afterSuspension: resume
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    values.append(value)
                    index += 1
                }
            }
            completion(.success(values))
        }
        drive()
    }

    private func evaluateArray(
        _ elements: [JSExpression?],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        var index = 0
        var values: [JSValue?] = []
        values.reserveCapacity(elements.count)

        func complete() {
            let array = interpreter.makeArray()
            for (index, value) in values.enumerated() where value != nil {
                array.defineOwn(String(index), JSProperty(slot: .data(value!)))
            }
            array.arrayLength = values.count
            completion(.success(.object(array)))
        }

        func resume(_ result: Result<JSValue, Error>) {
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                values.append(value)
                index += 1
                drive()
            }
        }

        func drive() {
            while index < elements.count {
                guard let element = elements[index] else {
                    values.append(nil)
                    index += 1
                    continue
                }
                guard
                    let result = immediate(
                        { self.evaluate(element, completion: $0) },
                        afterSuspension: resume
                    )
                else {
                    return
                }
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                    return
                case .success(let value):
                    values.append(value)
                    index += 1
                }
            }
            complete()
        }
        drive()
    }

    private func awaitValue(_ value: JSValue, completion: @escaping (Result<JSValue, Error>) -> Void) {
        func resume(_ result: Result<JSValue, Error>) throws -> JSValue {
            guard let call, !call.completed else { return .undefined }
            interpreter.sourceStack?.push(call.functionName)
            defer { interpreter.sourceStack?.pop() }
            completion(result)
            if let failure = call.failure { throw failure }
            return .undefined
        }

        do {
            let promise = try interpreter.promiseResolve(value)
            let fulfill = interpreter.makeBuiltin("", 1) { _, _, arguments, _ in
                try resume(.success(arguments.at(0)))
            }
            let reject = interpreter.makeBuiltin("", 1) { _, _, arguments, _ in
                try resume(.failure(JSThrow(value: arguments.at(0))))
            }
            _ = try interpreter.performPromiseThen(
                promise,
                onFulfilled: .object(fulfill),
                onRejected: .object(reject)
            )
        } catch { completion(.failure(error)) }
    }

    private static func containsAwait(_ statement: JSStatement) -> Bool {
        switch statement {
        case .located(_, let body): return containsAwait(body)
        case .expression(let expression), .return(let expression?): return containsAwait(expression)
        case .variable(_, let declarations):
            return declarations.contains { $0.initializer.map(containsAwait) == true }
        case .throw(let expression): return containsAwait(expression)
        case .block(let block): return block.statements.contains(where: containsAwait)
        case .if(let test, let yes, let no):
            return containsAwait(test) || containsAwait(yes) || no.map(containsAwait) == true
        case .while(let test, let body), .doWhile(let body, let test):
            return containsAwait(test) || containsAwait(body)
        case .for(let initializer, let test, let update, let body, _):
            return initializer.map(containsAwait) == true || test.map(containsAwait) == true
                || update.map(containsAwait) == true || containsAwait(body)
        case .forIn(_, _, let object, let body, _): return containsAwait(object) || containsAwait(body)
        case .try(let block, _, let handler, let finalizer):
            return block.statements.contains(where: containsAwait)
                || handler?.statements.contains(where: containsAwait) == true
                || finalizer?.statements.contains(where: containsAwait) == true
        case .switch(let expression, let cases, _):
            return containsAwait(expression)
                || cases.contains {
                    $0.test.map(containsAwait) == true || $0.body.contains(where: containsAwait)
                }
        case .labeled(_, let statement), .with(_, let statement): return containsAwait(statement)
        default: return false
        }
    }

    private static func containsSuspension(_ statement: JSStatement) -> Bool {
        containsAwait(statement)
    }

    private static func containsAwait(_ expression: JSExpression) -> Bool {
        switch expression {
        case .await, .yield: return true
        case .array(let values): return values.contains { $0.map(containsAwait) == true }
        case .object(let properties):
            return properties.contains { property in
                if containsAwait(property.value) { return true }
                if case .computed(let expression) = property.key { return containsAwait(expression) }
                return false
            }
        case .template(_, let values), .sequence(let values): return values.contains(where: containsAwait)
        case .taggedTemplate(let tag, _, let values):
            return containsAwait(tag) || values.contains(where: containsAwait)
        case .conditional(let a, let b, let c):
            return containsAwait(a) || containsAwait(b) || containsAwait(c)
        case .unary(_, let value), .update(let value, _, _), .spread(let value), .optionalChain(let value),
            .privateIn(_, let value):
            return containsAwait(value)
        case .binary(let a, _, let b), .assignment(let a, _, let b), .member(let a, let b),
            .optionalMember(let a, let b):
            return containsAwait(a) || containsAwait(b)
        case .destructure(_, let value): return containsAwait(value)
        case .dynamicImport(let specifier, let options):
            return containsAwait(specifier) || options.map(containsAwait) == true
        case .call(let callee, let values, _), .new(let callee, let values),
            .optionalCall(let callee, let values, _):
            return containsAwait(callee) || values.contains(where: containsAwait)
        case .superMember(let value): return containsAwait(value)
        case .superCall(let values): return values.contains(where: containsAwait)
        case .privateMember(let object, _), .optionalPrivateMember(let object, _):
            return containsAwait(object)
        default: return false
        }
    }

    private static func containsSuspension(_ expression: JSExpression) -> Bool {
        containsAwait(expression)
    }
}
