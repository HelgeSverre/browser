import Foundation
import Layout
import Networking
import Synchronization

/// Translate the script origin into plain network metadata. Neither the
/// inspector nor an outstanding transfer should keep the document alive.
struct DocumentNetwork: Sendable {
    let navigation: NetworkLog.Navigation?
    var timing: NavigationTiming?
    let console: PageConsole
    /// How the content blocker sees this document's requests.
    var filter: FilterContext?
    private final class Settings: Sendable {
        let hints: Mutex<ClientHintContext>
        init(_ hints: ClientHintContext) { self.hints = Mutex(hints) }
    }
    private var settings: Settings

    /// All loaders for a document observe the same viewport and opt-ins. Each
    /// request takes a value copy so redirects retain the initiating settings.
    var clientHints: ClientHintContext {
        get { settings.hints.withLock { $0 } }
        nonmutating set { settings.hints.withLock { $0 = newValue } }
    }

    func snapshot() -> Self {
        var copy = self
        copy.settings = Settings(clientHints)
        return copy
    }

    /// A nested document keeps its own console state and reports to the same tab.
    func nested() -> Self {
        var copy = Self(navigation: navigation, hints: clientHints, parentConsole: console)
        copy.timing = timing
        copy.filter = filter
        return copy
    }

    init(
        navigation: NetworkLog.Navigation?,
        hints: ClientHintContext = .navigation,
        parentConsole: PageConsole? = nil
    ) {
        self.navigation = navigation
        settings = Settings(hints)
        console = PageConsole(start: navigation?.start ?? .now, parent: parentConsole)
    }

    func source(
        _ kind: NetworkLog.Kind,
        from url: URL?,
        position: PageConsole.Position? = nil,
        policy: String = "Resource policy"
    ) -> NetworkLog.Source {
        NetworkLog.Source(
            navigation,
            kind: kind,
            initiator: position.flatMap { URL(string: $0.address) } ?? url,
            line: position?.line,
            policy: policy
        ) { [weak console] method, address, status in
            console?.recordNetworkFailure(
                method: method,
                address: address,
                status: status,
                position: position
            )
        }
    }
}

extension ClientHintContext {
    mutating func setViewport(_ size: CGSize, scale: Double) {
        viewportWidth = Int(exactly: size.width.rounded())
        viewportHeight = Int(exactly: size.height.rounded())
        self.scale = scale
    }
}
