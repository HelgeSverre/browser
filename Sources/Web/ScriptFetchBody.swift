import Foundation
import JavaScript
import WebAssemblyBindings

/// Fetch uses the stream's actual lock and disturbed state, even when a reader
/// was obtained through an earlier reference to the same stream.
struct ScriptFetchBody {
    let value: JSValue
    let stream: ScriptStream

    init(_ pair: (JSValue, ScriptStream)) {
        (value, stream) = pair
    }

    init(_ value: JSValue, using streams: ScriptStreams.Readable) throws {
        self.value = value
        stream = try streams.stream(value)
        try checkUsable()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(value)
        graph.visit(record: stream)
    }

    func checkUsable() throws {
        guard !stream.disturbed, stream.reader == nil else { throw JSError.type("Body is unusable") }
    }

    mutating func clone(using streams: ScriptStreams.Readable) throws -> Self {
        try checkUsable()
        let (first, second) = try StreamTee.split(stream, using: streams, cloneSecond: true)
        self = try Self(first, using: streams)
        return try Self(second, using: streams)
    }

    /// The Request copy constructor proxies the old stream through an
    /// identity transform, transferring ownership instead of teeing it.
    func proxy(using streams: ScriptStreams.Readable) throws -> Self {
        try checkUsable()
        let context = try stream.context
        let object = context.makeHostObject(prototype: streams.prototype)
        let owner = try context.makeObject()
        streams.endpoint[object] = .object(owner)
        let transform = try ScriptStream(.transform, controller: owner, arguments: [], context: context)
        try transform.start()
        _ = try StreamPipe.start(stream, transform, options: .undefined, handled: true)
        return Self((.object(object), transform))
    }

    func consume(
        into compilation: WebAssemblyHost.Compilation? = nil,
        complete: @escaping (Result<Data, any Error>) throws -> Void
    ) throws {
        try checkUsable()
        let reader = try StreamReader(stream: stream)
        reader.internalRead = true
        var data = Data()
        func next(_ source: ScriptStream) throws {
            let read = try source.read()
            try source.observe(read) { source, result in
                do {
                    guard case .object(let record) = try result.get() else {
                        throw JSError.type("Invalid read result")
                    }
                    if record["done"]?.isTruthy == true {
                        return try complete(.success(data))
                    }
                    let chunk = record["value"] ?? .undefined
                    let context = try source.context
                    _ = try context.uint8ArrayByteLength(chunk, operation: "Body")
                    let bytes = try context.bufferSourceBytes(chunk, operation: "Body")
                    if let compilation {
                        compilation.append(Data(bytes))
                    } else {
                        data.append(contentsOf: bytes)
                    }
                    try next(source)
                } catch {
                    try complete(.failure(error))
                }
            }
        }
        try next(stream)
    }
}
