import Networking
import Profile

/// Keeps the user's saved logins and identities. The rest of the browser only knows this protocol, so a
/// password manager or a synced folder can take the place of the profile.
@MainActor
protocol CredentialStoreBackend {
    /// What is saved now. A backend that loads later starts empty and reports the change.
    var value: Credentials { get }
    func update(_ change: (inout Credentials) -> Void)
    /// Calls `handler` with the old and new value after every change, until the observation is released.
    func observe(_ handler: @escaping @MainActor (_ old: Credentials, _ new: Credentials) -> Void)
        -> Profile.Observation
}

// TODO: Replace this with a backend that protects what it stores (#1597).
/// Writes every password and key as plain text to the profile's `credentials.json`, on purpose for now, so
/// that the file can be read while debugging.
struct UnsecureCredentialStoreBackend: CredentialStoreBackend {
    let store: Store<Credentials>

    var value: Credentials { store.value }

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
        UnsecureCredentialStoreBackend(store: store("credentials", default: Credentials()))
    }
}
