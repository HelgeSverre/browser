import DOM
import Foundation
import JavaScript

/// An audio output known to the browser shell. `deviceID` and `groupID` are
/// origin-scoped opaque web identifiers. `routingID` is private shell data and
/// is never exposed to a document.
public struct ScriptAudioOutputDevice: Sendable, Equatable {
    public let deviceID: String
    public let groupID: String
    public let label: String
    public let routingID: String

    public init(deviceID: String, groupID: String, label: String, routingID: String) {
        self.deviceID = deviceID
        self.groupID = groupID
        self.label = label
        self.routingID = routingID
    }
}

/// The shell owns consent and device identity. A request always represents one
/// user-mediated selection, allowing a document to retain only opaque IDs.
public protocol ScriptAudioOutputProvider: AnyObject, Sendable {
    func audioOutputs(for requester: ScriptMediaRequester) -> [ScriptAudioOutputDevice]
    func requestAudioOutput(
        for requester: ScriptMediaRequester,
        requestedDeviceID: String?,
        completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
    )
    func routeAudioOutput(deviceID: String, requester: ScriptMediaRequester) throws -> String
    func revokeAudioOutputs(for requester: ScriptMediaRequester)
}

public enum ScriptAudioOutputError: Error, Sendable {
    case notAllowed
    case notFound
    case aborted
    case notReadable
}

/// W3C Audio Output Devices API bindings. Selection and device identity stay
/// in the embedding browser; a document can only retain its origin-scoped
/// opaque identifier.
enum ScriptAudioOutput {
    private static let sinkIDSlot = JSHostSlot("HTMLMediaElement sink ID")

    static func install(on mediaDevices: JSObject, in bridge: ScriptBridge) {
        let context = bridge.context
        context.defineHostMethod("selectAudioOutput", length: 0, on: mediaDevices) {
            [weak bridge, weak context, weak mediaDevices] receiver, arguments in
            guard let bridge, let context, let mediaDevices, !bridge.isClosed else {
                throw JSHostException("InvalidStateError", "Document is no longer active")
            }
            guard case .object(let object) = receiver, object === mediaDevices else {
                throw JSError.type("Illegal invocation: expected a MediaDevices receiver")
            }

            let promise = try context.makePromise()
            try context.withExceptionCapture { take in
                do {
                    guard bridge.windowDocument.consumeActivation(at: bridge.timers.now()) else {
                        throw JSHostException(
                            "InvalidStateError",
                            "Audio output selection requires transient user activation"
                        )
                    }
                    guard
                        bridge.policy.network?.clientHints.policy?.allowsFeature("speaker-selection") ?? true
                    else {
                        throw JSHostException(
                            "NotAllowedError",
                            "Audio output selection blocked by Permissions Policy"
                        )
                    }
                    guard let provider = bridge.mediaCapture as? any ScriptAudioOutputProvider else {
                        throw ScriptAudioOutputError.notReadable
                    }

                    let requestedDeviceID = try requestedDeviceID(
                        from: arguments.first ?? .undefined,
                        in: context
                    )
                    let requests = bridge.audioOutputRequests
                    let now = bridge.timers.now
                    let request = requests.register { [weak bridge, weak context] result in
                        guard let bridge, let context, !bridge.isClosed else { return }
                        do {
                            switch result {
                            case .success(let device):
                                try context.resolve(
                                    promise,
                                    with: .object(try ScriptMedia.makeAudioOutputInfo(device, in: context))
                                )
                            case .failure(let error):
                                try context.reject(promise, because: rejection(for: error))
                            }
                        } catch {
                            try? context.reject(promise, because: error)
                        }
                    }
                    provider.requestAudioOutput(
                        for: bridge.mediaRequester,
                        requestedDeviceID: requestedDeviceID
                    ) { result in
                        requests.reply(result, for: request, at: now())
                    }
                } catch {
                    if let thrown = take() {
                        try context.reject(promise, because: try context.rejectionReason(thrown))
                    } else {
                        try context.reject(promise, because: rejection(for: error))
                    }
                }
            }
            return promise.value
        }
    }

