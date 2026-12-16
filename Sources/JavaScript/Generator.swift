import Foundation

struct JSGeneratorReturn: Error, @unchecked Sendable {
    let value: JSValue
}

final class JSGeneratorExecution {
    private enum State {
        case suspendedStart
        case suspendedYield((Result<JSValue, Error>) -> Void)
        case executing
        case completed
    }

    private let interpreter: JSInterpreter
    private let node: JSFunctionNode
    private let closure: JSScope
    private let function: JSObject
    private let receiver: JSValue
    private let arguments: [JSValue]
    private var state = State.suspendedStart
    private var result: JSValue?
    private var error: Error?

    init(
        interpreter: JSInterpreter,
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        receiver: JSValue,
        arguments: [JSValue]
    ) {
        self.interpreter = interpreter
        self.node = node
        self.closure = closure
        self.function = function
        self.receiver = receiver
        self.arguments = arguments
    }

    func resume(_ kind: Resume, value: JSValue) throws -> JSValue {
        switch state {
        case .completed:
            if case .throw = kind { throw JSThrow(value: value) }
            return interpreter.iteratorResult(kind == .return ? value : .undefined, done: true)
        case .executing:
            throw JSError.type("generator is already running")
        case .suspendedStart:
            if case .return = kind {
                state = .completed
                return interpreter.iteratorResult(value, done: true)
            }
            if case .throw = kind {
                state = .completed
                throw JSThrow(value: value)
            }
            try start()
        case .suspendedYield(let continuation):
            state = .executing
            switch kind {
            case .next: continuation(.success(value))
            case .throw: continuation(.failure(JSThrow(value: value)))
            case .return: continuation(.failure(JSGeneratorReturn(value: value)))
            }
        }
        if let error {
            self.error = nil
            throw error
        }
        return result ?? interpreter.iteratorResult(.undefined, done: true)
    }

    enum Resume { case next, `throw`, `return` }

    private func start() throws {
        state = .executing
        let environments = try interpreter.prepareUser(
            node,
            closure: closure,
            function: function,
            this: receiver,
            arguments,
            newTarget: nil
        )
        JSAsyncExecution(
            interpreter: interpreter,
            statements: node.body,
            scope: environments.body,
            strict: node.strict,
            onYield: { [weak self] value, continuation in self?.suspend(value, continuation) }
        ).startGenerator { [weak self] completion in self?.complete(completion) }
    }

    private func suspend(_ value: JSValue, _ continuation: @escaping (Result<JSValue, Error>) -> Void) {
        state = .suspendedYield(continuation)
        result = interpreter.iteratorResult(value, done: false)
    }

    private func complete(_ completion: Result<JSCompletion, Error>) {
        state = .completed
        switch completion {
        case .success(.returned(let value)): result = interpreter.iteratorResult(value, done: true)
        case .success: result = interpreter.iteratorResult(.undefined, done: true)
        case .failure(let error as JSGeneratorReturn):
            result = interpreter.iteratorResult(error.value, done: true)
        case .failure(let error):
            result = interpreter.iteratorResult(.undefined, done: true)
            self.error = error
        }
    }
}

final class JSGeneratorEntry {
    weak var iterator: JSObject?
    let execution: JSGeneratorExecution

    init(iterator: JSObject, execution: JSGeneratorExecution) {
        self.iterator = iterator
        self.execution = execution
    }
}

extension JSInterpreter {
    func startGeneratorUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue,
        _ arguments: [JSValue]
    ) throws -> JSObject {
        let prototype: JSObject
        if case .object(let value) = try get(function, "prototype") {
            prototype = value
        } else {
            prototype = generatorPrototypeObject
        }
        let iterator = makeObject(prototype: prototype)
        generators = generators.filter { $0.value.iterator != nil }
        let execution = JSGeneratorExecution(
            interpreter: self,
            node: node,
            closure: closure,
            function: function,
            receiver: this,
            arguments: arguments
        )
        generators[ObjectIdentifier(iterator)] = JSGeneratorEntry(iterator: iterator, execution: execution)
        return iterator
    }

    func resumeGenerator(_ value: JSValue, kind: JSGeneratorExecution.Resume, arguments: [JSValue]) throws
        -> JSValue
    {
        guard case .object(let iterator) = value,
            let entry = generators[ObjectIdentifier(iterator)], entry.iterator === iterator
        else { throw JSError.type("generator method requires a generator") }
        return try entry.execution.resume(kind, value: arguments.at(0))
    }
}
