import CoreVideo
import DOM
import Darwin
import Foundation
import JavaScript
import WebRTC

/// The browser owns a source. A page can stop its track but never accesses the
/// source directly.
public protocol ScriptMediaCaptureSource: AnyObject {
    func stop()
}

/// A local source supplies uncompressed frames on its own media queue. The
/// handler must stay outside JavaScript; the RTC bridge owns encoding.
public protocol ScriptMediaRawFrameSource: ScriptMediaCaptureSource {
    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID
    func removeRawFrameHandler(_ identifier: UUID)
}

/// A receiver-owned endpoint for decoded media. It is configured before the
/// decoder starts, then used only by that receiver's media queue. The wrapper
/// is Sendable solely to cross from document setup to that media queue; it
/// never owns or calls JavaScript.
final class ScriptMediaIncomingFrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((RTCTrackRawFrame) -> Void)?

    init(_ handler: @escaping (RTCTrackRawFrame) -> Void) { self.handler = handler }

    func deliver(_ frame: RTCTrackRawFrame) {
        let handler = lock.withLock { self.handler }
        handler?(frame)
    }

    func close() { lock.withLock { handler = nil } }
}

private final class ScriptMediaCaptureLease {
    private var source: (any ScriptMediaCaptureSource)?
    private var holders = 0

    var rawFrameSource: (any ScriptMediaRawFrameSource)? {
        source as? any ScriptMediaRawFrameSource
    }

    init(_ source: any ScriptMediaCaptureSource) { self.source = source }

    func acquire() { holders += 1 }

    func release() {
        guard holders > 0 else { return }
        holders -= 1
        guard holders == 0 else { return }
        source?.stop()
        source = nil
    }
}

/// The shell provides this only after it has recorded an explicit per-origin
/// decision. No provider means that capture is denied, without probing hardware.
public enum ScriptMediaCaptureKind: String, CaseIterable, Sendable { case audio, video }

/// A shell capture failure represented as the corresponding web-platform error.
public enum ScriptMediaCaptureError: Error, Sendable {
    case notAllowed
    case notFound
    case notReadable
}

public protocol ScriptMediaCaptureProvider: AnyObject, Sendable {
    func permissionState(for kind: ScriptMediaCaptureKind, origin: String) -> String
    func devices(for kinds: Set<ScriptMediaCaptureKind>) throws -> [ScriptMediaDevice]
    /// Requests a user decision for all requested inputs. The shell must never
    /// call this as an implicit grant; a decision is scoped to `origin`.
    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        completion: @escaping (Bool) -> Void
    )
    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        deviceIDs: [ScriptMediaCaptureKind: String]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )]
}

public struct ScriptMediaDevice: Sendable {
    public let kind: ScriptMediaCaptureKind
    public let deviceID: String
    public let groupID: String
    public let label: String

    public init(kind: ScriptMediaCaptureKind, deviceID: String, groupID: String, label: String) {
        self.kind = kind
        self.deviceID = deviceID
        self.groupID = groupID
        self.label = label
    }
}

/// Routes shell permission replies back to the document task queue. Provider
/// callbacks may arrive on any native queue, but actions that touch a realm
/// are registered and invoked only by `ScriptBridge.runNextTask`.
final class ScriptMediaPermissionRequests: @unchecked Sendable {
    private struct Reply: Sendable {
        let identifier: UUID
        let granted: Bool
    }

    private let replies = DocumentInbox<Reply>()
    private var actions: [UUID: (Bool) -> Void] = [:]

    var nextDeadline: ContinuousClock.Instant? { replies.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) { replies.observe(wake) }

    func register(_ action: @escaping (Bool) -> Void) -> UUID {
        let identifier = UUID()
        actions[identifier] = action
        return identifier
    }

    /// This is the only operation a provider callback may use.
    func reply(_ granted: Bool, for identifier: UUID, at time: ContinuousClock.Instant) {
        replies.post(Reply(identifier: identifier, granted: granted), at: time)
    }

    @discardableResult
    func deliver(before deadline: ContinuousClock.Instant?) -> Bool {
        guard let reply = replies.take(before: deadline)?.message else { return false }
        let action = actions.removeValue(forKey: reply.identifier)
        action?(reply.granted)
        return true
    }

    func cancelAll() {
        actions.removeAll()
        replies.removeAll { _ in true }
    }
}

