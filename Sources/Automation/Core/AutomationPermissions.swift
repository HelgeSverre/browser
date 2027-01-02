import Foundation
import Networking
import Web

/// One automation override. A missing origin applies to every site.
public struct AutomationPermission: Hashable, Sendable {
    public let name: String
    public let origin: String?
    public let embeddedOrigin: String?
    public let sysex: Bool

    public init(_ name: String, origin: String?, embeddedOrigin: String? = nil, sysex: Bool = false) {
        self.name = name
        self.origin = Self.key(origin)
        let frame = Self.key(embeddedOrigin)
        self.embeddedOrigin = name == "midi" && self.origin != nil && frame != self.origin ? frame : nil
        self.sysex = name == "midi" && sysex
    }

    private static func key(_ origin: String?) -> String? {
        guard let origin, !origin.isEmpty else { return nil }
        return URL(string: origin).flatMap(HTTPOrigin.init)?.serialized ?? origin
    }
}

/// The permission answers an automation client set, for one top-level origin or for every origin.
///
/// A client grants, denies or resets a permission instead of answering a prompt. A headless page asks
/// this object directly, where a request nobody set an answer for stays unanswered. A browser with
/// windows consults it before its own answers.
public final class AutomationPermissions: ScriptPermissionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [AutomationPermission: ScriptPermissionState] = [:]
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public init() {}

    public func set(_ name: String, to state: ScriptPermissionState, origin: String?) {
        set(AutomationPermission(name, origin: origin), to: state)
    }

    public func set(_ permission: AutomationPermission, to state: ScriptPermissionState) {
        let callbacks = lock.withLock {
            answers[permission] = state
            return Array(observers.values)
        }
        for callback in callbacks { callback() }
    }

    public func reset() {
        let callbacks = lock.withLock {
            answers.removeAll()
            return Array(observers.values)
        }
        for callback in callbacks { callback() }
    }

    public func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removePermissionObserver(_ token: UUID) {
        lock.withLock { observers[token] = nil }
    }

    /// An explicit prompt at one origin masks a wider grant.
    public func state(for name: String, origin: String, embeddedOrigin: String? = nil, sysex: Bool = false)
        -> ScriptPermissionState?
    {
        let key = AutomationPermission(name, origin: origin, embeddedOrigin: embeddedOrigin, sysex: sysex)
        let fallback = AutomationPermission(name, origin: nil, sysex: sysex)
        return lock.withLock { answers[key] ?? answers[fallback] }
    }

    public func permissionState(for name: String, site: String) -> ScriptPermissionState? {
        state(for: name, origin: site)
    }

    public func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState? {
        state(for: key.name, origin: key.site, embeddedOrigin: key.origin, sysex: key.sysex)
    }

    /// A headless page cannot open a prompt. Without an answer the request is dismissed.
    public func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    ) {
        let key = request.key
        guard key.name == "midi" else { return completion(permissionState(for: key) ?? .prompt) }
        guard key.site != "null", key.origin != "null" else { return completion(.denied) }
        let answer = ScriptPermissionState.midi(sysex: key.sysex) {
            state(for: key.name, origin: key.site, embeddedOrigin: key.origin, sysex: $0)
        }
        completion(answer ?? .prompt)
    }

    /// The Permissions API names a Chrome DevTools Protocol `PermissionType` covers.
    public static func names(forProtocolType type: String) -> [String] {
        switch type {
        case "midiSysex": ["midi"]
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

}
