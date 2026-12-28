import JavaScript

extension JSContext {
    /// Streams either schedule a job with undefined or observe a promise
    /// already created by the stream algorithms.
    func observeStreamPromise(
        _ value: JSValue,
        retaining owner: any JSReferenceHolder,
        _ reaction: @escaping (Result<JSValue, any Error>) throws -> Void
    ) throws {
        if case .undefined = value { return try observePromise(value, retaining: owner, reaction) }
        try observeNativePromise(value, retaining: owner, reaction)
    }
}

/// Owns the unforgeable controller created for one writable stream. A bare
/// JSContext does not install AbortController, so it exposes `undefined` there
/// while preserving the ordinary stream algorithms used by unit tests.
final class WritableAbortController: JSReferenceHolder {
    private let intrinsics: ScriptStreams.WritableAbortControllerIntrinsics?
    private let controller: JSObject?
    let signal: JSValue

    init(
        intrinsics: ScriptStreams.WritableAbortControllerIntrinsics?,
        in context: JSContext
    ) throws {
        self.intrinsics = intrinsics
        guard let intrinsics else {
            controller = nil
            signal = .undefined
            return
        }
        let value = try context.construct(intrinsics.constructor)
        guard case .object(let controller) = value else {
            throw JSError.host("AbortController did not construct an object")
        }
        self.controller = controller
        signal = try context.invokeCallback(intrinsics.signalGetter, this: value, arguments: [])
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let controller { graph.visit(.object(controller)) }
        graph.visit(signal)
    }

    func abort(reason: JSValue, in context: JSContext) throws {
        guard let intrinsics, let controller else { return }
        _ = try context.invokeCallback(intrinsics.abort, this: .object(controller), arguments: [reason])
    }
}

/// The controller owns the native state. Endpoints and locks keep it alive via
/// private slots so references from callbacks back to wrappers are traceable.
final class ScriptStream: JSReferenceHolder {
    enum Kind {
        case readable, writable, transform

        var members: [String] {
            switch self {
            case .readable: ["autoAllocateChunkSize", "cancel", "pull", "start", "type"]
            case .writable: ["abort", "close", "start", "type", "write"]
            case .transform: ["cancel", "flush", "readableType", "start", "transform", "writableType"]
            }
        }
    }

    let kind: Kind
    private weak var realm: JSContext?
    private weak var owner: JSObject?
    private let receiver = JSHostSlot("underlying object")
    private var methods: [String: JSHostSlot] = [:]
    var context: JSContext {
        get throws {
            guard let realm else { throw JSError.host("Stream realm closed") }
            return realm
        }
    }
    var controller: JSObject {
        get throws {
            guard let owner else { throw JSError.host("Stream controller released") }
            return owner
        }
    }

    let readable: StreamStrategy
    let bytes: StreamBytes?
    var tee: StreamTee?
    var fromIterable: StreamFromIterable?
    var cancelSource: (() -> Void)?
    var reader: StreamReader?
    var reads: [JSHostPromise] = []
    var chunks: [StreamChunk] = []
    var readSize = 0.0
    var readClosing = false
    var readClosed = false
    private var readFailure: JSStoredError?
    var readError: (any Error)? {
        get { readFailure?.error }
        set { readFailure = newValue.map(JSStoredError.init) }
    }
    var pulling = false
    var pullAgain = false
    var readStarted = false
    var disturbed = false

