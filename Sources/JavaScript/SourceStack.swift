/// Source data is for the embedding application's local inspector only. None
/// of these records retain JavaScript values, source text or environments.
package struct JSSourcePosition: Sendable {
    package let address: String
    package private(set) var line: Int
    package private(set) var column: Int

    mutating func advance(_ scalar: Unicode.Scalar, afterCR: inout Bool) {
        if JSLexer.isLineTerminator(scalar) {
            if !afterCR || scalar != "\n" { line += 1 }
            column = 1
        } else {
            column += scalar.utf16.count
        }
        afterCR = scalar == "\r"
    }

    package init(address: String, line: Int = 1, column: Int = 1) {
        self.address = address
        self.line = line
        self.column = column
    }
}

package struct JSSourceFrame: Sendable {
    package let functionName: String?
    package var position: JSSourcePosition?
}

package struct JSExceptionDetails: Sendable {
    package let frames: [JSSourceFrame]
    package let message: String?
}

/// Track source sites only when requested by the embedder. Snapshot on the
/// first unwind, before returning from the innermost JavaScript function.
final class JSSourceStack {
    var current = JSSourceFrame(functionName: nil)
    private var callers: [JSSourceFrame] = []
    var unwinding: [JSSourceFrame]?
    var lastException: JSExceptionDetails?

    func push(_ name: String?) {
        callers.append(current)
        current = JSSourceFrame(functionName: name)
    }

    func pop() { current = callers.removeLast() }

    var frames: [JSSourceFrame] {
        var result = [current]
        for caller in callers.reversed().prefix(15) where caller.position != nil || caller.functionName != nil
        {
            result.append(caller)
        }
        return result
    }

    func at<T>(_ position: JSSourcePosition, _ operation: () throws -> T) rethrows -> T {
        let saved = current.position
        current.position = position
        unwinding = nil
        defer { current.position = saved }
        do {
            let result = try operation()
            unwinding = nil
            return result
        } catch {
            if unwinding == nil { unwinding = frames }
            throw error
        }
    }

    func report(_ error: Error) {
        defer { unwinding = nil }
        let message: String?
        switch error {
        case let thrown as JSThrow:
            // Never consult a prototype, invoke a trap or coerce a value.
            if case .object(let object) = thrown.value, object.kind == .error,
                case .data(.string(let text))? = object.storage["message"]?.slot
            {
                message = text
            } else {
                message = nil
            }
        case JSError.type(let text), JSError.range(let text), JSError.reference(let text),
            JSError.syntax(let text):
            message = text
        default: message = nil
        }
        lastException = JSExceptionDetails(
            frames: unwinding ?? [],
            message: message.map { jsDisplayText($0) }
        )
    }
}

extension JSContext {
    package func enableSourceTracking() {
        interpreter.sourceStack = JSSourceStack()
    }

    package var sourceFrames: [JSSourceFrame] { interpreter.sourceStack?.frames ?? [] }

    /// When a throw becomes a rejection, its original frames have already
    /// unwound. Explicit rejection instead reports the active call site.
    package var rejectionFrames: [JSSourceFrame] {
        interpreter.sourceStack?.unwinding ?? sourceFrames
    }

    package func takeExceptionDetails() -> JSExceptionDetails? {
        defer { interpreter.sourceStack?.lastException = nil }
        return interpreter.sourceStack?.lastException
    }
}

extension JSInterpreter {
    func at<T>(_ position: JSSourcePosition?, _ operation: () throws -> T) rethrows -> T {
        guard let sourceStack, let position else { return try operation() }
        return try sourceStack.at(position, operation)
    }
}
