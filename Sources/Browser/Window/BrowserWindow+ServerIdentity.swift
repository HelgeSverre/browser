import AppKit
import Networking

extension BrowserWindow {
    func tab(_ tab: BrowserTab, refused change: ServerCertificateChanged) {
        // A tab in the background keeps the failure as its title. Reloading it asks again.
        guard tab === selectedTab, let window else { return }
        confirmServerIdentity(change, window) { [session, weak tab] accepted in
            guard accepted else { return }
            Task {
                await session.accept(change)
                tab?.open(change.url)
            }
        }
    }

    static func askToTrust(
        _ change: ServerCertificateChanged,
        in window: NSWindow,
        answer: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The identity of “\(change.host)” has changed"
        alert.informativeText = """
            Its certificate is not the one from your earlier visits, which was valid until \
            \(change.expected.expires.formatted(date: .abbreviated, time: .omitted)). The owner may have \
            replaced it, or someone may be intercepting the connection. Nothing was sent.
            """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Trust New Certificate").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
    }
}
