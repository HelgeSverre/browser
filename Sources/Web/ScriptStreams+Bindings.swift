import Foundation
import JavaScript

extension JSHostSlot {
    fileprivate func get(_ value: JSValue) throws -> JSValue {
        guard case .object(let object) = value, let member = self[object] else {
            throw JSError.type("Invalid stream receiver")
        }
        return member
    }

    fileprivate func stream(_ value: JSValue) throws -> ScriptStream {
        try ScriptStreams.state(get(value))
    }
}

extension JSContext {
    fileprivate func streamPromise(_ body: () throws -> JSValue) throws -> JSValue {
        do { return try body() } catch {
            let promise = try makePromise()
            try reject(promise, because: error)
            return promise.value
        }
    }
}

extension JSHostInterface {
    fileprivate func promiseMethod(
        _ name: String,
        in context: JSContext,
        body: @escaping (JSValue, JSValue) throws -> JSValue
    ) {
        method(name, length: 0) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            return try context.streamPromise { try body(receiver, args.first ?? .undefined) }
        }
    }

    fileprivate func promiseGetter(
        _ name: String,
        in context: JSContext,
        body: @escaping (JSValue) throws -> JSValue
    ) {
        getter(name) { [weak context] receiver in
            guard let context else { throw JSError.host("Context closed") }
            return try context.streamPromise { try body(receiver) }
        }
    }
}

enum ScriptStreams {
    // A lock belongs to the reader or writer even when its method comes from another realm.
    private static let readerLock = JSHostSlot("reader controller")
    private static let writerLock = JSHostSlot("writer controller")
    private static let writableRegistrySlot = JSHostSlot("writableStreamBindings")
    private static let lazyInstallerSlot = JSHostSlot("lazyStreamInstaller")
    private static let pendingWritableSubclassSlot = JSHostSlot("pendingWritableStreamSubclasses")

    private final class LazyInstaller {
        let install: () -> Readable
        init(_ install: @escaping () -> Readable) { self.install = install }
    }

    static func registerLazyInstaller(in context: JSContext, _ install: @escaping () -> Readable) {
        guard let holder = try? context.makeObject() else { return }
        holder.hostState = LazyInstaller(install)
        lazyInstallerSlot[context.globalObject] = .object(holder)
    }

    private final class PendingWritableSubclasses: JSReferenceHolder {
        var prototypes: [JSObject] = []

        func visitReferences(_ graph: inout JSReferenceGraph) {
            prototypes.claimStorage()
            for prototype in prototypes { graph.visit(.object(prototype)) }
        }
    }

    private final class WritableRegistry: JSReferenceHolder {
        let writable: Writable

