import Foundation
import JavaScript
import Networking

/// Convert the BodyInit union before processing the remaining init members. The byte snapshot
/// happens after the dictionary getters, which can mutate or detach the buffer.
enum ScriptBodyInit {
    case buffer(JSValue)
    case query(URLQuery)
    case text(String)

    init?(_ value: JSValue, in context: JSContext) throws {
        switch value {
        case .undefined, .null: return nil
        case .object(let object):
            if let query = object.hostState as? URLQuery {
                self = .query(query)
                return
            }
            do {
                try context.validateBufferSource(value, operation: "Body")
                self = .buffer(value)
                return
            } catch JSError.type { break }
        default: break
        }
        self = .text(try context.string(value))
    }

    func extract(in context: JSContext, headers: ScriptHeaders, byteLimit: Int = .max) throws -> Data {
        switch self {
        case .buffer(let value):
            let bytes = try context.bufferSourceBytes(value, operation: "Body", detachedAsEmpty: true)
            guard bytes.count <= byteLimit else { throw JSError.type("Request body too large") }
            return Data(bytes)
        case .query(let query):
            try headers.defaultContentType("application/x-www-form-urlencoded;charset=UTF-8")
            return try Self.encode(query.serialized, byteLimit: byteLimit)
        case .text(let text):
            try headers.defaultContentType(FetchHeader.textContentType)
            return try Self.encode(text, byteLimit: byteLimit)
        }
    }

    static func encode(_ text: String, byteLimit: Int) throws -> Data {
        guard text.utf8.count <= byteLimit else { throw JSError.type("Request body too large") }
        return Data(text.utf8)
    }

    static func installReaders(
        on interface: JSHostInterface,
        in context: JSContext,
        consume: @escaping (JSValue, @escaping (Result<Data, any Error>) throws -> Void) throws -> Void
    ) {
        for name in ["arrayBuffer", "bytes", "text", "json"] {
            interface.method(name, length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    try consume(receiver) { result in
                        try Self.settle(promise, method: name, body: result, in: context)
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }
    }

    private static func settle(
        _ promise: JSHostPromise,
        method: String,
        body: Result<Data, any Error>,
        in context: JSContext
    ) throws {
        do {
            let bytes = try body.get()
            switch method {
            case "arrayBuffer":
                try context.resolve(promise, with: try context.makeArrayBuffer(copying: Array(bytes)))
            case "bytes":
                try context.resolve(promise, with: try context.makeUint8Array(copying: Array(bytes)))
            case "json":
                try context.resolve(promise, json: decodeText(bytes))
            default:
                try context.resolve(promise, with: .string(decodeText(bytes)))
            }
        } catch {
            try context.reject(promise, because: error)
        }
    }

    private static func decodeText(_ bytes: Data) -> String {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return String(decoding: bytes.dropFirst(start), as: UTF8.self)
    }
}
