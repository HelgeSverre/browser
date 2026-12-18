import DOM
import Foundation
import JavaScript
import Networking

/// File API §6. The two reader interfaces share argument conversion and
/// packaging. The asynchronous interface also owns a sequence of reading tasks.
final class ScriptFileReader: JSReferenceHolder {
    private enum Format: String, CaseIterable {
        case text = "readAsText"
        case buffer = "readAsArrayBuffer"
        case binary = "readAsBinaryString"
        case dataURL = "readAsDataURL"
    }

    private struct Read {
        let blob: ScriptBlob
        let format: Format
        let charset: String?

        init(_ format: Format, _ args: [JSValue], in context: JSContext) throws {
            self.format = format
            blob = try ScriptBlob.require(args.first ?? .undefined)
            var label: String?
            if format == .text {
                switch args.dropFirst().first ?? .undefined {
                case .undefined: break
                case let argument:
                    let value = try context.string(argument)
                    if WebTextEncoding(label: value) != nil { label = value }
                }
                if label == nil { label = Response.mediaType([blob.type]).charset }
            }
            charset = label
        }

        func package(in context: JSContext) throws -> JSValue {
            let bytes = blob.bytes
            switch format {
            case .text:
                return .string(WebTextEncoding.decode(bytes, charset: charset))
            case .buffer:
                return try context.makeArrayBuffer(copying: Array(bytes))
            case .binary:
                return .string(String(decoding: bytes.lazy.map(UInt16.init), as: UTF16.self))
            case .dataURL:
                let type = blob.type.isEmpty ? "application/octet-stream" : blob.type
                return .string("data:\(type);base64," + bytes.base64EncodedString())
            }
        }
    }

    private final class SyncReader {}

    private enum State: Int { case empty, loading, done }
    private let target = DOMEventTarget()
    private var readyState = State.empty
    private var result = JSValue.null
    private var error = JSValue.null

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(result)
        graph.visit(error)
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        isWindow: Bool
    ) {
        if !isWindow {
            let sync = context.installHostInterface("FileReaderSync", length: 0) { object, _ in
                object.hostState = SyncReader()
            }
            for format in Format.allCases {
                sync.method(format.rawValue, length: 1) { [weak context] receiver, args in
                    guard let context, case .object(let object) = receiver, object.hostState is SyncReader
                    else {
                        throw JSError.type("Expected a FileReaderSync")
                    }
                    return try Read(format, args, in: context).package(in: context)
                }
            }
        }

        // Leave the public wrapper's host state available to EventTarget.
        let slot = JSHostSlot("file reader")
        let reader = context.installHostInterface("FileReader", length: 0, inheriting: events.targetPrototype)
        {
            [weak context] object, _ in
            guard let context else { throw JSError.host("Context closed") }
            let storage = try context.makeObject()
            let state = ScriptFileReader()
            object.hostState = state.target
            storage.hostState = state
            slot[object] = .object(storage)
        }
        func require(_ value: JSValue) throws -> (JSObject, ScriptFileReader) {
            guard case .object(let object) = value, case .object(let storage) = slot[object],
                let state = storage.hostState as? ScriptFileReader
            else { throw JSError.type("Expected a FileReader") }
            return (object, state)
        }
        reader.defineConstants(["EMPTY", "LOADING", "DONE"].enumerated().map { ($1, .number(Double($0))) })
        reader.getter("readyState") { .number(Double(try require($0).1.readyState.rawValue)) }
        reader.getter("result") { try require($0).1.result }
        reader.getter("error") { try require($0).1.error }
        for type in ["loadstart", "progress", "load", "abort", "error", "loadend"] {
            reader.accessor(
                "on" + type,
                get: { [weak events] receiver in
                    let target = try require(receiver).1.target
                    return events?.listeners.handler(type, on: target) ?? .null
                },
                set: { [weak events] receiver, value in
                    let target = try require(receiver).1.target
                    events?.listeners.setHandler(type, on: target, to: value)
                }
            )
        }
        for format in Format.allCases {
            reader.method(format.rawValue, length: 1) {
                [weak events, weak timers, weak context] receiver, args in
                guard let context, let events, let timers else { throw JSError.host("Context closed") }
                let (object, state) = try require(receiver)
                let read = try Read(format, args, in: context)
                try state.start(read, on: object, events: events, timers: timers)
                return .undefined
            }
        }
        reader.method("abort", length: 0) { [weak events, weak timers, weak context] receiver, _ in
            guard let context, let events, let timers else { throw JSError.host("Context closed") }
            let (object, state) = try require(receiver)
            state.result = .null
            guard state.readyState == .loading else { return .undefined }
            state.readyState = .done
            timers.cancelTasks(for: object)
            state.error = try context.rejectionValue(for: JSHostException("AbortError", "Read aborted"))
            try state.finish("abort", on: object, events: events, size: nil)
            return .undefined
        }
    }

    private func start(_ read: Read, on object: JSObject, events: EventInterfaces, timers: ScriptTimers)
        throws
    {
        guard readyState != .loading else {
            throw JSHostException("InvalidStateError", "Read already in progress")
        }
        result = .null
        error = .null
        readyState = .loading
        let size = read.blob.bytes.count
        timers.queueTask(for: object) { _ in
            try events.dispatchProgress(
                "loadstart",
                on: object,
                loaded: 0,
                total: size,
                lengthComputable: true
            )
        }
        // All bytes of an in-memory snapshot arrive together.
        if size > 0 {
            timers.queueTask(for: object) { _ in
                try events.dispatchProgress("progress", on: object, loaded: size, total: size)
            }
        }
        timers.queueTask(for: object) { [self] context in
            readyState = .done
            do {
                result = try read.package(in: context)
            } catch {
                self.error = try context.rejectionValue(for: error)
                return try finish("error", on: object, events: events, size: size)
            }
            try finish("load", on: object, events: events, size: size)
        }
    }

    private func finish(_ type: String, on object: JSObject, events: EventInterfaces, size: Int?) throws {
        func fire(_ name: String) throws {
            try events.dispatchProgress(
                name,
                on: object,
                loaded: size ?? 0,
                total: size ?? 0,
                lengthComputable: size != nil
            )
        }
        try fire(type)
        // Terminal handlers can start a new read, suppressing the old loadend.
        if readyState != .loading { try fire("loadend") }
    }
}
