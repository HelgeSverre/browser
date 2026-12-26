import Foundation

/// Drives an async or generator body through Promise reactions or iterator resumes.
///
/// A suspended body is a chain of frames from the innermost one back to the function's own frame.
/// The pending `await` or the generator owns the innermost frame, so the cycle pass follows the
/// chain like any other record. Continuations therefore refer to their frame `unowned`, and a
/// script value that a continuation needs once it resumes waits in `held`, never in its captures.
final class JSAsyncExecution: JSReferenceHolder {
    /// A value that a pending continuation reads once it resumes.
    private enum Held {
        case value(JSValue?)
        case reference(JSReference)
        case iterator(JSIterationSource)
        case binding(JSDestructuring)
        case completion(JSCompletion)
        /// A thrown value, or the value of a generator's `return()`, held apart from its error.
        case thrown(JSValue, generatorReturn: Bool)
        /// Any other failure, which holds no script values the engine knows of.
        case failure(Error)
    }

    // Async jobs own their interpreter. A generator can only resume through its
    // originating interpreter, so a suspended iterator need not keep it alive.
    private unowned let interpreter: JSInterpreter
    private let asyncOwner: JSInterpreter?
    private let statements: [JSStatement]
    private let scope: JSScope

    /// Nested blocks can resume the same async call. A host failure must
    /// escape the current entry point, never become a catchable rejection.
    private final class AsyncCall: JSReferenceHolder {
        let promise: JSObject
        let functionName: String?
        let function: ObjectIdentifier?
        var completed = false
        var failure: Error?

        init(_ promise: JSObject, frame: JSSourceFrame?) {
            self.promise = promise
            functionName = frame?.functionName
            function = frame?.function
        }

