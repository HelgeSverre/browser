import Foundation

/// A permission answer as the Permissions API names it.
public enum ScriptPermissionState: String, Sendable { case granted, denied, prompt }

public struct ScriptPermissionRequest: Sendable {
    /// Permissions API name: "geolocation", "notifications" or "clipboard-read".
    public let name: String
    /// Serialized origin of the requesting document.
    public let origin: String
    /// Whether the document had transient activation when it asked.
    public let hasTransientActivation: Bool

    public init(name: String, origin: String, hasTransientActivation: Bool) {
        self.name = name
        self.origin = origin
        self.hasTransientActivation = hasTransientActivation
    }
}

/// The embedding browser's answers for capabilities a page must be allowed to use.
/// Calls arrive on the document's executor, not the main actor; replies may come from any thread.
public protocol ScriptPermissionProvider: AnyObject, Sendable {
    /// The current answer, or nil when the host has no opinion and the engine default applies.
    func permissionState(for name: String, origin: String) -> ScriptPermissionState?
    /// Asks the user. The completion is called exactly once with the resulting state
    /// (`.prompt` when the user dismissed without deciding).
    func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    )
}

/// One Window document's view of the host permission provider. The provider is
/// attached after the realm is installed, so every use reads it at call time.
///
/// Host replies wait in the gate's queue until `ScriptBridge.runNextTask`
/// delivers them as document tasks; closing the document discards them.
final class ScriptPermissionGate: ScriptMediaRequestQueue {
    var provider: (any ScriptPermissionProvider)?
    private let replies = ScriptMediaRequests<ScriptPermissionState>()
    /// Continuations sharing the one host prompt that is open for a name.
    private var waiting: [String: [(ScriptPermissionState) -> Void]] = [:]
    private let origin: () -> String
    private let hasTransientActivation: () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        origin: @escaping () -> String,
        hasTransientActivation: @escaping () -> Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.origin = origin
        self.hasTransientActivation = hasTransientActivation
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? { replies.nextDeadline }
    func observe(_ wake: @escaping @Sendable () -> Void) { replies.observe(wake) }
    func deliver(before deadline: ContinuousClock.Instant?) { replies.deliver(before: deadline) }

    func cancelAll() {
        waiting.removeAll()
        replies.cancelAll()
    }

    /// The host's current answer, or nil when the engine default applies.
    func state(for name: String) -> ScriptPermissionState? {
        provider?.permissionState(for: name, origin: origin())
    }

    /// Returns a decided state, or nil when the engine default applies. When
    /// the state is `.prompt` the host is asked and `decided` runs later as a
    /// document task with its reply; otherwise `decided` is never called.
    func resolve(
        _ name: String,
        whenAsked decided: @escaping (ScriptPermissionState) -> Void
    ) -> ScriptPermissionState? {
        guard let provider else { return nil }
        let origin = origin()
        guard let state = provider.permissionState(for: name, origin: origin) else { return nil }
        guard state == .prompt else { return state }
        if waiting[name] != nil {
            waiting[name]?.append(decided)
            return .prompt
        }
        waiting[name] = [decided]
        let request = replies.register { [weak self] state in
            for decided in self?.waiting.removeValue(forKey: name) ?? [] { decided(state) }
        }
        provider.requestPermission(
            ScriptPermissionRequest(
                name: name,
                origin: origin,
                hasTransientActivation: hasTransientActivation()
            )
        ) { [replies, now] state in
            replies.reply(state, for: request, at: now())
        }
        return .prompt
    }
}