/// Applies `MediaStreamTrack.enabled` at the media boundary. It does not let a
/// disabled local track reveal captured samples or stop the RTP clock: audio
/// becomes silence and video becomes a black frame with the same timing.
private final class ScriptMediaTrackOutputGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true

    func setEnabled(_ value: Bool) { lock.withLock { enabled = value } }

    func output(_ frame: RTCTrackRawFrame) -> RTCTrackRawFrame? {
        guard !lock.withLock({ enabled }) else { return frame }
        switch frame {
        case .audio(let pcm, let timestamp):
            guard
                let silent = try? RTCPCMFrame(
                    samples: Array(repeating: 0, count: pcm.samples.count),
                    sampleRate: pcm.sampleRate,
                    channelCount: pcm.channelCount
                )
            else { return nil }
            return .audio(silent, timestamp: timestamp)
        case .video(let video):
            guard let pixelBuffer = Self.blackPixelBuffer(like: video.pixelBuffer) else { return nil }
            return .video(
                RTCVideoFrame(
                    pixelBuffer: pixelBuffer,
                    timestamp: video.timestamp,
                    duration: video.duration
                )
            )
        }
    }

    private static func blackPixelBuffer(like source: CVPixelBuffer) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                nil,
                CVPixelBufferGetWidth(source),
                CVPixelBufferGetHeight(source),
                CVPixelBufferGetPixelFormatType(source),
                nil,
                &buffer
            ) == kCVReturnSuccess, let buffer
        else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let planes = CVPixelBufferGetPlaneCount(buffer)
        if planes == 0 {
            fillPackedOpaqueBlack(
                CVPixelBufferGetBaseAddress(buffer),
                pixelFormat: CVPixelBufferGetPixelFormatType(buffer),
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                height: CVPixelBufferGetHeight(buffer)
            )
        } else {
            // Y'CbCr uses nominal black for luma and neutral chroma. This also
            // leaves unsupported planar formats opaque rather than exposing a
            // captured frame.
            for plane in 0..<planes {
                fill(
                    CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                    bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                    height: CVPixelBufferGetHeightOfPlane(buffer, plane),
                    with: plane == 0 ? 16 : 128
                )
            }
        }
        return buffer
    }

    private static func fillPackedOpaqueBlack(
        _ address: UnsafeMutableRawPointer?,
        pixelFormat: OSType,
        bytesPerRow: Int,
        height: Int
    ) {
        fill(address, bytesPerRow: bytesPerRow, height: height, with: 0)
        let alphaOffset: Int?
        switch pixelFormat {
        case kCVPixelFormatType_32ARGB, kCVPixelFormatType_32ABGR:
            alphaOffset = 0
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32RGBA:
            alphaOffset = 3
        default:
            alphaOffset = nil
        }
        guard let address, let alphaOffset else { return }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            for column in stride(from: alphaOffset, to: bytesPerRow, by: 4) {
                bytes[row * bytesPerRow + column] = 255
            }
        }
    }

    private static func fill(
        _ address: UnsafeMutableRawPointer?,
        bytesPerRow: Int,
        height: Int,
        with value: UInt8
    ) {
        guard let address, bytesPerRow > 0, height > 0 else { return }
        memset(address, Int32(value), bytesPerRow * height)
    }
}

/// Shared Web API state. A sender that uses the track retains its JS wrapper
/// and pairs that ownership with `attach(to:)` / `detach(from:)`.
final class ScriptMediaTrack: ScriptEventTarget {
    typealias Kind = ScriptMediaCaptureKind

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    let kind: Kind
    let id = UUID().uuidString.lowercased()
    let label: String
    let deviceID: String?
    weak var wrapperObject: JSObject?
    private(set) var enabled = true
    private(set) var muted = false
    private(set) var ended = false
    private var owners = Set<ObjectIdentifier>()
    private var sourceLease: ScriptMediaCaptureLease?
    private var remoteAudioOutput: RemoteAudioOutput?
    private weak var documentAudio: DocumentAudio?
    private var incomingFrameSink: ScriptMediaIncomingFrameSink?
    private var incomingFrameHandlers: [ObjectIdentifier: (RTCTrackRawFrame) -> Void] = [:]
    private let presentationLock = NSLock()
    private let outputGate = ScriptMediaTrackOutputGate()
    private var outgoingFrameHandlers: [ObjectIdentifier: UUID] = [:]

    init(
        kind: Kind,
        label: String = "",
        deviceID: String? = nil,
        source: (any ScriptMediaCaptureSource)? = nil,
        documentAudio: DocumentAudio? = nil,
        events: EventInterfaces
    ) {
        self.kind = kind
        self.label = label
        self.deviceID = deviceID
        sourceLease = source.map(ScriptMediaCaptureLease.init)
        sourceLease?.acquire()
        if kind == .audio, let documentAudio {
            let output = documentAudio.makeLiveOutput()
            remoteAudioOutput = output
            self.documentAudio = documentAudio
        }
        listeners = events.listeners.forSingleTarget()
    }

