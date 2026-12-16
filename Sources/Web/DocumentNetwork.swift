import Foundation
import Networking

/// Translate the script origin into plain network metadata. Neither the
/// inspector nor an outstanding transfer should keep the document alive.
struct DocumentNetwork: Sendable {
    let navigation: NetworkLog.Navigation?
    let console: PageConsole

    init(navigation: NetworkLog.Navigation?) {
        self.navigation = navigation
        console = PageConsole(start: navigation?.start ?? .now)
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
