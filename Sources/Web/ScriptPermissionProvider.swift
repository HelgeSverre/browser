import Foundation

/// A permission answer as the Permissions API names it.
public enum ScriptPermissionState: String, Sendable {
    case granted, denied, prompt

    /// Resolve an ordinary or System Exclusive request from exact permission answers.
    public static func midi(sysex: Bool, answer: (Bool) -> Self?) -> Self? {
        let ordinary = answer(false)
        if ordinary == .denied { return .denied }
        if !sysex, ordinary == .granted { return .granted }
        let exclusive = answer(true)
        if sysex { return exclusive }
        return exclusive == .granted ? .granted : ordinary
    }
}

/// What the host decides. MIDI grants are scoped to the requesting origin and strength.
public struct ScriptPermissionKey: Hashable, Sendable {
    public let name: String
    /// Serialized top-level origin, as shown in the address bar.
    public let site: String
    /// Serialized origin of the requesting document.
    public let origin: String
    public let sysex: Bool

    func midi(sysex: Bool) -> Self {
        Self(name: "midi", site: site, origin: origin, sysex: sysex)
    }
}

public struct ScriptPermissionRequest: Sendable {
    public let key: ScriptPermissionKey
    public var name: String { key.name }
    public var site: String { key.site }
    /// Whether the document had transient activation when it asked.
    public let hasTransientActivation: Bool

    public init(
        name: String,
        site: String,
        origin: String? = nil,
        sysex: Bool = false,
        hasTransientActivation: Bool
    ) {
        self.init(
            key: ScriptPermissionKey(name: name, site: site, origin: origin ?? site, sysex: sysex),
            hasTransientActivation: hasTransientActivation
        )
    }

    init(key: ScriptPermissionKey, hasTransientActivation: Bool) {
        self.key = key
        self.hasTransientActivation = hasTransientActivation
    }
}

/// The embedding browser's answers for capabilities a page must be allowed to use.
/// Calls arrive on the document's executor, not the main actor; replies may come from any thread.
public protocol ScriptPermissionProvider: AnyObject, Sendable {
    /// The current answer for a top-level site, or nil when the host has no opinion and the engine default applies.
    func permissionState(for name: String, site: String) -> ScriptPermissionState?
    /// Return the answer for this exact descriptor. The gate applies the MIDI permission hierarchy.
    func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState?
    /// Asks the user. The completion is called exactly once with the resulting state
    /// (`.prompt` when the user dismissed without deciding).
    func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    )
    /// Registers an observer invoked on any thread whenever a permission answer
    /// may have changed. Returns a token for ``removePermissionObserver(_:)``.
    func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID
    func removePermissionObserver(_ token: UUID)
}

extension ScriptPermissionProvider {
    public func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState? {
        // A name-only provider cannot distinguish either MIDI strength or a delegated origin.
        guard key.name != "midi" else { return nil }
        return permissionState(for: key.name, site: key.site)
    }

    public func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID { UUID() }
    public func removePermissionObserver(_ token: UUID) {}
}

/// One Window document's view of the host permission provider. The provider is
/// attached after the realm is installed, so every use reads it at call time.
///
/// Host replies wait in the gate's queue until `ScriptBridge.runNextTask`
/// delivers them as document tasks; closing the document discards them.
final class ScriptPermissionGate: ScriptMediaRequestQueue {
    var provider: (any ScriptPermissionProvider)? {
        didSet {
            guard oldValue !== provider else { return }
            // A new host must not join a prompt still open on the previous one.
            waiting.removeAll()
            detachObserver()
            guard !handlers.isEmpty else { return }
            if let provider { attachObserver(to: provider) }
            // Skip initial setup, but refresh live statuses even when a host attaches after a gap.
            if hasQueriedState { changeInbox.post((), at: now()) }
        }
    }
    private let replies = ScriptMediaRequests<ScriptPermissionState>()
    private let changeInbox = DocumentInbox<Void>()
    private var hasQueriedState = false
    typealias Notify = () -> Void
    private var handlers: [(refresh: () -> Notify?, close: () -> Void)] = []
    private weak var observedProvider: (any ScriptPermissionProvider)?
    private var observerToken: UUID?
    /// The continuations that share one host request.
    private final class Waiting {
        let hasActivation: Bool
        var continuations: [(ScriptPermissionState) -> Void]

        init(hasActivation: Bool, _ first: @escaping (ScriptPermissionState) -> Void) {
            self.hasActivation = hasActivation
            continuations = [first]
        }
    }

    private var waiting: [ScriptPermissionKey: Waiting] = [:]
    private let origin: () -> String
    private let site: () -> String
    private let isAllowed: (String) -> Bool
    private let hasTransientActivation: () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant

