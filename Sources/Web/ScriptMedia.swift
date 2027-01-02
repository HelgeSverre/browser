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
    /// A source can end independently of MediaStreamTrack.stop(), e.g. from the system picker.
    func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID?
    func removeEndHandler(_ token: UUID)
    var audioSettings: ScriptAudioSettings? { get }
    func configureAudio(_ settings: ScriptAudioSettings) throws
    var videoSettings: ScriptVideoSettings? { get }
    func configureVideo(_ settings: ScriptVideoSettings) throws
}

extension ScriptMediaCaptureSource {
    public func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? { nil }
    public func removeEndHandler(_ token: UUID) {}
    public var audioSettings: ScriptAudioSettings? { nil }
    public func configureAudio(_ settings: ScriptAudioSettings) throws {
        throw ScriptMediaCaptureError.notReadable
    }
    public var videoSettings: ScriptVideoSettings? { nil }
    public func configureVideo(_ settings: ScriptVideoSettings) throws {
        throw ScriptMediaCaptureError.notReadable
    }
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

final class ScriptMediaCaptureLease {
    private var source: (any ScriptMediaCaptureSource)?
    private var holders: [String: MediaConstraints] = [:]
    private let tracks = NSHashTable<ScriptMediaTrack>.weakObjects()
    private var cancelObservation: (() -> Void)?
    var videoSettings: ScriptVideoSettings? { source?.videoSettings }
    var audioSettings: ScriptAudioSettings? { source?.audioSettings }

    var rawFrameSource: (any ScriptMediaRawFrameSource)? {
        source as? any ScriptMediaRawFrameSource
    }

    init(_ source: any ScriptMediaCaptureSource) { self.source = source }

    func acquire(_ track: ScriptMediaTrack) {
        tracks.add(track)
        holders[track.id] = track.constraints
        (source as? CanvasCaptureSource)?.tracks.add(track)
    }

    @discardableResult
    func stopTracks() -> [ScriptMediaTrack] {
        let live = tracks.allObjects.filter { !$0.ended }
        for track in live { track.stop() }
        return live
    }

    func observeEnd(in bridge: ScriptBridge) {
        guard let source, cancelObservation == nil else { return }
        let requests = bridge.mediaEndRequests
        let now = bridge.timers.now
        let id = requests.register { [weak self, weak bridge] _ in
            guard let self, let bridge, !bridge.isClosed else { return }
            for track in stopTracks() {
                if let wrapper = track.wrapperObject {
                    try? bridge.events.dispatch(DOMEvent(type: "ended"), on: wrapper)
                }
            }
        }
        guard
            let observer = source.addEndHandler({ [weak requests] in
                requests?.reply((), for: id, at: now())
            })
        else {
            requests.cancel(id)
            return
        }
        cancelObservation = { [weak requests, weak source] in
            requests?.cancel(id)
            source?.removeEndHandler(observer)
        }
    }

    func apply(_ constraints: MediaConstraints, to id: String, device: ScriptMediaDevice) throws {
        let sharing = holders.compactMap { $0.key == id ? nil : $0.value }
        let selection = try constraints.select(
            from: [device],
            current: videoSettings,
            currentAudio: audioSettings,
            sharing: sharing
        )
        if let audio = selection.audio, audio != audioSettings {
            guard let source else { throw ScriptMediaCaptureError.notReadable }
            try source.configureAudio(audio)
        }
        if let video = selection.video, video != videoSettings {
            guard let source else { throw ScriptMediaCaptureError.notReadable }
            try source.configureVideo(video)
        }
        holders[id] = constraints
    }

    func release(_ id: String) {
        guard holders.removeValue(forKey: id) != nil, holders.isEmpty else { return }
        cancelObservation?()
        cancelObservation = nil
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
    /// The selected microphone's processing unit failed before capture started.
    case audioProcessingUnavailable
}

/// The document a media request comes from. The user sees and answers for its site, while the
/// identifiers a document receives stay with its own origin.
public struct ScriptMediaRequester: Hashable, Sendable {
    /// Serialized origin of the top-level document.
    public let site: String
    /// Origin of the requesting document. Each opaque origin has a name of its own.
    public let origin: String

    public init(site: String, origin: String) {
        self.site = site
        self.origin = origin
    }
}

extension ScriptBridge {
    var mediaRequester: ScriptMediaRequester {
        ScriptMediaRequester(site: windowDocument.site, origin: windowDocument.origin.identity)
    }

