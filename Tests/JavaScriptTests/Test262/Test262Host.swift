@testable import JavaScript

/// Records the single terminal signal required by an asynchronous Test262 scenario.
final class Test262Completion {
    enum Result {
        case pending
        case success
        case failure(JSValue)
        case duplicate
    }

    private(set) var result: Result = .pending

    func complete(with value: JSValue) {
        guard case .pending = result else {
            result = .duplicate
            return
        }
        if case .undefined = value {
            result = .success
        } else {
            result = .failure(value)
        }
    }
}

extension JSInterpreter {
    /// Defines the `$262` host object that INTERPRETING.md requires: `global`, `evalScript`,
    /// `detachArrayBuffer` and `gc`, and the global `print`. `createRealm` and `agent` remain
    /// unavailable because the engine has no second-realm host interface or agents.
    func installTest262Host(completion: Test262Completion? = nil) {
        let host = makeObject()
        host.defineOwn("global", .hidden(.object(globalObject)))
        method(host, "evalScript", 1) { interpreter, _, arguments, _ in
            guard case .string(let source) = arguments.first ?? .undefined else {
                throw JSError.type("$262.evalScript requires source text")
            }
            let program: JSProgramNode
            do {
                program = try interpreter.parse(source.text)
            } catch let failure as JSSyntaxFailure {
                throw JSThrow(value: .object(interpreter.makeError("SyntaxError", failure.message)))
            }
            return try interpreter.run(program)
        }
        method(host, "gc", 0) { _, _, _, _ in .undefined }
        method(host, "detachArrayBuffer", 1) { interpreter, _, arguments, _ in
            try interpreter.detachArrayBuffer(arguments.at(0))
            return .undefined
        }
        globalObject.defineOwn("$262", .hidden(.object(host)))
        // INTERPRETING.md also requires a global `print`; its output is not inspected.
        method(globalObject, "print", 1) { _, _, _, _ in .undefined }
        if let completion {
            method(globalObject, "$DONE", 1) { _, _, arguments, _ in
                completion.complete(with: arguments.first ?? .undefined)
                return .undefined
            }
        }
    }
}
