import Networking
import Profile

extension UserProfile {
    /// The user's Gemini identities. The file holds their keys and only the user can read it.
    var identities: Store<ClientIdentities> { store("identities", default: ClientIdentities()) }
}

/// Applies the profile's Gemini identities and proxy to every request made from then on.
enum GeminiSetting {
    @MainActor
    static func follow(_ profile: UserProfile, for session: BrowserSession) -> [Profile.Observation] {
        func apply(_ identities: ClientIdentities, _ settings: Settings) {
            session.geminiSettings.withLock {
                $0.identities = identities
                $0.proxy = settings.geminiProxy.flatMap(GeminiProxy.init)
            }
        }
        let identities = profile.identities
        let settings = profile.settings
        apply(identities.value, settings.value)
        return [
            identities.observe { _, new in apply(new, settings.value) },
            settings.observe { _, new in apply(identities.value, new) },
        ]
    }
}