    /// Whether the policy of the page lets this document use the device.
    func policyAllowsCapture(of kind: ScriptMediaCaptureKind) -> Bool {
        policy.network?.clientHints.policy?.allowsFeature(kind == .audio ? "microphone" : "camera") ?? true
    }

    /// The answer for a capture device. The site's answer reaches a frame only where the page's policy
    /// delegates the device to it.
    func captureState(for kind: ScriptMediaCaptureKind) -> String {
        guard policyAllowsCapture(of: kind) else { return "denied" }
        return mediaCapture?.permissionState(for: kind, requester: mediaRequester) ?? "denied"
    }
}

public protocol ScriptMediaCaptureProvider: AnyObject, Sendable {
    func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String
    func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
        -> [ScriptMediaDevice]
    /// Requests a user decision for all requested inputs. The shell must never
    /// call this as an implicit grant; a decision is scoped to the requester's site.
    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        completion: @escaping (Bool) -> Void
    )
    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )]
}

extension ScriptMediaCaptureProvider {
    fileprivate func capture(
        _ requests: [ScriptMediaCaptureKind: MediaConstraints],
        devices: [ScriptMediaDevice],
        requester: ScriptMediaRequester
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )] {
        let kinds = Set(requests.keys)
        var selections: [ScriptMediaCaptureKind: ScriptCaptureSelection] = [:]
        for (kind, request) in requests {
            selections[kind] = try request.select(from: devices.filter { $0.kind == kind })
        }
        do {
            return try startCapture(for: kinds, requester: requester, selections: selections)
        } catch ScriptMediaCaptureError.audioProcessingUnavailable {
            // Keep the selected microphone and reapply all requirements to its remaining modes.
            guard let request = requests[.audio], let selected = selections[.audio],
                selected.audio?.echoCancellation == true,
                let device = devices.first(where: { $0.kind == .audio && $0.deviceID == selected.deviceID }),
                let fallback = try? request.select(from: [device], unprocessedAudioOnly: true)
            else { throw ScriptMediaCaptureError.notReadable }
            selections[.audio] = fallback
            return try startCapture(for: kinds, requester: requester, selections: selections)
        }
    }
}

public struct ScriptMediaDevice: Sendable {
    public let kind: ScriptMediaCaptureKind
    public let deviceID: String
    public let groupID: String
    public let label: String

    public let facingMode: ScriptFacingMode?
    public let audioModes: [ScriptAudioSettings]
    public let videoModes: [ScriptVideoMode]
    public init(
        kind: ScriptMediaCaptureKind,
        deviceID: String,
        groupID: String,
        label: String,
        videoModes: [ScriptVideoMode] = [],
        facingMode: ScriptFacingMode? = nil,
        audioModes: [ScriptAudioSettings] = []
    ) {
        self.videoModes = videoModes
        self.facingMode = facingMode
        self.audioModes = audioModes
        self.kind = kind
        self.deviceID = deviceID
        self.groupID = groupID
        self.label = label
    }
}

/// Routes shell permission replies back to the document task queue. Provider
/// callbacks may arrive on any native queue, but actions that touch a realm
/// are registered and invoked only by `ScriptBridge.runNextTask`.
protocol ScriptMediaRequestQueue: AnyObject {
    var nextDeadline: ContinuousClock.Instant? { get }
    func observe(_ wake: @escaping @Sendable () -> Void)
    func deliver(before deadline: ContinuousClock.Instant?)
    func cancelAll()
}

final class ScriptMediaRequests<Value: Sendable>: ScriptMediaRequestQueue, @unchecked Sendable {
    private struct Reply: Sendable {
        let identifier: UUID
        let value: Value
    }

    private let replies = DocumentInbox<Reply>()
    private var actions: [UUID: (Value) -> Void] = [:]

    var nextDeadline: ContinuousClock.Instant? { replies.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) { replies.observe(wake) }

    func register(_ action: @escaping (Value) -> Void) -> UUID {
        let identifier = UUID()
        actions[identifier] = action
        return identifier
    }

    /// This is the only operation a provider callback may use.
    func reply(_ value: Value, for identifier: UUID, at time: ContinuousClock.Instant) {
        replies.post(Reply(identifier: identifier, value: value), at: time)
    }

    func deliver(before deadline: ContinuousClock.Instant?) {
        guard let reply = replies.take(before: deadline)?.message else { return }
        let action = actions.removeValue(forKey: reply.identifier)
        action?(reply.value)
    }