    static func installMediaElement(on prototype: JSHostInterface, in bridge: ScriptBridge) {
        guard bridge.policy.isSecureContext else { return }
        prototype.getter("sinkId") { [weak bridge] receiver in
            guard let bridge, !bridge.isClosed else { throw JSError.host("Context closed") }
            guard case .object(let element) = receiver else {
                throw JSError.type("Illegal invocation: expected an HTMLMediaElement receiver")
            }
            _ = try mediaNode(for: element, in: bridge)
            return sinkIDSlot[element] ?? .string("")
        }
        prototype.method("setSinkId", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge, !bridge.isClosed else { throw JSError.host("Context closed") }
            guard case .object(let element) = receiver else {
                throw JSError.type("Illegal invocation: expected an HTMLMediaElement receiver")
            }
            let node = try mediaNode(for: element, in: bridge)
            let context = bridge.context
            let deviceID = try context.string(arguments.first ?? .undefined)
            let promise = try context.makePromise()
            try context.withExceptionCapture { take in
                do {
                    guard
                        bridge.policy.network?.clientHints.policy?.allowsFeature("speaker-selection") ?? true
                    else {
                        throw JSHostException(
                            "NotAllowedError",
                            "Audio output selection blocked by Permissions Policy"
                        )
                    }
                    if deviceID.isEmpty {
                        try apply(route: nil, to: node, object: element, in: bridge)
                        sinkIDSlot[element] = .string("")
                        try context.resolve(promise, with: .undefined)
                        return
                    }
                    let route = try resolveAudioOutputRoute(deviceID: deviceID, in: bridge)
                    try apply(route: route, to: node, object: element, in: bridge)
                    sinkIDSlot[element] = .string(deviceID)
                    try context.resolve(promise, with: .undefined)
                } catch {
                    if let thrown = take() {
                        try context.reject(promise, because: try context.rejectionReason(thrown))
                    } else {
                        try context.reject(promise, because: rejection(for: error))
                    }
                }
            }
            return promise.value
        }
    }

    static func resolveAudioOutputRoute(
        deviceID: String,
        in bridge: ScriptBridge
    ) throws -> String {
        // AudioContextOptions can request a device even when setSinkId is not exposed.
        guard bridge.policy.isSecureContext else {
            throw JSHostException("NotAllowedError", "Audio output selection requires a secure context")
        }
        guard bridge.policy.network?.clientHints.policy?.allowsFeature("speaker-selection") ?? true else {
            throw JSHostException(
                "NotAllowedError",
                "Audio output selection blocked by Permissions Policy"
            )
        }
        guard let provider = bridge.mediaCapture as? any ScriptAudioOutputProvider else {
            throw rejection(for: ScriptAudioOutputError.notFound)
        }
        do {
            return try provider.routeAudioOutput(deviceID: deviceID, requester: bridge.mediaRequester)
        } catch {
            throw rejection(for: error)
        }
    }

    private static func mediaNode(for object: JSObject, in bridge: ScriptBridge) throws -> Node {
        let node = try bridge.wrappedElement(from: .object(object))
        guard node.htmlInterface == .webHTMLAudioElement || node.htmlInterface == .webHTMLVideoElement else {
            throw JSError.type("Illegal invocation: expected an HTMLMediaElement receiver")
        }
        return node
    }

    private static func apply(route: String?, to node: Node, object: JSObject, in bridge: ScriptBridge) throws
    {
        if node.htmlInterface == .webHTMLAudioElement {
            try bridge.audio.setOutputRoutingID(route, for: bridge.audio.element(for: node))
        } else {
            try bridge.video.setOutputRoutingID(route, for: bridge.video.element(for: node))
        }

        let source = bridge.mediaPresentation.sourceObject(for: object)
        guard case .object(let streamObject) = source,
            let stream = streamObject.hostState as? ScriptMediaStream
        else { return }
        for trackObject in stream.tracks {
            guard let track = trackObject.hostState as? ScriptMediaTrack, track.kind == .audio else {
                continue
            }
            try track.setAudioOutputRoute(route)
        }
    }

    private static func requestedDeviceID(from value: JSValue, in context: JSContext) throws -> String? {
        switch value {
        case .undefined, .null:
            return nil
        case .object:
            break
        default:
            throw JSError.type("AudioOutputOptions must be an object")
        }
        let deviceID = try context.property("deviceId", of: value)
        if case .undefined = deviceID { return nil }
        return try context.string(deviceID)
    }

    private static func rejection(for error: any Error) -> any Error {
        switch error as? ScriptAudioOutputError {
        case .notAllowed, .aborted:
            JSHostException("NotAllowedError", "Audio output was not granted")
        case .notFound:
            JSHostException("NotFoundError", "Audio output device was not found")
        case .notReadable:
            JSHostException("NotReadableError", "Audio output is unavailable")
        case nil:
            error is JSHostException || error is JSError
                ? error : JSHostException("AbortError", "Audio output could not be changed")
        }
    }
}
