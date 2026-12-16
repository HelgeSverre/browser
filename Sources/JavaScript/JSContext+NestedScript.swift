extension JSContext {
    /// Run a script inside an active host callback, preserving a thrown value
    /// for the caller's catch clause instead of converting it to a host error.
    package func evaluateNestedScript(_ source: String, sourceName: String) throws {
        try requireLive()
        guard interpreter.activations > 0 else { throw JSError.host("No active script") }
        let previous = interpreter.globalScope.dynamicImportReferrer
        defer { interpreter.globalScope.dynamicImportReferrer = previous }
        do {
            _ = try interpreter.run(interpreter.parse(source, sourceName: sourceName))
        } catch let diagnostic as JSSyntaxDiagnostic {
            throw JSError.syntax(diagnostic.message)
        }
    }
}
