import AppKit
import Interface
import Networking
import Profile
import Workspace

/// Holds every tab's viewport at the page size, and the view of every tab that shows an internal
/// page. Only the selected tab's content is visible, so a background tab still loads and lays out
/// at the real width.
@MainActor
final class PageContainer: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("page-container")
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Page" }
    override func isAccessibilityEnabled() -> Bool { true }

    /// A view laid over every page, such as the address of a hovered link. Pages are added below it.
    var overlay: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let overlay { addSubview(overlay) }
        }
    }

    /// Add a tab's viewport or internal page view, hidden and filling the page.
    func add(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        content.frame = bounds
        content.isHidden = true
        if let overlay {
            addSubview(content, positioned: .below, relativeTo: overlay)
        } else {
            addSubview(content)
        }
    }
}

/// One window with many tabs. The window owns everything on screen: the strip, the toolbar,
/// the single address field, keyboard focus and the title. Tabs report changes and the window
/// applies them only for the selected tab.
@MainActor
final class BrowserWindow: NSWindowController, NSWindowDelegate, NSMenuItemValidation,
    TabHost
{
    private weak var browser: Browser?
    private let session: BrowserSession
    let profile: UserProfile
    private(set) lazy var history = HistoryController(store: profile.history)
    private var historyObservation: Profile.Observation?
    let icons: PageIcons
    private var settingsObservation: Profile.Observation?
    /// Where the profile wants the bookmarks, limited to the places the window can show them.
    private(set) var bookmarksPosition: ChromeLayout.Position {
        didSet {
            guard bookmarksPosition != oldValue else { return }
            if bookmarksPosition != .side { positionWithoutPanel = bookmarksPosition }
            if bookmarksPosition != .hidden { positionWhenShown = bookmarksPosition }
            placeBookmarks()
        }
    }
    /// Where the bookmarks were before the panel opened; closing the panel puts them back there.
    private(set) var positionWithoutPanel = ChromeLayout.Position.top
    /// Where the bookmarks last showed; showing them again after hiding puts them back there.
    private(set) var positionWhenShown = ChromeLayout.Position.top
    /// How wide the profile wants the bookmarks panel, inside the range the window allows.
    private(set) var panelWidth: CGFloat {
        didSet { if panelWidth != oldValue { placeBookmarks() } }
    }
    /// The bookmarks bar, the star and the bookmark commands.
    private(set) lazy var bookmarks = BookmarkController(window: self, bookmarks: profile.bookmarks)
    private(set) var chrome: ChromeView?
    /// The view of each tab that shows an internal page.
    private var internalViews: [TabID: NSView] = [:]
    private(set) var strip = TabStrip()
    private(set) var tabs: [TabID: BrowserTab] = [:]
    var selectedTab: BrowserTab? { strip.selected.flatMap { tabs[$0] } }
    /// The tab whose viewport is visible. It differs from `selectedTab` only inside `present()`.
    private var shown: BrowserTab?
    let tabStrip = TabStripView()
    let toolbar = ToolbarView()
    var address: AddressField { toolbar.address }
    private let pages = PageContainer()
    /// The address of the link under the pointer, laid over the page area.
    let linkStatus = LinkStatus()
    /// The developer panel and its console.
    private(set) lazy var developer = DeveloperPanelController(window: self)
    /// How the user learns that the selected tab refused an address.
    var onRejectedInput: () -> Void = { NSSound.beep() }
    /// How groups are drawn and where a tab opened from a grouped tab goes.
    var tabStripPreferences = TabStripPreferences() {
        didSet {
            tabStrip.showsGroupLabels = tabStripPreferences.showsGroupLabels
            tabStrip.compactTabs = tabStripPreferences.compactTabs
        }
    }
    /// The open panel for a group's name and colour.
    var groupEditor: TabGroupEditor?
    /// The panel that lists this window's tabs.
    let tabSearch = TabSearch()
    let downloadsPanel: DownloadsPanel
    private let downloads: DownloadList

    static let commands =
        [
            MenuCommand(menu: .file, title: "New Tab", action: #selector(newTab(_:)), key: "t"),
            .separator(in: .file),
            MenuCommand(menu: .file, title: "Close Tab", action: #selector(closeTab(_:)), key: "w"),
            MenuCommand(
                menu: .file,
                title: "Close Window",
                action: #selector(closeWindow(_:)),
                key: "w",
                modifiers: [.command, .shift]
            ),
            MenuCommand(menu: .go, title: "Open Location", action: #selector(openLocation(_:)), key: "l"),
            MenuCommand(
                menu: .go,
                title: "Reload",
                action: #selector(reload(_:)),
                key: "r",
                isEnabled: { $0.selectedTab?.current != nil }
            ),
            MenuCommand(
                menu: .go,
                title: "Back",
                action: #selector(goBack(_:)),
                key: "[",
                isEnabled: { $0.selectedTab?.canGoBack == true }
            ),
            MenuCommand(
                menu: .go,
                title: "Forward",
                action: #selector(goForward(_:)),
                key: "]",
                isEnabled: { $0.selectedTab?.canGoForward == true }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "\t",
                modifiers: [.control, .shift],
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "{",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                modifiers: [.command, .option],
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "\t",
                modifiers: .control,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "}",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: String(UnicodeScalar(NSRightArrowFunctionKey)!),
                modifiers: [.command, .option],
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
            MenuCommand(
                menu: .window,
                title: "Move Tab Left",
                action: #selector(moveTabLeft(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: -1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab Right",
                action: #selector(moveTabRight(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: 1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab to New Window",
                action: #selector(moveTabToNewBrowserWindow(_:)),
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
        ]
        + (1...9).map { number in
            MenuCommand(
                menu: .window,
                title: "Select Tab \(number)",
                action: #selector(selectTab(_:)),
                key: String(number),
                tag: number,
                isHiddenAlternate: true
            )
        }

    init(browser: Browser, session: BrowserSession, profile: UserProfile) {
        self.browser = browser
        downloads = browser.downloads
        downloadsPanel = DownloadsPanel(downloads: downloads, button: toolbar.downloads)
        self.session = session
        self.profile = profile
        icons = browser.icons
        bookmarksPosition = ChromeLayout.supported(profile.settings.value.bookmarksPosition)
        if bookmarksPosition != .side { positionWithoutPanel = bookmarksPosition }
        if bookmarksPosition != .hidden { positionWhenShown = bookmarksPosition }
        panelWidth = ChromeLayout.panelWidth(for: profile.settings.value.sidePanelWidth)
        let window = WindowChrome.makeWindow(size: NSSize(width: 1280, height: 900))
        super.init(window: window)
        window.delegate = self
        window.title = "New Tab"
        configureControls(in: window)
        window.initialFirstResponder = address.keyView
        tabStripPreferences = TabStripPreferences(profile.settings.value)
        address.showsFullAddress = profile.settings.value.showsFullAddress
        settingsObservation = profile.settings.observe { [weak self] _, settings in
            self?.address.showsFullAddress = settings.showsFullAddress
            self?.bookmarksPosition = ChromeLayout.supported(settings.bookmarksPosition)
            self?.panelWidth = ChromeLayout.panelWidth(for: settings.sidePanelWidth)
            self?.tabStripPreferences = TabStripPreferences(settings)
        }
    }

    required init?(coder: NSCoder) { nil }

    private func configureControls(in window: ChromeWindow) {
        for button in [
            toolbar.back, toolbar.forward, toolbar.reload, toolbar.downloads, toolbar.bookmarksPanel,
            tabStrip.newTab,
        ] {
            button.target = self
        }
        address.onFocus = { [weak self] in self?.shown?.recordAddressInteraction() }
        address.onChange = { [weak self] text in
            guard let tab = self?.shown else { return }
            tab.recordAddressInteraction()
            tab.addressText = text
        }
        address.onCommit = { [weak self] in
            guard let self, let shown else { return }
            // A value set without typing, as assistive technology does, reports no change.
            shown.addressText = address.text
            shown.go()
        }
        toolbar.onLeave = { [weak self] direction in self?.moveFocusIntoPage(direction) ?? false }
        connectSuggestions(among: { [weak self] in self?.browser?.windows ?? [] }, profile: profile)
        historyObservation = profile.history.observe { [weak self] _, history in
            if history.visits.isEmpty { self?.address.suggestions.close() }
        }
        tabStrip.onSelect = { [weak self] id in self?.update { $0.select(id) } }
        tabStrip.onToggleMute = { [weak self] id in self?.tabs[id]?.toggleAudioMute() }
        tabStrip.onClose = { [weak self] id in
            if let tab = self?.tabs[id] { self?.close(tab) }
        }
        tabStrip.onContextMenu = { [weak self] id, event in
            guard let self else { return }
            if let event {
                KitMenu.popUpContextMenu(tabMenu(for: id), named: .tab, with: event, for: tabStrip)
            } else if let id {
                // Assistive technology waits for its answer, so the menu opens after the request
                // has returned, as a group's does.
                Task { [weak self] in self?.popUpTabMenu(for: id) }
            }
        }
        configureTabGroups()
        configureTabReordering()
        configureTabSearch()
        configureTabCommands()
        window.rightClickTarget = tabStrip
        let root = ThemeBridge.installRoot(in: window, accent: profile.settings.value.accent)
        let chrome = ChromeView(
            strip: tabStrip,
            toolbar: toolbar,
            pages: pages,
            bookmarks: bookmarks.bar,
            panel: bookmarks.panel,
            developer: developer.view
        )
        self.chrome = chrome
        pages.overlay = linkStatus.pill
        developer.chrome = chrome
        placeBookmarks()
        chrome.frame = root.bounds
        chrome.autoresizingMask = [.width, .height]
        root.addSubview(chrome)
        // A tab added before the window is shown must already see the page size.
        chrome.layoutSubtreeIfNeeded()
    }

    /// Show the bookmarks bar or panel where the setting says, and give the page what is left.
    private func placeBookmarks() {
        bookmarks.bar.edge = bookmarksPosition == .bottom ? .bottom : .top
        if bookmarksPosition == .side { bookmarks.bar.folders.close() }
        toolbar.bookmarksPanel.isOn = bookmarksPosition == .side
        chrome?.panelWidth = panelWidth
        chrome?.position = bookmarksPosition
        chrome?.layoutSubtreeIfNeeded()
    }

    /// Open the bookmarks panel, or close it and put the bookmarks back where they were. The
    /// change goes to the profile, so every window and the settings page follow it.
    @objc func toggleBookmarksPanel(_ sender: Any?) {
        let next = bookmarksPosition == .side ? positionWithoutPanel : .side
        profile.settings.update { $0.bookmarksPosition = next }
    }

    /// Hide the bookmarks wherever they show, or show them again where they last were. Hiding
    /// this way is not a place the panel returns to: closing the panel afterwards still puts the
    /// bookmarks where they were before it opened.
    @objc func toggleBookmarksBar(_ sender: Any?) {
        let next = bookmarksPosition == .hidden ? positionWhenShown : .hidden
        let beforePanel = positionWithoutPanel
        profile.settings.update { $0.bookmarksPosition = next }
        positionWithoutPanel = beforePanel
    }

    // MARK: - Tabs

    /// - Parameter page: What the tab shows first. Nil leaves it empty for a caller that loads an
    ///   address at once.
    @discardableResult
    func openTab(
        beside source: BrowserTab? = nil,
        selected: Bool = true,
        showing page: InternalPage? = .start,
        placement: NewTabPlacement? = nil
    ) -> BrowserTab {
        let tab = BrowserTab(session: session, profile: profile, downloads: downloads)
        if let page { tab.show(page) }
        install(tab)
        update {
            $0.insert(
                tab.id,
                after: source?.id,
                select: selected,
                placement: placement ?? tabStripPreferences.placement
            )
        }
        return tab
    }

    func select(_ tab: BrowserTab) {
        update { $0.select(tab.id) }
    }

    /// Remove the tab and end its loading and page. Closing the last tab closes the window.
    func close(_ tab: BrowserTab) {
        guard tabs[tab.id] === tab else { return }
        detach(tab).close()
    }

    /// Take a tab out of this window with its viewport, page, history and page focus intact,
    /// ready for `adopt`. A window left without tabs closes.
    @discardableResult
    func detach(_ tab: BrowserTab) -> BrowserTab {
        guard tabs[tab.id] === tab else { return tab }
        developer.network.detach(tab)
        if shown === tab {
            conceal(tab)
            shown = nil
        }
        tabs[tab.id] = nil
        tab.host = nil
        tab.viewport.removeFromSuperview()
        internalViews.removeValue(forKey: tab.id)?.removeFromSuperview()
        update { _ = $0.remove(tab.id) }
        if tabs.isEmpty { close() }
        return tab
    }

    /// Take in a detached tab so it ends at `index` in the strip, in `group` or outside every group.
    func adopt(_ tab: BrowserTab, at index: Int, select: Bool, joining group: GroupID? = nil) {
        precondition(tab.host == nil, "Detach a tab from its window before another adopts it.")
        install(tab)
        update { strip in
            strip.insert(tab.id, after: nil, select: select, placement: .endOfStrip)
            strip.move(tab.id, to: index, joining: group)
        }
    }

    /// Fill a new window from a saved one: its tabs in order with their groups and selection, each
    /// showing its saved title. Only the selected tab loads; the others load when first selected.
    ///
    /// A tab without a saved page, or with an address that is neither the web nor an internal page,
    /// shows the start page. A saved page without a tab is ignored. A window saved without tabs
    /// opens one start tab.
    func restore(_ snapshot: WindowSnapshot) {
        precondition(tabs.isEmpty, "Only a new window restores a saved one.")
        guard !snapshot.strip.tabs.isEmpty else {
            openTab()
            return
        }
        for entry in snapshot.strip.tabs {
            let tab = BrowserTab(id: entry.id, session: session, profile: profile, downloads: downloads)
            let saved = snapshot.pages.first { $0.id == entry.id }
            if let url = saved?.url, url.isWebAddress {
                tab.restore(url, title: saved?.title ?? "")
            } else {
                tab.show(saved?.url.flatMap(InternalPage.init(url:)) ?? .start)
            }
            install(tab)
        }
        update { $0 = snapshot.strip }
    }

    private func install(_ tab: BrowserTab) {
        tabs[tab.id] = tab
        tab.host = self
        // Every viewport but the shown one is hidden with its page focus suspended.
        tab.viewport.suspendFocus()
        pages.add(tab.viewport)
        showLinkAddresses(of: tab)
        showContent(of: tab)
    }

    /// Give the tab the view of its internal page, or take it away for a document. A shown tab
    /// swaps what is visible; the viewport stays in the container so the next load has a real width.
    private func showContent(of tab: BrowserTab) {
        internalViews.removeValue(forKey: tab.id)?.removeFromSuperview()
        if let page = tab.page {
            let view = InternalPageView.make(page, settings: profile.settings, history: history) {
                [weak tab] in tab?.show($0)
            }
            internalViews[tab.id] = view
            pages.add(view)
        }
        guard tab === shown else { return }
        if tab.page == nil {
            tab.viewport.isHidden = false
            tab.viewport.resumeFocus()
        } else {
            tab.viewport.suspendFocus()
            tab.viewport.isHidden = true
            internalViews[tab.id]?.isHidden = false
        }
    }

    /// Every change to the strip goes through here, so the screen always follows the model.
    func update(_ change: (inout TabStrip) -> Void) {
        change(&strip)
        present()
        refreshStrip()
        browser?.windowSession.record(self)
    }

    /// Bring the screen in line with the strip's selection.
    private func present() {
        let next = selectedTab
        guard next !== shown else { return }
        if let shown { conceal(shown) }
        shown = next
        developer.follow(next)
        guard let next else { return }
        if let view = internalViews[next.id] {
            view.isHidden = false
        } else {
            next.viewport.isHidden = false
            if window?.isKeyWindow == true { next.viewport.windowDidBecomeKey() }
            next.viewport.resumeFocus()
        }
        address.text = next.addressText
        window?.title = next.title
        refreshControls()
        applyFocus(of: next)
        next.loadRestored()
    }

    /// Hide a tab's viewport without telling its page: the document keeps its focused element.
    private func conceal(_ tab: BrowserTab) {
        dismissFindBar()
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: content(of: tab)) {
            tab.focus = .page
        } else if address.isEditing {
            tab.focus = .address
        }
        linkStatus.hide()
        tab.viewport.suspendFocus()
        tab.viewport.windowDidResignKey()
        tab.viewport.isHidden = true
        internalViews[tab.id]?.isHidden = true
    }

    private func applyFocus(of tab: BrowserTab) {
        switch tab.focus {
        case .page:
            let content = content(of: tab)
            // A page with nothing to focus leaves the keyboard in the address field. An internal page
            // names its first control as the view that follows it.
            if content.acceptsFirstResponder {
                window?.makeFirstResponder(content)
            } else if let first = content.nextValidKeyView, first.isDescendant(of: content) {
                window?.makeFirstResponder(first)
            } else {
                address.selectAll()
            }
        case .address: address.selectAll()
        }
    }

    /// The view that shows the tab's page: its internal page view, or its viewport for a document.
    func content(of tab: BrowserTab) -> NSView {
        internalViews[tab.id] ?? tab.viewport
    }

    private func refreshStrip() {
        tabStrip.show(
            strip,
            content: tabs.mapValues { tab in
                TabStripView.Content(
                    title: tab.title,
                    isLoading: tab.load == .loading,
                    progress: tab.load == .loading ? tab.progress.fraction : nil,
                    icon: tab.icon,
                    audio: tab.audio
                )
            }
        )
        for case let page as StartPage in internalViews.values { page.stripDidChange() }
    }

    private func refreshControls() {
        toolbar.back.isEnabled = shown?.canGoBack == true
        toolbar.forward.isEnabled = shown?.canGoForward == true
        bookmarks.refreshStar()
        developer.refreshPrompt()
    }

    /// Opens a tab's menu under the tab, for assistive technology, which has no pointer.
    private func popUpTabMenu(for id: TabID) {
        guard tabs[id] != nil, let frame = tabStrip.frame(of: id) else { return }
        KitMenu.popUp(tabMenu(for: id), named: .tab, at: NSPoint(x: frame.minX, y: frame.maxY), in: tabStrip)
    }

    /// The menu for a right click on a tab, or on empty strip when `id` is nil.
    func tabMenu(for id: TabID?) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id.flatMap { tabs[$0] }
        }
        add("New Tab", #selector(newTab(_:)))
        guard id.flatMap({ tabs[$0] }) != nil else { return menu }
        menu.addItem(.separator())
        for command in [TabCommand.reload, .duplicate, .pin] {
            add(title(of: command, on: id), command.action)
        }
        if let id { addGroupItems(to: menu, for: id) }
        add("Move Tab to New Window", #selector(moveTabFromMenu(_:)))
        menu.addItem(.separator())
        add("Close Tab", #selector(closeTabFromMenu(_:)))
        add(TabCommand.closeOthers.title, TabCommand.closeOthers.action)
        return menu
    }

    // MARK: - TabHost

    func tab(_ tab: BrowserTab, changed change: BrowserTab.Change) {
        guard tabs[tab.id] === tab else { return }
        if change == .history, let url = tab.current, tab.page == nil, icons[url] !== tab.icon {
            icons[url] = tab.icon
            for window in browser?.windows ?? [self] {
                window.bookmarks.bar.refreshIcons()
                window.bookmarks.panel.refreshIcons(for: url)
                for case let page as StartPage in window.internalViews.values { page.refreshIcons() }
            }
        }
        if change == .title || change == .load || change == .audio { refreshStrip() }
        if change == .load { developer.network.updateRecording(for: tab) }
        if change == .page { showContent(of: tab) }
        if change == .title || change == .history { browser?.windowSession.record(self) }
        if tab === shown, change == .history { dismissFindBar() }
        guard tab === shown else { return }
        // A navigation or an internal page takes away the page under a hovered link's address.
        if change == .load || change == .history || change == .page { linkStatus.hide() }
        switch change {
        case .title: window?.title = tab.title
        case .address:
            address.text = tab.addressText
        case .focus: applyFocus(of: tab)
        case .history, .load: refreshControls()
        case .console: developer.follow(tab)
        case .page, .network: developer.followNetwork(of: tab)
        case .audio: break
        }
    }

    func tab(_ tab: BrowserTab, opensTabFor url: URL, from source: URL, selected: Bool) {
        openTab(beside: tab, selected: selected, showing: nil).open(url, from: source)
    }

    func tabRejectedInput(_ tab: BrowserTab) {
        if tab === shown { onRejectedInput() }
    }

    // MARK: - Window and field

    func windowWillClose(_ notification: Notification) {
        browser?.windowSession.windowWillClose(self)
        let closing = tabs.values
        tabs = [:]
        strip = TabStrip()
        shown = nil
        internalViews = [:]
        settingsObservation?.cancel()
        developer.close()
        bookmarks.close()
        downloadsPanel.panel.dismiss()
        for tab in closing {
            tab.host = nil
            tab.close()
        }
        browser?.didClose(self)
    }

    // The session saves the frame where a move or a resize ends, not at every step of one.
    func windowDidMove(_ notification: Notification) { browser?.windowSession.record(self) }

    func windowDidEndLiveResize(_ notification: Notification) { browser?.windowSession.record(self) }

    func windowDidResize(_ notification: Notification) {
        if window?.inLiveResize == false { browser?.windowSession.record(self) }
    }

    func windowDidResignKey(_ notification: Notification) { shown?.viewport.windowDidResignKey() }

    func windowDidBecomeKey(_ notification: Notification) {
        if let shown, shown.page == nil { shown.viewport.windowDidBecomeKey() }
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        WindowChrome.fullScreenOptions
    }

    /// Tab past the toolbar enters the selected page at its first or last control.
    private func moveFocusIntoPage(_ direction: KeyboardNavigation.FocusDirection) -> Bool {
        if let shown, let view = internalViews[shown.id], let first = view.nextValidKeyView,
            first.isDescendant(of: view)
        {
            let target = direction == .forward ? first : first.previousValidKeyView ?? first
            return window?.makeFirstResponder(target) == true
        }
        guard let viewport = shown?.viewport, let frame = viewport.frameData,
            window?.makeFirstResponder(viewport) == true
        else { return false }
        if !frame.focusTargets.isEmpty { viewport.moveFocus(direction) }
        return true
    }

    // MARK: - Commands

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(moveTabFromMenu(_:)) { return tabs.count > 1 }
        if let enabled = validateTabCommand(item) { return enabled }
        if let enabled = developer.validate(item) { return enabled }
        if item.action == #selector(toggleBookmarksPanel(_:)) {
            item.state = bookmarksPosition == .side ? .on : .off
        }
        if item.action == #selector(toggleBookmarksBar(_:)) {
            item.state = bookmarksPosition == .hidden ? .off : .on
        }
        return MenuCommands.isEnabled(item.action, in: self)
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        strip.selected.map { canMoveTab($0, by: offset) } ?? false
    }

    private func moveSelectedTab(by offset: Int) {
        if let id = strip.selected { moveTab(id, by: offset) }
    }

    @objc func newTab(_ sender: Any?) {
        let source = (sender as? NSMenuItem)?.representedObject as? BrowserTab ?? shown
        if let source, tabs[source.id] !== source { return }
        openTab(beside: source)
    }

    /// Select this window's settings tab, opening one when it has none.
    func showSettings(section: InternalPage.SettingsSection? = nil) {
        if let open = strip.tabs.lazy.compactMap({ self.tabs[$0.id] }).first(where: \.showsSettings) {
            select(open)
            if let section, open.page != .settings(section) { open.show(.settings(section)) }
        } else {
            openTab(beside: shown, showing: .settings(section ?? .appearance))
        }
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func closeTab(_ sender: Any?) {
        if let shown { close(shown) }
    }
    @objc func closeWindow(_ sender: Any?) { window?.performClose(sender) }
    @objc func showNextTab(_ sender: Any?) { update { $0.selectAdjacent(1) } }
    @objc func showPreviousTab(_ sender: Any?) { update { $0.selectAdjacent(-1) } }
    @objc func selectTab(_ item: NSMenuItem) { update { $0.select(ordinal: item.tag) } }
    @objc func moveTabLeft(_ sender: Any?) { moveSelectedTab(by: -1) }
    @objc func moveTabRight(_ sender: Any?) { moveSelectedTab(by: 1) }
    @objc func moveTabToNewBrowserWindow(_ sender: Any?) {
        if tabs.count > 1, let shown { browser?.moveToNewWindow(shown) }
    }
    @objc func openLocation(_ sender: Any?) {
        shown?.recordAddressInteraction()
        address.selectAll()
    }
    @objc private func closeTabFromMenu(_ item: NSMenuItem) {
        if let tab = item.representedObject as? BrowserTab { close(tab) }
    }
    @objc private func moveTabFromMenu(_ item: NSMenuItem) {
        if tabs.count > 1, let tab = item.representedObject as? BrowserTab { browser?.moveToNewWindow(tab) }
    }
    @objc func reload(_ sender: Any?) { shown?.reload() }
    @objc func goBack(_ sender: Any?) { shown?.previous() }
    @objc func goForward(_ sender: Any?) { shown?.next() }
}
