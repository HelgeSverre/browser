import Foundation
import JavaScript
import Networking

/// Convert the BodyInit union before processing the remaining init members. The byte snapshot
/// happens after the dictionary getters, which can mutate or detach the buffer.
enum ScriptBodyInit {
    case part(ScriptBlob.Part)
    case query(URLQuery)
    case form(ScriptFormData)

    init?(_ value: JSValue, in context: JSContext) throws {
        switch value {
        case .undefined, .null: return nil
        case .object(let object):
            if let form = object.hostState as? ScriptFormData {
                self = .form(form)
                return
            }
            if let query = object.hostState as? URLQuery {
                self = .query(query)
                return
            }
        default: break
        }
        self = .part(try ScriptBlob.Part(value, in: context))
    }

    func extract(in context: JSContext, headers: ScriptHeaders) throws -> Data {
        let (data, type) = try extract(in: context)
        if let type { try headers.defaultContentType(type) }
        return data
    }

    func extract(in context: JSContext) throws -> (data: Data, contentType: String?) {
        switch self {
        case .form(let form):
            let body = FormDataCodec.multipart(form.entries)
            return (body.data, body.contentType)
        case .query(let query):
            return (Data(query.serialized.utf8), "application/x-www-form-urlencoded;charset=UTF-8")
        case .part(let part):
            let type: String? =
                switch part {
                case .blob(let blob): blob.type.isEmpty ? nil : blob.type
                case .text: FetchHeader.textContentType
                case .buffer: nil
                }
            return (try part.snapshot(in: context), type)
        }
    }

    static func installReaders(
        on interface: JSHostInterface,
        in context: JSContext,
        bodyPrototypes: ScriptBlob.Prototypes? = nil,
        consume:
            @escaping (JSValue, @escaping (Result<Data, any Error>, String?) throws -> Void) throws -> Void
    ) {
        func install(
            _ name: String,
            resolve: @escaping (JSContext, JSHostPromise, Data, String?) throws -> Void
        ) {
            interface.method(name, length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    try consume(receiver) { result, type in
                        do {
                            try resolve(context, promise, result.get(), type)
                        } catch {
                            try context.reject(promise, because: error)
                        }
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }

        install("arrayBuffer") { context, promise, bytes, _ in
            try context.resolve(promise, with: try context.makeArrayBuffer(copying: Array(bytes)))
        }
        install("bytes") { context, promise, bytes, _ in
            try context.resolve(promise, with: try context.makeUint8Array(copying: Array(bytes)))
        }
        install("text") { context, promise, bytes, _ in
            try context.resolve(promise, with: .string(decodeText(bytes)))
        }
        // Blob shares the byte and text readers. The remaining readers are specific to Fetch.
        guard let bodyPrototypes else { return }
        install("formData") { context, promise, bytes, contentType in
            let entries = try FormDataCodec.parse(bytes, contentType: contentType)
            let form = context.makeHostObject(prototype: bodyPrototypes.formData)
            form.hostState = ScriptFormData(entries, in: context, filePrototype: bodyPrototypes.file)
            try context.resolve(promise, with: .object(form))
        }
        install("blob") { context, promise, bytes, contentType in
            let type = Response.serializedMediaType(contentType)
            let blob = ScriptBlob.value(bytes: bytes, type: type, prototype: bodyPrototypes.blob, in: context)
            try context.resolve(promise, with: blob)
        }
        install("json") { context, promise, bytes, _ in
            try context.resolve(promise, json: decodeText(bytes))
        }
    }

    static func decodeText(_ bytes: Data) -> String {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return String(decoding: bytes.dropFirst(start), as: UTF8.self)
    }
}
