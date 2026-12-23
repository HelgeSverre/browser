import Foundation
import Networking
import Web

/// The permission answers an automation client set, for one top-level origin or for every origin.
///
/// A client grants, denies or resets a permission instead of answering a prompt. A headless page asks
/// this object directly, where a request nobody set an answer for stays unanswered. A browser with
/// windows consults it before its own answers.
public final class AutomationPermissions: ScriptPermissionProvider, @unchecked Sendable {
    private let lock = NSLock()
    /// Answers by origin, then by Permissions API name. The empty origin holds answers for every origin.
    private var answers: [String: [String: ScriptPermissionState]] = [:]

    public init() {}

    /// Sets the answer for `name`. A nil origin applies to every origin; `.prompt` for one origin
    /// overrides a wider answer, so that origin is asked again.
    public func set(_ name: String, to state: ScriptPermissionState, origin: String?) {
        lock.withLock { answers[Self.key(origin), default: [:]][name] = state }
    }

    /// Forgets every answer.
    public func reset() {
        lock.withLock { answers.removeAll() }
    }

    /// The client's answer for `name` on `origin`, or nil when it set none.
    public func state(for name: String, origin: String) -> ScriptPermissionState? {
        lock.withLock { answers[Self.key(origin)]?[name] ?? answers[""]?[name] }
    }

    public func permissionState(for name: String, site: String) -> ScriptPermissionState? {
        state(for: name, origin: site)
    }

    /// No user can answer a headless page, so a request without a set answer is dismissed.
    public func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    ) {
        completion(state(for: request.name, origin: request.site) ?? .prompt)
    }

    /// The Permissions API names a Chrome DevTools Protocol `PermissionType` covers.
    public static func names(forProtocolType type: String) -> [String] {
        switch type {
        case "audioCapture": ["microphone"]
        case "videoCapture": ["camera"]
        case "displayCapture": ["display-capture"]
        case "clipboardReadWrite": ["clipboard-read", "clipboard-write"]
        case "clipboardSanitizedWrite": ["clipboard-write"]
        default:
            // The remaining types are the API name in camel case, such as `backgroundSync`.
            [
                type.reduce(into: "") { name, character in
                    if character.isUppercase { name += "-" }
                    name += character.lowercased()
                }
            ]
        }
    }

    /// Clients name an origin as a URL, with or without a trailing slash or path.
    private static func key(_ origin: String?) -> String {
        guard let origin, !origin.isEmpty else { return "" }
        return URL(string: origin).flatMap(HTTPOrigin.init)?.serialized ?? origin
    }
}