    let writable: StreamStrategy
    var writer: StreamWriter?
    var writes: [(chunk: StreamChunk, promise: JSHostPromise)] = []
    var writeSize = 0.0
    var closeRequest: JSHostPromise?
    // A nil reason denotes an abort requested after erroring had begun.
    var abortRequest: (promise: JSHostPromise, reason: JSValue?)?
    var writeClosed = false
    private var writeFailure: JSStoredError?
    var writeError: (any Error)? {
        get { writeFailure?.error }
        set { writeFailure = newValue.map(JSStoredError.init) }
    }
    var writing = false
    var waitingForRead = false
    var backpressure = true
    var writeStarted = false
    var finishPromise: JSHostPromise?
    var finishOperation: Finish?
    private let writableAbortController: WritableAbortController?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        reads.claimStorage()
        writes.claimStorage()
        graph.visit(record: reader)
        graph.visit(record: tee)
        graph.visit(record: fromIterable)
        graph.visit(bytes?.request)
        graph.visit(record: writer)
        for request in reads { graph.visit(request) }
        for request in writes { graph.visit(request.promise) }
        graph.visit(closeRequest)
        graph.visit(abortRequest?.promise)
        graph.visit(abortRequest?.reason)
        graph.visit(finishPromise)
        graph.visit(record: writableAbortController)
        switch finishOperation {
        case .cancel(let reason), .abort(let reason): graph.visit(reason)
        case .close, nil: break
        }
        readFailure?.visitReferences(&graph)
        writeFailure?.visitReferences(&graph)
    }

    init(
        _ kind: Kind,
        controller: JSObject,
        arguments: [JSValue],
        context: JSContext,
        byteStream: Bool = false,
        defaultReadMark: Double? = nil,
        abortController: ScriptStreams.WritableAbortControllerIntrinsics? = nil
    ) throws {
        self.kind = kind
        realm = context
        owner = controller
        writableAbortController =
            kind == .writable
            ? try WritableAbortController(intrinsics: abortController, in: context)
            : nil
        let strategy = arguments.dropFirst().first ?? .undefined
        writable = try StreamStrategy(
            kind == .readable ? .undefined : strategy,
            defaultMark: 1,
            controller: controller,
            context: context
        )
        let readStrategy = kind == .transform ? arguments.dropFirst(2).first ?? .undefined : .undefined
        var readable = try StreamStrategy(
            kind == .readable ? strategy : readStrategy,
            defaultMark: defaultReadMark ?? (kind == .transform ? 0 : 1),
            controller: controller,
            context: context
        )
        let source = arguments.first ?? .undefined
        var byteMode = byteStream
        var allocation: Int?
        switch source {
        case .null, .undefined: break
        case .object:
            var unsupportedType = false
            for name in kind.members {
                let value = try context.property(name, of: source)
                if case .undefined = value { continue }
                if name == "autoAllocateChunkSize" {
                    allocation = try StreamBytes.count(value, in: context)
                    continue
                }
                if kind == .readable, name == "type" {
                    guard try context.string(value) == "bytes" else {
                        throw JSError.type("Invalid stream type")
                    }
                    byteMode = true
                    continue
                }
                if name == "type" || name.hasSuffix("Type") {
                    unsupportedType = true
                    continue
                }
                _ = try context.callback(from: value)
                let slot = JSHostSlot(name)
                slot[controller] = value
                methods[name] = slot
            }
            if unsupportedType { throw JSError.range("Unsupported stream type") }
            if !methods.isEmpty { receiver[controller] = source }
        default: throw JSError.type("Expected a stream dictionary")
        }
        if byteMode {
            try readable.useByteSize(on: controller)
            guard allocation != 0 else { throw JSError.type("Expected a positive autoAllocateChunkSize") }
            bytes = StreamBytes(autoAllocate: allocation)
        } else {
            bytes = nil
        }
        self.readable = readable
        controller.hostState = self
    }

    var writableAbortSignal: JSValue { writableAbortController?.signal ?? .undefined }

    func abortWritableController(reason: JSValue) throws {
        try writableAbortController?.abort(reason: reason, in: context)
    }

    func start() throws {
        let result = try invoke("start", [.object(controller)])
        clear("start")
        let start = try context.makePromise()
        try context.resolve(start, with: result)
        // Each transform endpoint starts by adopting the shared start promise.
        // Its reactions run after the shared promise's reactions.
        let gate: JSHostPromise
        if kind == .transform {
            let shared = try context.makePromise()
            try forward(start.value, to: shared)
            gate = shared
        } else {
            gate = start
        }
        if kind != .readable {
            try observe(gate.value) { stream, outcome in
                stream.writeStarted = true
                switch outcome {
                case .failure(let error): try stream.errorWritable(error)
                case .success: try stream.advance()
                }
            }
        }
        if kind != .writable {
            try observe(gate.value) { stream, outcome in
                stream.readStarted = true
                switch outcome {
                case .failure(let error): try stream.fail(error)
                case .success: try stream.pullIfNeeded()
                }
            }
        }
    }

    func invoke(_ name: String, _ arguments: [JSValue]) throws -> JSValue {
        if name == "cancel" { cancelSource?() }
        if let tee {
            if name == "pull" {
                try tee.pull(from: self)
                return .undefined
            }
            if name == "cancel" { return try tee.cancel(self, reason: arguments.first ?? .undefined) }
        }
        if let fromIterable {
            if name == "pull" { return try fromIterable.pull(self) }
            if name == "cancel" {
                return try fromIterable.cancel(self, reason: arguments.first ?? .undefined)
            }
        }
        let object = try controller
        guard let method = methods[name]?[object] else {
            if name == "transform", finishPromise == nil, let value = arguments.first { try enqueue(value) }
            return .undefined
        }
        return try context.invokeCallback(
            context.callback(from: method),
            this: receiver[object] ?? .undefined,
            arguments: arguments
        )
    }

    func clear(_ name: String? = nil) {
        guard let owner else { return }
        if let name {
            methods.removeValue(forKey: name)?[owner] = nil
        } else {
            tee = nil
            fromIterable = nil
            cancelSource = nil
            for slot in methods.values { slot[owner] = nil }
            methods.removeAll()
        }
        if methods.isEmpty { receiver[owner] = nil }
    }

    typealias Reaction = (ScriptStream, Result<JSValue, any Error>) throws -> Void

    func observe(_ value: JSValue, then reaction: @escaping Reaction) throws {
        let object = try controller
        try context.observeStreamPromise(value, retaining: object) { [weak object] result in
            if let stream = object?.hostState as? ScriptStream { try reaction(stream, result) }
        }
    }

    /// A request no longer in a queue still lives until its reaction runs.
    private final class Settlement: JSReferenceHolder {
        let owner: JSObject
        let request: JSHostPromise

        init(_ owner: JSObject, _ request: JSHostPromise) {
            self.owner = owner
            self.request = request
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(owner))
            graph.visit(request)
        }
    }

    func forward(
        _ value: JSValue,
        to request: JSHostPromise,
        then reaction: ((ScriptStream) throws -> Void)? = nil
    ) throws {
        let state = try Settlement(controller, request)
        try context.observeNativePromise(value, retaining: state) { [weak state] result in
            guard let state, let stream = state.owner.hostState as? ScriptStream else { return }
            switch result {
            case .success: try stream.context.resolve(state.request, with: .undefined)
            case .failure(let error): try stream.context.reject(state.request, because: error)
            }
            try reaction?(stream)
        }
    }

    /// Only start() throws into the constructor. The other Web IDL callbacks
    /// return promises, including when the underlying method throws.
    func run(_ name: String, _ arguments: [JSValue], then reaction: @escaping Reaction) throws {
        let promise = try context.makePromise(handled: true)
        do {
            try context.resolve(promise, with: invoke(name, arguments))
        } catch {
            try context.reject(promise, because: error)
        }
        try observe(promise.value, then: reaction)
    }

    func fail(_ error: any Error) throws {
        if kind != .writable { try errorReadable(error) }
        if kind != .readable { try errorWritable(error) }
        clear()
    }
}

