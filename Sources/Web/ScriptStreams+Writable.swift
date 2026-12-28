import JavaScript

final class StreamWriter: JSReferenceHolder {
    var closed: JSHostPromise
    var ready: JSHostPromise
    private var blocked = true
    private var closedSettled = false

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(closed)
        graph.visit(ready)
    }

    init(stream: ScriptStream) throws {
        guard stream.writer == nil else { throw JSError.type("Writable stream is locked") }
        let context = try stream.context
        closed = try context.makePromise(handled: true)
        ready = try context.makePromise(handled: true)
        if let error = stream.writeError {
            try rejectReady(error, in: context)
            if stream.writeClosed { try settleClosed(in: context, error: error) }
        } else {
            try updateReady(in: stream)
            if stream.writeClosed { try settleClosed(in: context) }
        }
        stream.writer = self
    }

    func updateReady(in stream: ScriptStream) throws {
        let pressure =
            !stream.writeClosed && stream.closeRequest == nil && stream.writeSize >= stream.writable.mark
        guard pressure != blocked else { return }
        blocked = pressure
        if blocked {
            ready = try stream.context.makePromise(handled: true)
        } else {
            try stream.context.resolve(ready, with: .undefined)
        }
    }

    func rejectReady(_ error: any Error, in context: JSContext) throws {
        if !blocked { ready = try context.makePromise(handled: true) }
        blocked = false
        try context.reject(ready, because: error)
    }

    func release(from stream: ScriptStream) throws {
        let context = try stream.context
        let error = context.hostError("TypeError", "Writer released")
        stream.writer = nil
        try rejectReady(error, in: context)
        // During abort the stream may already be errored while this writer's
        // closed promise is still awaiting the sink. Settle that promise too.
        if closedSettled { closed = try context.makePromise(handled: true) }
        try settleClosed(in: context, error: error)
    }

    func settleClosed(in context: JSContext, error: (any Error)? = nil) throws {
        closedSettled = true
        if let error {
            try context.reject(closed, because: error)
        } else {
            try context.resolve(closed, with: .undefined)
        }
    }
}

extension ScriptStream {
    var desiredWriteSize: JSValue {
        if writeError != nil { return .null }
        return .number(writeClosed ? 0 : writable.mark - writeSize)
    }

    func write(_ value: JSValue, from lock: StreamWriter) throws -> JSValue {
        let size: Double
        do {
            size = try writable.measure(value, in: self)
        } catch {
            try errorWritable(error)
            throw writeError ?? error
        }
        guard lock === writer else { throw JSError.type("Writer released") }
        if let writeError { throw writeError }
        guard !writeClosed, closeRequest == nil else { throw JSError.type("Writable stream is closing") }
        let promise = try context.makePromise()
        writes.append((StreamChunk(value, size: size, on: try controller), promise))
        writeSize += size
        try lock.updateReady(in: self)
        try advance()
        return promise.value
    }

    func close() throws -> JSValue {
        guard !writeClosed, closeRequest == nil else { throw JSError.type("Writable stream is closing") }
        let promise = try context.makePromise()
        closeRequest = promise
        if writeError == nil { try writer?.updateReady(in: self) }
        try advance()
        return promise.value
    }

    func abort(_ reason: JSValue) throws -> JSValue {
        if writeClosed {
            let promise = try context.makePromise()
            try context.resolve(promise, with: .undefined)
            return promise.value
        }

        // Streams requires the signal to fire before the state checks below:
        // abort listeners can synchronously close, error, or reenter the stream.
        try abortWritableController(reason: reason)
        if writeClosed {
            let promise = try context.makePromise()
            try context.resolve(promise, with: .undefined)
            return promise.value
        }
        if let abortRequest { return abortRequest.promise.value }

        let promise = try context.makePromise()
        if writeError != nil {
            abortRequest = (promise, nil)
        } else {
            abortRequest = (promise, reason)
            try errorWritable(context.rejectionReason(reason), unblock: false)
        }
        return promise.value
    }

    /// The first queued write, including its size, stays in flight until the
    /// sink's promise settles. Close never overtakes a queued write.
    func advance() throws {
        guard writeStarted, !writing, !writeClosed else { return }
        if let writeError {
            try finishError(writeError)
        } else if !writes.isEmpty {
            writing = true
            if kind == .transform && backpressure {
                waitingForRead = true
            } else {
                try processWrite()
            }
        } else if closeRequest != nil {
            writing = true
            try writable.clear(in: self)
            try observe(finish(.close)) { stream, result in
                guard let closeRequest = stream.closeRequest else { return }
                stream.writing = false
                stream.closeRequest = nil
                let abort = stream.abortRequest
                stream.abortRequest = nil
                switch result {
                case .success:
                    stream.writeClosed = true
                    stream.writeError = nil
                    try stream.context.resolve(closeRequest, with: .undefined)
                    if let abort { try stream.context.resolve(abort.promise, with: .undefined) }
                    try stream.writer?.settleClosed(in: stream.context)
                case .failure(let reason):
                    try stream.context.reject(closeRequest, because: reason)
                    if let abort { try stream.context.reject(abort.promise, because: reason) }
                    try stream.errorWritable(reason)
                }
            }
        }
    }