    private init(
        kind: Kind,
        label: String,
        deviceID: String?,
        sourceLease: ScriptMediaCaptureLease?,
        events: EventInterfaces
    ) {
        self.kind = kind
        self.label = label
        self.deviceID = deviceID
        self.sourceLease = sourceLease
        sourceLease?.acquire()
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { listeners.visitReferences(&graph) }

    func releaseReferences() {
        listeners.removeAll()
        owners.removeAll()
        incomingFrameSink?.close()
        incomingFrameSink = nil
        presentationLock.withLock { incomingFrameHandlers.removeAll() }
        stopRemoteAudioOutput()
        removeOutgoingFrameHandlers()
        sourceLease?.release()
        sourceLease = nil
    }

    func attach(to owner: JSObject) { owners.insert(ObjectIdentifier(owner)) }
    func detach(from owner: JSObject) {
        removeOutgoingFrameHandler(for: owner)
        owners.remove(ObjectIdentifier(owner))
    }
    func setEnabled(_ value: Bool) {
        enabled = value
        outputGate.setEnabled(value)
    }

    /// A sender owns its own subscription, because one track can be sent by
    /// more than one peer connection at the same time.
    func setOutgoingFrameHandler(
        for owner: JSObject,
        _ handler: @escaping (RTCTrackRawFrame) -> Void
    ) {
        removeOutgoingFrameHandler(for: owner)
        let gate = outputGate
        if let identifier = sourceLease?.rawFrameSource?.addRawFrameHandler({ frame in
            guard let frame = gate.output(frame) else { return }
            handler(frame)
        }) {
            outgoingFrameHandlers[ObjectIdentifier(owner)] = identifier
        }
    }

    func removeOutgoingFrameHandler(for owner: JSObject) {
        let owner = ObjectIdentifier(owner)
        if let identifier = outgoingFrameHandlers.removeValue(forKey: owner) {
            sourceLease?.rawFrameSource?.removeRawFrameHandler(identifier)
        }
    }

    private func removeOutgoingFrameHandlers() {
        for identifier in outgoingFrameHandlers.values {
            sourceLease?.rawFrameSource?.removeRawFrameHandler(identifier)
        }
        outgoingFrameHandlers.removeAll()
    }

    /// Receiver setup creates this on the document queue before decoder work
    /// begins. The decoder delivers raw output to it on its own media queue.
    func makeIncomingFrameSink(
        _ handler: @escaping (RTCTrackRawFrame) -> Void
    ) -> ScriptMediaIncomingFrameSink {
        incomingFrameSink?.close()
        let sink = ScriptMediaIncomingFrameSink(handler)
        incomingFrameSink = sink
        return sink
    }

    /// Decoder-owned frame sink. Its fan-out is presentation-only and may be
    /// called on a codec queue; neither it nor handlers may invoke JavaScript.
    func makeIncomingFrameSink() -> ScriptMediaIncomingFrameSink {
        makeIncomingFrameSink { [weak self] frame in
            guard let self else { return }
            guard let frame = self.outputGate.output(frame) else { return }
            let state = self.presentationLock.withLock {
                (self.remoteAudioOutput, Array(self.incomingFrameHandlers.values))
            }
            if case .audio(let pcm, _) = frame { state.0?.enqueue(pcm) }
            for handler in state.1 { handler(frame) }
        }
    }

    func addIncomingFrameHandler(
        for owner: AnyObject,
        _ handler: @escaping (RTCTrackRawFrame) -> Void
    ) {
        presentationLock.withLock { incomingFrameHandlers[ObjectIdentifier(owner)] = handler }
    }

    func removeIncomingFrameHandler(for owner: AnyObject) {
        _ = presentationLock.withLock { incomingFrameHandlers.removeValue(forKey: ObjectIdentifier(owner)) }
    }

    func removeIncomingFrameSink() {
        incomingFrameSink?.close()
        incomingFrameSink = nil
        presentationLock.withLock { incomingFrameHandlers.removeAll() }
    }

    func clone(events: EventInterfaces) -> ScriptMediaTrack {
        ScriptMediaTrack(
            kind: kind,
            label: label,
            deviceID: deviceID,
            sourceLease: sourceLease,
            events: events
        )
    }

    func stop() {
        guard !ended else { return }
        ended = true
        removeIncomingFrameSink()
        removeOutgoingFrameHandlers()
        sourceLease?.release()
        sourceLease = nil
        stopRemoteAudioOutput()
    }

    private func stopRemoteAudioOutput() {
        let remoteAudioOutput = presentationLock.withLock {
            defer { self.remoteAudioOutput = nil }
            return self.remoteAudioOutput
        }
        guard let remoteAudioOutput else { return }
        documentAudio?.detachLiveOutput(remoteAudioOutput)
    }

    static func require(_ value: JSValue) throws -> (JSObject, ScriptMediaTrack) {
        guard case .object(let object) = value, let track = object.hostState as? ScriptMediaTrack else {
            throw JSError.type("Illegal invocation: expected a MediaStreamTrack receiver")
        }
        return (object, track)
    }
}

/// MediaStream retains wrappers through the JS reference graph, so its tracks
/// stay alive even if script does not separately retain each one.
final class ScriptMediaStream: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    let id = UUID().uuidString.lowercased()
    private var trackObjects: [JSObject]