/// A chunk can itself be the stream, its controller or another wrapper
/// reaching either of them. Keep that edge visible to the cycle collector.
struct StreamChunk {
    private let slot = JSHostSlot("chunk")
    let size: Double

    init(_ value: JSValue, size: Double, on owner: JSObject) {
        self.size = size
        slot[owner] = value
    }

    @discardableResult
    func take(from owner: JSObject) -> JSValue {
        defer { slot[owner] = nil }
        return slot[owner] ?? .undefined
    }
}

struct StreamStrategy {
    private(set) var mark: Double
    private var explicitMark = false
    private let size = JSHostSlot("size")

    init(_ value: JSValue, defaultMark: Double, controller: JSObject, context: JSContext) throws {
        switch value {
        case .undefined, .null: mark = defaultMark
        case .object:
            switch try context.property("highWaterMark", of: value) {
            case .undefined: mark = defaultMark
            case let input:
                mark = try context.number(input)
                explicitMark = true
            }
            let method = try context.property("size", of: value)
            if case .undefined = method {
            } else {
                _ = try context.callback(from: method)
                size[controller] = method
            }
        default: throw JSError.type("Expected a queuing strategy")
        }
        guard mark >= 0 else { throw JSError.range("Invalid high water mark") }
    }

    mutating func useByteSize(on controller: JSObject) throws {
        guard size[controller] == nil else { throw JSError.range("Byte streams cannot have a size function") }
        if !explicitMark { mark = 0 }
    }

    func measure(_ chunk: JSValue, in stream: ScriptStream) throws -> Double {
        guard let callback = size[try stream.controller] else { return 1 }
        let context = try stream.context
        let value = try context.invokeCallback(
            context.callback(from: callback),
            this: .undefined,
            arguments: [chunk]
        )
        let amount = try context.number(value)
        guard amount.isFinite, amount >= 0 else {
            throw context.hostError("RangeError", "Invalid stream chunk size")
        }
        return amount
    }

    func clear(in stream: ScriptStream) throws { size[try stream.controller] = nil }
}