    func processWrite() throws {
        guard let request = writes.first else { return }
        let owner = try controller
        let value = request.chunk.take(from: owner)
        if let writeError {
            try completeWrite(.failure(writeError))
            return
        }
        if kind == .transform, let finishPromise {
            try observe(finishPromise.value) { stream, outcome in
                let reason: any Error
                switch outcome {
                case .failure(let error):
                    reason = error
                case .success:
                    if let writeError = stream.writeError {
                        reason = writeError
                    } else {
                        reason = try stream.context.hostError("TypeError", "Transform stream is closed")
                    }
                }
                try stream.completeWrite(.failure(reason))
            }
            return
        }
        try run(kind == .transform ? "transform" : "write", [value, .object(owner)]) { stream, result in
            if stream.kind == .transform {
                if case .failure(let error) = result { try stream.fail(error) }
                // PerformTransform reacts before the underlying sink settles.
                try stream.observe(.undefined) { target, _ in try target.completeWrite(result) }
            } else {
                try stream.completeWrite(result)
            }
        }
    }

    private func completeWrite(_ result: Result<JSValue, any Error>) throws {
        let request = writes.removeFirst()
        writing = false
        writeSize = max(0, writeSize - request.chunk.size)
        switch result {
        case .success:
            try context.resolve(request.promise, with: .undefined)
            if writeError == nil { try writer?.updateReady(in: self) }
            try advance()
        case .failure(let reason):
            try context.reject(request.promise, because: reason)
            try errorWritable(reason)
        }
    }

    func errorWritable(_ error: any Error, unblock: Bool = true) throws {
        guard !writeClosed else { return }
        if writeError == nil {
            writeError = error
            try writer?.rejectReady(error, in: context)
        }
        if waitingForRead && unblock {
            waitingForRead = false
            try observe(.undefined) { stream, _ in try stream.processWrite() }
        }
        try advance()
    }

    private func finishError(_ error: any Error) throws {
        writeClosed = true
        try writable.clear(in: self)
        for request in writes {
            request.chunk.take(from: try controller)
            try context.reject(request.promise, because: error)
        }
        writes.removeAll()
        if let abortRequest {
            self.abortRequest = nil
            guard let reason = abortRequest.reason else {
                try context.reject(abortRequest.promise, because: error)
                try rejectClose(error)
                return
            }
            try forward(finish(.abort(reason)), to: abortRequest.promise) { stream in
                if let error = stream.writeError { try stream.rejectClose(error) }
            }
        } else {
            if kind == .writable { clear() }
            try rejectClose(error)
        }
    }

    private func rejectClose(_ error: any Error) throws {
        if let closeRequest {
            self.closeRequest = nil
            try context.reject(closeRequest, because: error)
        }
        try writer?.settleClosed(in: context, error: error)
    }

    enum Finish {
        case close
        case cancel(JSValue)
        case abort(JSValue)
    }

    /// Parallel cancellation, abort and flush share one transform finish
    /// promise, including reentrant calls made by the callback itself.
    func finish(_ operation: Finish) throws -> JSValue {
        if let finishPromise { return finishPromise.value }
        let promise = try context.makePromise()
        finishPromise = promise
        let name: String
        let arguments: [JSValue]
        switch operation {
        case .cancel(let reason):
            name = "cancel"
            arguments = [reason]
        case .abort(let reason):
            name = kind == .transform ? "cancel" : "abort"
            arguments = [reason]
        case .close:
            name = kind == .transform ? "flush" : "close"
            arguments = kind == .transform ? [.object(try controller)] : []
        }
        finishOperation = operation
        try run(name, arguments) { stream, outcome in
            guard let promise = stream.finishPromise, let operation = stream.finishOperation else { return }
            stream.finishOperation = nil
            do {
                _ = try outcome.get()
                if stream.kind == .transform {
                    switch operation {
                    case .cancel(let reason):
                        if let error = stream.writeError, stream.writeClosed { throw error }
                        try stream.errorWritable(stream.context.rejectionReason(reason))
                    case .abort(let reason):
                        if let error = stream.readError { throw error }
                        try stream.errorReadable(stream.context.rejectionReason(reason))
                    case .close:
                        if let error = stream.readError { throw error }
                        try stream.closeReadable()
                    }
                }
                try stream.context.resolve(promise, with: .undefined)
            } catch {
                if stream.kind == .transform { try stream.fail(error) }
                try stream.context.reject(promise, because: error)
            }
        }
        clear()
        return promise.value
    }
}