    init(tracks: [JSObject] = [], events: EventInterfaces) {
        trackObjects = tracks
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        trackObjects.claimStorage()
        for object in trackObjects { graph.visit(.object(object)) }
    }

    func releaseReferences() {
        listeners.removeAll()
        trackObjects.removeAll()
    }

    var tracks: [JSObject] { trackObjects }
    var active: Bool { trackObjects.contains { ($0.hostState as? ScriptMediaTrack)?.ended == false } }
    func contains(_ track: JSObject) -> Bool { trackObjects.contains { $0 === track } }
    func add(_ track: JSObject) { if !contains(track) { trackObjects.append(track) } }
    func remove(_ track: JSObject) { trackObjects.removeAll { $0 === track } }

    static func require(_ value: JSValue) throws -> (JSObject, ScriptMediaStream) {
        guard case .object(let object) = value, let stream = object.hostState as? ScriptMediaStream else {
            throw JSError.type("Illegal invocation: expected a MediaStream receiver")
        }
        return (object, stream)
    }
}

private final class ScriptMediaDeviceBox {
    let value: ScriptMediaDevice
    init(_ value: ScriptMediaDevice) { self.value = value }
}

/// W3C Media Capture and Streams bindings for secure Window realms. The shell
/// must provide a capture provider before any hardware can be queried or opened.
enum ScriptMedia {
    static func install(
        on navigator: Navigator.Installed,
        in bridge: ScriptBridge,
        domException: JSHostExceptionType?
    ) {
        let context = bridge.context
        let trackPrototype = installTrack(in: context, events: bridge.events)
        let streamPrototype = installStream(
            in: context,
            events: bridge.events,
            trackPrototype: trackPrototype
        )
        installTrackEvent(in: context, events: bridge.events)
        let devicePrototypes = installDeviceInfo(in: context)
        installOverconstrainedError(in: context, inheriting: domException)
        let devices = installDevices(
            in: context,
            bridge: bridge,
            streamPrototype: streamPrototype,
            trackPrototype: trackPrototype,
            devicePrototype: devicePrototypes.input
        )
        JSHostSlot("mediaDevices")[navigator.object] = .object(devices)
        navigator.defineGetter("mediaDevices") { [weak devices] in devices.map(JSValue.object) ?? .undefined }
        if let permissionValue = try? context.property("permissions", of: .object(navigator.object)),
            case .object(let permissions) = permissionValue
        {
            ScriptPermissions.setStateOverride(on: permissions) { [weak bridge] name in
                guard name == "camera" || name == "microphone", let bridge else { return nil }
                let kind: ScriptMediaTrack.Kind = name == "camera" ? .video : .audio
                return bridge.mediaCapture?.permissionState(
                    for: kind,
                    origin: bridge.windowDocument.origin.serialized
                ) ?? "denied"
            }
        }
    }

    static func makeTrack(
        kind: ScriptMediaTrack.Kind,
        label: String = "",
        deviceID: String? = nil,
        source: (any ScriptMediaCaptureSource)? = nil,
        prototype: JSObject,
        context: JSContext,
        documentAudio: DocumentAudio? = nil,
        events: EventInterfaces
    ) -> JSObject {
        let track = ScriptMediaTrack(
            kind: kind,
            label: label,
            deviceID: deviceID,
            source: source,
            documentAudio: documentAudio,
            events: events
        )
        return makeTrack(track, prototype: prototype, context: context)
    }

    private static func makeTrack(_ track: ScriptMediaTrack, prototype: JSObject, context: JSContext)
        -> JSObject
    {
        let object = context.makeHostObject(prototype: prototype)
        track.wrapperObject = object
        object.hostState = track
        return object
    }

    /// Creates a receiver-owned remote track in the document's realm. The RTP
    /// layer owns the receiver and uses the returned wrapper in its reference
    /// graph for as long as the remote source remains associated.
    static func makeRemoteTrack(kind: ScriptMediaTrack.Kind, in bridge: ScriptBridge) throws -> JSObject {
        guard case .object(let constructor)? = bridge.context.globalObject["MediaStreamTrack"],
            case .object(let prototype)? = constructor["prototype"]
        else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        return makeTrack(
            kind: kind,
            prototype: prototype,
            context: bridge.context,
            documentAudio: bridge.audio,
            events: bridge.events
        )
    }

