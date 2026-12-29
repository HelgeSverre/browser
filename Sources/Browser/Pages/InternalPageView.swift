import AppKit
import Interface
import Networking
import Profile

/// Makes the view a tab shows for an internal page.
@MainActor
enum InternalPageView {
    /// - Parameters:
    ///   - settings: The profile's settings, which the settings page shows and changes.
    ///   - show: Shows another internal page in the same tab, as a settings section does.
    static func make(
        _ page: InternalPage,
        settings: Store<Settings>,
        permissions: Store<SitePermissions>,
        credentials: any CredentialStoreBackend,
        history: HistoryController,
        adBlocker: AdBlocker,
        terminalRuntime: TerminalRuntime = TerminalRuntime(),
        show: @escaping @MainActor (InternalPage) -> Void,
        onTitle: @escaping @MainActor (String) -> Void = { _ in },
        onOpenLink: @escaping @MainActor (URL) -> Void = { _ in },
        onHoverLink: @escaping @MainActor (URL?) -> Void = { _ in },
        onClose: @escaping @MainActor () -> Void = {}
    ) -> NSView {
        switch page {
        case .start: StartPage()
        case .terminal:
            TerminalPage(
                runtime: terminalRuntime,
                onTitle: onTitle,
                onOpenLink: onOpenLink,
                onHoverLink: onHoverLink,
                onClose: onClose
            )
        case .settings(let section):
            SettingsPage(
                section: section,
                settings: settings,
                permissions: permissions,
                credentials: credentials,
                history: history,
                adBlocker: adBlocker,
                show: show
            )
        }
    }
}