        init(_ writable: Writable) {
            self.writable = writable
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(writable.prototype))
            graph.visit(.object(writable.controllerPrototype))
        }
    }

    /// Captured before stream author code can replace the AbortController methods
    /// used to create and abort a writable controller's signal. Some unit tests
    /// install streams into a bare JSContext, where AbortController is absent.
    struct WritableAbortControllerIntrinsics {
        let constructor: JSObject
        let signalGetter: JSCallback
        let abort: JSCallback

        init?(in context: JSContext) {
            guard case .object(let constructor) = context.globalObject["AbortController"],
                case .object(let prototype) = constructor["prototype"],
                case .object(let objectConstructor) = context.globalObject["Object"]
            else { return nil }
            do {
                let signalDescriptor = try context.invokeMethod(
                    "getOwnPropertyDescriptor",
                    on: .object(objectConstructor),
                    arguments: [.object(prototype), .string("signal")]
                )
                let signalGetter = try context.callback(
                    from: context.property("get", of: signalDescriptor)
                )
                let abort = try context.callback(from: context.property("abort", of: .object(prototype)))
                self.constructor = constructor
                self.signalGetter = signalGetter
                self.abort = abort
            } catch {
                return nil
            }
        }
    }

    struct Writable {
        let prototype: JSObject
        let controllerPrototype: JSObject
        let endpoint: JSHostSlot
        let abortController: WritableAbortControllerIntrinsics?

        func attach(to object: JSObject, sink: JSObject, in context: JSContext) throws {
            let owner = context.makeHostObject(prototype: controllerPrototype)
            endpoint[object] = .object(owner)
            try ScriptStream(
                .writable,
                controller: owner,
                arguments: [.object(sink)],
                context: context,
                abortController: abortController
            ).start()
        }

        func stream(_ value: JSValue) throws -> ScriptStream {
            try endpoint.stream(value)
        }
    }

    static func writable(in context: JSContext) -> Writable? {
        if case .object(let holder) = writableRegistrySlot[context.globalObject],
            let registry = holder.hostState as? WritableRegistry
        {
            return registry.writable
        }
        if case .object(let installerHolder) = lazyInstallerSlot[context.globalObject],
            let installer = installerHolder.hostState as? LazyInstaller
        {
            lazyInstallerSlot[context.globalObject] = nil
            _ = installer.install()
            if case .object(let holder) = writableRegistrySlot[context.globalObject],
                let registry = holder.hostState as? WritableRegistry
            {
                return registry.writable
            }
        }
        return nil
    }

    /// Links `subclassPrototype` (and its constructor) to `WritableStream` immediately if
    /// installed, or defers linkage until `ScriptStreams.install(in:)` runs for the realm.
    static func registerWritableSubclass(_ subclassPrototype: JSObject, in context: JSContext) {
        if let bindings = writable(in: context) {
            linkWritableSubclass(subclassPrototype, to: bindings.prototype, in: context)
            return
        }
        let pending: PendingWritableSubclasses
        if case .object(let holder) = pendingWritableSubclassSlot[context.globalObject],
            let existing = holder.hostState as? PendingWritableSubclasses
        {
            pending = existing
        } else {
            pending = PendingWritableSubclasses()
            if let holder = try? context.makeObject() {
                holder.hostState = pending
                pendingWritableSubclassSlot[context.globalObject] = .object(holder)
            }
        }
        pending.prototypes.append(subclassPrototype)
    }

    private static func linkWritableSubclass(
        _ subclassPrototype: JSObject,
        to writablePrototype: JSObject,
        in context: JSContext
    ) {
        try? context.setPrototype(of: subclassPrototype, to: writablePrototype)
        if case .object(let subCtor) = subclassPrototype["constructor"],
            case .object(let superCtor) = writablePrototype["constructor"]
        {
            try? context.setPrototype(of: subCtor, to: superCtor)
        }
    }

    static func state<T>(_ value: JSValue) throws -> T {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Invalid stream receiver")
        }
        return state
    }

    static func slotValue(_ slot: JSHostSlot, of value: JSValue) throws -> JSValue {
        try slot.get(value)
    }

    struct TransformEndpoints {
        let readPrototype: JSObject
        let writePrototype: JSObject
        let controllerPrototype: JSObject
        let readSlot: JSHostSlot
        let writeSlot: JSHostSlot

        func attach(
            to object: JSObject,
            readable: JSHostSlot,
            writable: JSHostSlot,
            arguments: [JSValue],
            in context: JSContext
        ) throws {
            let owner = context.makeHostObject(prototype: controllerPrototype)
            let stream = try ScriptStream(
                .transform,
                controller: owner,
                arguments: arguments,
                context: context
            )
            let source = context.makeHostObject(prototype: readPrototype)
            let sink = context.makeHostObject(prototype: writePrototype)
            readSlot[source] = .object(owner)
            writeSlot[sink] = .object(owner)
            readable[object] = .object(source)
            writable[object] = .object(sink)
            try stream.start()
        }
    }

    struct Readable {
        let prototype: JSObject
        let endpoint: JSHostSlot

        func contains(_ value: JSValue) -> Bool {
            guard case .object(let object) = value else { return false }
            return endpoint[object] != nil
        }

        func stream(_ value: JSValue) throws -> ScriptStream {
            try endpoint.stream(value)
        }

        func buffered(_ bytes: Data, in context: JSContext) throws -> (JSValue, ScriptStream) {
            try buffered(chunk: nil, bytes: bytes, in: context)
        }

        func create(byteStream: Bool, in context: JSContext) throws -> (JSValue, ScriptStream) {
            let object = context.makeHostObject(prototype: prototype)
            let owner = try context.makeObject()
            endpoint[object] = .object(owner)
            let stream = try ScriptStream(
                .readable,
                controller: owner,
                arguments: [],
                context: context,
                byteStream: byteStream
            )
            return (.object(object), stream)
        }

        func buffered(chunk: JSValue?, bytes: Data? = nil, in context: JSContext) throws -> (
            JSValue, ScriptStream
        ) {
            let (object, stream) = try create(byteStream: bytes != nil, in: context)
            if let bytes, !bytes.isEmpty {
                stream.bytes?.append(Array(bytes), in: stream)
            }
            if let chunk { try stream.enqueue(chunk) }
            try stream.closeReadable()
            return (object, stream)
        }
    }

    @discardableResult
    static func install(in context: JSContext) -> Readable {
        installStrategy(
            "CountQueuingStrategy",
            in: context,
            size: context.makeHostFunction("size", length: 0) { _ in .number(1) }
        )
        let byteSize = context.makeHostFunction("size", length: 1) { [weak context] args in
            guard let context else { throw JSError.host("Context closed") }
            return try context.property("byteLength", of: args.first ?? .undefined)
        }
        installStrategy("ByteLengthQueuingStrategy", in: context, size: byteSize)
        let readSlot = JSHostSlot("readable controller")
        let writeSlot = JSHostSlot("writable controller")
        let read = installReadable(in: context, endpoint: readSlot, destination: writeSlot)
        let abortController = WritableAbortControllerIntrinsics(in: context)
        let (write, writeController) = installWritable(
            in: context,
            endpoint: writeSlot,
            abortController: abortController
        )
        let writableHolder = context.makeHostObject(prototype: write)
        writableHolder.hostState = WritableRegistry(
            Writable(
                prototype: write,
                controllerPrototype: writeController,
                endpoint: writeSlot,
                abortController: abortController
            )
        )
        writableRegistrySlot[context.globalObject] = .object(writableHolder)
        if case .object(let holder) = pendingWritableSubclassSlot[context.globalObject],
            let pending = holder.hostState as? PendingWritableSubclasses
        {
            for subclassPrototype in pending.prototypes {
                linkWritableSubclass(subclassPrototype, to: write, in: context)
            }
            pending.prototypes.removeAll()
            pendingWritableSubclassSlot[context.globalObject] = nil
        }
        let controller = installController(.transform, in: context)
        let endpoints = TransformEndpoints(
            readPrototype: read,
            writePrototype: write,
            controllerPrototype: controller,
            readSlot: readSlot,
            writeSlot: writeSlot
        )
        let readable = JSHostSlot("readable")
        let writable = JSHostSlot("writable")
        let pair = context.installHostInterface("TransformStream", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            try endpoints.attach(
                to: object,
                readable: readable,
                writable: writable,
                arguments: args,
                in: context
            )
        }
        pair.getter("readable", readable.get)
        pair.getter("writable", writable.get)
        ScriptCompressionStreams.install(in: context, endpoints: endpoints)
        return Readable(prototype: read, endpoint: readSlot)
    }

    private static func installStrategy(_ name: String, in context: JSContext, size: JSObject) {
        let mark = JSHostSlot("highWaterMark")
        let strategy = context.installHostInterface(name, length: 1) {
            [weak context] object, args in
            guard let context, case .object(let options) = args.first else {
                throw JSError.type("Expected queuing strategy options")
            }
            let value = try context.property("highWaterMark", of: .object(options))
            if case .undefined = value { throw JSError.type("Missing high water mark") }
            mark[object] = .number(try context.number(value))
        }
        strategy.getter("highWaterMark", mark.get)
        strategy.getter("size") { receiver in
            _ = try mark.get(receiver)
            return .object(size)
        }
    }

    private static func installController(
        _ kind: ScriptStream.Kind,
        in context: JSContext,
        request: JSObject? = nil
    ) -> JSObject {
        let name: String
        switch kind {
        case .transform: name = "TransformStreamDefaultController"
        case .readable:
            name = request == nil ? "ReadableStreamDefaultController" : "ReadableByteStreamController"
        case .writable: name = "WritableStreamDefaultController"
        }
        func require(_ receiver: JSValue) throws -> ScriptStream {
            let stream: ScriptStream = try state(receiver)
            guard stream.kind == kind, (stream.bytes != nil) == (request != nil) else {
                throw JSError.type("Expected " + name)
            }
            return stream
        }
        return context.installHostInterface(name) { interface in
            interface.method("error", length: 0) { receiver, args in
                let stream = try require(receiver)
                try stream.fail(stream.context.rejectionReason(args.first ?? .undefined))
                return .undefined
            }
            if kind == .writable {
                interface.getter("signal") { try require($0).writableAbortSignal }
                return
            }
            interface.getter("desiredSize") { try require($0).desiredReadSize }
            if let request {
                interface.getter("byobRequest") { receiver in
                    let stream = try require(receiver)
                    return try stream.bytes?.getRequest(stream, prototype: request) ?? .null
                }
            }
            interface.method("enqueue", length: request == nil ? 0 : 1) { receiver, args in
                try require(receiver).enqueue(args.first ?? .undefined)
                return .undefined
            }
            if kind == .readable {
                interface.method("close", length: 0) { receiver, _ in
                    let stream = try require(receiver)
                    guard !stream.readClosing, !stream.readClosed, stream.readError == nil else {
                        throw JSError.type("Stream cannot close")
                    }
                    try stream.closeReadable()
                    return .undefined
                }
            } else {
                interface.method("terminate", length: 0) { receiver, _ in
                    let stream = try require(receiver)
                    try stream.closeReadable()
                    stream.clear()
                    try stream.errorWritable(stream.context.hostError("TypeError", "Transform terminated"))
                    return .undefined
                }
            }
        }
    }

    private static func installReadable(in context: JSContext, endpoint: JSHostSlot, destination: JSHostSlot)
        -> JSObject
    {
        let controller = installController(.readable, in: context)
        let byteController = installController(.readable, in: context, request: installRequest(in: context))
        let source = context.installHostInterface("ReadableStream", length: 0) {
            [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let owner = context.makeHostObject(prototype: controller)
            endpoint[object] = .object(owner)
            let stream = try ScriptStream(.readable, controller: owner, arguments: args, context: context)
            if stream.bytes != nil { try context.setPrototype(of: owner, to: byteController) }
            try stream.start()
        }
        source.method("tee", length: 0) { [weak prototype = source.prototype] receiver, _ in
            guard let prototype else { throw JSError.host("Context closed") }
            let stream = try endpoint.stream(receiver)
            let readable = Readable(prototype: prototype, endpoint: endpoint)
            let branches = try StreamTee.split(stream, using: readable)
            return try stream.context.makeArray([branches.0, branches.1])
        }
        source.method("pipeTo", length: 1) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            return try context.streamPromise {
                let input = try endpoint.stream(receiver)
                let output = try destination.stream(args.first ?? .undefined)
                let options = args.dropFirst().first ?? .undefined
                return try StreamPipe.start(input, output, options: options, handled: false)
            }
        }
        source.method("pipeThrough", length: 1) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            let input = try endpoint.stream(receiver)
            let pair = args.first ?? .undefined
            let readable = try context.property("readable", of: pair)
            _ = try endpoint.stream(readable)
            let output = try destination.stream(context.property("writable", of: pair))
            let options = args.dropFirst().first ?? .undefined
            _ = try StreamPipe.start(input, output, options: options, handled: true)
            return readable
        }
        let lock = readerLock
        func acquire(_ object: JSObject, _ value: JSValue, byob: Bool) throws {
            object.hostState = try StreamReader(stream: endpoint.stream(value), byob: byob)
            lock[object] = try endpoint.get(value)
        }

        func installReader(_ name: String, byob: Bool) -> JSObject {
            func require(_ value: JSValue) throws -> StreamReader {
                let reader: StreamReader = try state(value)
                guard reader.byob == byob else { throw JSError.type("Expected " + name) }
                return reader
            }
            let reader = context.installHostInterface(name, length: 1) { object, args in
                try acquire(object, args.first ?? .undefined, byob: byob)
            }
            reader.promiseGetter("closed", in: context) { try require($0).closed.value }
            reader.method("read", length: byob ? 1 : 0) { [weak context] receiver, args in
                guard let context else { throw JSError.host("Context closed") }
                return try context.streamPromise {
                    if !byob {
                        return try ScriptBridge.withFrameReceiver(receiver) { value, _ in
                            _ = try require(value)
                            return try lock.stream(value).read()
                        }
                    }
                    _ = try require(receiver)
                    let input = args.first ?? .undefined
                    let view = try context.bufferView(input)
                    let minimum = try StreamBytes.minimum(args.dropFirst().first ?? .undefined, in: context)
                    guard view.byteLength > 0, minimum > 0 else {
                        throw JSError.type("Expected a nonempty read")
                    }
                    guard minimum <= view.byteLength / view.elementSize else {
                        throw JSError.range("Minimum exceeds the view length")
                    }
                    // Options conversion can release the lock or detach the view.
                    return try lock.stream(receiver).read(into: view, minimum: minimum)
                }
            }
            reader.promiseMethod("cancel", in: context) { receiver, reason in
                _ = try require(receiver)
                return try lock.stream(receiver).cancel(reason)
            }
            reader.method("releaseLock", length: 0) { receiver, _ in
                let reader = try require(receiver)
                if case .object(let object) = receiver, lock[object] != nil {
                    try reader.release(from: lock.stream(receiver))
                    lock[object] = nil
                }
                return .undefined
            }
            return reader.prototype
        }
        let prototype = installReader("ReadableStreamDefaultReader", byob: false)
        let bytePrototype = installReader("ReadableStreamBYOBReader", byob: true)
        source.getter("locked") { .boolean(try endpoint.stream($0).reader != nil) }
        source.method("getReader", length: 0) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            _ = try endpoint.get(receiver)
            var byob = false
            if let options = args.first {
                switch options {
                case .undefined, .null: break
                case .object:
                    switch try context.property("mode", of: options) {
                    case .undefined: break
                    case let value:
                        guard try context.string(value) == "byob" else {
                            throw JSError.type("Invalid reader mode")
                        }
                        byob = true
                    }
                default: throw JSError.type("Expected reader options")
                }
            }
            let object = context.makeHostObject(prototype: byob ? bytePrototype : prototype)
            try acquire(object, receiver, byob: byob)
            return .object(object)
        }
        source.promiseMethod("cancel", in: context) { receiver, reason in
            let stream = try endpoint.stream(receiver)
            guard stream.reader == nil else { throw JSError.type("Readable stream is locked") }
            return try stream.cancel(reason)
        }
        let asyncIterator = context.makeHostAsyncIteratorPrototype("ReadableStreamAsyncIterator")
        asyncIterator.promiseMethod("next", in: context) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            guard case .object(let object) = receiver,
                let iterator = object.hostState as? StreamAsyncIterator
            else {
                throw JSError.type("Expected a ReadableStreamAsyncIterator")
            }
            return try iterator.next(owner: object, in: context)
        }
        asyncIterator.promiseMethod("return", in: context) { [weak context] receiver, value in
            guard let context else { throw JSError.host("Context closed") }
            guard case .object(let object) = receiver,
                let iterator = object.hostState as? StreamAsyncIterator
            else {
                throw JSError.type("Expected a ReadableStreamAsyncIterator")
            }
            return try iterator.return(value, owner: object, in: context)
        }
        let asyncIteratorPrototype = asyncIterator.prototype
        source.method("values", length: 0) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            let stream = try endpoint.stream(receiver)
            var preventCancel = false
            if let options = args.first {
                switch options {
                case .undefined, .null: break
                case .object:
                    preventCancel = try context.property("preventCancel", of: options).isTruthy
                default: throw JSError.type("Expected iterator options")
                }
            }
            let object = context.makeHostObject(prototype: asyncIteratorPrototype)
            object.hostState = try StreamAsyncIterator(stream: stream, preventCancel: preventCancel)
            return .object(object)
        }
        context.installAsyncIterator(on: source.prototype, method: "values")
        if case .object(let constructor) = source.prototype["constructor"] {
            constructor["from"] = .object(
                context.makeHostFunction("from", length: 1) {
                    [weak context, weak readablePrototype = source.prototype] args in
                    guard let context, let readablePrototype else {
                        throw JSError.host("Context closed")
                    }
                    let iterator = try context.asyncIterator(for: args.first ?? .undefined)
                    let object = context.makeHostObject(prototype: readablePrototype)
                    let owner = context.makeHostObject(prototype: controller)
                    endpoint[object] = .object(owner)
                    let stream = try ScriptStream(
                        .readable,
                        controller: owner,
                        arguments: [],
                        context: context,
                        defaultReadMark: 0
                    )
                    stream.fromIterable = StreamFromIterable(iterator: iterator)
                    try stream.start()
                    return .object(object)
                }
            )
        }
        return source.prototype
    }

    private static func installRequest(in context: JSContext) -> JSObject {
        context.installHostInterface("ReadableStreamBYOBRequest") { interface in
            interface.getter("view") { try (state($0) as StreamByteRequest).view }
            interface.method("respond", length: 1) { [weak context] receiver, args in
                guard let context else { throw JSError.host("Context closed") }
                let request: StreamByteRequest = try state(receiver)
                let count = try StreamBytes.count(args.first ?? .undefined, in: context)
                try request.respond(count, in: context)
                return .undefined
            }
            interface.method("respondWithNewView", length: 1) { [weak context] receiver, args in
                guard let context else { throw JSError.host("Context closed") }
                let request: StreamByteRequest = try state(receiver)
                let view = try context.bufferView(args.first ?? .undefined)
                try request.respond(view.byteLength, replacement: view, in: context)
                return .undefined
            }
        }
    }

    private static func installWritable(
        in context: JSContext,
        endpoint: JSHostSlot,
        abortController: WritableAbortControllerIntrinsics?
    ) -> (
        prototype: JSObject, controller: JSObject
    ) {
        let controller = installController(.writable, in: context)
        let sink = context.installHostInterface("WritableStream", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let owner = context.makeHostObject(prototype: controller)
            endpoint[object] = .object(owner)
            try ScriptStream(
                .writable,
                controller: owner,
                arguments: args,
                context: context,
                abortController: abortController
            ).start()
        }
        let lock = writerLock
        func acquire(_ object: JSObject, _ value: JSValue) throws {
            object.hostState = try StreamWriter(stream: endpoint.stream(value))
            lock[object] = try endpoint.get(value)
        }
        let writer = context.installHostInterface("WritableStreamDefaultWriter", length: 1) { object, args in
            try acquire(object, args.first ?? .undefined)
        }
        let prototype = writer.prototype
        sink.getter("locked") { .boolean(try endpoint.stream($0).writer != nil) }
        sink.method("getWriter", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let object = context.makeHostObject(prototype: prototype)
            try acquire(object, receiver)
            return .object(object)
        }
        func unlocked(_ receiver: JSValue) throws -> ScriptStream {
            let stream = try endpoint.stream(receiver)
            guard stream.writer == nil else { throw JSError.type("Writable stream is locked") }
            return stream
        }
        sink.promiseMethod("abort", in: context) { try unlocked($0).abort($1) }
        sink.promiseMethod("close", in: context) { receiver, _ in try unlocked(receiver).close() }
        writer.promiseGetter("closed", in: context) { try (state($0) as StreamWriter).closed.value }
        writer.promiseGetter("ready", in: context) { try (state($0) as StreamWriter).ready.value }
        writer.getter("desiredSize") { try lock.stream($0).desiredWriteSize }
        writer.promiseMethod("write", in: context) { receiver, chunk in
            try ScriptBridge.withFrameReceiver(receiver, argument: chunk) {
                try lock.stream($0).write($1, from: state($0))
            }
        }
        writer.promiseMethod("abort", in: context) { receiver, reason in
            try ScriptBridge.withFrameReceiver(receiver, argument: reason) { try lock.stream($0).abort($1) }
        }
        writer.promiseMethod("close", in: context) { receiver, _ in
            try ScriptBridge.withFrameReceiver(receiver) { value, _ in try lock.stream(value).close() }
        }
        writer.method("releaseLock", length: 0) { receiver, _ in
            let writer: StreamWriter = try state(receiver)
            if case .object(let object) = receiver, lock[object] != nil {
                try writer.release(from: lock.stream(receiver))
                lock[object] = nil
            }
            return .undefined
        }
        return (sink.prototype, controller)
    }
}