    static func makeRemoteTrack(
        kind: ScriptMediaTrack.Kind,
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSObject {
        guard case .object(let constructor)? = context.globalObject["MediaStreamTrack"],
            case .object(let prototype)? = constructor["prototype"]
        else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        return makeTrack(kind: kind, prototype: prototype, context: context, events: events)
    }

    /// Creates a receiver-owned stream for an SDP `msid` association. The
    /// receiver and track wrappers retain it through their normal JS graphs.
    static func makeRemoteStream(
        tracks: [JSObject],
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSObject {
        guard case .object(let constructor)? = context.globalObject["MediaStream"],
            case .object(let prototype)? = constructor["prototype"]
        else {
            throw JSError.host("MediaStream is unavailable in this realm")
        }
        let stream = context.makeHostObject(prototype: prototype)
        stream.hostState = ScriptMediaStream(tracks: tracks, events: events)
        return stream
    }

    private static func installTrack(in context: JSContext, events: EventInterfaces) -> JSObject {
        context.installHostInterface("MediaStreamTrack", inheriting: events.targetPrototype) { interface in
            interface.getter("id") { .string(try ScriptMediaTrack.require($0).1.id) }
            interface.getter("kind") { .string(try ScriptMediaTrack.require($0).1.kind.rawValue) }
            interface.getter("label") { .string(try ScriptMediaTrack.require($0).1.label) }
            interface.getter("muted") { .boolean(try ScriptMediaTrack.require($0).1.muted) }
            interface.getter("readyState") {
                .string(try ScriptMediaTrack.require($0).1.ended ? "ended" : "live")
            }
            interface.accessor("enabled", get: { .boolean(try ScriptMediaTrack.require($0).1.enabled) }) {
                receiver,
                value in
                try ScriptMediaTrack.require(receiver).1.setEnabled(value.isTruthy)
            }
            interface.accessor("contentHint", get: { _ in .string("") }) { _, _ in }
            for type in ["ended", "mute", "unmute", "overconstrained"] {
                interface.accessor(
                    "on" + type,
                    get: { receiver in
                        let track = try ScriptMediaTrack.require(receiver).1
                        return track.listeners.handler(type, on: track.target)
                    }
                ) { receiver, value in
                    let track = try ScriptMediaTrack.require(receiver).1
                    track.listeners.setHandler(type, on: track.target, to: value)
                }
            }
            interface.method("clone", length: 0) { [weak context, weak events] receiver, _ in
                guard let context, let events else { throw JSError.host("Context closed") }
                let track = try ScriptMediaTrack.require(receiver).1
                return .object(
                    makeTrack(track.clone(events: events), prototype: interface.prototype, context: context)
                )
            }
            interface.method("stop", length: 0) { receiver, _ in
                try ScriptMediaTrack.require(receiver).1.stop()
                return .undefined
            }
            for name in ["getCapabilities", "getConstraints", "getSettings"] {
                interface.method(name, length: 0) { [weak context] receiver, _ in
                    let track = try ScriptMediaTrack.require(receiver).1
                    guard let context else { throw JSError.host("Context closed") }
                    let result = try context.makeObject()
                    if name == "getSettings", let deviceID = track.deviceID {
                        result["deviceId"] = .string(deviceID)
                    }
                    return .object(result)
                }
            }
            interface.method("applyConstraints", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                _ = try ScriptMediaTrack.require(receiver)
                let promise = try context.makePromise()
                try context.resolve(promise, with: .undefined)
                return promise.value
            }
        }
    }

    private static func installStream(
        in context: JSContext,
        events: EventInterfaces,
        trackPrototype: JSObject
    ) -> JSObject {
        let interface = context.installHostInterface(
            "MediaStream",
            length: 0,
            inheriting: events.targetPrototype
        ) { object, arguments in
            var tracks: [JSObject] = []
            if let input = arguments.first, case .undefined = input {
                // No tracks.
            } else if let input = arguments.first {
                let iterable = try context.forEachIterable(input) { value in
                    tracks.append(try ScriptMediaTrack.require(value).0)
                }
                guard iterable else {
                    throw JSError.type("MediaStream constructor expects an iterable of MediaStreamTracks")
                }
            }
            object.hostState = ScriptMediaStream(tracks: tracks, events: events)
        }
        interface.getter("id") { .string(try ScriptMediaStream.require($0).1.id) }
        interface.getter("active") { .boolean(try ScriptMediaStream.require($0).1.active) }
        for type in ["addtrack", "removetrack"] {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let stream = try ScriptMediaStream.require(receiver).1
                    return stream.listeners.handler(type, on: stream.target)
                }
            ) { receiver, value in
                let stream = try ScriptMediaStream.require(receiver).1
                stream.listeners.setHandler(type, on: stream.target, to: value)
            }
        }
        func tracks(_ receiver: JSValue, kind: ScriptMediaTrack.Kind? = nil) throws -> JSValue {
            let stream = try ScriptMediaStream.require(receiver).1
            return try context.makeArray(
                stream.tracks.filter { kind == nil || ($0.hostState as? ScriptMediaTrack)?.kind == kind }.map(
                    JSValue.object
                )
            )
        }
        interface.method("getTracks", length: 0) { receiver, _ in try tracks(receiver) }
        interface.method("getAudioTracks", length: 0) { receiver, _ in try tracks(receiver, kind: .audio) }
        interface.method("getVideoTracks", length: 0) { receiver, _ in try tracks(receiver, kind: .video) }
        interface.method("getTrackById", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Context closed") }
            let id = try context.string(arguments.first ?? .undefined)
            let stream = try ScriptMediaStream.require(receiver).1
            return stream.tracks.first { ($0.hostState as? ScriptMediaTrack)?.id == id }.map(JSValue.object)
                ?? .null
        }
        interface.method("addTrack", length: 1) { [weak events] receiver, arguments in
            let (streamObject, stream) = try ScriptMediaStream.require(receiver)
            let (track, _) = try ScriptMediaTrack.require(arguments.first ?? .undefined)
            guard !stream.contains(track) else { return .undefined }
            stream.add(track)
            if let events { try events.dispatch(DOMEvent(type: "addtrack"), on: streamObject) }
            return .undefined
        }
        interface.method("removeTrack", length: 1) { [weak events] receiver, arguments in
            let (streamObject, stream) = try ScriptMediaStream.require(receiver)
            let (track, _) = try ScriptMediaTrack.require(arguments.first ?? .undefined)
            guard stream.contains(track) else { return .undefined }
            stream.remove(track)
            if let events { try events.dispatch(DOMEvent(type: "removetrack"), on: streamObject) }
            return .undefined
        }
        interface.method("clone", length: 0) { [weak context, weak events] receiver, _ in
            guard let context, let events else { throw JSError.host("Context closed") }
            let stream = try ScriptMediaStream.require(receiver).1
            let tracks = try stream.tracks.map { object -> JSObject in
                let track = try ScriptMediaTrack.require(.object(object)).1
                return makeTrack(track.clone(events: events), prototype: trackPrototype, context: context)
            }
            let copy = context.makeHostObject(prototype: interface.prototype)
            copy.hostState = ScriptMediaStream(tracks: tracks, events: events)
            return .object(copy)
        }
        return interface.prototype
    }

