import CoreMedia
import DOM
import Foundation
import JavaScript
import Networking

/// A realm's object URLs, media sources and pending source-buffer operations.
/// Only the document executor touches the JS objects. The native renderers
/// consume time-stamped samples and have no access to the URL registry.
final class ScriptMediaSource {
    private enum ReadyState: String { case closed, open, ended }

    private final class Source: ScriptEventTarget {
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        weak var object: JSObject?
        /// `sourceBuffers`. This backend plays every buffer it accepts, so
        /// `activeSourceBuffers` is the same list.
        var listObject: JSObject?
        var readyState = ReadyState.closed
        var duration = Double.nan
        var objects: [JSObject] = []
        var playback: SegmentPlayback?

        init(listeners: ScriptEventListeners) { self.listeners = listeners }

        var buffers: [Buffer] { objects.compactMap { $0.hostState as? Buffer } }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            for object in objects { graph.visit(.object(object)) }
            if let listObject { graph.visit(.object(listObject)) }
        }

        func remove(_ object: JSObject) {
            guard let index = objects.firstIndex(where: { $0 === object }) else { return }
            if let buffer = object.hostState as? Buffer {
                buffer.source = nil
                buffer.updating = false
                buffer.reader.reset()
            }
            objects.remove(at: index)
            playback?.setActiveStreams(Set(buffers.map(\.stream)))
        }
    }

    private final class BufferList: ScriptEventTarget {
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        weak var source: Source?

        init(source: Source, listeners: ScriptEventListeners) {
            self.source = source
            self.listeners = listeners
        }

        var objects: [JSObject] { source?.objects ?? [] }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
        }
    }

    private final class Buffer: ScriptEventTarget {
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        weak var source: Source?
        let stream: SegmentPlayback.Stream
        var updating = false
        var mode = "segments"
        var timestampOffset = 0.0
        var appendWindowStart = 0.0
        var appendWindowEnd = Double.infinity
        var groupEnd = 0.0
        let reader = MP4SegmentReader()

        init(source: Source, stream: SegmentPlayback.Stream, listeners: ScriptEventListeners) {
            self.source = source
            self.stream = stream
            self.listeners = listeners
        }

        func visitReferences(_ graph: inout JSReferenceGraph) { listeners.visitReferences(&graph) }

        func append(_ bytes: Data, to playback: SegmentPlayback) throws {
            var samples = try reader.append(bytes)
            if let type = reader.mediaType, (type == .h264) != (stream == .video) {
                throw MP4SegmentReader.ReaderError.unsupportedTrack
            }
            if let duration = reader.duration, playback.duration == nil { playback.setDuration(duration) }
            guard !samples.isEmpty else { return }
            if mode == "sequence", let first = samples.map({ $0.presentationTimeStamp.seconds }).min() {
                timestampOffset = groupEnd - first
            }
            if timestampOffset != 0 {
                samples = try samples.map { sample in
                    let offset = CMTime(
                        seconds: timestampOffset,
                        preferredTimescale: sample.presentationTimeStamp.timescale
                    )
                    var timing = CMSampleTimingInfo(
                        duration: sample.duration,
                        presentationTimeStamp: sample.presentationTimeStamp + offset,
                        decodeTimeStamp: sample.decodeTimeStamp + offset
                    )
                    var copy: CMSampleBuffer?
                    let status = CMSampleBufferCreateCopyWithNewTiming(
                        allocator: kCFAllocatorDefault,
                        sampleBuffer: sample,
                        sampleTimingEntryCount: 1,
                        sampleTimingArray: &timing,
                        sampleBufferOut: &copy
                    )
                    guard status == noErr, let copy else { throw MP4SegmentReader.ReaderError.native(status) }
                    return copy
                }
            }
            samples.removeAll { sample in
                let pts = sample.presentationTimeStamp.seconds
                return pts < appendWindowStart || pts + sample.duration.seconds > appendWindowEnd
            }
            try playback.append(samples)
            for sample in samples {
                groupEnd = max(groupEnd, sample.presentationTimeStamp.seconds + sample.duration.seconds)
            }
        }
    }

    private enum Operation {
        case event(String)
        case append(Data)
        case remove(Range<Double>)
    }

    private weak var bridge: ScriptBridge?
    private var pending: [(time: ContinuousClock.Instant, target: JSObject, operation: Operation)] = []
    private var urls: [String: JSObject] = [:]
    private var wake: AsyncStream<Void>.Continuation?
    private var bufferPrototype: JSObject!
    private var bufferListPrototype: JSObject!

    var nextDeadline: ContinuousClock.Instant? { pending.first?.time }
    func observe(_ wake: AsyncStream<Void>.Continuation) { self.wake = wake }

    func close() {
        pending.removeAll()
        urls.removeAll()
        wake = nil
    }

    private func queue(_ operation: Operation, on object: JSObject) {
        pending.append((bridge?.timers.now() ?? .now, object, operation))
        wake?.yield()
    }

    func deliver(in bridge: ScriptBridge) throws {
        guard !pending.isEmpty else { return }
        let (_, object, operation) = pending.removeFirst()
        if case .event(let type) = operation {
            try bridge.events.dispatch(DOMEvent(type: type), on: object)
            return
        }
        guard let buffer = object.hostState as? Buffer, let source = buffer.source,
            let playback = source.playback, buffer.updating
        else { return }
        do {
            switch operation {
            case .append(let bytes):
                try buffer.append(bytes, to: playback)
                if let duration = playback.duration { source.duration = duration }
            case .remove(let range):
                playback.remove(range, stream: buffer.stream)
            case .event: return
            }
            queue(.event("update"), on: object)
        } catch {
            buffer.reader.reset()
            queue(.event("error"), on: object)
        }
        buffer.updating = false
        queue(.event("updateend"), on: object)
    }

    private var origin: String {
        guard let bridge else { return "null" }
        return URLRecord.parse(bridge.location.documentURL.absoluteString)?.origin ?? "null"
    }

    func createURL(for object: JSObject) -> String? {
        guard object.hostState is Source else { return nil }
        let url = "blob:" + origin + "/" + UUID().uuidString.lowercased()
        urls[url] = object
        return url
    }

    func revoke(_ value: String) { urls[value] = nil }

    /// The media element retains its selected source across revocation.
    func source(for url: URL) -> JSObject? { urls[url.absoluteString] }

    func attach(_ object: JSObject, notify: @escaping @Sendable (VideoOutputEvent) -> Void)
        -> SegmentPlayback?
    {
        guard let source = object.hostState as? Source, source.playback == nil else { return nil }
        let playback = SegmentPlayback(notify: notify)
        source.playback = playback
        source.readyState = .open
        queue(.event("sourceopen"), on: object)
        return playback
    }

    func detach(_ object: JSObject) {
        guard let source = object.hostState as? Source, source.readyState != .closed else { return }
        source.readyState = .closed
        source.playback = nil
        source.duration = .nan
        for buffer in source.objects {
            pending.removeAll { $0.target === buffer }
            removeBuffer(buffer, from: source)
        }
        queue(.event("sourceclose"), on: object)
    }

    private var isInstalled = false

    func installLazy(in bridge: ScriptBridge) {
        self.bridge = bridge
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.mediaSource) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.install(in: bridge)
        }
    }

    func install(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
        self.bridge = bridge
        let context = bridge.context
        let events = bridge.events
        let sourcePrototype = context.installHostInterface(
            "MediaSource",
            length: 0,
            inheriting: events.targetPrototype
        ) { object, _ in
            let source = Source(listeners: events.listeners.forSingleTarget())
            source.object = object
            object.hostState = source
        }
        sourcePrototype.eventHandlers(["sourceopen", "sourceended", "sourceclose"], Self.requireSource)
        sourcePrototype.getter("readyState") { receiver in
            .string(try Self.requireSource(receiver).readyState.rawValue)
        }
        sourcePrototype.accessor(
            "duration",
            get: { receiver in .number(try Self.requireSource(receiver).duration) },
            set: { receiver, value in
                let source = try Self.requireSource(receiver)
                let duration = try context.number(value)
                guard source.readyState == .open, !source.buffers.contains(where: \.updating) else {
                    throw JSHostException("InvalidStateError", "Cannot update the media duration")
                }
                guard duration >= 0 else {
                    throw JSHostException(
                        "TypeError",
                        "MediaSource duration must be a nonnegative number"
                    )
                }
                source.duration = duration
                source.playback?.setDuration(duration)
            }
        )
        sourcePrototype.getter("sourceBuffers") { [weak self] receiver in
            guard let self else { return .undefined }
            return .object(try self.list(for: Self.requireSource(receiver), in: context))
        }
        sourcePrototype.getter("activeSourceBuffers") { [weak self] receiver in
            guard let self else { return .undefined }
            return .object(try self.list(for: Self.requireSource(receiver), in: context))
        }
        sourcePrototype.method("addSourceBuffer", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let source = try Self.requireSource(receiver)
            guard source.readyState == .open else {
                throw JSHostException("InvalidStateError", "MediaSource is not open")
            }
            let type = try context.string(arguments.first ?? .undefined)
            guard let stream = Self.supportedStream(type) else {
                throw JSHostException("NotSupportedError", "Unsupported media type")
            }
            guard !source.buffers.contains(where: { $0.stream == stream }) else {
                throw JSHostException("QuotaExceededError", "The renderer already has this type of track")
            }
            let buffer = Buffer(source: source, stream: stream, listeners: events.listeners.forSingleTarget())
            let object = context.makeHostObject(prototype: self.bufferPrototype)
            object.hostState = buffer
            source.objects.append(object)
            source.playback?.setActiveStreams(Set(source.buffers.map(\.stream)))
            if let list = source.listObject { self.queue(.event("addsourcebuffer"), on: list) }
            return .object(object)
        }
        sourcePrototype.method("removeSourceBuffer", length: 1) { [weak self] receiver, arguments in
            let source = try Self.requireSource(receiver)
            guard source.readyState == .open else {
                throw JSHostException("InvalidStateError", "MediaSource is not open")
            }
            guard let input = arguments.first, case .object(let object) = input,
                let buffer = object.hostState as? Buffer, buffer.source === source
            else { throw JSError.type("Expected a source buffer belonging to this MediaSource") }
            self?.pending.removeAll { $0.target === object }
            source.playback?.remove(0..<Double.greatestFiniteMagnitude, stream: buffer.stream)
            self?.removeBuffer(object, from: source)
            return .undefined
        }
        sourcePrototype.method("endOfStream", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let source = try Self.requireSource(receiver)
            guard source.readyState == .open, !source.buffers.contains(where: \.updating) else {
                throw JSHostException("InvalidStateError", "MediaSource is not ready to end")
            }
            source.readyState = .ended
            source.playback?.endOfStream()
            if case .object(let object) = receiver { self.queue(.event("sourceended"), on: object) }
            return .undefined
        }
        guard case .object(let constructor) = context.globalObject["MediaSource"] else { return }
        constructor["isTypeSupported"] = .object(
            context.makeHostFunction("isTypeSupported", length: 1) { arguments in
                .boolean(try Self.supportedStream(context.string(arguments.first ?? .undefined)) != nil)
            }
        )

        bufferPrototype = context.installHostInterface("SourceBuffer", inheriting: events.targetPrototype) {
            [weak self] interface in
            guard let self else { return }
            self.installBuffer(on: interface, in: context)
        }
        bufferListPrototype = context.installHostInterface(
            "SourceBufferList",
            inheriting: events.targetPrototype
        ) { interface in
            interface.eventHandlers(["addsourcebuffer", "removesourcebuffer"], Self.requireList)
            interface.getter("length") { .number(Double(try Self.requireList($0).objects.count)) }
            context.installArrayLikeIterator(on: interface.prototype)
        }
    }

    private func removeBuffer(_ object: JSObject, from source: Source) {
        source.remove(object)
        if let list = source.listObject { queue(.event("removesourcebuffer"), on: list) }
    }

    private func installBuffer(on prototype: JSHostInterface, in context: JSContext) {
        prototype.eventHandlers(
            ["updatestart", "update", "updateend", "error", "abort"],
            Self.requireBuffer
        )
        prototype.getter("updating") { receiver in .boolean(try Self.requireBuffer(receiver).updating) }
        prototype.getter("buffered") { [weak self] receiver in
            let buffer = try Self.requireBuffer(receiver)
            guard let bridge = self?.bridge, let playback = buffer.source?.playback else {
                throw JSHostException("InvalidStateError", "SourceBuffer is detached")
            }
            return bridge.makeTimeRanges(playback.buffered(for: buffer.stream))
        }
        prototype.accessor(
            "mode",
            get: { receiver in .string(try Self.requireBuffer(receiver).mode) },
            set: { receiver, value in
                let buffer = try Self.requireBuffer(receiver)
                let mode = try context.string(value)
                guard ["segments", "sequence"].contains(mode) else {
                    throw JSError.type("Unsupported SourceBuffer mode")
                }
                guard !buffer.updating else {
                    throw JSHostException("InvalidStateError", "SourceBuffer is updating")
                }
                buffer.mode = mode
            }
        )
        for name in ["timestampOffset", "appendWindowStart", "appendWindowEnd"] {
            prototype.accessor(
                name,
                get: { receiver in
                    let buffer = try Self.requireBuffer(receiver)
                    switch name {
                    case "timestampOffset": return .number(buffer.timestampOffset)
                    case "appendWindowStart": return .number(buffer.appendWindowStart)
                    default: return .number(buffer.appendWindowEnd)
                    }
                },
                set: { receiver, value in
                    let buffer = try Self.requireBuffer(receiver)
                    let number = try context.number(value)
                    guard number.isFinite || (name == "appendWindowEnd" && number == .infinity) else {
                        throw JSError.type("Invalid media time")
                    }
                    guard !buffer.updating else {
                        throw JSHostException("InvalidStateError", "SourceBuffer is updating")
                    }
                    switch name {
                    case "timestampOffset":
                        buffer.timestampOffset = number
                        if buffer.mode == "sequence" { buffer.groupEnd = number }
                    case "appendWindowStart":
                        guard number >= 0, number < buffer.appendWindowEnd else {
                            throw JSError.type("Invalid append window")
                        }
                        buffer.appendWindowStart = number
                    default:
                        guard number > buffer.appendWindowStart else {
                            throw JSError.type("Invalid append window")
                        }
                        buffer.appendWindowEnd = number
                    }
                }
            )
        }
        prototype.method("appendBuffer", length: 1) { [weak self] receiver, arguments in
            let bytes = try context.bufferSourceBytes(
                arguments.first ?? .undefined,
                operation: "SourceBuffer.appendBuffer"
            )
            try self?.update(receiver, operation: .append(Data(bytes)))
            return .undefined
        }
        prototype.method("remove", length: 2) { [weak self] receiver, arguments in
            let start = try context.number(arguments.first ?? .undefined)
            let end = try context.number(arguments.dropFirst().first ?? .undefined)
            guard start.isFinite, start >= 0, end > start else {
                throw JSError.type("Invalid source buffer range")
            }
            try self?.update(receiver, operation: .remove(start..<min(end, Double.greatestFiniteMagnitude)))
            return .undefined
        }
        prototype.method("abort", length: 0) { [weak self] receiver, _ in
            let buffer = try Self.requireBuffer(receiver)
            guard case .object(let object) = receiver, buffer.source?.readyState == .open else {
                throw JSHostException("InvalidStateError", "MediaSource is not open")
            }
            if buffer.updating {
                self?.pending.removeAll { entry in
                    guard entry.target === object else { return false }
                    if case .event = entry.operation { return false }
                    return true
                }
                buffer.updating = false
                self?.queue(.event("abort"), on: object)
                self?.queue(.event("updateend"), on: object)
            }
            buffer.reader.discardPendingBytes()
            buffer.appendWindowStart = 0
            buffer.appendWindowEnd = .infinity
            return .undefined
        }
        prototype.method("changeType", length: 1) { receiver, arguments in
            let buffer = try Self.requireBuffer(receiver)
            guard buffer.source != nil, !buffer.updating else {
                throw JSHostException("InvalidStateError", "SourceBuffer is unavailable")
            }
            let type = try context.string(arguments.first ?? .undefined)
            guard Self.supportedStream(type) == buffer.stream else {
                throw JSHostException("NotSupportedError", "Unsupported media type")
            }
            buffer.reader.reset()
            return .undefined
        }
    }

    private func update(_ receiver: JSValue, operation: Operation) throws {
        let buffer = try Self.requireBuffer(receiver)
        guard let source = buffer.source, source.readyState != .closed,
            !buffer.updating, case .object(let object) = receiver
        else {
            throw JSHostException("InvalidStateError", "SourceBuffer cannot update now")
        }
        if source.readyState == .ended, let owner = source.object {
            source.playback?.resetEndOfStream()
            source.readyState = .open
            queue(.event("sourceopen"), on: owner)
        }
        buffer.updating = true
        queue(.event("updatestart"), on: object)
        queue(operation, on: object)
    }

    private func list(for source: Source, in context: JSContext) -> JSObject {
        if let object = source.listObject { return object }
        let object = context.makeHostObject(prototype: bufferListPrototype)
        let list = BufferList(source: source, listeners: source.listeners.forSingleTarget())
        object.hostState = list
        object.defineLiveProperties(
            indexed: true,
            keys: { [weak list] in list?.objects.indices.map { String($0) } ?? [] },
            value: { [weak list] key in
                guard let list, let index = Int(key), String(index) == key,
                    list.objects.indices.contains(index)
                else { return nil }
                return .object(list.objects[index])
            }
        )
        source.listObject = object
        // A script can hold the list alone, and it stays the list of its source.
        if let owner = source.object { JSHostSlot("media source")[object] = .object(owner) }
        return object
    }

    private static func requireList(_ receiver: JSValue) throws -> BufferList {
        guard case .object(let object) = receiver, let list = object.hostState as? BufferList else {
            throw JSError.type("Expected a SourceBufferList")
        }
        return list
    }

    private static func requireSource(_ receiver: JSValue) throws -> Source {
        guard case .object(let object) = receiver, let source = object.hostState as? Source else {
            throw JSError.type("Expected a MediaSource")
        }
        return source
    }

    private static func requireBuffer(_ receiver: JSValue) throws -> Buffer {
        guard case .object(let object) = receiver, let buffer = object.hostState as? Buffer else {
            throw JSError.type("Expected a SourceBuffer")
        }
        return buffer
    }

    static func supports(_ type: String, kind: String) -> Bool {
        supportedStream(type) == (kind == "audio" ? .audio : .video)
    }

    /// This backend decodes one elementary stream per fragmented MP4 buffer.
    private static func supportedStream(_ raw: String) -> SegmentPlayback.Stream? {
        guard let type = MediaType.extract(from: [raw]) else { return nil }
        let codec = type.codecs?.lowercased().trimmingCharacters(in: .whitespaces)
        switch type.essence {
        case "audio/mp4":
            return codec == nil || codec == "mp4a.40.2" ? .audio : nil
        case "video/mp4":
            guard let codec else { return .video }
            guard codec.hasPrefix("avc1."), codec.count == 11, codec.dropFirst(5).allSatisfy(\.isHexDigit)
            else { return nil }
            return .video
        default: return nil
        }
    }
}
