import Foundation

struct JSGeneratorReturn: Error, @unchecked Sendable {
    let value: JSValue
}

/// The generator's internal slots belong to the iterator, independently of its prototype.
/// Only a suspended iterator keeps a frame. The result is handed off to the caller of resume.
final class JSGeneratorExecution: JSReferenceHolder {
    private enum State {
        /// Before the first next(), the frame has no yield continuation.
        case suspended(JSAsyncExecution, ((Result<JSValue, Error>) -> Void)?)
        case executing
        case completed
    }

    private struct Request {
        let kind: JSIteratorOperation
        let value: JSValue
        let promise: JSObject
    }

    let isAsync: Bool
    private var requests: [Request?] = []
    private var head = 0
    private var draining = false
    private var state = State.completed
    private var outcome: Result<JSValue, Error>?

    init(interpreter: JSInterpreter, node: JSFunctionNode, scope: JSScope) {
        isAsync = node.isAsync
        state = .suspended(
            JSAsyncExecution(
                interpreter: interpreter,
                statements: node.body,
                scope: scope,
                strict: node.strict,
                generator: self
            ),
            nil
        )
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        requests.claimStorage()
        for case let request? in requests {
            graph.visit(request.value)
            graph.visit(request.promise)
        }
        switch state {
        case .suspended(let frame, _): graph.visit(record: frame)
        case .executing, .completed: break
        }
    }

    func resume(in interpreter: JSInterpreter, kind: JSIteratorOperation, value: JSValue) throws -> JSValue {
        if isAsync {
            guard requests.count - head < interpreter.limits.maximumQueuedJobs else {
                throw JSError.budgetExceeded("maximumQueuedJobs reached")
            }
            let promise = interpreter.makePromise()
            requests.append(Request(kind: kind, value: value, promise: promise))
            try drain(in: interpreter)
            return .object(promise)
        }
        try advance(in: interpreter, kind: kind, value: value)
        return try result(in: interpreter)
    }

    /// Run until a yield, completion or await. Settling a promise can itself call next(),
    /// so only the outermost drain may advance the body or consume the head request.
    func drain(in interpreter: JSInterpreter) throws {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        while head < requests.count, let request = requests[head] {
            do {
                if case .executing = state { return }
                if outcome == nil {
                    try advance(in: interpreter, kind: request.kind, value: request.value)
                    if case .executing = state { return }
                }
                try interpreter.resolvePromise(request.promise, with: result(in: interpreter))
            } catch {
                guard let reason = interpreter.catchValue(for: error) else {
                    requests.removeAll()
                    head = 0
                    state = .completed
                    throw error
                }
                try interpreter.rejectPromise(request.promise, reason: reason)
            }
            requests[head] = nil
            head += 1
            if head * 2 >= requests.count {
                requests.removeFirst(head)
                head = 0
            }
        }
    }

    private func advance(in interpreter: JSInterpreter, kind: JSIteratorOperation, value: JSValue) throws {
        if case .suspended(_, nil) = state, kind != .next { state = .completed }
        switch state {
        case .completed:
            if kind == .throw { throw JSThrow(value: value) }
            if isAsync && kind == .return {
                // No frame remains to await a return before start or after completion.
                try interpreter.awaitValue(value, capturing: self) { generator, interpreter, result in
                    generator.state = .completed
                    generator.outcome = result
                    try generator.drain(in: interpreter)
                }
                state = .executing
            } else {
                outcome = .success(kind == .return ? value : .undefined)
            }
        case .executing:
            throw JSError.type("generator is already running")
        case .suspended(let frame, let continuation):
            guard interpreter.callDepth < interpreter.limits.maximumCallDepth else {
                throw JSError.range("maximumCallDepth reached")
            }
            interpreter.callDepth += 1
            defer { interpreter.callDepth -= 1 }
            state = .executing
            if let continuation {
                switch kind {
                case .next: continuation(.success(value))
                case .throw: continuation(.failure(JSThrow(value: value)))
                case .return where isAsync:
                    frame.awaitValue(value) { result in
                        continuation(result.flatMap { .failure(JSGeneratorReturn(value: $0)) })
                    }
                case .return: continuation(.failure(JSGeneratorReturn(value: value)))
                }
            } else {
                frame.startGenerator { [weak self] completion in self?.complete(completion) }
            }
        }
    }

    private func result(in interpreter: JSInterpreter) throws -> JSValue {
        defer { outcome = nil }
        guard let outcome else {
            state = .completed
            throw JSError.type("generator did not yield or complete")
        }
        let value = try outcome.get()
        if case .completed = state { return interpreter.iteratorResult(value, done: true) }
        return value
    }

    func suspend(
        _ frame: JSAsyncExecution,
        result: JSValue,
        continuation: @escaping (Result<JSValue, Error>) -> Void
    ) {
        state = .suspended(frame, continuation)
        outcome = .success(result)
    }

    private func complete(_ completion: Result<JSCompletion, Error>) {
        state = .completed
        switch completion {
        case .success(.returned(let value)): outcome = .success(value)
        case .success: outcome = .success(.undefined)
        case .failure(let error as JSGeneratorReturn): outcome = .success(error.value)
        case .failure(let error): outcome = .failure(error)
        }
    }
}

extension JSInterpreter {
    func generatorPrototype(isAsync: Bool) -> JSObject {
        isAsync ? asyncGeneratorPrototypeObject : generatorPrototypeObject
    }

    func makeGenerator(_ node: JSFunctionNode, function: JSObject, scope: JSScope) throws -> JSObject {
        let prototype = try prototype(forNew: function, default: generatorPrototype(isAsync: node.isAsync))
        let iterator = makeObject(prototype: prototype)
        registerScope(scope)
        iterator.generator = JSGeneratorExecution(interpreter: self, node: node, scope: scope)
        return iterator
    }

    func resumeGenerator(
        _ value: JSValue,
        kind: JSIteratorOperation,
        arguments: UnsafeBufferPointer<JSValue>,
        isAsync: Bool
    ) throws
        -> JSValue
    {
        if !isAsync, case .object(let iterator) = value, iterator.realm === realm,
            let coroutine = iterator.coroutine, !coroutine.isAsyncGenerator
        {
            let (value, outcome) = try resume(coroutine, kind, arguments.at(0))
            return outcome == .result ? value : iteratorResult(value, done: outcome == .returned)
        }
        if isAsync, case .object(let iterator) = value, iterator.realm === realm,
            let promise = try request(iterator, kind, arguments.at(0))
        {
            return .object(promise)
        }
        guard case .object(let iterator) = value, iterator.realm === realm,
            let generator = iterator.generator, generator.isAsync == isAsync
        else {
            guard isAsync else { throw JSError.type("generator method requires a generator") }
            let promise = makePromise()
            try rejectPromise(promise, reason: .object(makeError("TypeError", "expected an async generator")))
            return .object(promise)
        }
        return try generator.resume(in: self, kind: kind, value: arguments.at(0))
    }
}
