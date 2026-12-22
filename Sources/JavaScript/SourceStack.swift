/// Source records retain no JavaScript values, source text or environments.
/// Script-visible traces must omit muted frames, including their function names.
package struct JSSourcePosition: Sendable {
    package let address: String
    /// Embedder policy for this evaluation, independent of the display address.
    package let redactErrors: Bool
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

    package init(address: String, line: Int = 1, column: Int = 1, redactErrors: Bool = false) {
        self.address = address
        self.redactErrors = redactErrors
        self.line = line
        self.column = column
    }
}

/// The position of a statement or call in a compiled function.
final class JSSourceSite {
    let position: JSSourcePosition

    init(_ position: JSSourcePosition) { self.position = position }
}

package struct JSSourceFrame: Sendable {
    package var functionName: String?
    package var position: JSSourcePosition?
}

package struct JSExceptionDetails: Sendable {
    package let frames: [JSSourceFrame]
    package let errorClass: String?
    package let message: String?
}

/// Track source sites only when requested by the embedder. Snapshot on the
/// first unwind, before returning from the innermost JavaScript function.
final class JSSourceStack {
    /// A compiled function records its own site. `frame` then only holds the position of
    /// syntax that the evaluator runs for it.
    private struct Entry {
        var frame = JSSourceFrame(functionName: nil)
        var compiled: JSFramePointer?

        var resolved: JSSourceFrame {
            guard let compiled else { return frame }
            return JSSourceFrame(
                functionName: compiled.pointee.function.takeUnretainedValue().name,
                position: frame.position ?? compiled.pointee.site?.takeUnretainedValue().position
            )
        }
    }

    private var entry = Entry()
    private var callers: [Entry] = []
    private var depth = 0
    var unwinding: [JSSourceFrame]?
    var lastException: JSExceptionDetails?

    var current: JSSourceFrame { entry.resolved }

    func push(_ name: String?) {
        pushEmpty()
        entry.frame.functionName = name
    }

    func push(_ compiled: JSFramePointer) {
        pushEmpty()
        entry.compiled = compiled
    }

    /// Entries above the current depth stay empty.
    @inline(__always)
    private func pushEmpty() {
        if depth == callers.count { callers.append(Entry()) }
        swap(&entry, &callers[depth])
        depth += 1
    }

    func pop() {
        depth -= 1
        swap(&entry, &callers[depth])
        callers[depth].compiled = nil
        callers[depth].frame.functionName = nil
        callers[depth].frame.position = nil
    }

    var frames: [JSSourceFrame] {
        var result = [current]
        for caller in callers[..<depth].reversed() {
            let frame = caller.resolved
            if frame.position != nil || frame.functionName != nil { result.append(frame) }
        }
        return result
    }

    /// Keeps the frames of the first unwind.
    func snapshotUnwinding() {
        if unwinding == nil { unwinding = frames }
    }

    @inline(__always)
    func at<T>(_ position: JSSourcePosition, _ operation: () throws -> T) rethrows -> T {
        let saved = entry.frame.position
        entry.frame.position = position
        unwinding = nil
        defer { entry.frame.position = saved }
        do {
            let result = try operation()
            unwinding = nil
            return result
        } catch {
            snapshotUnwinding()
            throw error
        }
    }

    func report(_ error: Error) {
        defer { unwinding = nil }
        var errorClass: String?
        let message: String?
        switch error {
        case let thrown as JSThrow:
            // An Error has an intrinsic class and may have an own data message.
            // Never look up a prototype or ask a thrown object to describe itself.
            switch thrown.value {
            case .object(let object):
                if object.kind == .error, case .error(let name, let text) = thrown.value.inspection {
                    errorClass = name
                    message = text
                } else {
                    message = nil
                }
            case .symbol: message = "Symbol"
            default: message = thrown.value.description
            }
        case JSError.type(let text), JSError.range(let text), JSError.reference(let text),
            JSError.syntax(let text):
            message = text
        default: message = nil
        }
        lastException = JSExceptionDetails(
            frames: unwinding ?? [],
            errorClass: errorClass,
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
    /// Snapshot at construction, before a later throw or a change to the error's
    /// prototype. Reading own data slots avoids running user-defined getters.
    func captureStack(on error: JSObject, name: String, unwinding: Bool = false) {
        var text = name
        if let message = error.dataString("message"), !message.isEmpty {
            text += ": " + message
        }
        if let sourceStack {
            let frames = unwinding ? sourceStack.unwinding ?? sourceStack.frames : sourceStack.frames
            for frame in frames {
                guard let position = frame.position, !position.redactErrors else { continue }
                let location = "\(position.address):\(position.line):\(position.column)"
                if let function = frame.functionName, !function.isEmpty {
                    text += "\n    at \(function) (\(location))"
                } else {
                    text += "\n    at " + location
                }
            }
        }
        error.defineOwn("stack", .hidden(.string(text)))
    }

    /// Records the frames of an error before a compiled function handles it or returns.
    @inline(__always)
    func snapshotUnwinding() {
        if executionState.pointee.hasSourceStack { sourceStack?.snapshotUnwinding() }
    }

    @inline(__always)
    func at<T>(_ position: JSSourcePosition?, _ operation: () throws -> T) rethrows -> T {
        guard let sourceStack, let position else { return try operation() }
        return try sourceStack.at(position, operation)
    }
}
