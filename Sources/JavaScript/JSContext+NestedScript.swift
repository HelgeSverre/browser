extension JSContext {
    /// Run a script inside an active host callback, preserving a thrown value
    /// for the caller's catch clause instead of converting it to a host error.
    package func evaluateNestedScript(_ source: String, sourceName: String) throws {
        try requireLive()
        guard interpreter.activations > 0 else { throw JSError.host("No active script") }
        do {
            _ = try interpreter.run(
                interpreter.parse(source, sourceName: sourceName),
                wantsValue: false
            )
        } catch let diagnostic as JSSyntaxDiagnostic {
            throw JSError.syntax(diagnostic.message)
        }
    }

    /// Compile a non-constructible ordinary function in this realm. Object
    /// environments extend the global scope from outermost to innermost.
    package func compileFunction(
        name: String,
        parameters: String,
        body: String,
        objectEnvironments: [JSValue]
    ) throws -> JSValue {
        try perform {
            try interpreter.withActivation {
                guard objectEnvironments.count <= limits.maximumCallDepth else {
                    throw JSError.budgetExceeded("Too many object environments")
                }
                var scope = interpreter.globalScope
                for value in objectEnvironments {
                    guard case .object(let object) = value, object.realm === interpreter.realm else {
                        throw JSError.type("Expected an object from this context")
                    }
                    scope = try interpreter.withScope(value, in: scope)
                }
                try interpreter.step()
                let node = try JSParser.parseDynamicFunction(
                    parameters: parameters,
                    body: body,
                    isAsync: false,
                    isGenerator: false,
                    // HTML §8.1.8.1 gives an event handler no script or module.
                    referrer: nil,
                    limits: limits
                )
                node.name = name
                // Parse as a standalone body (no super), then omit [[Construct]].
                node.isMethod = true
                return .object(interpreter.makeFunction(node, scope: scope))
            }
        }
    }
}
