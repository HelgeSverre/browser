import Foundation

/// A permission answer as the Permissions API names it.
public enum ScriptPermissionState: String, Sendable { case granted, denied, prompt }

public struct ScriptPermissionRequest: Sendable {
    /// Permissions API name: "geolocation", "notifications" or "clipboard-read".
    public let name: String
    /// Serialized origin of the top-level document. A frame asks in the name of the page it is on.
    public let site: String
    /// Whether the document had transient activation when it asked.
    public let hasTransientActivation: Bool

    public init(name: String, site: String, hasTransientActivation: Bool) {
        self.name = name
        self.site = site
        self.hasTransientActivation = hasTransientActivation
    }
}

/// The embedding browser's answers for capabilities a page must be allowed to use.
/// Calls arrive on the document's executor, not the main actor; replies may come from any thread.
public protocol ScriptPermissionProvider: AnyObject, Sendable {
    /// The current answer for a top-level site, or nil when the host has no opinion and the engine default applies.
    func permissionState(for name: String, site: String) -> ScriptPermissionState?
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
            if let old = observedProvider, old === provider { return }
            let hadProvider = observedProvider != nil || oldValue != nil
            detachObserver()
            guard let provider, changeHandler != nil else { return }
            attachObserver(to: provider)
            if hadProvider { changeInbox.post((), at: now()) }
        }
    }
    private let replies = ScriptMediaRequests<ScriptPermissionState>()
    private let changeInbox = DocumentInbox<Void>()
    private var changeHandler: (() -> Void)?
    private var closeHandler: (() -> Void)?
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

    /// The host request that is open for a name.
    private var waiting: [String: Waiting] = [:]
    private let site: () -> String
    private let isAllowed: (String) -> Bool
    private let hasTransientActivation: () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant

    /// - Parameter isAllowed: Whether the document may ask for a permission at all, by its name.
    init(
        site: @escaping () -> String,
        isAllowed: @escaping (String) -> Bool = { _ in true },
        hasTransientActivation: @escaping () -> Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.site = site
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
        if changed { changeHandler?() }
    }

    func onStateChange(_ handler: @escaping () -> Void, onClose: @escaping () -> Void = {}) {
        changeHandler = handler
        closeHandler = onClose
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
        changeHandler = nil
        let close = closeHandler
        closeHandler = nil
        close?()
        waiting.removeAll()
        replies.cancelAll()
        changeInbox.removeAll { _ in true }
    }

    /// The current answer: denied when the document may not ask, and nil when the engine default applies.
    func state(for name: String) -> ScriptPermissionState? {
        guard isAllowed(name) else { return .denied }
        return provider?.permissionState(for: name, site: site())
    }

    /// Returns a decided state, or nil when the engine default applies. When
    /// the state is `.prompt` the host is asked and `decided` runs later as a
    /// document task with its reply; otherwise `decided` is never called.
    func resolve(
        _ name: String,
        whenAsked decided: @escaping (ScriptPermissionState) -> Void
    ) -> ScriptPermissionState? {
        guard let state = state(for: name) else { return nil }
        guard state == .prompt, let provider else { return state }
        let hasActivation = hasTransientActivation()
        // A request after a click may interrupt the user where an earlier one could not, so the host
        // hears about it.
        if let open = waiting[name], open.hasActivation || !hasActivation {
            open.continuations.append(decided)
            return .prompt
        }
        let group = Waiting(hasActivation: hasActivation, decided)
        waiting[name] = group
        let request = replies.register { [weak self] state in
            if self?.waiting[name] === group { self?.waiting[name] = nil }
            for decided in group.continuations { decided(state) }
        }
        provider.requestPermission(
            ScriptPermissionRequest(
                name: name,
                site: site(),
                hasTransientActivation: hasActivation
            )
        ) { [replies, now] state in
            replies.reply(state, for: request, at: now())
        }
        return .prompt
    }
}
