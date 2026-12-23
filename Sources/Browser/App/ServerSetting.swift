import Networking
import Profile

/// Applies the profile's credentials and Gemini proxy to every request made from then on.
enum ServerSetting {
    @MainActor
    static func follow(_ profile: UserProfile, for session: BrowserSession) -> [Profile.Observation] {
        let credentials = profile.credentials
        let settings = profile.settings
        func applyCredentials() {
            session.credentials.withLock { [value = credentials.value] in $0 = value }
        }
        func applyProxy() {
            let proxy = settings.value.geminiProxy.flatMap(GeminiProxy.init)
            session.geminiProxy.withLock { $0 = proxy }
        }
        applyCredentials()
        applyProxy()
        return [
            credentials.observe { _, _ in applyCredentials() },
            settings.observe { _, _ in applyProxy() },
        ]
    }
}
