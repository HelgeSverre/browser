import JavaScript

/// A default stream pipe owns both locks until shutdown and its propagation
/// actions have settled. Only one read can be pending, but writes may overlap
/// up to the destination's high water mark and the host queue bound.
final class StreamPipe: AbortAlgorithm {
    private struct Options {
        var preventAbort = false
        var preventCancel = false
        var preventClose = false
        var signal: JSValue?

        init(_ value: JSValue, in context: JSContext) throws {
            switch value {
            case .null, .undefined: return
            case .object: break
            default: throw JSError.type("Expected pipe options")
            }
            preventAbort = try context.property("preventAbort", of: value).isTruthy
            preventCancel = try context.property("preventCancel", of: value).isTruthy
            preventClose = try context.property("preventClose", of: value).isTruthy
            let member = try context.property("signal", of: value)
            if case .undefined = member { return }
            _ = try ScriptAbortSignal.require(member, in: context)
            signal = member
        }
    }

    private enum Action { case close, abort, cancel, signal }
    private enum Phase {
        case running
        case draining(Action)
        case acting, finished
    }

    private let source: ScriptStream
    private let sink: ScriptStream
    private let sourceOwner: JSObject
    private let sinkOwner: JSObject
    private let reader: StreamReader
    private let writer: StreamWriter
    private let result: JSHostPromise
    private let options: Options
    private var phase = Phase.running
    private var reading = false
    private var writes = 0
    private var actions = 0
    private var failure: JSStoredError?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(record: source)
        graph.visit(record: sink)
        graph.visit(.object(sourceOwner))
        graph.visit(.object(sinkOwner))
        graph.visit(record: reader)
        graph.visit(record: writer)
        graph.visit(result)
        graph.visit(options.signal)
        failure?.visitReferences(&graph)
    }

    private init(_ source: ScriptStream, _ sink: ScriptStream, options: Options, handled: Bool) throws {
        self.source = source
        self.sink = sink
        self.options = options
        sourceOwner = try source.controller
        sinkOwner = try sink.controller
        result = try source.context.makePromise(handled: handled)
        guard source.reader == nil, sink.writer == nil else { throw JSError.type("Stream is locked") }
        reader = try StreamReader(stream: source)
        reader.piping = true
        do {
            writer = try StreamWriter(stream: sink)
        } catch {
            try reader.release(from: source)
            throw error
        }
    }

    static func start(_ source: ScriptStream, _ sink: ScriptStream, options: JSValue, handled: Bool) throws
        -> JSValue
    {
        // Dictionary getters can lock either end or throw. Convert before acquiring either lock.
        let settings = try Options(options, in: source.context)
        let pipe = try StreamPipe(source, sink, options: settings, handled: handled)
        do {
            try pipe.begin()
        } catch {
            try pipe.finish(error)
        }
        return pipe.result.value
    }

    private typealias Outcome = Result<JSValue, any Error>

    private func observe(_ promise: JSValue, then reaction: @escaping (StreamPipe, Outcome) throws -> Void)
        throws
    {
        try source.context.observePromise(promise, retaining: self) { [weak self] outcome in
            guard let self else { return }
            if case .finished = phase { return }
            do {
                try reaction(self, outcome)
            } catch {
                if case .finished = phase { throw error }
                try finish(error)
            }
        }
    }

    func abort(reason: JSValue) throws {
        try stop(.signal, source.context.rejectionReason(reason))
    }

    private func begin() throws {
        if let signal = options.signal {
            try ScriptAbortSignal.require(signal, in: source.context).add(self)
            guard case .running = phase else { return }
        }
        // Apply simultaneous initial conditions in Streams' shutdown order.
        if let error = source.readError { return try stop(.abort, error) }
        if sink.writeClosed, let error = sink.writeError { return try stop(.cancel, error) }
        if source.readClosed { return try stop(.close) }
        if sink.closeRequest != nil || sink.writeClosed {
            return try stop(.cancel, source.context.hostError("TypeError", "Destination closed"))
        }
        try observe(reader.closed.value) { pipe, outcome in
            switch outcome {
            case .failure(let error): try pipe.stop(.abort, error)
            case .success: try pipe.stop(.close)
            }
        }
        try observe(writer.closed.value) { pipe, outcome in
            if case .failure(let error) = outcome { try pipe.stop(.cancel, error) }
        }
        try pump()
    }

    private func pump() throws {
        guard case .running = phase else { return }
        // A size algorithm can return zero, so writer.ready alone cannot bound the queue.
        if sink.writes.count >= ScriptStream.capacity {
            try observe(sink.writes[0].promise.value) { pipe, outcome in
                if case .success = outcome { try pipe.pump() }
            }
            return
        }
        try observe(writer.ready.value) { pipe, outcome in
            guard case .running = pipe.phase, case .success = outcome, pipe.sink.writeError == nil else {
                return
            }
            if pipe.source.readClosed || pipe.source.readError != nil { return }
            pipe.reading = true
            try pipe.observe(pipe.source.read()) { pipe, outcome in
                pipe.reading = false
                if case .success(.object(let record)) = outcome, record["done"]?.isTruthy == false,
                    pipe.sink.writeError == nil
                {
                    try pipe.write(record["value"] ?? .undefined)
                }
                try pipe.drain()
                try pipe.pump()
            }
        }
    }

    private func write(_ chunk: JSValue) throws {
        // Count this write before the strategy or sink can synchronously abort.
        writes += 1
        let request: JSValue
        do {
            request = try sink.write(chunk, from: writer)
        } catch {
            writes -= 1
            try stop(.cancel, error)
            return
        }
        try observe(request) { pipe, outcome in
            pipe.writes -= 1
            if case .failure(let error) = outcome { try pipe.stop(.cancel, error) }
            try pipe.drain()
        }
    }

    private func stop(_ action: Action, _ error: (any Error)? = nil) throws {
        guard case .running = phase else { return }
        phase = .draining(action)
        failure = error.map(JSStoredError.init)
        try drain()
    }

    private func drain() throws {
        guard case .draining(let action) = phase else { return }
        // A close can resolve reader.closed before delivery of the last read.
        let writable = sink.writeError == nil && !sink.writeClosed && sink.closeRequest == nil
        if writable && (writes > 0 || (reading && source.reads.isEmpty)) { return }
        phase = .acting
        if writable {
            // Even an empty write queue resumes on a job, with both locks still held.
            try observe(.undefined) { pipe, _ in try pipe.propagate(action) }
        } else {
            try propagate(action)
        }
    }

    private func propagate(_ action: Action) throws {
        switch action {
        case .close:
            if options.preventClose || sink.closeRequest != nil { return try finish() }
            if let error = sink.writeError { return try finish(error) }
            if sink.writeClosed { return try finish() }
            try waitForAction(sink.close())
        case .abort:
            guard !options.preventAbort, let failure else { return try finish() }
            try waitForAction(sink.abort(source.context.rejectionValue(for: failure.error)))
        case .cancel:
            guard !options.preventCancel, let failure else { return try finish() }
            try waitForAction(source.cancel(source.context.rejectionValue(for: failure.error)))
        case .signal: try abortBoth()
        }
    }

    private func abortBoth() throws {
        guard let failure else { return try finish() }
        let reason = try source.context.rejectionValue(for: failure.error)
        if !options.preventAbort, !sink.writeClosed, sink.writeError == nil {
            try waitForAction(sink.abort(reason))
        }
        if !options.preventCancel, !source.readClosed, source.readError == nil {
            try waitForAction(source.cancel(reason))
        }
        if actions == 0 { try finish() }
    }

    private func waitForAction(_ operation: JSValue) throws {
        actions += 1
        try observe(operation) { pipe, outcome in
            pipe.actions -= 1
            if case .failure(let error) = outcome { return try pipe.finish(error) }
            if pipe.actions == 0 { try pipe.finish() }
        }
    }

    private func finish(_ error: (any Error)? = nil) throws {
        if case .finished = phase { return }
        phase = .finished
        if let signal = options.signal {
            try ScriptAbortSignal.require(signal, in: source.context).remove(self)
        }
        do {
            try writer.release(from: sink)
        } catch {
            try reader.release(from: source)
            throw error
        }
        try reader.release(from: source)
        if let reason = error ?? failure?.error {
            try source.context.reject(result, because: reason)
        } else {
            try source.context.resolve(result, with: .undefined)
        }
    }
}
