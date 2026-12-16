@testable import JavaScript

extension JSInterpreter {
    /// Defines the `$262` host object that INTERPRETING.md requires: `global`, `evalScript` and `gc`, and the global `print`.
    /// `createRealm`, `detachArrayBuffer` and `agent` are absent because the engine has no second
    /// realm, array buffers or agents.
    func installTest262Host() {
        let host = makeObject()
        host.defineOwn("global", .hidden(.object(globalObject)))
        method(host, "evalScript", 1) { interpreter, _, arguments, _ in
            guard case .string(let source) = arguments.first ?? .undefined else {
                throw JSError.type("$262.evalScript requires source text")
            }
            let program: JSProgramNode
            do {
                program = try interpreter.parse(source)
            } catch let failure as JSSyntaxFailure {
                throw JSThrow(value: .object(interpreter.makeError("SyntaxError", failure.message)))
            }
            return try interpreter.run(program)
        }
        method(host, "gc", 0) { _, _, _, _ in .undefined }
        globalObject.defineOwn("$262", .hidden(.object(host)))
        // INTERPRETING.md also requires a global `print`; its output is not inspected.
        method(globalObject, "print", 1) { _, _, _, _ in .undefined }
    }
}