    func cancel(_ identifier: UUID) { actions.removeValue(forKey: identifier) }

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
    let device: ScriptMediaDevice?
    private(set) var constraints: MediaConstraints
    weak var wrapperObject: JSObject?
    private(set) var enabled = true
    private(set) var muted = false
    private(set) var ended = false
    private var owners = Set<ObjectIdentifier>()
    private var sourceLease: ScriptMediaCaptureLease?
    var captureSource: (any ScriptMediaRawFrameSource)? { sourceLease?.rawFrameSource }
    func observeSourceEnd(in bridge: ScriptBridge) { sourceLease?.observeEnd(in: bridge) }
    func registerInput(in bridge: ScriptBridge) {
        guard let sourceLease else { return }
        bridge.activeInputLeases.add(sourceLease)
        bridge.webAudio.permissionChanged()
        sourceLease.observeEnd(in: bridge)
    }
    private var incomingFrameSink: ScriptMediaIncomingFrameSink?
    private var incomingFrameHandlers: [ObjectIdentifier: (RTCTrackRawFrame) -> Void] = [:]
    private let presentationLock = NSLock()
    private let outputGate = ScriptMediaTrackOutputGate()
    private var outgoingFrameHandlers: [ObjectIdentifier: UUID] = [:]

    init(
        kind: Kind,
        label: String = "",
        device: ScriptMediaDevice? = nil,
        constraints: MediaConstraints = .init(),
        source: (any ScriptMediaCaptureSource)? = nil,
        events: EventInterfaces
    ) {
        self.kind = kind
        self.label = label
        self.device = device
        self.constraints = constraints
        sourceLease = source.map(ScriptMediaCaptureLease.init)
        listeners = events.listeners.forSingleTarget()
        sourceLease?.acquire(self)
    }

