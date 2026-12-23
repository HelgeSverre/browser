import AppKit
import Networking
import Profile
import Web
import Workspace

/// What a tab needs from the window showing it. The tab changes only its own state and reports
/// it here; the host decides whether anything on screen moves.
@MainActor
protocol TabHost: AnyObject {
    var selectedTab: BrowserTab? { get }

    func makeAuxiliaryContext() -> AuxiliaryContext?
    func tab(_ tab: BrowserTab, changed change: BrowserTab.Change)
    func tab(_ tab: BrowserTab, opensTabFor url: URL, from source: URL, selected: Bool, withOpener: Bool)
    /// The tab refused an address. Only a selected tab may tell the user.
    func tabRejectedInput(_ tab: BrowserTab)
    /// The tab has a question about its server, which waits until the tab is in front.
    func tabAsksAboutServer(_ tab: BrowserTab)
    func close(_ tab: BrowserTab)
}
