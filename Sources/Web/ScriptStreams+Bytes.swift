import JavaScript

/// The current BYOB request keeps its controller and the source-facing view
/// alive until the source responds, enqueues, errors or is cancelled.
final class StreamByteRequest: JSReferenceHolder {
    private var owner: JSObject?
    private(set) var view: JSValue

    init(owner: JSObject, view: JSValue) {
        self.owner = owner
        self.view = view
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let owner { graph.visit(.object(owner)) }
        graph.visit(view)
    }

    func invalidate() {
        owner = nil
        view = .null
    }

    func respond(_ count: Int, replacement: JSBufferView? = nil, in context: JSContext) throws {
        guard let stream = owner?.hostState as? ScriptStream, let bytes = stream.bytes else {
            throw JSError.type("BYOB request is no longer active")
        }
        let source = try replacement ?? context.bufferView(view)
        try bytes.respond(count, with: source, in: stream)
    }
}

/// Readable byte streams queue byte ranges, independent of the original
/// element type. The reader chooses the result's type and alignment.
final class StreamBytes {
    private struct Chunk {
        let bytes: [UInt8]
        var range: Range<Int>
    }

    private struct PullInto {
        var bytes: [UInt8]
        let offset: Int
        let length: Int
        let kind: JSBufferView.Kind
        let width: Int
        let minimum: Int
        var filled = 0
        var released = false

        var position: Int { offset + filled }
        var remaining: Int { length - filled }
        var remainder: Int { filled % width }

        func result(in context: JSContext) throws -> JSValue {
            try context.makeBufferView(kind, bytes: bytes, byteOffset: offset, byteLength: filled)
        }
    }

    private let autoAllocate: Int?
    private var queue: [Chunk] = []
    private var pending: [PullInto] = []
    private(set) var request: JSValue?
    var hasChunks: Bool { !queue.isEmpty }
    var hasPartialElement: Bool { (pending.first?.remainder ?? 0) != 0 }

    init(autoAllocate: Int?) {
        self.autoAllocate = autoAllocate
    }

    // Web IDL [EnforceRange] unsigned long long.
    static func count(_ value: JSValue, in context: JSContext) throws -> Int {
        let number = try context.number(value).rounded(.towardZero)
        guard number >= 0, number < 0x1p53 else { throw JSError.type("Invalid byte count") }
        return Int(number)
    }

    static func minimum(_ options: JSValue, in context: JSContext) throws -> Int {
        switch options {
        case .undefined, .null: return 1
        case .object:
            let value = try context.property("min", of: options)
            if case .undefined = value { return 1 }
            return try count(value, in: context)
        default: throw JSError.type("Expected read options")
        }
    }

    private var current: StreamByteRequest? {
        guard case .object(let object) = request else { return nil }
        return object.hostState as? StreamByteRequest
    }

    func getRequest(_ stream: ScriptStream, prototype: JSObject) throws -> JSValue {
        if let request { return request }
        guard let head = pending.first else { return .null }
        let context = try stream.context
        let view = try context.makeBufferView(
            .typedArray(.uint8),
            bytes: head.bytes,
            byteOffset: head.position,
            byteLength: head.remaining
        )
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = try StreamByteRequest(owner: stream.controller, view: view)
        request = .object(object)
        return .object(object)
    }

    private func invalidate() {
        current?.invalidate()
        request = nil
    }

    func discard() {
        invalidate()
        pending.removeAll()
        queue.removeAll()
    }

    func release() {
        // The source can still be writing to the first buffer. Preserve that
        // request and queue its bytes for the next reader when it responds.
        guard !pending.isEmpty else { return }
        pending.removeLast(pending.count - 1)
        pending[0].released = true
    }

    func read(_ stream: ScriptStream, into view: JSBufferView?, minimum: Int) throws -> JSValue {
        let context = try stream.context
        let promise = try context.makePromise()
        if let view {
            let descriptor = PullInto(
                bytes: try view.transfer(),
                offset: view.byteOffset,
                length: view.byteLength,
                kind: view.kind,
                width: view.elementSize,
                minimum: minimum * view.elementSize
            )
            if stream.readClosed && pending.isEmpty {
                try stream.deliver(promise, descriptor.result(in: context))
                return promise.value
            }
            pending.append(descriptor)
        } else if stream.readClosed {
            try stream.deliver(promise)
            return promise.value
        } else if queue.isEmpty, let autoAllocate {
            pending.append(
                PullInto(
                    bytes: try context.allocateBufferBytes(autoAllocate),
                    offset: 0,
                    length: autoAllocate,
                    kind: .typedArray(.uint8),
                    width: 1,
                    minimum: 1
                )
            )
        }
        stream.reads.append(promise)
        try drain(stream)
        return promise.value
    }