        func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(promise) }
    }

    private let call: AsyncCall?
    private let strict: Bool
    /// The script or module of the body, which is active again whenever the body resumes.
    private let referrer: JSDynamicImportReferrer?
    private weak var generator: JSGeneratorExecution?
    /// The frame that runs this one. A suspended continuation reaches its frames only through it.
    private let parent: JSAsyncExecution?
    private var index = 0
    /// Values that pending continuations read once they resume, innermost last. Evaluation within
    /// one frame nests, so each continuation reads from the depth it recorded and drops the rest.
    private var held: [Held] = []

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
                AsyncCall($0.promise, frame: interpreter.sourceStack?.current)
            }
        self.strict = strict
        self.referrer = parent == nil ? interpreter.activeReferrer : parent?.referrer
        self.generator = generator
        self.parent = parent
        interpreter.registerScope(scope)
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        held.claimStorage()
        graph.visit(scope)
        graph.visit(record: parent)
        graph.visit(record: call)
        for entry in held {
            switch entry {
            case .value(let value), .completion(.normal(let value)), .completion(.breakTo(_, let value)),
                .completion(.continueTo(_, let value)):
                graph.visit(value)
            case .completion(.returned(let value)), .thrown(let value, _):
                graph.visit(value)
            case .reference(let reference): reference.visitReferences(&graph)
            case .iterator(.values(let record)): graph.visit(record: record)
            case .iterator(.keys(let keys)): graph.visit(record: keys)
            case .binding(let binding): graph.visit(record: binding)
            case .failure: break
            }
        }
    }

    func start() throws {
        runInScope { [unowned self] in self.finish($0) }
        if let failure = call?.failure { throw failure }
    }

    func startGenerator(_ completion: @escaping (Result<JSCompletion, Error>) -> Void) {
        runInScope(completion)
    }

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

    // MARK: Held values

    /// Holds values for a continuation and returns the depth it reads them from.
    private func keep(_ entries: Held...) -> Int {
        let depth = held.count
        held.append(contentsOf: entries)
        return depth
    }

    /// Holds a value at `depth`, dropping whatever a finished evaluation left above it.
    private func place(_ entry: Held, at depth: Int) {
        release(from: depth)
        held.append(entry)
    }

    /// Drops the values held from `depth` on.
    private func release(from depth: Int) {
        held.removeSubrange(depth...)
    }

    private func optionalValue(at depth: Int) -> JSValue? {
        guard case .value(let value) = held[depth] else {
            preconditionFailure("the held entry is not a value")
        }
        return value
    }

    private func value(at depth: Int) -> JSValue { optionalValue(at: depth) ?? .undefined }

    private func reference(at depth: Int) -> JSReference {
        guard case .reference(let reference) = held[depth] else {
            preconditionFailure("the held entry is not a reference")
        }
        return reference
    }

    private func iterator(at depth: Int) -> JSIterationSource {
        guard case .iterator(let record) = held[depth] else {
            preconditionFailure("the held entry is not an iterator")
        }
        return record
    }

    private static func held(_ result: Result<JSCompletion, Error>) -> Held {
        switch result {
        case .success(let completion): .completion(completion)
        case .failure(let error as JSThrow): .thrown(error.value, generatorReturn: false)
        case .failure(let error as JSGeneratorReturn): .thrown(error.value, generatorReturn: true)
        case .failure(let error): .failure(error)
        }
    }

    private func completion(at depth: Int) -> Result<JSCompletion, Error> {
        switch held[depth] {
        case .completion(let completion): .success(completion)
        case .thrown(let value, false): .failure(JSThrow(value: value))
        case .thrown(let value, true): .failure(JSGeneratorReturn(value: value))
        case .failure(let error): .failure(error)
        default: preconditionFailure("the held entry is not a completion")
        }
    }

    // MARK: Statements

    private func execute(
        _ statement: JSStatement,
        labels: [JSString] = [],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let saved = interpreter.beginCode(strict: strict, referrer: referrer)
        defer { interpreter.endCode(saved) }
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
        case .moduleDefault(let expression):
            evaluate(expression) { [unowned self] result in
                completion(
                    result.map { value in
                        self.scope.bindings["*default*"] = JSScope.Binding(value: value)
                        return .normal(nil)
                    }
                )
            }
        case .classDeclaration(let node):
            evaluateClass(node) { [unowned self] result in
                completion(
                    result.map { value in
                        if let name = node.name {
                            self.scope.bindings[name] = JSScope.Binding(value: value, lexical: true)
                        }
                        return .normal(nil)
                    }
                )
            }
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
        case .switch(let discriminant, let cases, let declarations, let cache):
            evaluate(discriminant) { [unowned self] result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let subject):
                    let inner = self.interpreter.lexicalScope(declarations, in: self.scope)
                    self.nestedExecution(in: inner).executeSwitch(
                        subject,
                        cases,
                        cache: cache,
                        completion: completion
                    )
                }
            }
        case .if(let condition, let consequent, let alternative):
            evaluate(condition) { [unowned self] result in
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
            executeWhile(condition, body: body, labels: labels, completion: completion)
        case .doWhile(let body, let condition):
            executeDoWhile(body, condition: condition, labels: labels, completion: completion)
        case .for(let initializer, let test, let update, let body, let perIteration, let captures):
            executeFor(
                initializer,
                test: test,
                update: update,
                body: body,
                perIteration: perIteration,
                captures: captures,
                labels: labels,
                completion: completion
            )
        case .forIn(let kind, let target, let subject, let body, let iteration, let layout):
            executeIteration(
                JSIterationBinding(kind, target, layout: layout),
                iteration: iteration,
                subject: subject,
                body: body,
                labels: labels,
                completion: completion
            )
        case .with(let object, let body):
            evaluate(object) { [unowned self] result in
                do {
                    let inner = try self.interpreter.withScope(result.get(), in: self.scope)
                    self.run([body], in: inner, completion: completion)
                } catch {
                    completion(.failure(error))
                }
            }
        case .labeled(let label, let body):
            execute(body, labels: labels + [label]) { result in
                if case .success(.breakTo(let target, let value)) = result, target == label {
                    completion(.success(.normal(value ?? .undefined)))
                } else {
                    completion(result)
                }
            }
        default:
            // A default inside an otherwise synchronous statement can be skipped.
            // The direct evaluator rejects a suspension only if execution reaches it.
            completion(Result { try interpreter.execute(statement, in: scope, labels: labels) })
        }
    }

    private func executeBlock(
        _ block: JSBlockNode,
        in parent: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let blockScope = interpreter.lexicalScope(block.declarations, in: parent)
        let blockFrame = nestedExecution(block.statements, in: blockScope)
        if blockScope === parent {
            blockFrame.run(completion)
        } else {
            blockFrame.runInScope(completion)
        }
    }

    /// The discriminant stays live only while case tests can still inspect it.
    private func executeSwitch(
        _ subject: JSValue,
        _ cases: [JSSwitchCase],
        cache: JSSwitchCache,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self
        func runFrom(_ start: Int?) {
            guard let start else {
                completion(.success(.normal(.undefined)))
                return
            }
            // Fall-through runs one statement list, without evaluating any further tests.
            frame.run(cases[start...].flatMap(\.body), in: frame.scope) { result in
                if case .success(.breakTo(nil, let value)) = result {
                    completion(.success(.normal(value)))
                } else {
                    completion(result)
                }
            }
        }
        if case .start(let start) = cache.match(cases: cases, subject: subject) {
            runFrom(start)
            return
        }
        let depth = keep(.value(subject))
        var search = JSSwitchSearch(cases)

        func drive(_ resumed: Result<JSValue, Error>?) {
            var result = resumed
            do {
                while true {
                    if let result, search.matches(try result.get(), subject: frame.value(at: depth)) { break }
                    guard let test = search.nextTest() else { break }
                    result = immediate({ frame.evaluate(test, completion: $0) }, afterSuspension: drive)
                    if result == nil { return }
                }
            } catch {
                frame.release(from: depth)
                completion(.failure(error))
                return
            }
            frame.release(from: depth)
            runFrom(search.start)
        }
        drive(nil)
    }

    private func executeTry(
        _ block: JSBlockNode,
        parameter: JSPattern?,
        handler: JSBlockNode?,
        finalizer: JSBlockNode?,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        executeBlock(block, in: scope) { [unowned self] result in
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

        let handlerScope = interpreter.makeCatchScope(for: parameter, in: scope)
        unowned let frame = self
        func finish(_ result: Result<JSCompletion, Error>) {
            frame.executeFinally(finalizer, after: result, completion: completion)
        }
        guard let parameter else {
            executeBlock(handler, in: handlerScope, completion: finish)
            return
        }
        let binding = nestedExecution(in: handlerScope)
        binding.bind(parameter, to: thrown, mode: .parameter) { [unowned binding] result in
            switch result {
            case .failure(let error): finish(.failure(error))
            case .success: binding.executeBlock(handler, in: binding.scope, completion: finish)
            }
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
        let depth = keep(Self.held(prior))
        let unwinding = interpreter.sourceStack?.unwinding
        executeBlock(finalizer, in: scope) { [unowned self] result in
            let prior = self.completion(at: depth)
            self.release(from: depth)
            switch result {
            case .success(.normal):
                self.interpreter.sourceStack?.unwinding = unwinding
                completion(prior)
            case .success, .failure: completion(result)
            }
        }
    }

    private func executeWhile(
        _ condition: JSExpression,
        body: JSStatement,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self

        func resumeAfterBody(_ result: Result<JSCompletion, Error>) {
            if let exit = frame.interpreter.loopExit(result, labels: labels) {
                completion(exit)
            } else {
                drive()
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
                    { frame.run([body], in: frame.scope, completion: $0) },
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
                        { frame.evaluate(condition, completion: $0) },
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
                        { frame.run([body], in: frame.scope, completion: $0) },
                        afterSuspension: resumeAfterBody
                    )
                else {
                    return
                }
                if let exit = frame.interpreter.loopExit(result, labels: labels) {
                    completion(exit)
                    return
                }
            }
        }
        drive()
    }

    private func executeDoWhile(
        _ body: JSStatement,
        condition: JSExpression,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self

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
            if let exit = frame.interpreter.loopExit(result, labels: labels) {
                completion(exit)
                return
            }
            if let test = immediate(
                { frame.evaluate(condition, completion: $0) },
                afterSuspension: resumeAfterTest
            ) {
                resumeAfterTest(test)
            }
        }

        func drive() {
            while true {
                guard
                    let bodyResult = immediate(
                        { frame.run([body], in: frame.scope, completion: $0) },
                        afterSuspension: resumeAfterBody
                    )
                else {
                    return
                }
                if let exit = frame.interpreter.loopExit(bodyResult, labels: labels) {
                    completion(exit)
                    return
                }
                guard
                    let test = immediate(
                        { frame.evaluate(condition, completion: $0) },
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

    private func executeIteration(
        _ binding: JSIterationBinding,
        iteration: JSIterationKind,
        subject: JSExpression,
        body: JSStatement,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let head = nestedExecution(in: binding.makeScope(interpreter, in: scope))
        head.evaluate(subject) { [unowned self] result in
            let iterator = self.strictResult { () -> JSIterationSource in
                let value = try result.get()
                if iteration == .awaitOf { return .values(try self.interpreter.getAsyncIterator(value)) }
                return try JSIterationSource(value, isOf: iteration == .of, using: self.interpreter)
            }
            switch iterator {
            case .failure(let error): completion(.failure(error))
            case .success(.values(let record)) where iteration == .awaitOf:
                self.executeAsyncIteration(
                    record,
                    binding: binding,
                    body: body,
                    labels: labels,
                    completion: completion
                )
            case .success(let record):
                self.executeIterationBody(
                    record,
                    binding: binding,
                    body: body,
                    labels: labels,
                    completion: completion
                )
            }
        }
    }

    private func runIteration(
        _ item: JSValue,
        binding: JSIterationBinding,
        body: JSStatement,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        if binding.resource != nil {
            do {
                let inner = try binding.bind(item, using: interpreter, in: scope)
                nestedExecution([body], in: inner).runInScope(completion)
            } catch { completion(.failure(error)) }
            return
        }
        let iteration = nestedExecution([body], in: binding.makeScope(interpreter, in: scope))
        iteration.bind(binding.target, to: item, mode: binding.mode) { [unowned iteration] bound in
            switch bound {
            case .failure(let error): completion(.failure(error))
            case .success: iteration.run(completion)
            }
        }
    }

    /// Each successful step suspends at Await(nextResult), even for a plain object.
    /// Step failures propagate directly. Only binding or body exits close the iterator.
    private func executeAsyncIteration(
        _ iterator: JSIteratorRecord,
        binding: JSIterationBinding,
        body: JSStatement,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let depth = keep(.iterator(.values(iterator)))
        unowned let frame = self
        unowned let record = iterator

        func finish(_ result: Result<JSCompletion, Error>) {
            frame.release(from: depth)
            completion(result)
        }

        func advance(_ result: Result<JSCompletion, Error>) {
            if let exit = frame.interpreter.loopExit(result, labels: labels) {
                frame.closeAsyncIterator(record, after: exit, completion: finish)
                return
            }
            let next = frame.strictResult {
                try frame.interpreter.step()
                return try frame.interpreter.call(record.next, this: .object(record.iterator), [])
            }
            switch next {
            case .failure(let error): finish(.failure(error))
            case .success(let result): frame.awaitValue(result, completion: resume)
            }
        }

        func resume(_ result: Result<JSValue, Error>) {
            switch frame.strictResult({ try frame.interpreter.iteratorStepValue(result.get()) }) {
            case .failure(let error): finish(.failure(error))
            case .success(nil): finish(.success(.normal(.undefined)))
            case .success(let item?):
                frame.runIteration(item, binding: binding, body: body, completion: advance)
            }
        }
        advance(.success(.normal(nil)))
    }

    private func closeAsyncIterator(
        _ iterator: JSIteratorRecord,
        after exit: Result<JSCompletion, Error>,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let throwing: Bool
        if case .failure(let error) = exit, !(error is JSGeneratorReturn) {
            guard interpreter.catchValue(for: error) != nil else {
                completion(exit)
                return
            }
            throwing = true
        } else {
            throwing = false
        }
        let depth = keep(Self.held(exit))
        unowned let frame = self
        func closed(_ result: Result<JSValue, Error>) {
            let pending = frame.completion(at: depth)
            frame.release(from: depth)
            switch result {
            case .failure(let error) where !throwing || frame.interpreter.catchValue(for: error) == nil:
                completion(.failure(error))
            case .success(.object): completion(pending)
            case .success where !throwing:
                completion(.failure(JSError.type("an iterator result must be an object")))
            default: completion(pending)
            }
        }
        switch strictResult({ try interpreter.iteratorReturn(iterator) }) {
        case .failure(let error): closed(.failure(error))
        case .success(nil):
            release(from: depth)
            completion(exit)
        case .success(let result?): awaitValue(result, completion: closed)
        }
    }

    private func executeIterationBody(
        _ iterator: JSIterationSource,
        binding: JSIterationBinding,
        body: JSStatement,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self
        // The iterator and the loop's completion value outlive a suspended body.
        let depth = keep(.iterator(iterator), .value(.undefined))

        func finish(_ result: Result<JSCompletion, Error>) {
            frame.release(from: depth)
            completion(result)
        }

        // A synchronous iteration stays in this loop. Only a suspended body needs
        // to re-enter it, with the same iterator and the resumed completion.
        func drive(_ previous: Result<JSCompletion, Error>?) {
            let interpreter = frame.interpreter
            let saved = interpreter.beginCode(strict: frame.strict, referrer: frame.referrer)
            defer { interpreter.endCode(saved) }
            let record = frame.iterator(at: depth)
            var result = previous
            do {
                while true {
                    if let result {
                        var value = frame.value(at: depth + 1)
                        let exit = try interpreter.iterationExit(result, record, labels, &value)
                        frame.place(.value(value), at: depth + 1)
                        if let exit {
                            finish(.success(exit))
                            return
                        }
                    }
                    guard let item = try record.next(using: interpreter) else {
                        finish(.success(.normal(frame.value(at: depth + 1))))
                        return
                    }
                    result = immediate(
                        { frame.runIteration(item, binding: binding, body: body, completion: $0) },
                        afterSuspension: { drive($0) }
                    )
                    if result == nil { return }
                }
            } catch {
                finish(.failure(error))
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
        captures: Bool,
        labels: [JSString],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        let initialScope: JSScope
        if perIteration.isEmpty {
            initialScope = scope
        } else {
            initialScope = interpreter.makeScope(parent: scope)
            if let first = perIteration.first {
                interpreter.setStaticLayout(initialScope, first.layout)
            }
            interpreter.instantiate(JSDeclarations(lexicals: perIteration), in: initialScope)
        }
        // The nested frame holds the loop scope while the initializer is suspended.
        let setup = nestedExecution(initializer.map { [$0] } ?? [], in: initialScope)
        // A resource in a classic for head lives across all iterations.
        let ownsResources = initializer?.isResourceDeclaration == true
        let copiedBindings = (ownsResources || !captures) ? [] : perIteration
        setup.run { [unowned setup] result in
            func finish(_ result: Result<JSCompletion, Error>) {
                if ownsResources {
                    setup.disposeResources(after: result, completion: completion)
                } else {
                    completion(result)
                }
            }
            guard case .success(.normal) = result else { return finish(result) }
            let firstScope =
                copiedBindings.isEmpty ? setup.scope : setup.interpreter.copyBindings(of: setup.scope)
            setup.executeForIteration(
                test,
                update: update,
                body: body,
                perIteration: copiedBindings,
                labels: labels,
                scope: firstScope,
                completion: finish
            )
        }
    }

    /// Each step runs in a nested frame whose scope is the iteration's, which a suspended
    /// continuation reads back from that frame.
    private func executeForIteration(
        _ test: JSExpression?,
        update: JSExpression?,
        body: JSStatement,
        perIteration: [JSLexicalName],
        labels: [JSString],
        scope iterationScope: JSScope,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self
        let updates: [JSStatement] = update.map { [.expression($0)] } ?? []

        func resumeAfterUpdate(_ result: Result<JSCompletion, Error>, scope: JSScope) {
            guard case .success(.normal) = result else {
                completion(result)
                return
            }
            frame.executeForIteration(
                test,
                update: update,
                body: body,
                perIteration: perIteration,
                labels: labels,
                scope: scope,
                completion: completion
            )
        }

        func resumeAfterBody(_ result: Result<JSCompletion, Error>, scope: JSScope) {
            if let exit = frame.interpreter.loopExit(result, labels: labels) {
                completion(exit)
                return
            }
            let updateScope = perIteration.isEmpty ? scope : frame.interpreter.copyBindings(of: scope)
            let updating = frame.nestedExecution(updates, in: updateScope)
            if let result = immediate(
                { updating.run($0) },
                afterSuspension: { [unowned updating] in resumeAfterUpdate($0, scope: updating.scope) }
            ) {
                resumeAfterUpdate(result, scope: updateScope)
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
                let running = frame.nestedExecution([body], in: scope)
                if let result = immediate(
                    { running.run($0) },
                    afterSuspension: { [unowned running] in resumeAfterBody($0, scope: running.scope) }
                ) {
                    resumeAfterBody(result, scope: scope)
                }
            }
        }

        var currentScope = iterationScope
        while true {
            if let test {
                let testing = nestedExecution(in: currentScope)
                guard
                    let result = immediate(
                        { testing.evaluate(test, completion: $0) },
                        afterSuspension: { [unowned testing] in resumeAfterTest($0, scope: testing.scope) }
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
            let running = nestedExecution([body], in: currentScope)
            guard
                let bodyResult = immediate(
                    { running.run($0) },
                    afterSuspension: { [unowned running] in resumeAfterBody($0, scope: running.scope) }
                )
            else {
                return
            }
            if let exit = interpreter.loopExit(bodyResult, labels: labels) {
                completion(exit)
                return
            }
            let updateScope = perIteration.isEmpty ? currentScope : interpreter.copyBindings(of: currentScope)
            let updating = nestedExecution(updates, in: updateScope)
            guard
                let updateResult = immediate(
                    { updating.run($0) },
                    afterSuspension: { [unowned updating] in resumeAfterUpdate($0, scope: updating.scope) }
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

    /// A frame owning a lexical environment releases its resources on every exit.
    /// Frames that merely evaluate part of a loop or reuse a parent's scope do not.
    private func runInScope(_ completion: @escaping (Result<JSCompletion, Error>) -> Void) {
        run { [unowned self] in self.disposeResources(after: $0, completion: completion) }
    }

    private func disposeResources(
        after result: Result<JSCompletion, Error>,
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        guard !scope.resources.isEmpty else { return completion(result) }
        let depth = keep(Self.held(result))
        unowned let frame = self
        var disposal = JSResourceDisposal()
        func resume(_ previous: Result<JSValue, Error>?) {
            var resumed = previous
            var pending = frame.completion(at: depth)
            while let value = disposal.next(
                in: frame.scope,
                using: frame.interpreter,
                pending: &pending,
                resumed: resumed
            ) {
                frame.place(Self.held(pending), at: depth)
                resumed = immediate({ frame.awaitValue(value, completion: $0) }, afterSuspension: resume)
                if resumed == nil { return }
            }
            frame.release(from: depth)
            completion(pending)
        }
        resume(nil)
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
                    afterSuspension: { [unowned self] result in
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

    private func executeDeclarations(
        _ kind: JSVariableKind,
        _ declarations: [JSVariableDeclarator],
        completion: @escaping (Result<JSCompletion, Error>) -> Void
    ) {
        unowned let frame = self
        var index = 0

        func initialize(
            _ declaration: JSVariableDeclarator,
            completion: @escaping (Result<Void, Error>) -> Void
        ) {
            func bind(_ result: Result<JSValue, Error>) {
                if let pattern = declaration.pattern, case .success(let value) = result {
                    frame.bind(pattern, to: value, mode: JSBindingMode(kind), completion: completion)
                } else {
                    completion(
                        frame.strictResult {
                            let value = try result.get()
                            try frame.interpreter.declare(kind, declaration, in: frame.scope) { value }
                        }
                    )
                }
            }
            if let initializer = declaration.initializer {
                frame.evaluate(initializer, completion: bind)
            } else {
                bind(.success(.undefined))
            }
        }

        func drive(_ previous: Result<Void, Error>) {
            var result = previous
            while case .success = result, index < declarations.count {
                let declaration = declarations[index]
                index += 1
                guard
                    let next = immediate({ initialize(declaration, completion: $0) }, afterSuspension: drive)
                else { return }
                result = next
            }
            completion(result.map { .normal(nil) })
        }
        drive(.success(()))
    }

    /// The pending source, iterators and references stay visible to cycle collection.
    private func bind(
        _ pattern: JSPattern,
        to value: JSValue,
        mode: JSBindingMode,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard Self.containsAwait(pattern) else {
            completion(strictResult { try interpreter.bind(pattern, to: value, mode: mode, in: scope) })
            return
        }
        let start = strictResult {
            try JSDestructuring(pattern, value: value, mode: mode, using: interpreter)
        }
        switch start {
        case .failure(let error): completion(.failure(error))
        case .success(let binding):
            let depth = keep(.binding(binding))
            unowned let pending = binding
            unowned let frame = self
            func drive(_ resumed: Result<JSValue, Error>?) {
                var input = resumed
                do {
                    while let expression = try frame.strictResult({
                        try pending.advance(input, using: frame.interpreter, in: frame.scope)
                    }).get() {
                        input = immediate(
                            { frame.evaluate(expression, completion: $0) },
                            afterSuspension: drive
                        )
                        if input == nil { return }
                    }
                    frame.release(from: depth)
                    completion(.success(()))
                } catch {
                    frame.release(from: depth)
                    completion(.failure(error))
                }
            }
            drive(nil)
        }
    }

    // MARK: Expressions

    /// Class heritage and computed names use the enclosing function's suspension
    /// context, but the class's strict environment and uninitialized name binding.
    private func evaluateClass(_ node: JSClassNode, completion: @escaping (Result<JSValue, Error>) -> Void) {
        let child = JSAsyncExecution(
            interpreter: interpreter,
            statements: [],
            scope: interpreter.classScope(node, in: scope),
            strict: true,
            generator: generator,
            parent: self
        )
        unowned let frame = child
        var keys: [JSPropertyKey] = []
        var index = 0

        func members(_ resumed: Result<JSValue, Error>?) {
            var result = resumed
            do {
                while index < node.members.count {
                    let member = node.members[index]
                    if case .computed(let expression) = member.key {
                        if result == nil {
                            result = immediate(
                                { frame.evaluate(expression, completion: $0) },
                                afterSuspension: members
                            )
                        }
                        guard let computed = result else { return }
                        keys.append(
                            try frame.strictResult {
                                try frame.interpreter.classKey(computed.get(), isStatic: member.isStatic)
                            }.get()
                        )
                        result = nil
                    }
                    index += 1
                }
                guard case .object(let constructor) = frame.value(at: 0),
                    case .object(let prototype) = frame.value(at: 1)
                else { preconditionFailure("class constructor and prototype must be objects") }
                completion(
                    frame.strictResult {
                        try frame.interpreter.finishClass(
                            node,
                            in: frame.scope,
                            constructor: constructor,
                            prototype: prototype,
                            keys: keys
                        )
                        return .object(constructor)
                    }
                )
            } catch {
                completion(.failure(error))
            }
        }

        func begin(_ heritage: Result<JSValue, Error>?) {
            do {
                let (constructor, prototype) = try frame.strictResult {
                    try frame.interpreter.beginClass(node, in: frame.scope, heritage: heritage?.get())
                }.get()
                _ = frame.keep(.value(.object(constructor)), .value(.object(prototype)))
                members(nil)
            } catch {
                completion(.failure(error))
            }
        }

        withExtendedLifetime(child) {
            if let heritage = node.heritage {
                child.evaluate(heritage) { begin($0) }
            } else {
                begin(nil)
            }
        }
    }

    private func evaluate(_ expression: JSExpression, completion: @escaping (Result<JSValue, Error>) -> Void)
    {
        let saved = interpreter.beginCode(strict: strict, referrer: referrer)
        defer { interpreter.endCode(saved) }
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
        case .class(let node): evaluateClass(node, completion: completion)
        case .await(let operand):
            evaluate(operand) { [unowned self] result in
                switch result {
                case .success(let value): self.awaitValue(value, completion: completion)
                case .failure(let error): completion(.failure(error))
                }
            }
        case .yieldStar(let operand):
            guard let isAsync = generator?.isAsync else {
                completion(.failure(JSError.syntax("yield outside a generator function")))
                return
            }
            evaluate(operand) { [unowned self] result in
                do {
                    let source = try result.get()
                    let iterator =
                        try isAsync
                        ? self.interpreter.getAsyncIterator(source) : self.interpreter.getIterator(source)
                    self.delegate(iterator, isAsync: isAsync, completion: completion)
                } catch {
                    completion(.failure(error))
                }
            }
        case .yield(let operand):
            guard let generator else {
                completion(.failure(JSError.syntax("yield outside a generator function")))
                return
            }
            let yielded = generator.isAsync ? JSExpression.await(operand ?? .literal(.undefined)) : operand
            if let yielded {
                evaluate(yielded) { [unowned self, weak generator] result in
                    switch result {
                    case .failure(let error): completion(.failure(error))
                    case .success(let value):
                        generator?.suspend(
                            self,
                            result: self.interpreter.iteratorResult(value, done: false),
                            continuation: completion
                        )
                    }
                }
            } else {
                generator.suspend(
                    self,
                    result: interpreter.iteratorResult(.undefined, done: false),
                    continuation: completion
                )
            }
        case .sequence(let expressions):
            evaluateSequence(expressions, completion: completion)
        case .conditional(let condition, let consequent, let alternative):
            evaluate(condition) { [unowned self] result in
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
            evaluate(object) { [unowned self] result in
                completion(
                    Result {
                        let name = try self.interpreter.privateName(name, in: self.scope)
                        return try self.interpreter.hasPrivate(name, in: result.get())
                    }
                )
            }
        case .binary(let left, let operation, let right):
            evaluate(left) { [unowned self] result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let lhs):
                    switch operation {
                    case .logicalAnd:
                        if JSInterpreter.toBoolean(lhs) {
                            self.evaluate(right, completion: completion)
                        } else {
                            completion(.success(lhs))
                        }
                    case .logicalOr:
                        if JSInterpreter.toBoolean(lhs) {
                            completion(.success(lhs))
                        } else {
                            self.evaluate(right, completion: completion)
                        }
                    case .nullishCoalescing:
                        if JSInterpreter.isNullish(lhs) {
                            self.evaluate(right, completion: completion)
                        } else {
                            completion(.success(lhs))
                        }
                    default:
                        let depth = self.keep(.value(lhs))
                        self.evaluate(right) { [unowned self] result in
                            let lhs = self.value(at: depth)
                            self.release(from: depth)
                            switch result {
                            case .success(let rhs):
                                completion(Result { try self.interpreter.applyBinary(operation, lhs, rhs) })
                            case .failure(let error): completion(.failure(error))
                            }
                        }
                    }
                }
            }
        case .unary(.delete, .member(let object, let key, _)):
            evaluateMember(object, key) { [unowned self] result in
                completion(
                    self.strictResult {
                        let (base, name) = try result.get()
                        return .boolean(try self.interpreter.deleteMember(base, name))
                    }
                )
            }
        case .unary(let operation, let operand):
            evaluate(operand) { [unowned self] result in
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
            evaluate(specifier) { [unowned self] specifierResult in
                switch specifierResult {
                case .failure(let error): completion(.failure(error))
                case .success(let specifier):
                    guard let options else {
                        completion(
                            self.strictResult {
                                try self.interpreter.dynamicImport(specifier, options: nil)
                            }
                        )
                        return
                    }
                    let depth = self.keep(.value(specifier))
                    self.evaluate(options) { [unowned self] optionsResult in
                        let specifier = self.value(at: depth)
                        self.release(from: depth)
                        completion(
                            optionsResult.flatMap { options in
                                self.strictResult {
                                    try self.interpreter.dynamicImport(
                                        specifier,
                                        options: options
                                    )
                                }
                            }
                        )
                    }
                }
            }
        case .destructure(let pattern, let source):
            evaluate(source) { [unowned self] result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let value):
                    let depth = self.keep(.value(value))
                    self.bind(pattern, to: value, mode: .assign) { [unowned self] result in
                        let source = self.value(at: depth)
                        self.release(from: depth)
                        completion(result.map { source })
                    }
                }
            }
        case .assignment(let target, let operation, let value):
            captureAssignmentReference(target) { [unowned self] reference in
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
            evaluateInvocation(callee, arguments.expressions, completion: completion) {
                [unowned self] function, receiver, values in
                try self.interpreter.at(position) {
                    try self.interpreter.invoke(
                        callee,
                        function: function,
                        this: receiver,
                        arguments: values,
                        in: self.scope
                    )
                }
            }
        case .new(let callee, let arguments):
            evaluateInvocation(callee, arguments, completion: completion) {
                [unowned self] constructor, _, values in
                try self.interpreter.construct(callee, constructor: constructor, arguments: values)
            }
        case .member, .optionalMember:
            evaluateCallee(expression) { completion($0.map { $0.0 }) }
        case .optionalChain(let chain):
            evaluate(chain) { result in
                if case .failure(let error) = result, error is JSOptionalChainExit {
                    completion(.success(.undefined))
                } else {
                    completion(result)
                }
            }
        case .optionalCall(let callee, let arguments, let position):
            evaluateInvocation(callee, arguments, optional: true, completion: completion) {
                [unowned self] function, receiver, values in
                try self.interpreter.at(position) {
                    try self.interpreter.call(function, this: receiver, values)
                }
            }
        case .array(let elements):
            evaluateArray(elements, completion: completion)
        case .object(let properties):
            evaluateObject(properties, completion: completion)
        case .template(let strings, let expressions):
            var output = strings.first ?? ""
            evaluateOperands(
                expressions,
                append: { [unowned self] index, value in
                    try self.interpreter.appendSubstitution(
                        value ?? .undefined,
                        suffix: strings[index + 1],
                        to: &output
                    )
                },
                completion: { completion($0.map { .string(output) }) }
            )
        default:
            // As for statements, an untaken default does not require suspension.
            completion(Result { try interpreter.evaluate(expression, in: scope) })
        }
    }

    /// YieldExpression with delegation. The iterator remains on the active frame
    /// across both promise reactions and suspensions at the caller's yield point.
    private func delegate(
        _ iterator: JSIteratorRecord,
        isAsync: Bool,
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        let depth = keep(.iterator(.values(iterator)))
        unowned let frame = self
        unowned let record = iterator

        func finish(_ result: Result<JSValue, Error>) {
            frame.release(from: depth)
            completion(result)
        }

        func returned(_ result: Result<JSValue, Error>) {
            finish(result.flatMap { .failure(JSGeneratorReturn(value: $0)) })
        }

        func receive(_ result: Result<JSValue, Error>, operation: JSIteratorOperation) {
            let interpreter = frame.interpreter
            do {
                guard case .object(let object) = try result.get() else {
                    throw JSError.type("an iterator result must be an object")
                }
                if JSInterpreter.toBoolean(try interpreter.get(object, "done")) {
                    let value = try interpreter.get(object, "value")
                    if operation == .return { returned(.success(value)) } else { finish(.success(value)) }
                    return
                }
                // A synchronous delegate exposes its exact result without reading value.
                // AsyncGeneratorYield unwraps the result but does not await its value again.
                let yielded =
                    isAsync
                    ? interpreter.iteratorResult(try interpreter.get(object, "value"), done: false)
                    : .object(object)
                frame.generator?.suspend(frame, result: yielded, continuation: resume)
            } catch {
                finish(.failure(error))
            }
        }

        func resume(_ input: Result<JSValue, Error>) {
            let operation: JSIteratorOperation
            let value: JSValue
            switch input {
            case .success(let next): (operation, value) = (.next, next)
            case .failure(let abrupt as JSGeneratorReturn): (operation, value) = (.return, abrupt.value)
            case .failure(let error):
                guard let reason = frame.interpreter.catchValue(for: error) else {
                    finish(.failure(error))
                    return
                }
                (operation, value) = (.throw, reason)
            }
            do {
                let interpreter = frame.interpreter
                try interpreter.step()
                if let result = try interpreter.invokeIterator(
                    record,
                    operation: operation,
                    arguments: [value]
                ) {
                    if isAsync {
                        frame.awaitValue(result) { receive($0, operation: operation) }
                    } else {
                        receive(.success(result), operation: operation)
                    }
                } else if operation == .return {
                    if isAsync {
                        frame.awaitValue(value, completion: returned)
                    } else {
                        returned(.success(value))
                    }
                } else {
                    let missing = JSError.type("delegate has no throw method")
                    if isAsync {
                        frame.closeAsyncIterator(record, after: .success(.normal(nil))) { result in
                            finish(result.flatMap { _ in .failure(missing) })
                        }
                    } else {
                        try interpreter.iteratorClose(record)
                        finish(.failure(missing))
                    }
                }
            } catch {
                finish(.failure(error))
            }
        }

        resume(.success(.undefined))
    }

    private func executeSynchronously(_ statement: JSStatement) throws -> JSCompletion {
        let saved = interpreter.beginCode(strict: strict, referrer: referrer)
        defer { interpreter.endCode(saved) }
        return try interpreter.execute(statement, in: scope)
    }

    private func strictResult<Value>(_ operation: () throws -> Value) -> Result<Value, Error> {
        let saved = interpreter.beginCode(strict: strict, referrer: referrer)
        defer { interpreter.endCode(saved) }
        return Result(catching: operation)
    }

    /// Only the last value is the result, so nothing waits between the expressions.
    private func evaluateSequence(
        _ expressions: [JSExpression],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        guard !expressions.isEmpty else {
            completion(.success(.undefined))
            return
        }
        unowned let frame = self
        var index = 0

        func resume(_ result: Result<JSValue, Error>) {
            guard case .success = result, index < expressions.count - 1 else {
                completion(result)
                return
            }
            index += 1
            drive()
        }

        func drive() {
            while true {
                guard
                    let result = immediate(
                        { frame.evaluate(expressions[index], completion: $0) },
                        afterSuspension: resume
                    )
                else {
                    return
                }
                guard case .success = result, index < expressions.count - 1 else {
                    completion(result)
                    return
                }
                index += 1
            }
        }
        drive()
    }

    /// Calls and constructions both evaluate the target before the arguments.
    private func evaluateInvocation(
        _ callee: JSExpression,
        _ arguments: [JSExpression],
        optional: Bool = false,
        completion: @escaping (Result<JSValue, Error>) -> Void,
        invoke: @escaping (JSValue, JSValue, [JSValue]) throws -> JSValue
    ) {
        evaluateCallee(callee) { [unowned self] target in
            switch target {
            case .failure(let error): completion(.failure(error))
            case .success(let (function, receiver)):
                if optional, JSInterpreter.isNullish(function) {
                    completion(.failure(JSOptionalChainExit()))
                    return
                }
                let depth = self.keep(.value(function), .value(receiver))
                self.evaluateArguments(arguments) { [unowned self] result in
                    let function = self.value(at: depth)
                    let receiver = self.value(at: depth + 1)
                    self.release(from: depth)
                    completion(self.strictResult { try invoke(function, receiver, result.get()) })
                }
            }
        }
    }

    /// Reads and calls use the value of a reference. Assignment and delete need
    /// the reference itself and must not invoke a getter.
    private func evaluateMember(
        _ object: JSExpression,
        _ key: JSExpression,
        optional: Bool = false,
        completion: @escaping (Result<(JSValue, JSValue), Error>) -> Void
    ) {
        evaluate(object) { [unowned self] result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let base):
                if optional, JSInterpreter.isNullish(base) {
                    completion(.failure(JSOptionalChainExit()))
                    return
                }
                let depth = self.keep(.value(base))
                self.evaluate(key) { [unowned self] result in
                    let base = self.value(at: depth)
                    self.release(from: depth)
                    completion(result.map { (base, $0) })
                }
            }
        }
    }

    private func evaluateCallee(
        _ expression: JSExpression,
        completion: @escaping (Result<(JSValue, JSValue), Error>) -> Void
    ) {
        guard Self.containsSuspension(expression) else {
            completion(strictResult { try interpreter.evaluateCallee(expression, in: scope) })
            return
        }
        unowned let frame = self
        func read(_ result: Result<(JSValue, JSValue), Error>) {
            completion(
                frame.strictResult {
                    let (receiver, key) = try result.get()
                    let name = try frame.interpreter.propertyKey(key, of: receiver)
                    return (try frame.interpreter.getValue(receiver, name), receiver)
                }
            )
        }
        switch expression {
        case .member(let object, let key, _):
            evaluateMember(object, key, completion: read)
        case .optionalMember(let object, let key):
            evaluateMember(object, key, optional: true, completion: read)
        case .optionalChain(let chain):
            evaluateCallee(chain) { result in
                if case .failure(let error) = result, error is JSOptionalChainExit {
                    completion(.success((.undefined, .undefined)))
                } else {
                    completion(result)
                }
            }
        case .superMember, .privateMember, .optionalPrivateMember:
            completion(strictResult { try interpreter.evaluateCallee(expression, in: scope) })
        default:
            evaluate(expression) { result in
                completion(result.map { ($0, .undefined) })
            }
        }
    }

    private func captureAssignmentReference(
        _ target: JSExpression,
        completion: @escaping (Result<JSReference, Error>) -> Void
    ) {
        switch target {
        case .member(let object, let key, _) where Self.containsSuspension(target):
            evaluateMember(object, key) { completion($0.map { .property($0.0, $0.1) }) }
        default:
            completion(strictResult { try interpreter.assignmentReference(target, in: scope) })
        }
    }

    private func evaluateAssignment(
        _ reference: JSReference,
        operation: JSAssignmentOperator,
        value: JSExpression,
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        var reference = reference
        switch strictResult({ try interpreter.prepareAssignment(&reference, operation) }) {
        case .failure(let error): completion(.failure(error))
        case .success(.shortCircuit(let existing)): completion(.success(existing))
        case .success(.evaluate(let previous)):
            let depth = keep(.reference(reference), .value(previous))
            evaluate(value) { [unowned self] result in
                let reference = self.reference(at: depth)
                let previous = self.optionalValue(at: depth + 1)
                self.release(from: depth)
                completion(
                    self.strictResult {
                        try self.interpreter.finishAssignment(
                            reference,
                            operation,
                            previous: previous,
                            right: result.get()
                        )
                    }
                )
            }
        }
    }

    private func evaluateArguments(
        _ arguments: [JSExpression],
        completion: @escaping (Result<[JSValue], Error>) -> Void
    ) {
        evaluateList(arguments) { completion($0.map { $0.compactMap { $0 } }) }
    }

    private func evaluateArray(
        _ elements: [JSExpression?],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        evaluateList(elements) { [unowned self] result in
            completion(
                result.map { values in
                    let array = self.interpreter.makeArray()
                    for (position, value) in values.enumerated() {
                        if let value { array.defineOwn(String(position), JSProperty(slot: .data(value))) }
                    }
                    array.arrayLength = values.count
                    return .object(array)
                }
            )
        }
    }

    /// Only an array elision leaves a hole. List elements stay visible to cycle collection.
    private func evaluateList(
        _ elements: [JSExpression?],
        completion: @escaping (Result<[JSValue?], Error>) -> Void
    ) {
        let depth = held.count
        evaluateOperands(
            elements,
            append: { [unowned self] _, value in
                self.held.append(.value(value))
            },
            completion: { [unowned self] result in
                let values = result.map { (depth..<self.held.count).map(self.optionalValue(at:)) }
                self.release(from: depth)
                completion(values)
            }
        )
    }

    /// Consume each substitution or spread before evaluating the next operand.
    private func evaluateOperands(
        _ elements: [JSExpression?],
        append: @escaping (Int, JSValue?) throws -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        unowned let frame = self
        var index = 0
        func drive(_ resumed: Result<JSValue, Error>?) {
            let interpreter = frame.interpreter
            let saved = interpreter.beginCode(strict: frame.strict, referrer: frame.referrer)
            defer { interpreter.endCode(saved) }
            var input = resumed
            do {
                while index < elements.count {
                    guard let element = elements[index] else {
                        try append(index, nil)
                        index += 1
                        continue
                    }
                    let (expression, spread) = element.listOperand
                    guard
                        let result = input
                            ?? immediate(
                                { frame.evaluate(expression, completion: $0) },
                                afterSuspension: drive
                            )
                    else { return }
                    input = nil
                    let value = try result.get()
                    if spread {
                        for item in try interpreter.iterate(value) { try append(index, item) }
                    } else {
                        try append(index, value)
                    }
                    index += 1
                }
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
        drive(nil)
    }

    /// Install each property before evaluating the next one. The frame holds the partial object
    /// across both key and value suspensions, including any methods that refer back to it.
    private func evaluateObject(
        _ properties: [JSPropertyNode],
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        unowned let frame = self
        let depth = keep(.value(.object(interpreter.makeObject())))
        var index = 0
        var key: JSPropertyKey?

        func drive(_ resumed: Result<JSValue, Error>?) {
            let interpreter = frame.interpreter
            let saved = interpreter.beginCode(strict: frame.strict, referrer: frame.referrer)
            defer { interpreter.endCode(saved) }
            guard case .object(let object) = frame.value(at: depth) else {
                preconditionFailure("expected the object being initialized")
            }
            var result = resumed
            do {
                while index < properties.count {
                    let property = properties[index]
                    let operand: JSExpression
                    switch property.key {
                    case .fixed(let name):
                        key = .string(name)
                        operand = property.value
                    case .computed(let expression):
                        operand = key == nil ? expression : property.value
                    }
                    guard
                        let evaluated = result
                            ?? immediate(
                                { frame.evaluate(operand, completion: $0) },
                                afterSuspension: drive
                            )
                    else { return }
                    result = nil
                    let value = try evaluated.get()
                    if let key {
                        try interpreter.define(property, on: object, key: key, value: value)
                    } else {
                        key = try interpreter.toPropertyKey(value)
                        continue
                    }
                    key = nil
                    index += 1
                }
                frame.release(from: depth)
                completion(.success(.object(object)))
            } catch {
                frame.release(from: depth)
                completion(.failure(error))
            }
        }
        drive(nil)
    }

    func awaitValue(_ value: JSValue, completion: @escaping (Result<JSValue, Error>) -> Void) {
        do {
            let continuation = JSAwaitContinuation(frame: self, generator: generator, completion: completion)
            try interpreter.awaitValue(value, capturing: continuation) { continuation, _, result in
                try continuation.resume(with: result)
            }
        } catch { completion(.failure(error)) }
    }

    /// Continues the async call once the awaited promise settles.
    fileprivate func resume(
        _ completion: (Result<JSValue, Error>) -> Void,
        with result: Result<JSValue, Error>
    ) throws {
        if let generator {
            completion(result)
            try generator.drain(in: interpreter)
            return
        }
        guard let call, !call.completed else { return }
        interpreter.sourceStack?.push(call.functionName, call.function)
        defer { interpreter.sourceStack?.pop() }
        completion(result)
        if let failure = call.failure { throw failure }
    }

    private static func containsAwait(_ pattern: JSPattern) -> Bool {
        func suspends(_ element: JSPatternElement) -> Bool {
            element.initializer.map(containsAwait) == true || containsAwait(element.pattern)
        }
        switch pattern {
        case .target(let expression): return containsAwait(expression)
        case .array(let elements, let rest):
            return elements.contains { $0.map(suspends) == true } || rest.map(containsAwait) == true
        case .object(let properties, let rest):
            return properties.contains { property in
                if suspends(property.element) { return true }
                if case .computed(let key) = property.key { return containsAwait(key) }
                return false
            } || rest.map(containsAwait) == true
        }
    }

    private static func containsAwait(_ node: JSClassNode) -> Bool {
        node.heritage.map(containsAwait) == true
            || node.members.contains { member in
                if case .computed(let expression) = member.key { return containsAwait(expression) }
                return false
            }
    }

    private static func containsAwait(_ statement: JSStatement) -> Bool {
        switch statement {
        case .located(_, let body): return containsAwait(body)
        case .classDeclaration(let node): return containsAwait(node)
        case .expression(let expression), .return(let expression?), .moduleDefault(let expression):
            return containsAwait(expression)
        case .variable(let kind, let declarations):
            return kind == .awaitUsing
                || declarations.contains {
                    $0.initializer.map(containsAwait) == true || $0.pattern.map(containsAwait) == true
                }
        case .throw(let expression): return containsAwait(expression)
        case .block(let block): return block.statements.contains(where: containsAwait)
        case .if(let test, let yes, let no):
            return containsAwait(test) || containsAwait(yes) || no.map(containsAwait) == true
        case .while(let test, let body), .doWhile(let body, let test):
            return containsAwait(test) || containsAwait(body)
        case .for(let initializer, let test, let update, let body, _, _):
            return initializer.map(containsAwait) == true || test.map(containsAwait) == true
                || update.map(containsAwait) == true || containsAwait(body)
        case .forIn(let kind, let target, let object, let body, let iteration, _):
            return kind == .awaitUsing || iteration == .awaitOf || containsAwait(object)
                || containsAwait(target)
                || containsAwait(body)
        case .try(let block, let parameter, let handler, let finalizer):
            return block.statements.contains(where: containsAwait) || parameter.map(containsAwait) == true
                || handler?.statements.contains(where: containsAwait) == true
                || finalizer?.statements.contains(where: containsAwait) == true
        case .switch(let expression, let cases, _, _):
            return containsAwait(expression)
                || cases.contains {
                    $0.test.map(containsAwait) == true || $0.body.contains(where: containsAwait)
                }
        case .with(let object, let body): return containsAwait(object) || containsAwait(body)
        case .labeled(_, let statement): return containsAwait(statement)
        default: return false
        }
    }

    private static func containsSuspension(_ statement: JSStatement) -> Bool {
        containsAwait(statement)
    }

    private static func containsAwait(_ expression: JSExpression) -> Bool {
        switch expression {
        case .class(let node): return containsAwait(node)
        case .await, .yield, .yieldStar: return true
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
        case .binary(let a, _, let b), .assignment(let a, _, let b), .member(let a, let b, _),
            .optionalMember(let a, let b):
            return containsAwait(a) || containsAwait(b)
        case .destructure(let pattern, let value): return containsAwait(value) || containsAwait(pattern)
        case .dynamicImport(let specifier, let options):
            return containsAwait(specifier) || options.map(containsAwait) == true
        case .call(let callee, let values, _):
            return containsAwait(callee) || values.expressions.contains(where: containsAwait)
        case .new(let callee, let values),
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

extension JSInterpreter {
    func awaitValue<Owner: JSReferenceHolder>(
        _ value: JSValue,
        capturing owner: Owner,
        resume: @escaping (Owner, JSInterpreter, Result<JSValue, Error>) throws -> Void
    ) throws {
        let promise = try promiseResolve(value)
        let fulfill = makeBuiltin("", 1, capturing: owner) { owner, interpreter, arguments in
            try resume(owner, interpreter, .success(arguments.at(0)))
            return .undefined
        }
        let reject = makeBuiltin("", 1, capturing: owner) { owner, interpreter, arguments in
            try resume(owner, interpreter, .failure(JSThrow(value: arguments.at(0))))
            return .undefined
        }
        try performPromiseThen(
            promise,
            onFulfilled: .object(fulfill),
            onRejected: .object(reject),
            capability: nil
        )
    }
}

/// The pending continuation of an `await`, which its fulfill and reject functions share.
private final class JSAwaitContinuation: JSReferenceHolder {
    // A temporary iterator may be released while an outstanding request still needs its generator.
    private let generator: JSGeneratorExecution?
    private var frame: JSAsyncExecution?
    private var completion: ((Result<JSValue, Error>) -> Void)?

    init(
        frame: JSAsyncExecution,
        generator: JSGeneratorExecution?,
        completion: @escaping (Result<JSValue, Error>) -> Void
    ) {
        self.generator = generator
        self.frame = frame
        self.completion = completion
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(record: frame)
        graph.visit(record: generator)
    }

    /// Only one of the two functions runs, once. The frames leave the record before the body
    /// continues, so a later pass does not find them here.
    func resume(with result: Result<JSValue, Error>) throws {
        guard let frame, let completion else { return }
        self.frame = nil
        self.completion = nil
        try frame.resume(completion, with: result)
    }
}

/// Runs a continuation-passing operation and returns its result if it finished before returning.
/// Otherwise `afterSuspension` receives the result later. Promise reactions call it from a job,
/// so resuming those paths never grows the native stack.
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
