import Networking
import Profile

/// Applies the profile's credentials and Gemini proxy to every request made from then on.
enum ServerSetting {
    @MainActor
    static func follow(_ profile: UserProfile, for session: BrowserSession) -> [Profile.Observation] {
        func apply(_ credentials: Credentials) {
            session.credentials.withLock { $0 = credentials }
        }
        func apply(_ settings: Settings) {
            let proxy = settings.geminiProxy.flatMap(GeminiProxy.init)
            session.geminiProxy.withLock { $0 = proxy }
        }
        apply(profile.credentials.value)
        apply(profile.settings.value)
        // The handlers hold no store, or it would keep itself and the profile's lock.
        return [
            profile.credentials.observe { _, new in apply(new) },
            profile.settings.observe { _, new in apply(new) },
        ]
    }
}