    func enqueue(_ value: JSValue, in stream: ScriptStream) throws {
        let view = try stream.context.bufferView(value)
        guard view.byteLength > 0 else { throw JSError.type("Expected a nonempty byte chunk") }
        let bytes = try view.transfer()
        if let current {
            pending[0].bytes = try stream.context.bufferView(current.view).transfer()
            invalidate()
        }
        if pending.first?.released == true { try recoverReleased(in: stream) }
        let range = view.byteOffset..<(view.byteOffset + view.byteLength)
        try append(bytes, range: range, in: stream)
        try drain(stream)
    }

    func append(_ bytes: [UInt8], range: Range<Int>? = nil, in stream: ScriptStream) throws {
        let range = range ?? bytes.indices
        guard !range.isEmpty else { return }
        queue.append(Chunk(bytes: bytes, range: range))
        stream.readSize += Double(range.count)
    }

    private func recoverReleased(in stream: ScriptStream) throws {
        let head = pending.removeFirst()
        try append(Array(head.bytes[head.offset..<head.position]), in: stream)
    }

    func respond(_ count: Int, with view: JSBufferView, in stream: ScriptStream) throws {
        guard let head = pending.first, stream.readClosed == (count == 0) else {
            throw JSError.type("Invalid response for byte stream state")
        }
        guard count <= head.remaining, view.byteOffset == head.position,
            view.bufferByteLength == head.bytes.count
        else {
            throw JSError.range("Response is outside the requested buffer")
        }
        pending[0].bytes = try view.transfer()
        invalidate()
        if stream.readClosed {
            if head.released { pending.removeFirst() }
            if stream.reader?.byob == true {
                let descriptors = pending
                let reads = stream.reads
                pending.removeAll()
                stream.reads.removeAll()
                for (promise, descriptor) in zip(reads, descriptors) {
                    try stream.deliver(promise, descriptor.result(in: stream.context))
                }
            }
            return
        }
        pending[0].filled += count
        if head.released {
            try recoverReleased(in: stream)
        } else if pending[0].filled >= head.minimum {
            var filled = pending.removeFirst()
            let end = filled.position
            filled.filled -= filled.remainder
            try append(Array(filled.bytes[filled.position..<end]), in: stream)
            try stream.deliver(stream.reads.removeFirst(), filled.result(in: stream.context), done: false)
        }
        try drain(stream)
    }

    /// Copy up to the last complete element once the minimum can be met.
    /// Before then even a partial element belongs to this pending request.
    private func fill(in stream: ScriptStream) -> Bool {
        let capacity = pending[0].remaining
        let available = Int(min(Double(capacity), stream.readSize))
        let total = pending[0].filled + available
        let ready = total >= pending[0].minimum
        var count = ready ? available - total % pending[0].width : available
        while count > 0 {
            let chunk = queue[0]
            let part = chunk.range.prefix(count)
            let offset = pending[0].position
            pending[0].bytes.replaceSubrange(offset..<(offset + part.count), with: chunk.bytes[part])
            pending[0].filled += part.count
            stream.readSize -= Double(part.count)
            count -= part.count
            if part == chunk.range {
                queue.removeFirst()
            } else {
                queue[0].range = part.upperBound..<chunk.range.upperBound
            }
        }
        return ready
    }

    private func drain(_ stream: ScriptStream) throws {
        while !queue.isEmpty, !stream.reads.isEmpty {
            let result: JSValue
            if stream.reader?.byob == true {
                guard fill(in: stream) else {
                    if stream.readClosing {
                        try stream.fail(stream.context.hostError("TypeError", "Insufficient bytes for read"))
                    }
                    break
                }
                result = try pending.removeFirst().result(in: stream.context)
            } else {
                if !pending.isEmpty { pending.removeFirst() }
                let chunk = queue.removeFirst()
                stream.readSize -= Double(chunk.range.count)
                result = try stream.context.makeBufferView(
                    .typedArray(.uint8),
                    bytes: chunk.bytes,
                    byteOffset: chunk.range.lowerBound,
                    byteLength: chunk.range.count
                )
            }
            let promise = stream.reads.removeFirst()
            if stream.readClosing && queue.isEmpty { try stream.closeReadable() }
            try stream.deliver(promise, result, done: false)
        }
        try stream.pullIfNeeded()
    }
}
