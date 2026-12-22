import Networking
import Profile

/// Applies the user agent the profile's settings choose to every request and document made from then on.
enum UserAgentSetting {
    static func identity(for settings: Settings) -> UserAgentIdentity {
        switch settings.userAgent {
        case .browser: .browser
        case .chrome: UserAgentIdentity(.chrome)
        case .firefox: UserAgentIdentity(.firefox)
        case .safari: UserAgentIdentity(.safari)
        case .custom: UserAgentIdentity(custom: settings.customUserAgent) ?? .browser
        }
    }

    /// Apply the stored choice now and after every change, until the observation is cancelled or released.
    @MainActor
    static func follow(_ store: Store<Settings>) -> Profile.Observation {
        UserAgentIdentity.use(identity(for: store.value))
        return store.observe { old, new in
            guard old.userAgent != new.userAgent || old.customUserAgent != new.customUserAgent else { return }
            UserAgentIdentity.use(identity(for: new))
        }
    }
}
