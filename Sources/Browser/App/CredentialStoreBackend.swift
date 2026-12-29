import Networking
import Profile

/// Keeps the user's saved logins and identities. The rest of the browser only knows this protocol, so a
/// password manager or a synced folder can take the place of the profile.
@MainActor
protocol CredentialStoreBackend {
    /// What is saved now. A backend that loads later starts empty and reports the change.
    var value: Credentials { get }
    var failure: StoreFailure? { get }
    func update(_ change: (inout Credentials) -> Void)
    /// Calls `handler` with the old and new value after every change, until the observation is released.
    func observe(_ handler: @escaping @MainActor (_ old: Credentials, _ new: Credentials) -> Void)
        -> Profile.Observation
}

/// For explicit use in development only. Never fall back to this on Keychain errors.
struct UnsecureCredentialStoreBackend: CredentialStoreBackend {
    let store: Store<Credentials>

    var value: Credentials { store.value }
    var failure: StoreFailure? { store.failure }

    func update(_ change: (inout Credentials) -> Void) { store.update(change) }

    func observe(
        _ handler: @escaping @MainActor (_ old: Credentials, _ new: Credentials) -> Void
    ) -> Profile.Observation {
        store.observe(handler)
    }
}

extension UserProfile {
    /// The only place that chooses the backend.
    var credentials: any CredentialStoreBackend {
        component { SecureCredentialStoreBackend(profile: self) }
    }
}
