import AppKit
import Interface
import Profile

/// The developer panel of one window: it follows the console of the tab in front, counts its
/// errors and warnings, and shows the panel where the profile says. It opens from the menus and
/// their shortcut; the toolbar has no button for it.
@MainActor
final class DeveloperPanelController {
    let model = ConsoleModel()
    let network = NetworkToolController()
    let view: DeveloperPanelView
    /// The tool the user chose. The Console shows in its place while a page makes no requests.
    private var chosenTool = DeveloperPanelView.Tool.console
    private var needsConsoleReload = false
    /// The window's content, which gives the panel its place beside the page.
    weak var chrome: ChromeView? {
        didSet { apply(profile.settings.value) }
    }
    private weak var window: BrowserWindow?
    private let profile: UserProfile
    private var observation: Profile.Observation?
    private(set) var isOpen = false
    /// The error and warning rows of the console in front.
    private(set) var errors = 0
    private(set) var warnings = 0
    private(set) var dock = DeveloperPanelLayout.Dock.bottom

    init(window: BrowserWindow) {
        self.window = window
        profile = window.profile
        view = DeveloperPanelView(model: model, network: network.view)
        view.tools.onChange = { [weak self] index in self?.choose(DeveloperPanelView.Tool(rawValue: index)) }
        network.view.onReloadPage = { [weak window] in window?.reload(nil) }
        view.clear.onPress = { [weak self] in self?.clear() }
        view.onClear = { [weak self] in self?.clear() }
        view.dockToggle.onPress = { [weak self] in self?.toggleDock() }
        view.close.onPress = { [weak self] in self?.toggle() }
        view.resizer.size = { [weak self] in self?.shownSize ?? 0 }
        view.resizer.onResize = { [weak self] size in self?.resize(to: size) }
        view.resizer.onCommit = { [weak self] in self?.keepSize() }
        model.onChange = { [weak self] in self?.rowsChanged() }
        apply(profile.settings.value)
        observation = profile.settings.observe { [weak self] _, settings in self?.apply(settings) }
        rowsChanged()
    }

    /// Follow the console of the tab in front, or none when there is no tab.
    func follow(_ tab: BrowserTab?) {
        model.attach(tab?.console)
        followNetwork(of: tab)
    }

    /// Follow the requests of the tab in front. A page the shell draws has none, and the Console
    /// then stands in for the Network tool until a page that makes requests is in front again.
    func followNetwork(of tab: BrowserTab?) {
        network.follow(tab)
        showTool()
    }

    private func choose(_ tool: DeveloperPanelView.Tool?) {
        guard let tool else { return }
        chosenTool = tool
        showTool()
    }

    private func showTool() {
        view.networkIsAvailable = network.isAvailable
        view.tool = chosenTool == .network && !network.isAvailable ? .console : chosenTool
        network.isChosen = isOpen && chosenTool == .network
        reloadConsoleIfVisible()
    }

    /// Stop listening to the feed and the profile. The window calls this as it closes.
    func close() {
        observation?.cancel()
        observation = nil
        model.attach(nil)
        network.close()
    }

    private func apply(_ settings: Settings) {
        let wasOpen = isOpen
        isOpen = settings.developerPanelIsOpen
        dock = settings.developerPanelDock
        if wasOpen, !isOpen, view.hasKeyboard { view.window?.makeFirstResponder(nil) }
        view.dock = dock
        chrome?.developerSize = DeveloperPanelLayout.size(
            for: dock == .bottom ? settings.developerPanelHeight : settings.developerPanelWidth,
            dock: dock
        )
        chrome?.developerDock = isOpen ? dock : nil
        chrome?.layoutSubtreeIfNeeded()
        // Requests are recorded only while the panel is open.
        if wasOpen, !isOpen { network.stopRecording() }
        showTool()
    }

    /// The size the panel is shown at now.
    var shownSize: CGFloat {
        guard let frame = chrome?.developerArrangement?.panel else { return 0 }
        return dock == .bottom ? frame.height : frame.width
    }

    private func rowsChanged() {
        view.console.resetIfDocumentChanged()
        needsConsoleReload = true
        reloadConsoleIfVisible()
        refreshPrompt()
        let counts = ConsoleModel.counts(of: model.rows)
        (errors, warnings) = (counts.errors, counts.warnings)
    }

    /// Keep counting while hidden. Build the AppKit rows from the latest snapshot on reveal.
    private func reloadConsoleIfVisible() {
        guard needsConsoleReload, isOpen, view.tool == .console else { return }
        needsConsoleReload = false
        view.console.reload()
    }

    /// A provisional load suspends the visible page without replacing its console.
    func refreshPrompt() {
        view.console.refreshPrompt(isLoading: window?.selectedTab?.load == .loading)
    }

    // MARK: Actions

    /// Open the panel, or close it. The change goes to the profile, so every window follows it.
    func toggle() {
        let opens = !isOpen
        profile.settings.update { $0.developerPanelIsOpen = opens }
        guard opens else { return }
        if view.tool == .network { network.view.focus() } else { view.console.focus() }
    }

    func toggleDock() {
        let next: DeveloperPanelLayout.Dock = dock == .bottom ? .side : .bottom
        profile.settings.update { $0.developerPanelDock = next }
    }

    /// Empty the tool in front.
    func clear() {
        if view.tool == .network { network.clear() } else { model.clear() }
    }

    /// Show the panel at a size while its edge is dragged. The size is kept when the drag ends.
    func resize(to size: CGFloat) {
        chrome?.developerSize = max(size, DeveloperPanelLayout.minimumSize(dock))
        chrome?.layoutSubtreeIfNeeded()
    }

    /// Store the size the panel is shown at, which is the size asked for fitted to the window.
    private func keepSize() {
        let size = Double(shownSize)
        guard isOpen, size > 0 else { return }
        let dock = dock
        profile.settings.update {
            if dock == .bottom { $0.developerPanelHeight = size } else { $0.developerPanelWidth = size }
        }
    }

    /// The state of the panel's menu items. Nil for an item that is not the panel's.
    func validate(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(BrowserWindow.toggleConsole(_:)):
            item.title = isOpen ? "Hide Console" : "Show Console"
            return true
        case #selector(BrowserWindow.toggleConsoleDock(_:)):
            item.title = dock == .bottom ? "Dock Console at the Side" : "Dock Console at the Bottom"
            return true
        case #selector(BrowserWindow.clearConsole(_:)):
            return model.feed != nil
        default:
            return nil
        }
    }
}
