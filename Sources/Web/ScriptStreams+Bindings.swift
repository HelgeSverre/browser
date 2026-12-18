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
    fileprivate static func state<T>(_ value: JSValue) throws -> T {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Invalid stream receiver")
        }
        return state
    }

    struct Readable {
        let prototype: JSObject
        let endpoint: JSHostSlot

        func contains(_ value: JSValue) -> Bool {
            guard case .object(let object) = value else { return false }
            return endpoint[object] != nil
        }

        func buffered(_ bytes: Data, in context: JSContext) throws -> (JSValue, ScriptStream) {
            try buffered(chunk: context.makeUint8Array(copying: Array(bytes)), in: context)
        }

        func buffered(chunk: JSValue?, in context: JSContext) throws -> (JSValue, ScriptStream) {
            let object = context.makeHostObject(prototype: prototype)
            let owner = try context.makeObject()
            endpoint[object] = .object(owner)
            let stream = try ScriptStream(.readable, controller: owner, arguments: [], context: context)
            if let chunk { try stream.enqueue(chunk) }
            try stream.closeReadable()
            return (.object(object), stream)
        }
    }

    @discardableResult
    static func install(in context: JSContext) -> Readable {
        installCountStrategy(in: context)
        let readSlot = JSHostSlot("readable controller")
        let writeSlot = JSHostSlot("writable controller")
        let read = installReadable(in: context, endpoint: readSlot, destination: writeSlot)
        let write = installWritable(in: context, endpoint: writeSlot)
        let controller = installController(.transform, in: context)
        let readable = JSHostSlot("readable")
        let writable = JSHostSlot("writable")
        let pair = context.installHostInterface("TransformStream", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let owner = context.makeHostObject(prototype: controller)
            let stream = try ScriptStream(.transform, controller: owner, arguments: args, context: context)
            let source = context.makeHostObject(prototype: read)
            let sink = context.makeHostObject(prototype: write)
            readSlot[source] = .object(owner)
            writeSlot[sink] = .object(owner)
            readable[object] = .object(source)
            writable[object] = .object(sink)
            try stream.start()
        }
        pair.getter("readable", readable.get)
        pair.getter("writable", writable.get)
        return Readable(prototype: read, endpoint: readSlot)
    }

    private static func installCountStrategy(in context: JSContext) {
        let mark = JSHostSlot("highWaterMark")
        let size = context.makeHostFunction("size", length: 0) { _ in .number(1) }
        let strategy = context.installHostInterface("CountQueuingStrategy", length: 1) {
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

    private static func installController(_ kind: ScriptStream.Kind, in context: JSContext) -> JSObject {
        let name: String
        switch kind {
        case .transform: name = "TransformStreamDefaultController"
        case .readable: name = "ReadableStreamDefaultController"
        case .writable: name = "WritableStreamDefaultController"
        }
        func require(_ receiver: JSValue) throws -> ScriptStream {
            let stream: ScriptStream = try state(receiver)
            guard stream.kind == kind else { throw JSError.type("Expected " + name) }
            return stream
        }
        return context.installHostInterface(name) { interface in
            interface.method("error", length: 0) { receiver, args in
                let stream = try require(receiver)
                try stream.fail(stream.context.rejectionReason(args.first ?? .undefined))
                return .undefined
            }
            guard kind != .writable else { return }
            interface.getter("desiredSize") { try require($0).desiredReadSize }
            interface.method("enqueue", length: 0) { receiver, args in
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
        let source = context.installHostInterface("ReadableStream", length: 0) {
            [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let owner = context.makeHostObject(prototype: controller)
            endpoint[object] = .object(owner)
            try ScriptStream(.readable, controller: owner, arguments: args, context: context).start()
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
        let lock = JSHostSlot("reader controller")
        func acquire(_ object: JSObject, _ value: JSValue) throws {
            object.hostState = try StreamReader(stream: endpoint.stream(value))
            lock[object] = try endpoint.get(value)
        }
        let reader = context.installHostInterface("ReadableStreamDefaultReader", length: 1) { object, args in
            try acquire(object, args.first ?? .undefined)
        }
        let prototype = reader.prototype
        source.getter("locked") { .boolean(try endpoint.stream($0).reader != nil) }
        source.method("getReader", length: 0) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            if let options = args.first {
                switch options {
                case .undefined, .null: break
                case .object:
                    guard case .undefined = try context.property("mode", of: options) else {
                        throw JSError.type("Expected a default reader")
                    }
                default: throw JSError.type("Expected reader options")
                }
            }
            let object = context.makeHostObject(prototype: prototype)
            try acquire(object, receiver)
            return .object(object)
        }
        source.promiseMethod("cancel", in: context) { receiver, reason in
            let stream = try endpoint.stream(receiver)
            guard stream.reader == nil else { throw JSError.type("Readable stream is locked") }
            return try stream.cancel(reason)
        }
        reader.promiseGetter("closed", in: context) { try (state($0) as StreamReader).closed.value }
        reader.promiseMethod("read", in: context) { receiver, _ in try lock.stream(receiver).read() }
        reader.promiseMethod("cancel", in: context) { try lock.stream($0).cancel($1) }
        reader.method("releaseLock", length: 0) { receiver, _ in
            let reader: StreamReader = try state(receiver)
            if case .object(let object) = receiver, lock[object] != nil {
                try reader.release(from: lock.stream(receiver))
                lock[object] = nil
            }
            return .undefined
        }
        return source.prototype
    }

    private static func installWritable(in context: JSContext, endpoint: JSHostSlot) -> JSObject {
        let controller = installController(.writable, in: context)
        let sink = context.installHostInterface("WritableStream", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let owner = context.makeHostObject(prototype: controller)
            endpoint[object] = .object(owner)
            try ScriptStream(.writable, controller: owner, arguments: args, context: context).start()
        }
        let lock = JSHostSlot("writer controller")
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
        writer.promiseMethod("write", in: context) { try lock.stream($0).write($1, from: state($0)) }
        writer.promiseMethod("abort", in: context) { try lock.stream($0).abort($1) }
        writer.promiseMethod("close", in: context) { receiver, _ in try lock.stream(receiver).close() }
        writer.method("releaseLock", length: 0) { receiver, _ in
            let writer: StreamWriter = try state(receiver)
            if case .object(let object) = receiver, lock[object] != nil {
                try writer.release(from: lock.stream(receiver))
                lock[object] = nil
            }
            return .undefined
        }
        return sink.prototype
    }
}
