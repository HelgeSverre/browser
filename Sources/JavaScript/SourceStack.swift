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

/// The functions on the stack at one moment, innermost first.
///
/// Most traces are never read, and runaway recursion can have more than 100,000 functions on the stack.
/// So a trace only notes which instruction each function had reached, and `frames` looks up the rest.
struct JSTrace {
    /// A function that runs as bytecode and an instruction of it, or an index of `others`.
    private struct Place {
        let sites: JSCodeSites?
        let index: Int
    }

    private var places: [Place] = []
    private var others: [JSSourceFrame] = []

    mutating func append(_ frame: JSFramePointer) {
        let bytecode = frame.pointee.code.takeUnretainedValue()
        let word = frame.pointee.instruction.map { $0 - UnsafePointer(bytecode.words) }
        places.append(Place(sites: bytecode.sites, index: word ?? -1))
    }

    mutating func append(_ frame: JSSourceFrame) {
        places.append(Place(sites: nil, index: others.count))
        others.append(frame)
    }

    /// The functions that a trace shows. The innermost one is always among them.
    var frames: [JSSourceFrame] {
        var result: [JSSourceFrame] = []
        for place in places {
            let frame = place.sites?.frame(at: place.index) ?? others[place.index]
            if result.isEmpty || frame.position != nil || frame.functionName != nil { result.append(frame) }
        }
        return result
    }
}

/// The value of a `stack` property that nothing has read yet.
final class JSErrorStack {
    private let title: String
    private let trace: JSTrace

    init(title: String, _ trace: JSTrace) {
        self.title = title
        self.trace = trace
    }

    var text: String { title + JSInterpreter.traceText(trace.frames) }
}

package struct JSSourceFrame: Sendable {
    package var functionName: String?
    package var position: JSSourcePosition?
    /// The syntax or compiled code of the function while it is on the stack.
    var function: ObjectIdentifier?
}

package struct JSExceptionDetails: Sendable {
    package let frames: [JSSourceFrame]
    package let errorClass: String?
    package let message: String?
}

/// Track source sites only when requested by the embedder. Snapshot on the
/// first unwind, before returning from the innermost JavaScript function.
final class JSSourceStack {
    private let state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
    /// The innermost evaluated function. Compiled functions link their own frames.
    private var evaluated = JSSourceFrame(functionName: nil)
    private var callers: [JSSourceFrame] = []
    var unwinding: JSTrace? {
        didSet { state.pointee.hasUnwinding = unwinding != nil }
    }
    var lastException: JSExceptionDetails?

    init(state: UnsafeMutablePointer<JSInterpreter.ExecutionState>) { self.state = state }

    /// The running compiled function, or nil when an evaluated function runs.
    private var compiled: JSFramePointer? {
        guard let frame = state.pointee.frame, frame.pointee.sourceDepth == state.pointee.sourceDepth else {
            return nil
        }
        return frame
    }

    var current: JSSourceFrame {
        guard let compiled else { return evaluated }
        var trace = JSTrace()
        trace.append(compiled)
        return trace.frames[0]
    }

    func push(_ name: String?, _ function: ObjectIdentifier?) {
        let depth = state.pointee.sourceDepth
        if depth < callers.count {
            swap(&evaluated, &callers[depth])
        } else {
            callers.append(evaluated)
            evaluated = JSSourceFrame(functionName: nil)
        }
        state.pointee.sourceDepth = depth + 1
        evaluated.functionName = name
        evaluated.function = function
        evaluated.position = nil
    }

    func pop() {
        let depth = state.pointee.sourceDepth - 1
        state.pointee.sourceDepth = depth
        swap(&evaluated, &callers[depth])
        callers[depth] = JSSourceFrame(functionName: nil)
    }

    var trace: JSTrace {
        var result = JSTrace()
        let depth = state.pointee.sourceDepth
        var next = state.pointee.frame
        for level in stride(from: depth, through: 0, by: -1) {
            // Compiled functions that this evaluated function called.
            while let frame = next, frame.pointee.sourceDepth == level {
                result.append(frame)
                next = frame.pointee.caller
            }
            result.append(level == depth ? evaluated : callers[level])
        }
        return result
    }

    /// Keeps the frames of the first unwind.
    func snapshotUnwinding() {
        if unwinding == nil { unwinding = trace }
    }

    @inline(__always)
    func at<T>(_ position: JSSourcePosition, _ operation: () throws -> T) rethrows -> T {
        // The instruction that runs the syntax has the position of a function that runs as bytecode.
        if compiled != nil {
            unwinding = nil
            return try tracked(operation)
        }
        let saved = evaluated.position
        evaluated.position = position
        unwinding = nil
        defer { evaluated.position = saved }
        return try tracked(operation)
    }

    @inline(__always)
    private func tracked<T>(_ operation: () throws -> T) rethrows -> T {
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
            frames: unwinding?.frames ?? [],
            errorClass: errorClass,
            message: message.map { jsDisplayText($0) }
        )
    }
}

extension JSContext {
    package func enableSourceTracking() {
        interpreter.sourceStack = JSSourceStack(state: interpreter.executionState)
    }

    package var sourceFrames: [JSSourceFrame] { interpreter.sourceStack?.trace.frames ?? [] }

