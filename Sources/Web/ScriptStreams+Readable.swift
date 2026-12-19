import JavaScript

final class StreamReader: JSReferenceHolder {
    var closed: JSHostPromise
    let byob: Bool
    var internalRead = false

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(closed)
    }

    init(stream: ScriptStream, byob: Bool = false) throws {
        guard stream.reader == nil else { throw JSError.type("Readable stream is locked") }
        guard !byob || stream.bytes != nil else { throw JSError.type("Expected a readable byte stream") }
        self.byob = byob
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
        stream.bytes?.release()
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

    func read(into view: JSBufferView? = nil, minimum: Int = 1) throws -> JSValue {
        disturbed = true
        if let readError { throw readError }
        if let bytes { return try bytes.read(self, into: view, minimum: minimum) }
        let request = try context.makePromise()
        if readClosed {
            try deliver(request)
        } else if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            readSize = max(0, readSize - chunk.size)
            if readClosing && chunks.isEmpty { try closeReadable() } else { try pullIfNeeded() }
            try deliver(request, chunk.take(from: controller), done: false)
        } else {
            reads.append(request)
            try pullIfNeeded()
        }
        return request.value
    }

    func deliver(_ request: JSHostPromise, _ value: JSValue = .undefined, done: Bool = true) throws {
        // Internal pipe and tee results must not consult Object.prototype.then.
        if reader?.internalRead == true {
            let result = try context.frozenRecord([
                ("done", .boolean(done)), ("value", value),
            ])
            try context.resolve(request, with: .object(result))
            return
        }
        let result = try context.makeObject()
        result["value"] = value
        result["done"] = .boolean(done)
        try context.resolve(request, with: .object(result))
    }

    func enqueue(_ value: JSValue) throws {
        guard canEnqueue else { throw JSError.type("Stream cannot enqueue") }
        if let bytes { return try bytes.enqueue(value, in: self) }
        if !reads.isEmpty {
            try deliver(reads.removeFirst(), value, done: false)
        } else {
            do {
                let size = try readable.measure(value, in: self)
                // User size() can recursively enqueue or close the stream.
                guard canEnqueue else { return }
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
        guard chunks.isEmpty, bytes?.hasChunks != true else { return }
        if bytes?.hasPartialElement == true {
            let error = try context.hostError("TypeError", "Byte stream ended with an incomplete element")
            try fail(error)
            throw error
        }
        readClosed = true
        try readable.clear(in: self)
        if kind == .readable && !cancelling { clear() }
        if let reader { try context.resolve(reader.closed, with: .undefined) }
        // Byte sources return ownership of an outstanding view by responding
        // with zero bytes after close. Cancellation discards it instead.
        if !cancelling, reader?.byob == true { return }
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
        bytes?.discard()
        readSize = 0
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

/// Async iterator state backing `ReadableStream.prototype.values()`.
/// Calls to `next()` and `return()` are serialized through `ongoing`.
final class StreamAsyncIterator: JSReferenceHolder {
    private var controller: JSObject?
    private let reader: StreamReader
    private let preventCancel: Bool
    private var isFinished = false
    private var ongoing: Step?

    private final class Step: JSReferenceHolder {
        let owner: JSObject
        let promise: JSHostPromise
        let value: JSValue?

        init(owner: JSObject, promise: JSHostPromise, value: JSValue? = nil) {
            self.owner = owner
            self.promise = promise
            self.value = value
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(owner))
            graph.visit(promise)
            graph.visit(value)
        }
    }

    init(stream: ScriptStream, preventCancel: Bool) throws {
        reader = try StreamReader(stream: stream, byob: false)
        reader.internalRead = true
        controller = try stream.controller
        self.preventCancel = preventCancel
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let controller { graph.visit(.object(controller)) }
        graph.visit(record: reader)
        graph.visit(record: ongoing)
    }

    private func finish(_ step: Step) {
        if ongoing === step { ongoing = nil }
    }

    private func release(from stream: ScriptStream) throws {
        if stream.reader === reader { try reader.release(from: stream) }
        controller = nil
    }

    private func resolveResult(
        _ promise: JSHostPromise,
        value: JSValue,
        done: Bool,
        in context: JSContext
    ) throws {
        let result = try context.makeObject()
        result["value"] = value
        result["done"] = .boolean(done)
        try context.resolve(promise, with: .object(result))
    }

    func next(owner: JSObject, in context: JSContext) throws -> JSValue {
        let promise = try context.makePromise()
        if isFinished, ongoing == nil {
            try resolveResult(promise, value: .undefined, done: true, in: context)
            return promise.value
        }
        let step = Step(owner: owner, promise: promise)
        let previous = ongoing
        ongoing = step
        if let previous {
            try context.observeNativePromise(previous.promise.value, retaining: step) {
                [weak step, weak context] _ in
                guard let step, let context, let iterator = step.owner.hostState as? StreamAsyncIterator
                else {
                    return
                }
                iterator.performNext(step, in: context)
            }
        } else {
            performNext(step, in: context)
        }
        return promise.value
    }

    func `return`(_ value: JSValue, owner: JSObject, in context: JSContext) throws -> JSValue {
        let promise = try context.makePromise()
        if isFinished, ongoing == nil {
            try resolveResult(promise, value: value, done: true, in: context)
            return promise.value
        }
        let step = Step(owner: owner, promise: promise, value: value)
        let previous = ongoing
        ongoing = step
        if let previous {
            try context.observeNativePromise(previous.promise.value, retaining: step) {
                [weak step, weak context] _ in
                guard let step, let context, let iterator = step.owner.hostState as? StreamAsyncIterator
                else {
                    return
                }
                iterator.performReturn(step, in: context)
            }
        } else {
            performReturn(step, in: context)
        }
        return promise.value
    }

    private func performNext(_ step: Step, in context: JSContext) {
        do {
            if isFinished {
                finish(step)
                try resolveResult(step.promise, value: .undefined, done: true, in: context)
                return
            }
            guard let stream = controller?.hostState as? ScriptStream else {
                isFinished = true
                finish(step)
                try resolveResult(step.promise, value: .undefined, done: true, in: context)
                return
            }
            let result = try stream.read()
            try context.observeNativePromise(result, retaining: step) { [weak step, weak context] outcome in
                guard let step, let context, let iterator = step.owner.hostState as? StreamAsyncIterator
                else {
                    return
                }
                defer { iterator.finish(step) }
                do {
                    guard case .object(let record) = try outcome.get() else {
                        throw JSError.type("Invalid read result")
                    }
                    if record["done"]?.isTruthy == true {
                        iterator.isFinished = true
                        if let stream = iterator.controller?.hostState as? ScriptStream {
                            try iterator.release(from: stream)
                        }
                        try iterator.resolveResult(step.promise, value: .undefined, done: true, in: context)
                    } else {
                        try iterator.resolveResult(
                            step.promise,
                            value: record["value"] ?? .undefined,
                            done: false,
                            in: context
                        )
                    }
                } catch {
                    iterator.isFinished = true
                    if let stream = iterator.controller?.hostState as? ScriptStream {
                        try? iterator.release(from: stream)
                    }
                    try? context.reject(step.promise, because: error)
                }
            }
        } catch {
            isFinished = true
            if let stream = controller?.hostState as? ScriptStream {
                try? release(from: stream)
            }
            finish(step)
            try? context.reject(step.promise, because: error)
        }
    }

    private func performReturn(_ step: Step, in context: JSContext) {
        let returnValue = step.value ?? .undefined
        do {
            if isFinished {
                finish(step)
                try resolveResult(step.promise, value: returnValue, done: true, in: context)
                return
            }
            isFinished = true
            guard let stream = controller?.hostState as? ScriptStream else {
                finish(step)
                try resolveResult(step.promise, value: returnValue, done: true, in: context)
                return
            }
            if preventCancel {
                try release(from: stream)
                finish(step)
                try resolveResult(step.promise, value: returnValue, done: true, in: context)
                return
            }
            let cancelPromise: JSValue
            do {
                cancelPromise = try stream.cancel(returnValue)
            } catch {
                try? release(from: stream)
                finish(step)
                try context.reject(step.promise, because: error)
                return
            }
            try release(from: stream)
            try context.observeNativePromise(cancelPromise, retaining: step) {
                [weak step, weak context] outcome in
                guard let step, let context, let iterator = step.owner.hostState as? StreamAsyncIterator
                else {
                    return
                }
                defer { iterator.finish(step) }
                do {
                    _ = try outcome.get()
                    try iterator.resolveResult(
                        step.promise,
                        value: step.value ?? .undefined,
                        done: true,
                        in: context
                    )
                } catch {
                    try? context.reject(step.promise, because: error)
                }
            }
        } catch {
            finish(step)
            try? context.reject(step.promise, because: error)
        }
    }
}

/// Underlying source backing `ReadableStream.from(asyncIterable)`.
final class StreamFromIterable: JSReferenceHolder {
    private let iterator: JSHostAsyncIterator

    private final class Settlement: JSReferenceHolder {
        let iterator: JSHostAsyncIterator
        let controller: JSObject
        let promise: JSHostPromise

        init(iterator: JSHostAsyncIterator, controller: JSObject, promise: JSHostPromise) {
            self.iterator = iterator
            self.controller = controller
            self.promise = promise
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            iterator.visitReferences(&graph)
            graph.visit(.object(controller))
            graph.visit(promise)
        }
    }

    init(iterator: JSHostAsyncIterator) {
        self.iterator = iterator
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        iterator.visitReferences(&graph)
    }

    func pull(_ stream: ScriptStream) throws -> JSValue {
        let context = try stream.context
        let nextResult = try iterator.next()
        let done = try context.makePromise(handled: true)
        let state = try Settlement(iterator: iterator, controller: stream.controller, promise: done)
        try context.observePromise(nextResult, retaining: state) { [weak state] outcome in
            guard let state, let stream = state.controller.hostState as? ScriptStream else { return }
            do {
                let context = try stream.context
                let result = try outcome.get()
                guard case .object = result else {
                    throw JSError.type("Iterator result is not an object")
                }
                if try context.property("done", of: result).isTruthy {
                    try stream.closeReadable()
                } else {
                    let value = try context.property("value", of: result)
                    if !stream.readClosing, !stream.readClosed, stream.readError == nil {
                        try stream.enqueue(value)
                    }
                }
                try context.resolve(state.promise, with: .undefined)
            } catch {
                try? stream.context.reject(state.promise, because: error)
            }
        }
        return done.value
    }

    func cancel(_ stream: ScriptStream, reason: JSValue) throws -> JSValue {
        let context = try stream.context
        let (hasMethod, returnResult) = try iterator.return(reason)
        guard hasMethod else { return .undefined }
        let done = try context.makePromise(handled: true)
        let state = try Settlement(iterator: iterator, controller: stream.controller, promise: done)
        try context.observePromise(returnResult, retaining: state) { [weak state] outcome in
            guard let state, let stream = state.controller.hostState as? ScriptStream else { return }
            do {
                let context = try stream.context
                let result = try outcome.get()
                guard case .object = result else {
                    throw JSError.type("Iterator result is not an object")
                }
                try context.resolve(state.promise, with: .undefined)
            } catch {
                try? stream.context.reject(state.promise, because: error)
            }
        }
        return done.value
    }
}