    private init(
        kind: Kind,
        label: String,
        device: ScriptMediaDevice?,
        constraints: MediaConstraints,
        sourceLease: ScriptMediaCaptureLease?,
        events: EventInterfaces
    ) {
        self.kind = kind
        self.label = label
        self.device = device
        self.constraints = constraints
        self.sourceLease = sourceLease
        listeners = events.listeners.forSingleTarget()
        sourceLease?.acquire(self)
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { listeners.visitReferences(&graph) }

    func releaseReferences() {
        listeners.removeAll()
        owners.removeAll()
        incomingFrameSink?.close()
        incomingFrameSink = nil
        presentationLock.withLock { incomingFrameHandlers.removeAll() }
        removeOutgoingFrameHandlers()
        sourceLease?.release(id)
        sourceLease = nil
    }

    func attach(to owner: JSObject) { owners.insert(ObjectIdentifier(owner)) }
    func detach(from owner: JSObject) {
        removeOutgoingFrameHandler(for: owner)
        owners.remove(ObjectIdentifier(owner))
    }
    func setMuted(_ value: Bool, in bridge: ScriptBridge) {
        guard !ended, muted != value else { return }
        muted = value
        guard let wrapperObject else { return }
        bridge.timers.queueTask(for: wrapperObject) { [weak self, weak bridge, weak wrapperObject] _ in
            guard let self, !ended, let wrapperObject else { return }
            try bridge?.events.dispatch(DOMEvent(type: value ? "mute" : "unmute"), on: wrapperObject)
        }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        outputGate.setEnabled(value)
    }

    /// The hints the Content Hints specification defines for a track's kind. The empty string
    /// means that the page expresses no preference.
    var supportedContentHints: [String] {
        switch kind {
        case .audio: ["", "speech", "speech-recognition", "music"]
        case .video: ["", "motion", "detail", "text"]
        }
    }

    private(set) var contentHint = ""

    /// Stores `hint` when it is valid for the kind of this track; any other value is ignored.
    func setContentHint(_ hint: String) {
        guard supportedContentHints.contains(hint) else { return }
        contentHint = hint
    }

    func addPresentationFrameHandler(for owner: AnyObject, _ handler: @escaping (RTCTrackRawFrame) -> Void) {
        if captureSource != nil {
            setOutgoingFrameHandler(for: owner, handler)
        } else {
            addIncomingFrameHandler(for: owner, handler)
        }
    }

    func removePresentationFrameHandler(for owner: AnyObject) {
        removeOutgoingFrameHandler(for: owner)
        removeIncomingFrameHandler(for: owner)
    }

    /// A sender owns its own subscription, because one track can be sent by
    /// more than one peer connection at the same time.
    func setOutgoingFrameHandler(
        for owner: AnyObject,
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

    func removeOutgoingFrameHandler(for owner: AnyObject) {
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
    func makeIncomingFrameSink(audioStatistics: ScriptRTCAudioReceptionStatistics? = nil)
        -> ScriptMediaIncomingFrameSink
    {
        makeIncomingFrameSink { [weak self] frame in
            guard let self else { return }
            if case .audio(let pcm, _) = frame { audioStatistics?.record(pcm: pcm) }
            guard let frame = self.outputGate.output(frame) else { return }
            let handlers = self.presentationLock.withLock { Array(self.incomingFrameHandlers.values) }
            for handler in handlers { handler(frame) }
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
    }

    func apply(_ requested: MediaConstraints) throws {
        guard !ended else { return }
        if let device, let sourceLease {
            try sourceLease.apply(requested, to: id, device: device)
        }
        constraints = requested
    }

    func settings(in context: JSContext) throws -> JSValue {
        let result = try context.makeObject()
        if let device {
            result["deviceId"] = .string(device.deviceID)
            result["groupId"] = .string(device.groupID)
            if let facing = device.facingMode { result["facingMode"] = .string(facing.rawValue) }
        }
        if kind == .audio {
            sourceLease?.audioSettings?.writeSettings(to: result)
        }
        if kind == .video, let video = sourceLease?.videoSettings {
            result["resizeMode"] = .string("none")
            if video.height > 0 {
                result["aspectRatio"] = .number(Double(video.width) / Double(video.height))
            }
            result["width"] = .number(Double(video.width))
            result["height"] = .number(Double(video.height))
            result["frameRate"] = .number(video.frameRate)
        }
        return .object(result)
    }

    func clone(events: EventInterfaces) -> ScriptMediaTrack {
        let copy = ScriptMediaTrack(
            kind: kind,
            label: label,
            device: device,
            constraints: constraints,
            sourceLease: sourceLease,
            events: events
        )
        copy.setEnabled(enabled)
        copy.contentHint = contentHint
        copy.muted = muted
        copy.ended = ended
        return copy
    }

    func stop() {
        guard !ended else { return }
        ended = true
        removeIncomingFrameSink()
        presentationLock.withLock { incomingFrameHandlers.removeAll() }
        removeOutgoingFrameHandlers()
        sourceLease?.release(id)
        sourceLease = nil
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
    let id: String
    private(set) var trackRevision = 0
    private var trackObjects: [JSObject] {
        didSet { trackRevision &+= 1 }
    }

    init(id: String = UUID().uuidString.lowercased(), tracks: [JSObject] = [], events: EventInterfaces) {
        self.id = id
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
    let input: ScriptMediaDevice?
    let kind: String
    let deviceID: String
    let groupID: String
    let label: String

    init(_ device: ScriptMediaDevice) {
        input = device
        kind = "\(device.kind.rawValue)input"
        deviceID = device.deviceID
        groupID = device.groupID
        label = device.label
    }

    init(_ output: ScriptAudioOutputDevice) {
        input = nil
        kind = "audiooutput"
        deviceID = output.deviceID
        groupID = output.groupID
        label = output.label
    }
}

/// W3C Media Capture and Streams bindings for Window realms. The shell
/// must provide a capture provider before any hardware can be queried or opened.
enum ScriptMedia {
    static let canvasCaptureElementSlot = JSHostSlot("canvasCaptureElement")
    private static let localTrackPrototype = JSHostSlot("localTrackPrototype")
    private static let baseTrackPrototype = JSHostSlot("mediaTrackPrototype")
    private static let baseStreamPrototype = JSHostSlot("mediaStreamPrototype")
    private static let baseDevicePrototype = JSHostSlot("mediaDevicePrototype")
    private static let streamTrackEventPrototype = JSHostSlot("mediaStreamTrackEventPrototype")
    private static let streamTrackEventTrack = JSHostSlot("mediaStreamTrackEventTrack")

    struct StreamInterfaces {
        let track: JSObject
        let stream: JSObject
        let constraintError: JSObject?
    }

    /// Tracks and streams exist in every Window realm. Only device access
    /// requires a secure context.
    static func installStreams(
        in bridge: ScriptBridge,
        domException: JSHostExceptionType?,
        installExtras: Bool = true
    ) -> StreamInterfaces {
        let context = bridge.context
        let constraintError = installOverconstrainedError(in: context, inheriting: domException)
        let trackPrototype = installTrack(
            in: context,
            events: bridge.events,
            constraintError: constraintError
        )
        let streamPrototype = installStream(
            in: context,
            events: bridge.events,
            trackPrototype: trackPrototype
        )
        baseTrackPrototype[context.globalObject] = .object(trackPrototype)
        baseStreamPrototype[context.globalObject] = .object(streamPrototype)
        if installExtras {
            bridge.canvases.installCaptureTrack(inheriting: trackPrototype)
            ScriptWebAudio.install(in: bridge)
        }
        installTrackEvent(in: context, events: bridge.events)
        return StreamInterfaces(
            track: trackPrototype,
            stream: streamPrototype,
            constraintError: constraintError
        )
    }

    static func permissionStateOverride(in bridge: ScriptBridge) -> (String) -> String? {
        { [weak bridge] name in
            guard let bridge else { return nil }
            if name == "display-capture" {
                guard bridge.mediaCapture is any ScriptDisplayCaptureProvider,
                    bridge.policy.network?.clientHints.policy?.allowsFeature(name) ?? true
                else { return "denied" }
                return "prompt"
            }
            guard name == "camera" || name == "microphone" else { return nil }
            let kind: ScriptMediaTrack.Kind = name == "camera" ? .video : .audio
            return bridge.captureState(for: kind)
        }
    }

    static func installDevicesObject(
        in bridge: ScriptBridge,
        using interfaces: StreamInterfaces
    ) -> JSObject {
        let context = bridge.context
        let devicePrototypes = installDeviceInfo(in: context)
        baseDevicePrototype[context.globalObject] = .object(devicePrototypes.device)
        let devices = installDevices(
            in: context,
            bridge: bridge,
            streamPrototype: interfaces.stream,
            trackPrototype: interfaces.track,
            devicePrototype: devicePrototypes.input,
            constraintError: interfaces.constraintError
        )
        ScriptDisplayCapture.install(on: devices, in: bridge)
        ScriptAudioOutput.install(on: devices, in: bridge)
        return devices
    }

    static func install(
        on navigator: Navigator.Installed,
        in bridge: ScriptBridge,
        using interfaces: StreamInterfaces
    ) {
        let context = bridge.context
        let devices = installDevicesObject(in: bridge, using: interfaces)
        JSHostSlot("mediaDevices")[navigator.object] = .object(devices)
        navigator.defineGetter("mediaDevices") { [weak devices] in devices.map(JSValue.object) ?? .undefined }
        if let permissionValue = try? context.property("permissions", of: .object(navigator.object)),
            case .object(let permissions) = permissionValue
        {
            ScriptPermissions.setStateOverride(
                on: permissions,
                permissionStateOverride(in: bridge)
            )
        }
    }

    static func makeTrack(
        kind: ScriptMediaTrack.Kind,
        label: String = "",
        device: ScriptMediaDevice? = nil,
        constraints: MediaConstraints = .init(),
        source: (any ScriptMediaCaptureSource)? = nil,
        prototype: JSObject,
        context: JSContext,
        events: EventInterfaces
    ) -> JSObject {
        let track = ScriptMediaTrack(
            kind: kind,
            label: label,
            device: device,
            constraints: constraints,
            source: source,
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

    /// A track of a stream the page captures: its kind, the source of its samples and its label.
    typealias LocalTrack = (kind: ScriptMediaTrack.Kind, source: any ScriptMediaCaptureSource, label: String)

    /// One stream of several captured tracks, such as a shared screen with the computer's sound.
    static func makeLocalStream(tracks: [LocalTrack], in bridge: ScriptBridge) throws -> JSObject {
        bridge.ensureMediaStreams()
        let context = bridge.context
        guard case .object(let base)? = baseTrackPrototype[context.globalObject] else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        let objects = tracks.map { entry in
            let track = makeTrack(
                kind: entry.kind,
                label: entry.label,
                source: entry.source,
                prototype: base,
                context: context,
                events: bridge.events
            )
            (track.hostState as? ScriptMediaTrack)?.observeSourceEnd(in: bridge)
            return track
        }
        return try makeStream(tracks: objects, in: context, events: bridge.events)
    }

    static func makeLocalStream(
        kind: ScriptMediaTrack.Kind,
        source: any ScriptMediaCaptureSource,
        in bridge: ScriptBridge,
        trackPrototype: JSObject? = nil,
        label: String = ""
    ) throws -> JSObject {
        bridge.ensureMediaStreams()
        let context = bridge.context
        guard case .object(let base)? = baseTrackPrototype[context.globalObject] else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        let track = makeTrack(
            kind: kind,
            label: label,
            source: source,
            prototype: trackPrototype ?? base,
            context: context,
            events: bridge.events
        )
        (track.hostState as? ScriptMediaTrack)?.observeSourceEnd(in: bridge)
        if let trackPrototype { localTrackPrototype[track] = .object(trackPrototype) }
        return try makeStream(tracks: [track], in: context, events: bridge.events)
    }

    private static func cloneTrack(
        _ object: JSObject,
        track: ScriptMediaTrack,
        base: JSObject,
        context: JSContext,
        events: EventInterfaces
    ) -> JSObject {
        let prototype: JSObject
        if case .object(let subtype)? = localTrackPrototype[object] {
            prototype = subtype
        } else {
            prototype = base
        }
        let copy = makeTrack(track.clone(events: events), prototype: prototype, context: context)
        localTrackPrototype[copy] = localTrackPrototype[object]
        canvasCaptureElementSlot[copy] = canvasCaptureElementSlot[object]
        return copy
    }

    /// Creates a receiver-owned remote track in the document's realm. The RTP
    /// layer owns the receiver and uses the returned wrapper in its reference
    /// graph for as long as the remote source remains associated.
    static func makeRemoteTrack(kind: ScriptMediaTrack.Kind, in bridge: ScriptBridge) throws -> JSObject {
        bridge.ensureMediaStreams()
        guard case .object(let prototype)? = baseTrackPrototype[bridge.context.globalObject]
        else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        return makeTrack(
            kind: kind,
            prototype: prototype,
            context: bridge.context,
            events: bridge.events
        )
    }

    static func makeRemoteTrack(
        kind: ScriptMediaTrack.Kind,
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSObject {
        guard case .object(let prototype)? = baseTrackPrototype[context.globalObject]
        else {
            throw JSError.host("MediaStreamTrack is unavailable in this realm")
        }
        return makeTrack(kind: kind, prototype: prototype, context: context, events: events)
    }

    static func makeStream(
        id: String = UUID().uuidString.lowercased(),
        tracks: [JSObject],
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSObject {
        guard case .object(let prototype)? = baseStreamPrototype[context.globalObject]
        else {
            throw JSError.host("MediaStream is unavailable in this realm")
        }
        let stream = context.makeHostObject(prototype: prototype)
        stream.hostState = ScriptMediaStream(id: id, tracks: tracks, events: events)
        return stream
    }

    private static func installTrack(
        in context: JSContext,
        events: EventInterfaces,
        constraintError: JSObject?
    ) -> JSObject {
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
            interface.accessor(
                "contentHint",
                get: { .string(try ScriptMediaTrack.require($0).1.contentHint) }
            ) {
                [weak context] receiver, value in
                guard let context else { throw JSError.host("Context closed") }
                let track = try ScriptMediaTrack.require(receiver).1
                track.setContentHint(try context.string(value))
            }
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
                let (object, track) = try ScriptMediaTrack.require(receiver)
                return .object(
                    cloneTrack(
                        object,
                        track: track,
                        base: interface.prototype,
                        context: context,
                        events: events
                    )
                )
            }
            interface.method("stop", length: 0) { receiver, _ in
                try ScriptMediaTrack.require(receiver).1.stop()
                return .undefined
            }
            interface.method("getCapabilities", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let track = try ScriptMediaTrack.require(receiver).1
                return try track.device?.capabilities(in: context) ?? .object(context.makeObject())
            }
            interface.method("getSettings", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                return try ScriptMediaTrack.require(receiver).1.settings(in: context)
            }
            interface.method("getConstraints", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                return try ScriptMediaTrack.require(receiver).1.constraints.snapshot(in: context)
            }
            interface.method("applyConstraints", length: 0) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let track = try ScriptMediaTrack.require(receiver).1
                        try track.apply(MediaConstraints(arguments.first ?? .undefined, in: context))
                        try context.resolve(promise, with: .undefined)
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(
                                promise,
                                because: captureFailure(error, constraintError, in: context)
                            )
                        }
                    }
                }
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
                return cloneTrack(
                    object,
                    track: track,
                    base: trackPrototype,
                    context: context,
                    events: events
                )
            }
            let copy = context.makeHostObject(prototype: interface.prototype)
            copy.hostState = ScriptMediaStream(tracks: tracks, events: events)
            return .object(copy)
        }
        return interface.prototype
    }

    private static func installTrackEvent(in context: JSContext, events: EventInterfaces) {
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
            streamTrackEventTrack[object] = track
        }
        interface.getter("track") { receiver in
            guard case .object(let object) = receiver, let track = streamTrackEventTrack[object] else {
                throw JSError.type("Illegal invocation: expected a MediaStreamTrackEvent receiver")
            }
            return track
        }
        streamTrackEventPrototype[context.globalObject] = .object(interface.prototype)
    }

    static func dispatchStreamTrackEvent(
        _ type: String,
        track: JSObject,
        on stream: JSObject,
        events: EventInterfaces,
        in context: JSContext
    ) throws {
        guard case .object(let prototype)? = streamTrackEventPrototype[context.globalObject] else {
            throw JSError.host("MediaStreamTrackEvent is unavailable")
        }
        try events.dispatch(DOMEvent(type: type), on: stream, prototype: prototype) { event in
            streamTrackEventTrack[event] = .object(track)
        }
    }

    static func makeAudioOutputInfo(_ device: ScriptAudioOutputDevice, in context: JSContext) throws
        -> JSObject
    {
        guard case .object(let prototype)? = baseDevicePrototype[context.globalObject] else {
            throw JSError.host("MediaDeviceInfo is unavailable")
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = ScriptMediaDeviceBox(device)
        return object
    }

    private static func installDeviceInfo(in context: JSContext) -> (device: JSObject, input: JSObject) {
        func require(_ receiver: JSValue) throws -> ScriptMediaDeviceBox {
            guard case .object(let object) = receiver, let box = object.hostState as? ScriptMediaDeviceBox
            else {
                throw JSError.type("Illegal invocation: expected a MediaDeviceInfo receiver")
            }
            return box
        }
        let device = context.installHostInterface("MediaDeviceInfo") { interface in
            interface.getter("deviceId") { .string(try require($0).deviceID) }
            interface.getter("groupId") { .string(try require($0).groupID) }
            interface.getter("label") { .string(try require($0).label) }
            interface.getter("kind") { .string(try require($0).kind) }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let device = try require(receiver)
                let result = try context.makeObject()
                result["deviceId"] = .string(device.deviceID)
                result["groupId"] = .string(device.groupID)
                result["label"] = .string(device.label)
                result["kind"] = .string(device.kind)
                return .object(result)
            }
        }
        let input = context.installHostInterface("InputDeviceInfo", inheriting: device) { interface in
            interface.method("getCapabilities", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                guard let input = try require(receiver).input else {
                    throw JSError.type("Illegal invocation: expected an InputDeviceInfo receiver")
                }
                return try input.capabilities(in: context)
            }
        }
        return (device, input)
    }

    private static func installOverconstrainedError(
        in context: JSContext,
        inheriting domException: JSHostExceptionType?
    ) -> JSObject? {
        guard let domException else { return nil }
        return context.installHostException(
            "OverconstrainedError",
            inheriting: domException,
            attributes: [("constraint", { _ in .string("") })]
        ) { arguments, toString in
            let constraint = try arguments.first.map(toString) ?? ""
            let message = try arguments.dropFirst().first.map(toString) ?? ""
            return (JSHostException("OverconstrainedError", message), ["constraint": .string(constraint)])
        }?.constructor
    }

    private static func installDevices(
        in context: JSContext,
        bridge: ScriptBridge,
        streamPrototype: JSObject,
        trackPrototype: JSObject,
        devicePrototype: JSObject,
        constraintError: JSObject?
    ) -> JSObject {
        final class State: ScriptEventTarget {
            let target = DOMEventTarget()
            let listeners: ScriptEventListeners
            weak var bridge: ScriptBridge?
            init(bridge: ScriptBridge, events: EventInterfaces) {
                self.bridge = bridge
                listeners = events.listeners.forSingleTarget()
            }

            // Group identifiers are local to this document, even if two
            // documents share the same origin and capture provider.
            private var groups: [String: String] = [:]
            func devices(
                from provider: any ScriptMediaCaptureProvider,
                kinds: Set<ScriptMediaCaptureKind>,
                requester: ScriptMediaRequester
            ) throws -> [ScriptMediaDevice] {
                try provider.devices(for: kinds, requester: requester).map { device in
                    let group = groups[device.groupID] ?? UUID().uuidString
                    groups[device.groupID] = group
                    return ScriptMediaDevice(
                        kind: device.kind,
                        deviceID: device.deviceID,
                        groupID: group,
                        label: device.label,
                        videoModes: device.videoModes,
                        facingMode: device.facingMode,
                        audioModes: device.audioModes
                    )
                }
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
                for property in [
                    "deviceId", "groupId", "width", "height", "frameRate", "aspectRatio", "resizeMode",
                    "facingMode",
                ] + AudioMediaConstraintSet.supportedConstraintNames {
                    result[property] = .boolean(true)
                }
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
                        let requester = bridge.mediaRequester
                        let allowed = Set(
                            ScriptMediaTrack.Kind.allCases.filter {
                                bridge.captureState(for: $0) == "granted"
                            }
                        )
                        var devices: [ScriptMediaDevice] = []
                        for kind in ScriptMediaTrack.Kind.allCases {
                            let isPermitted = allowed.contains(kind)
                            guard isPermitted || bridge.policyAllowsCapture(of: kind) else { continue }
                            let known = try state.devices(from: provider, kinds: [kind], requester: requester)
                            // Media Capture §9.2: without a grant, a page learns only that one exists.
                            devices +=
                                isPermitted
                                ? known
                                : known.prefix(1).map {
                                    ScriptMediaDevice(kind: $0.kind, deviceID: "", groupID: "", label: "")
                                }
                        }
                        var values = devices.map { device -> JSValue in
                            let item = context.makeHostObject(prototype: devicePrototype)
                            item.hostState = ScriptMediaDeviceBox(device)
                            return .object(item)
                        }
                        if let outputs = provider as? any ScriptAudioOutputProvider,
                            bridge.policy.network?.clientHints.policy?.allowsFeature("speaker-selection")
                                ?? true
                        {
                            for output in outputs.audioOutputs(for: requester) {
                                values.append(.object(try makeAudioOutputInfo(output, in: context)))
                            }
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
                        let requests = try requestedInputs(arguments.first ?? .undefined, in: context)
                        let kinds = Set(requests.keys)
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
                        let requester = bridge.mediaRequester
                        func capture() throws {
                            guard !bridge.isClosed else {
                                throw JSHostException("InvalidStateError", "Document is no longer active")
                            }
                            guard
                                kinds.allSatisfy({
                                    provider.permissionState(for: $0, requester: requester) == "granted"
                                })
                            else {
                                throw JSHostException(
                                    "NotAllowedError",
                                    "Media capture has not been granted for this origin"
                                )
                            }
                            let devices = try state.devices(
                                from: provider,
                                kinds: kinds,
                                requester: requester
                            )
                            let captures = try provider.capture(
                                requests,
                                devices: devices,
                                requester: requester
                            )
                            let tracks = captures.map { capture in
                                let device = devices.first {
                                    $0.kind == capture.kind && $0.deviceID == capture.deviceID
                                }
                                let track = makeTrack(
                                    kind: capture.kind,
                                    label: capture.label,
                                    device: device,
                                    constraints: requests[capture.kind] ?? .init(),
                                    source: capture.source,
                                    prototype: trackPrototype,
                                    context: context,
                                    events: bridge.events
                                )
                                (track.hostState as? ScriptMediaTrack)?.registerInput(in: bridge)
                                return track
                            }
                            let stream = context.makeHostObject(prototype: streamPrototype)
                            stream.hostState = ScriptMediaStream(tracks: tracks, events: bridge.events)
                            try context.resolve(promise, with: .object(stream))
                        }

                        if kinds.allSatisfy({
                            provider.permissionState(for: $0, requester: requester) == "granted"
                        }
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
                                    try? context.reject(
                                        promise,
                                        because: captureFailure(error, constraintError, in: context)
                                    )
                                }
                            }
                            let replies = bridge.mediaCapturePermissions
                            let now = bridge.timers.now
                            provider.requestPermission(for: kinds, requester: requester) { granted in
                                replies.reply(granted, for: request, at: now())
                            }
                        }
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(
                                promise,
                                because: captureFailure(error, constraintError, in: context)
                            )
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

    private static func requestedInputs(_ value: JSValue, in context: JSContext) throws
        -> [ScriptMediaCaptureKind: MediaConstraints]
    {
        guard case .object = value else { throw JSError.type("MediaStreamConstraints must be an object") }
        var result: [ScriptMediaCaptureKind: MediaConstraints] = [:]
        for kind in ScriptMediaCaptureKind.allCases {
            let input = try context.property(kind.rawValue, of: value)
            if case .object = input {
                result[kind] = try MediaConstraints(input, in: context)
            } else if input.isTruthy {
                result[kind] = MediaConstraints()
            }
        }
        return result
    }

    private static func captureFailure(_ error: Error, _ constructor: JSObject?, in context: JSContext) throws
        -> Error
    {
        if let failed = error as? UnsatisfiedConstraint, let constructor {
            let value = try context.construct(
                constructor,
                arguments: [
                    .string(failed.name), .string("No input satisfies the requested constraints"),
                ]
            )
            return try context.rejectionReason(value)
        }
        return switch error as? ScriptMediaCaptureError {
        case .notAllowed: JSHostException("NotAllowedError", "Media capture was not granted")
        case .notFound: JSHostException("NotFoundError", "No requested media input is available")
        case .notReadable, .audioProcessingUnavailable:
            JSHostException("NotReadableError", "The requested media input is unavailable")
        case nil: error
        }
    }
}
