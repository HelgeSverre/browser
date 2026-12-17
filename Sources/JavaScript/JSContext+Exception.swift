extension JSContext {
    /// Preserve a thrown value only while the host handles a synchronous call.
    /// Nested calls have independent slots. Nothing is attached to the host error.
    package func withExceptionCapture<Result>(_ operation: (_ take: () -> JSValue?) throws -> Result)
        rethrows -> Result
    {
        var exception: JSValue?
        let previous = interpreter.captureException
        interpreter.captureException = { exception = $0 }
        defer { interpreter.captureException = previous }
        return try operation {
            defer { exception = nil }
            return exception
        }
    }
}
