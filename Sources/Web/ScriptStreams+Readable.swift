import JavaScript

final class StreamReader: JSReferenceHolder {
    var closed: JSHostPromise
    var piping = false

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(closed)
    }

    init(stream: ScriptStream) throws {
        guard stream.reader == nil else { throw JSError.type("Readable stream is locked") }
        let context = try stream.context
        closed = try context.makePromise(handled: true)
        if let error = stream.readError {
            try context.reject(closed, because: error)
        } else if stream.readClosed {
            try context.resolve(closed, with: .undefined)
        }
        stream.reader = self
    }

    func release(from stream: ScriptStream) throws {
        let context = try stream.context
        if stream.readClosed || stream.readError != nil { closed = try context.makePromise(handled: true) }
        let error = context.hostError("TypeError", "Reader released")
        stream.reader = nil
        try context.reject(closed, because: error)
        try stream.rejectReads(error)
    }
}

extension ScriptStream {
    var desiredReadSize: JSValue {
        if readError != nil { return .null }
        return .number(readClosed ? 0 : readable.mark - readSize)
    }

    private var canEnqueue: Bool { !readClosing && !readClosed && readError == nil }
    private var hasDemand: Bool { readStarted && canEnqueue && (!reads.isEmpty || readable.mark > readSize) }

    func read() throws -> JSValue {
        disturbed = true
        if let readError { throw readError }
        let request = try context.makePromise()
        if readClosed {
            try deliver(request)
        } else if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            readSize = max(0, readSize - chunk.size)
            if readClosing && chunks.isEmpty { try closeReadable() } else { try pullIfNeeded() }
            try deliver(request, chunk.take(from: controller))
        } else {
            guard reads.count < Self.capacity else { throw JSError.range("Too many pending reads") }
            reads.append(request)
            try pullIfNeeded()
        }
        return request.value
    }

    private func deliver(_ request: JSHostPromise, _ value: JSValue? = nil) throws {
        // The pipe's internal result must not consult a script-defined Object.prototype.then.
        if reader?.piping == true {
            let result = try context.frozenRecord([
                ("done", .boolean(value == nil)), ("value", value ?? .undefined),
            ])
            try context.resolve(request, with: .object(result))
            return
        }
        let result = try context.makeObject()
        result["value"] = value ?? .undefined
        result["done"] = .boolean(value == nil)
        try context.resolve(request, with: .object(result))
    }

    func enqueue(_ value: JSValue) throws {
        guard canEnqueue else { throw JSError.type("Stream cannot enqueue") }
        if !reads.isEmpty {
            try deliver(reads.removeFirst(), value)
        } else {
            do {
                let size = try readable.measure(value, in: self)
                // User size() can recursively enqueue or close the stream.
                guard canEnqueue else { return }
                guard chunks.count < Self.capacity else {
                    throw try context.hostError("RangeError", "Readable queue full")
                }
                chunks.append(StreamChunk(value, size: size, on: try controller))
                readSize += size
            } catch {
                try fail(error)
                throw readError ?? error
            }
        }
        try pullIfNeeded()
        if kind == .transform && !hasDemand { backpressure = true }
    }

    func pullIfNeeded() throws {
        guard hasDemand else { return }
        if kind == .transform {
            // A pull grants demand until an enqueue re-applies pressure.
            // Releasing a reader doesn't retract a pull already in progress.
            backpressure = false
            if waitingForRead {
                waitingForRead = false
                try observe(.undefined) { stream, _ in try stream.processWrite() }
            }
            return
        }
        if pulling {
            pullAgain = true
            return
        }
        pulling = true
        try run("pull", [.object(controller)]) { stream, result in
            stream.pulling = false
            switch result {
            case .failure(let reason): try stream.fail(reason)
            case .success:
                if stream.pullAgain {
                    stream.pullAgain = false
                    try stream.pullIfNeeded()
                }
            }
        }
    }

    func closeReadable(cancelling: Bool = false) throws {
        guard !readClosed, readError == nil else { return }
        readClosing = true
        guard chunks.isEmpty else { return }
        readClosed = true
        try readable.clear(in: self)
        if kind == .readable && !cancelling { clear() }
        if let reader { try context.resolve(reader.closed, with: .undefined) }
        let pending = reads
        reads.removeAll()
        for request in pending { try deliver(request) }
    }

    func errorReadable(_ reason: any Error) throws {
        guard !readClosed, readError == nil else { return }
        readError = reason
        try discardChunks()
        try readable.clear(in: self)
        if let reader { try context.reject(reader.closed, because: reason) }
        try rejectReads(reason)
    }

    func rejectReads(_ error: any Error) throws {
        let pending = reads
        reads.removeAll()
        for request in pending { try context.reject(request, because: error) }
    }

    private func discardChunks() throws {
        let owner = try controller
        for chunk in chunks { chunk.take(from: owner) }
        chunks.removeAll()
    }

    func cancel(_ reason: JSValue) throws -> JSValue {
        disturbed = true
        if let readError { throw readError }
        let request = try context.makePromise()
        if readClosed {
            try context.resolve(request, with: .undefined)
        } else {
            try discardChunks()
            try closeReadable(cancelling: true)
            try forward(finish(.cancel(reason)), to: request)
        }
        return request.value
    }

    /// Fetch has already taken the byte snapshot. A reader now owns this stream.
    func consumeBufferedBody() throws {
        _ = try StreamReader(stream: self)
        disturbed = true
        try discardChunks()
        try closeReadable()
    }
}
