import Foundation

/// Drives one async function body. It holds the lexical environment created at
/// invocation and resumes through ordinary Promise reaction jobs.
final class JSAsyncExecution {
    private enum AssignmentReference {
        case binding(String, JSScope?)
        case property(JSValue, JSPropertyKey)
    }

    private let interpreter: JSInterpreter
    private let statements: [JSStatement]
    private let scope: JSScope
    private let capability: JSPromiseCapability
    private let strict: Bool
    private var index = 0
    private var completed = false

    init(
        interpreter: JSInterpreter,
        statements: [JSStatement],
        scope: JSScope,
        capability: JSPromiseCapability,
        strict: Bool
    ) {
        self.interpreter = interpreter
        self.statements = statements
        self.scope = scope
        self.capability = capability
        self.strict = strict
    }

    func start() { advance() }

    private func advance() {
        while !completed, index < statements.count {
            let statement = statements[index]
            index += 1
            if !Self.containsAwait(statement) {
                switch Result(catching: { try executeSynchronously(statement) }) {
                case .success(.normal): continue
                case .success(.returned(let value)): settle(.success(value))
                case .success: settle(.failure(JSError.syntax("abrupt async control flow")))
                case .failure(let error): settle(.failure(error))
                }
                continue
            }
            execute(statement) { result in self.finish(result) }
            return
        }
        if !completed { settle(.success(.undefined)) }
    }

    private func finish(_ result: Result<JSCompletion, Error>) {
        guard !completed else { return }
        switch result {
        case .success(.returned(let value)): settle(.success(value))
        case .success(.normal): advance()
        case .success: settle(.failure(JSError.syntax("abrupt async control flow")))
        case .failure(let error): settle(.failure(error))
        }
    }