    /// When a throw becomes a rejection, its original frames have already
    /// unwound. Explicit rejection instead reports the active call site.
    package var rejectionFrames: [JSSourceFrame] {
        interpreter.sourceStack?.unwinding?.frames ?? sourceFrames
    }

    package func takeExceptionDetails() -> JSExceptionDetails? {
        defer { interpreter.sourceStack?.lastException = nil }
        return interpreter.sourceStack?.lastException
    }
}

extension JSInterpreter {
    private static let errorMessageKey = JSPropertyKey.string("message")
    private static let errorStackKey = JSPropertyKey.string("stack")
    private static let plainErrorName = JSString("Error")
    private static let plainErrorPrefix = JSString("Error: ")
    private static let typeErrorName = JSString("TypeError")
    private static let typeErrorPrefix = JSString("TypeError: ")
    private static let rangeErrorName = JSString("RangeError")
    private static let rangeErrorPrefix = JSString("RangeError: ")
    private static let referenceErrorName = JSString("ReferenceError")
    private static let referenceErrorPrefix = JSString("ReferenceError: ")
    private static let syntaxErrorName = JSString("SyntaxError")
    private static let syntaxErrorPrefix = JSString("SyntaxError: ")
    private static let uriErrorName = JSString("URIError")
    private static let uriErrorPrefix = JSString("URIError: ")
    private static let evalErrorName = JSString("EvalError")
    private static let evalErrorPrefix = JSString("EvalError: ")
    private static let aggregateErrorName = JSString("AggregateError")
    private static let aggregateErrorPrefix = JSString("AggregateError: ")
    private static let suppressedErrorName = JSString("SuppressedError")
    private static let suppressedErrorPrefix = JSString("SuppressedError: ")

    @inline(__always)
    private static func errorName(for name: String) -> JSString {
        switch name {
        case "Error": plainErrorName
        case "TypeError": typeErrorName
        case "RangeError": rangeErrorName
        case "ReferenceError": referenceErrorName
        case "SyntaxError": syntaxErrorName
        case "URIError": uriErrorName
        case "EvalError": evalErrorName
        case "AggregateError": aggregateErrorName
        case "SuppressedError": suppressedErrorName
        default: JSString(name)
        }
    }

    @inline(__always)
    private static func errorTitlePrefix(for name: String) -> JSString? {
        switch name {
        case "Error": plainErrorPrefix
        case "TypeError": typeErrorPrefix
        case "RangeError": rangeErrorPrefix
        case "ReferenceError": referenceErrorPrefix
        case "SyntaxError": syntaxErrorPrefix
        case "URIError": uriErrorPrefix
        case "EvalError": evalErrorPrefix
        case "AggregateError": aggregateErrorPrefix
        case "SuppressedError": suppressedErrorPrefix
        default: nil
        }
    }

    /// Snapshot at construction, before a later throw or a change to the error's
    /// prototype. Reading own data slots avoids running user-defined getters.
    func captureStack(on error: JSObject, name: String, unwinding: Bool = false) {
        let title: JSString
        if case .data(.string(let message)) = error.storedProperty(Self.errorMessageKey)?.slot,
            message.length > 0
        {
            title =
                if let prefix = Self.errorTitlePrefix(for: name) {
                    prefix + message
                } else {
                    JSString(name).appending(": ", message)
                }
        } else {
            title = Self.errorName(for: name)
        }
        guard let sourceStack else { return error.defineOwn(Self.errorStackKey, .hidden(.string(title))) }
        let trace = (unwinding ? sourceStack.unwinding : nil) ?? sourceStack.trace
        error.defineStack(JSErrorStack(title: title.text, trace))
    }

    /// `Error.captureStackTrace`. A function argument hides its topmost call and every call
    /// above it, so an error factory can leave itself out of the trace.
    func installCaptureStackTrace(on constructor: JSObject) {
        method(constructor, "captureStackTrace", 2) { interpreter, _, arguments, _ in
            let target = try interpreter.requireObject(arguments.at(0), "Error.captureStackTrace")
            var text = try interpreter.errorText(target)
            if let sourceStack = interpreter.sourceStack {
                var frames = sourceStack.trace.frames[...]
                if case .object(let function) = arguments.at(1), function.isCallable {
                    var identities: [ObjectIdentifier] = []
                    if let node = function.asFunction?.node {
                        identities.append(ObjectIdentifier(node))
                        if let compiled = node.compiled {
                            identities.append(ObjectIdentifier(compiled.sites))
                        }
                    }
                    let call = frames.firstIndex { $0.function.map(identities.contains) == true }
                    frames = call.map { frames[($0 + 1)...] } ?? []
                }
                text += Self.traceText(frames)
            }
            guard
                try interpreter.defineOwnProperty(
                    target,
                    "stack",
                    JSPropertyDescriptor(
                        value: .string(text),
                        writable: true,
                        enumerable: false,
                        configurable: true
                    )
                )
            else { throw JSError.type("cannot define property 'stack'") }
            return .undefined
        }
    }

    fileprivate static func traceText(_ frames: some Sequence<JSSourceFrame>) -> String {
        var text = ""
        for frame in frames {
            guard let position = frame.position, !position.redactErrors else { continue }
            let location = "\(position.address):\(position.line):\(position.column)"
            if let function = frame.functionName, !function.isEmpty {
                text += "\n    at \(function) (\(location))"
            } else {
                text += "\n    at " + location
            }
        }
        return text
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
