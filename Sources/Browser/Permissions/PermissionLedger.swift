import Foundation
import Profile

/// The profile's remembered answers, readable from any thread.
///
/// A page asks for its permission state synchronously on its document's executor, while the store
/// belongs to the main actor. The ledger keeps a copy of the store's value behind a lock and follows
/// every change, including those made in Settings or by another tab.
final class PermissionLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: SitePermissions
    @MainActor private let store: Store<SitePermissions>
    @MainActor private var observation: Profile.Observation?
    /// Called on the main actor after the remembered answers changed.
    @MainActor var onChange: ((SitePermissions, SitePermissions) -> Void)?

    @MainActor init(_ store: Store<SitePermissions>) {
        self.store = store
        answers = store.value
        observation = store.observe { [weak self] old, new in
            guard let self else { return }
            self.lock.withLock { self.answers = new }
            self.onChange?(old, new)
        }
    }

    func answer(for capability: SitePermissions.Capability, scope: SitePermissions.Scope) -> SitePermissions
        .Answer?
    {
        lock.withLock {
            answers.answer(for: capability, site: scope.site, embeddedOrigin: scope.embeddedOrigin)
        }
    }

    func embeddedOrigins(on site: String) -> [String] {
        lock.withLock { answers.entries.compactMap { $0.site == site ? $0.embeddedOrigin : nil } }
    }

    func fallback(for capability: SitePermissions.Capability) -> SitePermissions.Fallback {
        lock.withLock { answers.fallback(for: capability) }
    }

    /// Whether the profile cannot take new answers, for instance because another process holds it.
    @MainActor var isReadOnly: Bool { store.isReadOnly }

    /// Remembers `answer`, or forgets the site's answer when it is nil.
    @MainActor func set(
        _ answer: SitePermissions.Answer?,
        for capability: SitePermissions.Capability,
        scope: SitePermissions.Scope
    ) {
        if let answer {
            store.remember(answer, for: capability, site: scope.site, embeddedOrigin: scope.embeddedOrigin)
        } else {
            store.forget(capability, site: scope.site, embeddedOrigin: scope.embeddedOrigin)
        }
    }
}