    /// - Parameter isAllowed: Whether the document may ask for a permission at all, by its name.
    init(
        site: @escaping () -> String,
        origin: (() -> String)? = nil,
        isAllowed: @escaping (String) -> Bool = { _ in true },
        hasTransientActivation: @escaping () -> Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.site = site
        self.origin = origin ?? site
        self.isAllowed = isAllowed
        self.hasTransientActivation = hasTransientActivation
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? {
        switch (replies.nextDeadline, changeInbox.nextDeadline) {
        case (let a?, let b?): min(a, b)
        case (let a?, nil): a
        case (nil, let b?): b
        case (nil, nil): nil
        }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        replies.observe(wake)
        changeInbox.observe(wake)
    }

    func deliver(before deadline: ContinuousClock.Instant?) {
        replies.deliver(before: deadline)
        var changed = false
        while changeInbox.take(before: deadline) != nil {
            changed = true
        }
        if changed {
            // A handler can read both the permission status and the objects it controls.
            // Revoke access and update all descriptors before calling script in either API.
            let notifications = handlers.compactMap { $0.refresh() }
            for notify in notifications { notify() }
        }
    }

    func onStateChange(_ handler: @escaping () -> Notify?, onClose: @escaping () -> Void = {}) {
        handlers.append((handler, onClose))
        if let provider, observerToken == nil {
            attachObserver(to: provider)
        }
    }

    private func attachObserver(to provider: any ScriptPermissionProvider) {
        let token = provider.addPermissionObserver { [changeInbox, now] in
            changeInbox.post((), at: now())
        }
        observedProvider = provider
        observerToken = token
    }

    private func detachObserver() {
        if let observed = observedProvider, let token = observerToken {
            observed.removePermissionObserver(token)
        }
        observedProvider = nil
        observerToken = nil
    }

    func cancelAll() {
        detachObserver()
        for handler in handlers { handler.close() }
        handlers.removeAll()
        waiting.removeAll()
        replies.cancelAll()
        changeInbox.removeAll { _ in true }
    }

    /// The current answer: denied when the document may not ask, and nil when the engine default applies.
    func state(for name: String, sysex: Bool = false) -> ScriptPermissionState? {
        hasQueriedState = true
        return state(for: key(for: name, sysex: sysex))
    }

    private func key(for name: String, sysex: Bool) -> ScriptPermissionKey {
        ScriptPermissionKey(name: name, site: site(), origin: origin(), sysex: sysex)
    }

    private func state(for key: ScriptPermissionKey) -> ScriptPermissionState? {
        guard isAllowed(key.name) else { return .denied }
        guard key.name == "midi" else { return provider?.permissionState(for: key) }
        // Opaque origins all serialize as "null" and cannot share a grant, even under allow="midi *".
        guard key.origin != "null", key.site != "null" else { return .denied }
        guard let provider else { return nil }
        return ScriptPermissionState.midi(sysex: key.sysex) {
            provider.permissionState(for: key.midi(sysex: $0))
        }
    }

    /// Returns a decided state, or nil when the engine default applies. When
    /// the state is `.prompt` the host is asked and `decided` runs later as a
    /// document task with its reply; otherwise `decided` is never called.
    func resolve(
        _ name: String,
        sysex: Bool = false,
        whenAsked decided: @escaping (ScriptPermissionState) -> Void
    ) -> ScriptPermissionState? {
        hasQueriedState = true
        let key = key(for: name, sysex: sysex)
        guard let state = state(for: key) else { return nil }
        guard state == .prompt, let provider else { return state }
        let hasActivation = hasTransientActivation()
        // A request after a click may interrupt the user where an earlier one could not, so the host
        // hears about it.
        if let open = waiting[key], open.hasActivation || !hasActivation {
            open.continuations.append(decided)
            return .prompt
        }
        let group = Waiting(hasActivation: hasActivation, decided)
        waiting[key] = group
        let request = replies.register { [weak self, weak provider] reply in
            guard let self else { return }
            if self.waiting[key] === group { self.waiting[key] = nil }
            // Ordinary access may have been denied while the SysEx prompt was open.
            let staleGrant =
                key.name == "midi" && reply == .granted
                && (provider == nil || self.provider !== provider || self.state(for: key) == .denied)
            for decided in group.continuations { decided(staleGrant ? .denied : reply) }
        }
        provider.requestPermission(
            ScriptPermissionRequest(key: key, hasTransientActivation: hasActivation)
        ) { [replies, now] state in
            replies.reply(state, for: request, at: now())
        }
        return .prompt
    }
}
