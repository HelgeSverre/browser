import Networking
import Profile

/// Applies the profile's credentials and Gemini proxy to every request made from then on.
@MainActor
enum ServerSetting {
    static func apply(_ profile: UserProfile, to session: BrowserSession) {
        apply(profile.credentials.value, to: session)
        apply(profile.settings.value, to: session)
    }

    static func follow(_ profile: UserProfile, for session: BrowserSession) -> [Profile.Observation] {
        apply(profile, to: session)
        // The handlers hold no store, or it would keep itself and the profile's lock.
        return [
            profile.credentials.observe { _, new in apply(new, to: session) },
            profile.settings.observe { _, new in apply(new, to: session) },
        ]
    }

    private static func apply(_ credentials: Credentials, to session: BrowserSession) {
        session.fileServerPool.setTrustedServers(credentials.trustedServers)
        session.credentials.withLock { $0 = credentials }
    }

    private static func apply(_ settings: Settings, to session: BrowserSession) {
        let proxy = settings.geminiProxy.flatMap(GeminiProxy.init)
        session.geminiProxy.withLock { $0 = proxy }
    }
}
