import Foundation

struct JSGeneratorReturn: Error, @unchecked Sendable {
    let value: JSValue
}

/// The generator's internal slots belong to the iterator, independently of its prototype.
/// Only a suspended iterator keeps a frame. The result is handed off to the caller of resume.
final class JSGeneratorExecution: JSReferenceHolder {
    enum Resume { case next, `throw`, `return` }

    private enum State {
        /// Before the first next(), the frame has no yield continuation.
        case suspended(JSAsyncExecution, ((Result<JSValue, Error>) -> Void)?)
        case executing
        case completed
    }

    private var state = State.completed
    private var outcome: Result<JSValue, Error>?

    init(interpreter: JSInterpreter, node: JSFunctionNode, scope: JSScope) {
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
        switch state {
        case .suspended(let frame, _):
            frame.visitGeneratorScopes(&graph)
        case .executing, .completed: break
        }
    }

    func resume(in interpreter: JSInterpreter, kind: Resume, value: JSValue) throws -> JSValue {
        if case .suspended(_, nil) = state, kind != .next { state = .completed }
        switch state {
        case .completed:
            if kind == .throw { throw JSThrow(value: value) }
            return interpreter.iteratorResult(kind == .return ? value : .undefined, done: true)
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
                case .return: continuation(.failure(JSGeneratorReturn(value: value)))
                }
            } else {
                frame.startGenerator { [weak self] completion in self?.complete(completion) }
            }
        }
        defer { outcome = nil }
        guard let outcome else {
            state = .completed
            throw JSError.type("generator did not yield or complete")
        }
        let value = try outcome.get()
        if case .completed = state { return interpreter.iteratorResult(value, done: true) }
        return interpreter.iteratorResult(value, done: false)
    }

    func suspend(
        _ frame: JSAsyncExecution,
        value: JSValue,
        continuation: @escaping (Result<JSValue, Error>) -> Void
    ) {
        state = .suspended(frame, continuation)
        outcome = .success(value)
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
    func makeGenerator(_ node: JSFunctionNode, function: JSObject, scope: JSScope) throws -> JSObject {
        let prototype = try prototype(forNew: function, default: generatorPrototypeObject)
        let iterator = makeObject(prototype: prototype)
        iterator.generator = JSGeneratorExecution(interpreter: self, node: node, scope: scope)
        return iterator
    }

    func resumeGenerator(_ value: JSValue, kind: JSGeneratorExecution.Resume, arguments: [JSValue]) throws
        -> JSValue
    {
        guard case .object(let iterator) = value, iterator.realm === realm, let generator = iterator.generator
        else { throw JSError.type("generator method requires a generator") }
        return try generator.resume(in: self, kind: kind, value: arguments.at(0))
    }
}