    private func execute(
        _ statement: JSStatement,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        if !Self.containsAwait(statement) {
            completion(Result { try executeSynchronously(statement) })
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
            executeDeclarations(kind, declarators, at: 0, completion: completion)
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
        func next() {
            self.evaluate(condition) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let value):
                    guard JSInterpreter.toBoolean(value) else {
                        completion(.success(.normal(.undefined)))
                        return
                    }
                    self.run([body], in: self.scope) { result in
                        self.continueLoop(result, next: next, completion: completion)
                    }
                }
            }
        }
        next()
    }

    private func executeDoWhile(
        _ body: JSStatement,
        condition: JSExpression,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        func next() {
            self.run([body], in: self.scope) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                    completion(result)
                case .success:
                    self.evaluate(condition) { result in
                        switch result {
                        case .failure(let error): completion(.failure(error))
                        case .success(let value):
                            if JSInterpreter.toBoolean(value) {
                                next()
                            } else {
                                completion(.success(.normal(.undefined)))
                            }
                        }
                    }
                }
            }
        }
        next()
    }

    private func continueLoop(
        _ result: Result<JSCompletion, Error>,
        next: @escaping () -> Void,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        switch result {
        case .failure(let error): completion(.failure(error))
        case .success(.normal), .success(.continueTo(nil, _)): next()
        case .success(.breakTo(nil, let value)): completion(.success(.normal(value)))
        case .success: completion(result)
        }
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
        let runBody = {
            self.run([body], in: iterationScope) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(.returned), .success(.breakTo(.some, _)), .success(.continueTo(.some, _)):
                    completion(result)
                case .success(.breakTo(nil, let value)):
                    completion(.success(.normal(value)))
                case .success:
                    let updateScope =
                        perIteration.isEmpty
                        ? iterationScope : self.interpreter.copyBindings(of: iterationScope)
                    self.run(update.map { [.expression($0)] } ?? [], in: updateScope) { result in
                        guard case .success(.normal) = result else {
                            completion(result)
                            return
                        }
                        self.executeForIteration(
                            test,
                            update: update,
                            body: body,
                            perIteration: perIteration,
                            scope: updateScope,
                            completion: completion
                        )
                    }
                }
            }
        }
        guard let test else {
            runBody()
            return
        }
        let testExecution = JSAsyncExecution(
            interpreter: interpreter,
            statements: [],
            scope: iterationScope,
            capability: capability,
            strict: strict
        )
        testExecution.evaluate(test) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let value):
                if JSInterpreter.toBoolean(value) {
                    runBody()
                } else {
                    completion(.success(.normal(.undefined)))
                }
            }
        }
    }

    private func run(
        _ statements: [JSStatement],
        in scope: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        JSAsyncExecution(
            interpreter: interpreter,
            statements: statements,
            scope: scope,
            capability: capability,
            strict: strict
        ).run(completion)
    }

    private func run(_ completion: @escaping (Result<JSCompletion, Error>) -> Void) {
        while index < statements.count {
            let statement = statements[index]
            index += 1
            if !Self.containsAwait(statement) {
                let result = Result { try executeSynchronously(statement) }
                guard case .success(.normal) = result else {
                    completion(result)
                    return
                }
                continue
            }
            execute(statement) { result in
                if case .success(.normal) = result { self.run(completion) } else { completion(result) }
            }
            return
        }
        completion(.success(.normal(nil)))
    }

    private func executeDeclarations(
        _ kind: JSVariableKind,
        _ declarations: [JSVariableDeclarator],
        at index: Int,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        guard index < declarations.count else {
            completion(.success(.normal(nil)))
            return
        }
        let declaration = declarations[index]
        guard declaration.pattern == nil, !declaration.name.isEmpty else {
            completion(.failure(JSError.syntax("await with destructuring declaration is not yet supported")))
            return
        }
        guard let initializer = declaration.initializer else {
            completion(.failure(JSError.syntax("missing initializer")))
            return
        }
        evaluate(initializer) { result in
            switch result {
            case .success(let value):
                do {
                    switch kind {
                    case .var:
                        let holder = try self.interpreter.lookup(declaration.name, in: self.scope)
                        try self.interpreter.writeBinding(declaration.name, value, in: holder)
                    case .let, .const:
                        if self.scope.bindings[declaration.name] == nil {
                            self.scope.bindings[declaration.name] = JSScope.Binding(
                                value: value,
                                mutable: kind == .let,
                                lexical: true
                            )
                        } else {
                            self.scope.bindings[declaration.name]?.value = value
                            self.scope.bindings[declaration.name]?.initialized = true
                        }
                    }
                } catch {
                    completion(.failure(error))
                    return
                }
                self.executeDeclarations(kind, declarations, at: index + 1, completion: completion)
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    private func evaluate(_ expression: JSExpression, completion: @escaping (Result<JSValue, Error>) -> Void)
    {
        let savedStrict = interpreter.strict
        interpreter.strict = strict
        defer { interpreter.strict = savedStrict }
        guard Self.containsAwait(expression) else {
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
        case .sequence(let expressions):
            evaluateSequence(expressions, at: 0, completion: completion)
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
        case .call(let callee, let arguments):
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
                                    return try self.interpreter.call(target.0, this: target.1, values)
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
        case .array(let elements):
            let values = elements.map { $0 }
            evaluateArray(values, at: 0, values: [], completion: completion)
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

    private func evaluateSequence(
        _ expressions: [JSExpression],
        at index: Int,
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        guard index < expressions.count else {
            completion(.success(.undefined))
            return
        }
        evaluate(expressions[index]) { result in
            guard case .success(let value) = result else {
                completion(result)
                return
            }
            if index + 1 == expressions.count {
                completion(.success(value))
            } else {
                self.evaluateSequence(expressions, at: index + 1, completion: completion)
            }
        }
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
                    let assigned = Result {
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
        evaluateArguments(arguments, at: 0, values: [], completion: completion)
    }

    private func evaluateArguments(
        _ arguments: [JSExpression],
        at index: Int,
        values: [JSValue],
        completion: @escaping (Result<[JSValue], Error>) -> Void
    ) {
        guard index < arguments.count else {
            completion(.success(values))
            return
        }
        evaluate(arguments[index]) { result in
            switch result {
            case .success(let value):
                self.evaluateArguments(
                    arguments,
                    at: index + 1,
                    values: values + [value],
                    completion: completion
                )
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    private func evaluateArray(
        _ elements: [JSExpression?],
        at index: Int,
        values: [JSValue?],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        guard index < elements.count else {
            let array = interpreter.makeArray()
            for (index, value) in values.enumerated() where value != nil {
                array.defineOwn(String(index), JSProperty(slot: .data(value!)))
            }
            array.arrayLength = values.count
            completion(.success(.object(array)))
            return
        }
        guard let element = elements[index] else {
            evaluateArray(elements, at: index + 1, values: values + [nil], completion: completion)
            return
        }
        evaluate(element) { result in
            switch result {
            case .success(let value):
                self.evaluateArray(elements, at: index + 1, values: values + [value], completion: completion)
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    private func awaitValue(_ value: JSValue, completion: @escaping (Result<JSValue, Error>) -> Void) {
        do {
            let promise = try interpreter.promiseResolve(value)
            let fulfill = interpreter.makeBuiltin("", 1) { [self] _, _, arguments, _ in
                guard !completed else { return .undefined }
                completion(.success(arguments.at(0)))
                return .undefined
            }
            let reject = interpreter.makeBuiltin("", 1) { [self] _, _, arguments, _ in
                guard !completed else { return .undefined }
                completion(.failure(JSThrow(value: arguments.at(0))))
                return .undefined
            }
            _ = try interpreter.performPromiseThen(
                promise,
                onFulfilled: .object(fulfill),
                onRejected: .object(reject)
            )
        } catch { completion(.failure(error)) }
    }

    private func settle(_ result: Result<JSValue, Error>) {
        guard !completed else { return }
        completed = true
        switch result {
        case .success(let value): try? interpreter.resolvePromise(capability.promise, with: value)
        case .failure(let error):
            let reason =
                interpreter.catchValue(for: error)
                ?? .object(interpreter.makeError("Error", String(describing: error)))
            try? interpreter.rejectPromise(capability.promise, reason: reason)
        }
    }

    private static func containsAwait(_ statement: JSStatement) -> Bool {
        switch statement {
        case .expression(let expression), .return(let expression?): return containsAwait(expression)
        case .variable(_, let declarations):
            return declarations.contains { $0.initializer.map(containsAwait) == true }
        case .throw(let expression): return containsAwait(expression)
        case .block(let block): return block.statements.contains(where: containsAwait)
        case .if(let test, let yes, let no):
            return containsAwait(test) || containsAwait(yes) || no.map(containsAwait) == true
        case .while(let test, let body), .doWhile(let body, let test):
            return containsAwait(test) || containsAwait(body)
        case .for(_, let test, let update, let body, _):
            return test.map(containsAwait) == true || update.map(containsAwait) == true || containsAwait(body)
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

    private static func containsAwait(_ expression: JSExpression) -> Bool {
        switch expression {
        case .await: return true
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
        case .call(let callee, let values), .new(let callee, let values),
            .optionalCall(let callee, let values):
            return containsAwait(callee) || values.contains(where: containsAwait)
        case .superMember(let value): return containsAwait(value)
        case .superCall(let values): return values.contains(where: containsAwait)
        case .privateMember(let object, _), .optionalPrivateMember(let object, _):
            return containsAwait(object)
        default: return false
        }
    }
}