    private static func installTrackEvent(in context: JSContext, events: EventInterfaces) {
        let trackSlot = JSHostSlot("track")
        let interface = context.installHostInterface(
            "MediaStreamTrackEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { object, arguments in
            guard let type = arguments.first else {
                throw JSError.type("MediaStreamTrackEvent requires a type")
            }
            object.hostState = DOMEvent(type: try context.string(type))
            let initObject = arguments.dropFirst().first ?? .undefined
            guard case .object = initObject else {
                throw JSError.type("MediaStreamTrackEventInit.track is required")
            }
            let track = try context.property("track", of: initObject)
            _ = try ScriptMediaTrack.require(track)
            trackSlot[object] = track
        }
        interface.getter("track") { receiver in
            guard case .object(let object) = receiver, let track = trackSlot[object] else {
                throw JSError.type("Illegal invocation: expected a MediaStreamTrackEvent receiver")
            }
            return track
        }
    }

    private static func installDeviceInfo(in context: JSContext) -> (device: JSObject, input: JSObject) {
        func require(_ receiver: JSValue) throws -> ScriptMediaDevice {
            guard case .object(let object) = receiver, let box = object.hostState as? ScriptMediaDeviceBox
            else {
                throw JSError.type("Illegal invocation: expected a MediaDeviceInfo receiver")
            }
            return box.value
        }
        let device = context.installHostInterface("MediaDeviceInfo") { interface in
            interface.getter("deviceId") { .string(try require($0).deviceID) }
            interface.getter("groupId") { .string(try require($0).groupID) }
            interface.getter("label") { .string(try require($0).label) }
            interface.getter("kind") { .string("\(try require($0).kind.rawValue)input") }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let device = try require(receiver)
                let result = try context.makeObject()
                result["deviceId"] = .string(device.deviceID)
                result["groupId"] = .string(device.groupID)
                result["label"] = .string(device.label)
                result["kind"] = .string("\(device.kind.rawValue)input")
                return .object(result)
            }
        }
        let input = context.installHostInterface("InputDeviceInfo", inheriting: device) { interface in
            interface.method("getCapabilities", length: 0) { [weak context] receiver, _ in
                _ = try require(receiver)
                guard let context else { throw JSError.host("Context closed") }
                return .object(try context.makeObject())
            }
        }
        return (device, input)
    }

    private static func installOverconstrainedError(
        in context: JSContext,
        inheriting domException: JSHostExceptionType?
    ) {
        guard let domException else { return }
        _ = context.installHostException(
            "OverconstrainedError",
            inheriting: domException,
            attributes: [("constraint", { _ in .string("") })]
        ) { arguments, toString in
            let constraint = try arguments.first.map(toString) ?? ""
            let message = try arguments.dropFirst().first.map(toString) ?? ""
            return (JSHostException("OverconstrainedError", message), ["constraint": .string(constraint)])
        }
    }

    private static func installDevices(
        in context: JSContext,
        bridge: ScriptBridge,
        streamPrototype: JSObject,
        trackPrototype: JSObject,
        devicePrototype: JSObject
    ) -> JSObject {
        final class State: ScriptEventTarget {
            let target = DOMEventTarget()
            let listeners: ScriptEventListeners
            weak var bridge: ScriptBridge?
            init(bridge: ScriptBridge, events: EventInterfaces) {
                self.bridge = bridge
                listeners = events.listeners.forSingleTarget()
            }
            func visitReferences(_ graph: inout JSReferenceGraph) { listeners.visitReferences(&graph) }
            func releaseReferences() { listeners.removeAll() }
        }
        func require(_ receiver: JSValue) throws -> State {
            guard case .object(let object) = receiver, let state = object.hostState as? State else {
                throw JSError.type("Illegal invocation: expected a MediaDevices receiver")
            }
            return state
        }
        let prototype = context.installHostInterface(
            "MediaDevices",
            inheriting: bridge.events.targetPrototype
        ) { interface in
            interface.accessor(
                "ondevicechange",
                get: { receiver in
                    let state = try require(receiver)
                    return state.listeners.handler("devicechange", on: state.target)
                }
            ) { receiver, value in
                let state = try require(receiver)
                state.listeners.setHandler("devicechange", on: state.target, to: value)
            }
            interface.method("getSupportedConstraints", length: 0) { [weak context] receiver, _ in
                _ = try require(receiver)
                guard let context else { throw JSError.host("Context closed") }
                let result = try context.makeObject()
                result["deviceId"] = .boolean(true)
                return .object(result)
            }
            interface.method("enumerateDevices", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let state = try require(receiver)
                        guard let bridge = state.bridge, !bridge.isClosed else {
                            throw JSHostException("InvalidStateError", "Document is no longer active")
                        }
                        // A missing provider means no grant and returns the privacy-preserving empty list.
                        guard let provider = bridge.mediaCapture else {
                            try context.resolve(promise, with: try context.makeArray([]))
                            return
                        }
                        let origin = bridge.windowDocument.origin.serialized
                        let allowed = Set(
                            ScriptMediaTrack.Kind.allCases.filter {
                                provider.permissionState(for: $0, origin: origin) == "granted"
                            }
                        )
                        let devices = try provider.devices(for: allowed)
                        let values = devices.map { device -> JSValue in
                            let item = context.makeHostObject(prototype: devicePrototype)
                            item.hostState = ScriptMediaDeviceBox(device)
                            return .object(item)
                        }
                        try context.resolve(promise, with: try context.makeArray(values))
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(promise, because: error)
                        }
                    }
                }
                return promise.value
            }
            interface.method("getUserMedia", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let state = try require(receiver)
                        guard let bridge = state.bridge, !bridge.isClosed else {
                            throw JSHostException("InvalidStateError", "Document is no longer active")
                        }
                        let kinds = try requestedKinds(arguments.first ?? .undefined, in: context)
                        let requestedDevices = try requestedDeviceIDs(
                            arguments.first ?? .undefined,
                            in: context
                        )
                        guard !kinds.isEmpty else {
                            throw JSError.type("At least one of audio or video must be requested")
                        }
                        for kind in kinds {
                            let feature = kind == .audio ? "microphone" : "camera"
                            guard bridge.policy.network?.clientHints.policy?.allowsFeature(feature) ?? true
                            else {
                                throw JSHostException(
                                    "NotAllowedError",
                                    "Media capture blocked by Permissions Policy"
                                )
                            }
                        }
                        guard let provider = bridge.mediaCapture else {
                            throw JSHostException(
                                "NotAllowedError",
                                "Media capture has not been granted for this origin"
                            )
                        }
                        let origin = bridge.windowDocument.origin.serialized
                        func capture() throws {
                            guard !bridge.isClosed else {
                                throw JSHostException("InvalidStateError", "Document is no longer active")
                            }
                            guard
                                kinds.allSatisfy({
                                    provider.permissionState(for: $0, origin: origin) == "granted"
                                })
                            else {
                                throw JSHostException(
                                    "NotAllowedError",
                                    "Media capture has not been granted for this origin"
                                )
                            }
                            let devices = try provider.devices(for: kinds)
                            var deviceIDs: [ScriptMediaCaptureKind: String] = [:]
                            for (kind, choice) in requestedDevices {
                                if let exact = choice.exact {
                                    guard devices.contains(where: { $0.kind == kind && $0.deviceID == exact })
                                    else {
                                        guard
                                            case .object(let constructor) = context.globalObject[
                                                "OverconstrainedError"
                                            ]
                                        else {
                                            throw JSHostException(
                                                "OverconstrainedError",
                                                "No input satisfies deviceId"
                                            )
                                        }
                                        let error = try context.construct(
                                            constructor,
                                            arguments: [
                                                .string("deviceId"), .string("No input satisfies deviceId"),
                                            ]
                                        )
                                        throw try context.rejectionReason(error)
                                    }
                                    deviceIDs[kind] = exact
                                } else if let ideal = choice.ideal,
                                    devices.contains(where: { $0.kind == kind && $0.deviceID == ideal })
                                {
                                    deviceIDs[kind] = ideal
                                }
                            }
                            let captures = try provider.startCapture(
                                for: kinds,
                                origin: origin,
                                deviceIDs: deviceIDs
                            )
                            let tracks = captures.map {
                                makeTrack(
                                    kind: $0.kind,
                                    label: $0.label,
                                    deviceID: $0.deviceID,
                                    source: $0.source,
                                    prototype: trackPrototype,
                                    context: context,
                                    events: bridge.events
                                )
                            }
                            let stream = context.makeHostObject(prototype: streamPrototype)
                            stream.hostState = ScriptMediaStream(tracks: tracks, events: bridge.events)
                            try context.resolve(promise, with: .object(stream))
                        }

                        if kinds.allSatisfy({ provider.permissionState(for: $0, origin: origin) == "granted" }
                        ) {
                            try capture()
                        } else {
                            // A shell callback may arrive on an AppKit or capture
                            // queue. It posts only a value; the document task
                            // below creates tracks and settles the JS promise.
                            let request = bridge.mediaCapturePermissions.register { [weak bridge] granted in
                                guard let bridge, !bridge.isClosed else { return }
                                do {
                                    guard granted else {
                                        throw JSHostException(
                                            "NotAllowedError",
                                            "Media capture was not granted"
                                        )
                                    }
                                    try capture()
                                } catch {
                                    try? context.reject(promise, because: captureFailure(error))
                                }
                            }
                            let replies = bridge.mediaCapturePermissions
                            let now = bridge.timers.now
                            provider.requestPermission(for: kinds, origin: origin) { granted in
                                replies.reply(granted, for: request, at: now())
                            }
                        }
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(promise, because: captureFailure(error))
                        }
                    }
                }
                return promise.value
            }
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = State(bridge: bridge, events: bridge.events)
        return object
    }

    private struct DeviceChoice {
        var exact: String?
        var ideal: String?
    }

    private static func requestedDeviceIDs(_ value: JSValue, in context: JSContext) throws
        -> [ScriptMediaCaptureKind: DeviceChoice]
    {
        var choices: [ScriptMediaCaptureKind: DeviceChoice] = [:]
        for kind in ScriptMediaCaptureKind.allCases {
            let constraints = try context.property(kind.rawValue, of: value)
            guard case .object = constraints else { continue }
            let deviceID = try context.property("deviceId", of: constraints)
            switch deviceID {
            case .undefined, .null: break
            case .object:
                let exact = try context.property("exact", of: deviceID)
                let ideal = try context.property("ideal", of: deviceID)
                let exactID: String?
                if case .undefined = exact { exactID = nil } else { exactID = try context.string(exact) }
                let idealID: String?
                if case .undefined = ideal { idealID = nil } else { idealID = try context.string(ideal) }
                choices[kind] = DeviceChoice(
                    exact: exactID,
                    ideal: idealID
                )
            default:
                choices[kind] = DeviceChoice(ideal: try context.string(deviceID))
            }
        }
        return choices
    }

    private static func requestedKinds(_ value: JSValue, in context: JSContext) throws -> Set<
        ScriptMediaTrack.Kind
    > {
        guard case .object = value else { throw JSError.type("MediaStreamConstraints must be an object") }
        var result = Set<ScriptMediaTrack.Kind>()
        for (name, kind) in [("audio", ScriptMediaTrack.Kind.audio), ("video", .video)] {
            switch try context.property(name, of: value) {
            case .undefined, .null, .boolean(false): break
            case .boolean(true), .object: result.insert(kind)
            default: throw JSError.type("\(name) must be a boolean or constraints dictionary")
            }
        }
        return result
    }

    private static func captureFailure(_ error: Error) -> Error {
        switch error as? ScriptMediaCaptureError {
        case .notAllowed: JSHostException("NotAllowedError", "Media capture was not granted")
        case .notFound: JSHostException("NotFoundError", "No requested media input is available")
        case .notReadable: JSHostException("NotReadableError", "The requested media input is unavailable")
        case nil: error
        }
    }
}
