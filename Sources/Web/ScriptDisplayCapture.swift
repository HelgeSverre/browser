import Foundation
import JavaScript

/// A shell-mediated display source. Requests are intentionally separate from
/// microphone and camera permissions because display capture always requires
/// a fresh choice by the person using the browser.
public protocol ScriptDisplayCaptureProvider: AnyObject, Sendable {
    func requestDisplayCapture(
        site: String,
        completion: @escaping @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void
    )
}

/// The shell returns one selected visual surface. System audio is optional in
/// the Screen Capture specification, so the first implementation is video-only.
public final class ScriptDisplayCaptureResult: @unchecked Sendable {
    public let label: String
    public let source: any ScriptMediaCaptureSource
    // Only the document executor adopts the source. If the document closes
    // while the picker reply is in flight, nobody else owns a track to stop it.
    fileprivate var adopted = false

    public init(label: String, source: any ScriptMediaCaptureSource) {
        self.label = label
        self.source = source
    }

    deinit {
        if !adopted { source.stop() }
    }
}

/// Errors a shell may report without exposing details about available displays.
public enum ScriptDisplayCaptureError: Error, Sendable {
    case denied
    case cancelled
    case unavailable
}

/// The Screen Capture binding. This only establishes web-platform semantics.
/// The browser shell owns the picker and never receives constraints that could
/// restrict which display, window, or tab the person may choose.
enum ScriptDisplayCapture {
    static func install(on mediaDevices: JSObject, in bridge: ScriptBridge) {
        let context = bridge.context
        context.defineHostMethod("getDisplayMedia", length: 0, on: mediaDevices) {
            [weak bridge, weak mediaDevices, weak context] receiver, arguments in
            guard let bridge, let mediaDevices, let context, !bridge.isClosed else {
                throw JSHostException("InvalidStateError", "Document is no longer active")
            }
            guard case .object(let object) = receiver, object === mediaDevices else {
                throw JSError.type("Illegal invocation: expected a MediaDevices receiver")
            }

            let promise = try context.makePromise()
            try context.withExceptionCapture { take in
                do {
                    guard bridge.windowDocument.activation.isActive(at: bridge.timers.now()) else {
                        throw JSHostException(
                            "InvalidStateError",
                            "Display capture requires transient user activation"
                        )
                    }
                    _ = try DisplayOptions(arguments.first ?? .undefined, in: context)
                    guard
                        bridge.windowDocument.window.active === bridge.windowDocument,
                        !bridge.documentHidden
                    else {
                        throw JSHostException("InvalidStateError", "Document is not focused")
                    }
                    guard bridge.windowDocument.consumeActivation(at: bridge.timers.now()) else {
                        throw JSHostException(
                            "InvalidStateError",
                            "Display capture requires transient user activation"
                        )
                    }
                    guard bridge.policy.network?.clientHints.policy?.allowsFeature("display-capture") ?? true
                    else {
                        throw JSHostException(
                            "NotAllowedError",
                            "Display capture blocked by Permissions Policy"
                        )
                    }
                    guard let provider = bridge.mediaCapture as? any ScriptDisplayCaptureProvider else {
                        throw ScriptDisplayCaptureError.unavailable
                    }

                    let queue = bridge.displayCaptureRequests
                    let now = bridge.timers.now
                    let request = queue.register { [weak bridge] result in
                        guard let bridge, !bridge.isClosed else { return }
                        do {
                            switch result {
                            case .success(let capture):
                                let stream = try ScriptMedia.makeLocalStream(
                                    kind: .video,
                                    source: capture.source,
                                    in: bridge,
                                    label: capture.label
                                )
                                capture.adopted = true
                                try context.resolve(promise, with: .object(stream))
                            case .failure(let error):
                                try context.reject(
                                    promise,
                                    because: rejection(for: error)
                                )
                            }
                        } catch {
                            try? context.reject(promise, because: error)
                        }
                    }
                    provider.requestDisplayCapture(site: bridge.windowDocument.site) {
                        result in
                        queue.reply(result, for: request, at: now())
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

    private static func rejection(for error: any Error) -> any Error {
        switch error as? ScriptDisplayCaptureError {
        case .denied, .cancelled:
            JSHostException("NotAllowedError", "Display capture was not granted")
        case .unavailable:
            JSHostException("NotReadableError", "Display capture is unavailable")
        case nil:
            error
        }
    }

    private struct DisplayOptions {
        init(_ value: JSValue, in context: JSContext) throws {
            switch value {
            case .undefined, .null:
                return
            case .object:
                break
            default:
                throw JSError.type("DisplayMediaStreamOptions must be an object")
            }

            let controller = try context.property("controller", of: value)
            if case .undefined = controller {
            } else if case .null = controller {
            } else {
                throw JSError.type("CaptureController is not supported")
            }

            try Self.validateEnum(
                "selfBrowserSurface",
                allowed: ["include", "exclude"],
                in: value,
                context: context
            )
            try Self.validateEnum(
                "systemAudio",
                allowed: ["include", "exclude"],
                in: value,
                context: context
            )
            try Self.validateEnum(
                "windowAudio",
                allowed: ["system", "window", "exclude"],
                in: value,
                context: context
            )
            try Self.validateEnum(
                "surfaceSwitching",
                allowed: ["include", "exclude"],
                in: value,
                context: context
            )
            try Self.validateEnum(
                "monitorTypeSurfaces",
                allowed: ["include", "exclude"],
                in: value,
                context: context
            )
            try Self.validateEnum(
                "audioSelection",
                allowed: ["preferred"],
                in: value,
                context: context
            )

            let video = try context.property("video", of: value)
            if case .boolean(false) = video {
                throw JSError.type("Display capture requires video")
            }
            try Self.validateConstraints(
                video,
                applicableProperties: [
                    "aspectRatio", "cursor", "deviceId", "displaySurface", "frameRate", "height",
                    "logicalSurface", "resizeMode", "width",
                ],
                in: context
            )

            let audio = try context.property("audio", of: value)
            try Self.validateConstraints(
                audio,
                applicableProperties: ["restrictOwnAudio", "suppressLocalAudioPlayback"],
                in: context
            )
        }

        private static func validateEnum(
            _ name: String,
            allowed: Set<String>,
            in options: JSValue,
            context: JSContext
        ) throws {
            let value = try context.property(name, of: options)
            guard case .undefined = value else {
                guard allowed.contains(try context.string(value)) else {
                    throw JSError.type("Invalid DisplayMediaStreamOptions." + name)
                }
                return
            }
        }

        private static func validateConstraints(
            _ value: JSValue,
            applicableProperties: [String],
            in context: JSContext
        ) throws {
            switch value {
            case .undefined, .boolean:
                return
            case .object:
                break
            default:
                throw JSError.type("Display capture constraints must be a boolean or object")
            }
            let advanced = try context.property("advanced", of: value)
            if case .undefined = advanced {
            } else {
                throw JSError.type("Display capture does not accept advanced constraints")
            }

            // Required constraints on properties that apply to a display
            // surface would turn source selection into a fingerprinting
            // vector, so Screen Capture requires a TypeError before the
            // picker appears. Other MediaTrackConstraintSet members are not
            // applicable to display capture and are ignored here.
            for name in applicableProperties {
                let constraint = try context.property(name, of: value)
                guard case .object = constraint else { continue }
                for required in ["exact", "min"] {
                    let member = try context.property(required, of: constraint)
                    if case .undefined = member {
                    } else {
                        throw JSError.type("Display capture does not accept required constraints")
                    }
                }
            }
        }
    }
}
