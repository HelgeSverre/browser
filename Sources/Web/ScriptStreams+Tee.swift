import JavaScript

/// A tee owns the source reader for its lifetime. Either branch can request
/// the next chunk, but only one source read may be in flight.
final class StreamTee: JSReferenceHolder {
    private enum Side {
        case left, right
        var other: Side { self == .left ? .right : .left }
    }

    private let source: ScriptStream
    private let sourceOwner: JSObject
    private let left: JSObject
    private let right: JSObject
    private let cancellation: JSHostPromise
    private let cloneSecond: Bool
    private var leftReason: JSValue?
    private var rightReason: JSValue?
    private var reading = false
    private var requested: Set<Side> = []

    private init(_ source: ScriptStream, left: ScriptStream, right: ScriptStream, cloneSecond: Bool) throws {
        self.source = source
        self.cloneSecond = cloneSecond
        sourceOwner = try source.controller
        self.left = try left.controller
        self.right = try right.controller
        cancellation = try source.context.makePromise()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(record: source)
        graph.visit(.object(sourceOwner))
        graph.visit(.object(left))
        graph.visit(.object(right))
        graph.visit(cancellation)
        graph.visit(leftReason)
        graph.visit(rightReason)
    }

    private subscript(_ side: Side) -> ScriptStream? {
        let branch = (side == .left ? left : right).hostState as? ScriptStream
        return branch?.tee === self ? branch : nil
    }

    static func split(
        _ source: ScriptStream,
        using readable: ScriptStreams.Readable,
        cloneSecond: Bool = false
    ) throws -> (
        JSValue, JSValue
    ) {
        guard source.reader == nil else { throw JSError.type("Readable stream is locked") }
        let context = try source.context
        let (first, left) = try readable.create(byteStream: source.bytes != nil, in: context)
        let (second, right) = try readable.create(byteStream: source.bytes != nil, in: context)
        let tee = try StreamTee(source, left: left, right: right, cloneSecond: cloneSecond)
        left.tee = tee
        right.tee = tee
        do {
            try tee.useReader(byob: false)
            try left.start()
            try right.start()
        } catch {
            left.tee = nil
            right.tee = nil
            try source.reader?.release(from: source)
            throw error
        }
        return (first, second)
    }

    private func useReader(byob: Bool) throws {
        if let reader = source.reader {
            if reader.byob == byob { return }
            try reader.release(from: source)
        }
        let reader = try StreamReader(stream: source, byob: byob)
        reader.internalRead = true
        try source.context.observeNativePromise(reader.closed.value, retaining: self) {
            [weak self, weak reader] outcome in
            // A switch between default and BYOB readers rejects the old
            // reader's closed promise. Only the current reader forwards errors.
            guard let self, self.source.reader === reader, case .failure(let error) = outcome else { return }
            try self.fail(error)
        }
    }

    func cancel(_ branch: ScriptStream, reason: JSValue) throws -> JSValue {
        if try branch.controller === left { leftReason = reason } else { rightReason = reason }
        if let leftReason, let rightReason {
            let context = try source.context
            do {
                let reasons = try context.makeArray([leftReason, rightReason])
                try source.forward(source.cancel(reasons), to: cancellation)
            } catch {
                try context.reject(cancellation, because: error)
            }
        }
        return cancellation.value
    }

    private func finishCancellation() throws {
        // With both branches cancelled the original source's cancel algorithm
        // determines the outcome, even if a pending read closes first.
        if leftReason == nil || rightReason == nil {
            try source.context.resolve(cancellation, with: .undefined)
        }
    }

    private func fail(_ error: any Error) throws {
        reading = false
        try self[.left]?.fail(error)
        try self[.right]?.fail(error)
        try finishCancellation()
    }

    func pull(from branch: ScriptStream) throws {
        let side: Side = try branch.controller === left ? .left : .right
        if reading {
            requested.insert(side)
            return
        }
        reading = true
        do {
            try read(from: branch, side: side)
        } catch {
            try fail(error)
        }
    }

    private func read(from branch: ScriptStream, side: Side) throws {
        let context = try source.context
        let view = try branch.bytes?.takeView(in: context).map(context.bufferView)
        try useReader(byob: view != nil)
        if let error = source.readError { return try fail(error) }
        let result = try source.read(into: view)
        let into = view == nil ? nil : side
        // Deliver in a microtask so an earlier source error can reach the
        // branches through the reader's closed promise first.
        try context.observeNativePromise(result, retaining: self) { [weak self] outcome in
            guard let self else { return }
            do {
                guard case .object(let record) = try outcome.get() else { return }
                let chunk = record["value"] ?? .undefined
                if record["done"]?.isTruthy == true {
                    try self.close(chunk, into: into)
                } else {
                    try self.distribute(chunk, into: into)
                }
            } catch {
                try self.fail(error)
            }
        }
    }

    private func distribute(_ chunk: JSValue, into: Side?) throws {
        // Demand registered before this chunk is satisfied by the chunk
        // itself. Demand raised during delivery may require one further read.
        requested.removeAll()
        let primary = into ?? .left
        let other = primary.other
        let context = try source.context
        var copy = chunk
        if source.bytes != nil, self[other] != nil, into != nil || self[primary] != nil {
            copy = try context.makeUint8Array(copying: context.bufferSourceBytes(chunk, operation: "tee"))
        } else if source.bytes == nil, cloneSecond, self[.right] != nil {
            do {
                copy = try context.cloneMessage([chunk], accept: context.reconstructStructuredClone)
            } catch {
                _ = try source.cancel(context.rejectionValue(for: error))
                throw error
            }
        }
        if let branch = self[primary] {
            if into != nil, let bytes = branch.bytes {
                let view = try context.bufferView(chunk)
                try bytes.respond(view.byteLength, with: view, in: branch)
            } else {
                try branch.enqueue(chunk)
            }
        }
        try self[other]?.enqueue(copy)
        reading = false
        // Delivering the second result may have cancelled the first branch.
        // Prefer the first live branch with demand for another chunk.
        for side in [Side.left, .right] where requested.contains(side) {
            if let branch = self[side] { return try pull(from: branch) }
        }
    }

    private func close(_ chunk: JSValue, into: Side?) throws {
        reading = false
        let context = try source.context
        let primary = into ?? .left
        for side in [primary, primary.other] {
            guard let branch = self[side] else { continue }
            do {
                try branch.closeReadable()
                guard let bytes = branch.bytes, branch.readClosed else { continue }
                let result = try side == into ? chunk : bytes.takeView(in: context)
                if let result { try bytes.respond(0, with: context.bufferView(result), in: branch) }
            } catch {
                // A partial multi-byte element can error only its own branch.
                try branch.fail(error)
            }
        }
        try finishCancellation()
    }
}
