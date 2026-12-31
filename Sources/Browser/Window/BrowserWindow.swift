import AppKit
import Automation
import Interface
import Networking
import Profile
import Web
import Workspace

/// One window with many tabs. The window owns everything on screen: the strip, the toolbar,
/// the single address field, keyboard focus and the title. Tabs report changes and the window
/// applies them only for the selected tab.
@MainActor
final class BrowserWindow: NSWindowController, NSWindowDelegate, TabHost {
    private(set) weak var browser: Browser?
    let session: BrowserSession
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
    /// The native folder view of each tab that shows a directory.
    private var fileViews: [TabID: FileBrowserView] = [:]
    private(set) var strip = TabStrip()
    private(set) var tabs: [TabID: BrowserTab] = [:] {
        didSet { browser?.tabsChanged() }
    }
    var selectedTab: BrowserTab? { strip.selected.flatMap { tabs[$0] } }
    var selectedTerminalPage: TerminalPage? {
        selectedTab.flatMap { internalViews[$0.id] as? TerminalPage }
    }
    var shownTerminalPage: TerminalPage? {
        shown.flatMap { internalViews[$0.id] as? TerminalPage }
    }
    /// The tab whose page has the keyboard, the address field and the window's controls. It differs
    /// from `selectedTab` inside `present()`, and while a held tab shows where it would split.
    private(set) var shown: BrowserTab?
    /// The other page of the shown tab's split. It is visible and stays live, but the window's
    /// controls and the keyboard belong to `shown`.
    private(set) var companion: BrowserTab?
    /// The tab the page area shows in place of the selected one, while a tab is held over it.
    var paneDropTarget: TabID? {
        didSet { if paneDropTarget != oldValue { present() } }
    }
    /// Whether the current native fullscreen transition was initiated by a
    /// document, rather than the browser's existing window command.
    private var pageOwnsNativeFullscreen = false
    private var changingPageFullscreen = false
    private weak var transitioningViewport: Viewport?
    /// Retain the window's last occlusion notification across tab switches.
    /// Losing keyboard focus alone leaves document visibility unchanged.
    var occlusionState: NSWindow.OcclusionState = [] {
        didSet { updateDocumentVisibility() }
    }
    let tabStrip = TabStripView()
    let toolbar = ToolbarView()
    var address: AddressField { toolbar.address }
    let pages = PageContainer()
    /// The address of the link under the pointer, laid over the page area.
    let linkStatus = LinkStatus()
    /// The developer panel and its console.
    private(set) lazy var developer = DeveloperPanelController(window: self)
    /// How the user learns that the selected tab refused an address.
    var onRejectedInput: () -> Void = { NSSound.beep() }
    /// How the user answers questions about Gemini servers.
    var serverPrompts = ServerPrompts()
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
    /// The popover for the permission requests and site panel of the tab in front.
    let permissionPanel = PermissionPanel()
    /// Whether the macOS picker is open with no page waiting for it. Tests put their own answer here.
    var isPickerLeftOpen: () -> Bool = { BrowserDisplayPickerBroker.shared.isLeftOpen }
    var forgetLeftoverPicker: () -> Void = { BrowserDisplayPickerBroker.shared.forgetLeftover() }
    var leftoverPickerObservation: (any NSObjectProtocol)?
    private let downloads: DownloadList
    let adBlocker: AdBlocker

    init(browser: Browser, session: BrowserSession, profile: UserProfile) {
        self.browser = browser
        downloads = browser.downloads
        adBlocker = browser.adBlocker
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
        // An initializer does not run the property's observer, so the strip is told here.
        tabStrip.showsGroupLabels = tabStripPreferences.showsGroupLabels
        tabStrip.compactTabs = tabStripPreferences.compactTabs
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
        configurePermissions()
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
        window.titleBarPointerTarget = tabStrip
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
        chrome.onExitFullscreen = { [weak self] in self?.shown?.viewport.exitFullscreenFromShell() }
        pages.overlay = linkStatus.pill
        configureSplits()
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
        let tab = BrowserTab(
            session: session,
            profile: profile,
            downloads: downloads,
            automationPermissions: browser?.automationPermissions ?? AutomationPermissions()
        )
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
        browser?.closedTabs.record(tab, in: self)
        detach(tab).close()
    }

    /// Bring a closed tab back and select it: at the place it had in the strip, in its group when
    /// that still exists, pinned when it was, and on its side of its split when the other page is
    /// still open and single. It has its back and forward list again and loads the entry it showed,
    /// as going back to that entry would.
    @discardableResult
    func reopen(_ closed: ClosedTab) -> BrowserTab {
        let tab = BrowserTab(
            id: closed.page.id,
            session: session,
            profile: profile,
            downloads: downloads,
            automationPermissions: browser?.automationPermissions ?? AutomationPermissions()
        )
        if closed.history.current != nil {
            tab.restore(closed.history, title: closed.page.title)
        } else {
            tab.show(closed.page.url.flatMap(InternalPage.init(url:)) ?? .start)
        }
        install(tab)
        update { strip in
            strip.insert(tab.id, after: nil, select: false, placement: .endOfStrip)
            if closed.isPinned { strip.pin(tab.id) }
            strip.move(tab.id, to: closed.index, joining: closed.group)
            if let split = closed.split,
                strip.split(split.partner, with: tab.id, axis: split.axis, leading: split.isLeading)
            {
                strip.setSplitFraction(split.fraction, containing: tab.id)
            }
            strip.select(tab.id)
        }
        return tab
    }

    /// Take a tab out of this window with its viewport, page, history and page focus intact,
    /// ready for `adopt`. A window left without tabs closes.
    @discardableResult
    func detach(_ tab: BrowserTab) -> BrowserTab {
        guard tabs[tab.id] === tab else { return tab }
        developer.network.detach(tab)
        if shown === tab {
            leave(tab)
            hide(tab)
            shown = nil
        } else if companion === tab {
            hide(tab)
            companion = nil
        }
        tabs[tab.id] = nil
        tab.host = nil
        tab.viewport.removeFromSuperview()
        removeInternalView(for: tab.id, closingTerminal: false)
        if let removed = fileViews.removeValue(forKey: tab.id) {
            removed.cancelSearch()
            removed.removeFromSuperview()
        }
        tab.folderSearch.cancelAndClear()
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
            let tab = BrowserTab(
                id: entry.id,
                session: session,
                profile: profile,
                downloads: downloads,
                automationPermissions: browser?.automationPermissions ?? AutomationPermissions()
            )
            let saved = snapshot.pages.first { $0.id == entry.id }
            if let url = saved?.url, url.isNavigable {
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
        tab.viewport.setDocumentHidden(true)
        tab.viewport.suspendFocus()
        pages.add(tab.viewport, for: tab.id)
        showLinkAddresses(of: tab)
        showContent(of: tab)
    }

    private func removeInternalView(for id: TabID, closingTerminal: Bool) {
        if let oldView = internalViews.removeValue(forKey: id) {
            if let terminal = oldView as? TerminalPage {
                terminal.clearHostCallbacks()
                if closingTerminal {
                    terminal.close()
                    if tabs[id]?.terminalPage === terminal { tabs[id]?.terminalPage = nil }
                }
            }
            oldView.removeFromSuperview()
        }
    }

    private func bindTerminalCallbacks(of terminal: TerminalPage, for tab: BrowserTab) {
        terminal.onTitle = { [weak tab] title in tab?.updateInternalTitle(title) }
        terminal.onOpenLink = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            self.tab(
                tab,
                opensTabFor: url,
                from: InternalPage.terminal.url,
                selected: true,
                withOpener: false
            )
        }
        terminal.onHoverLink = { [weak self, weak tab] url in
            guard let self, let tab, tab === selectedTab else { return }
            guard let url, let area = linkStatus.pill.superview, let window else {
                linkStatus.withdraw()
                return
            }
            let pointer = area.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            linkStatus.show(url, pointer: pointer)
        }
        terminal.onClose = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.close(tab)
        }
    }

    /// Give the tab the view of its internal page or folder, or take it away for a document. A shown
    /// tab swaps what is visible; the viewport stays in the container so the next load has a real width.
    private func showContent(of tab: BrowserTab) {
        if let folder = tab.folder {
            removeInternalView(for: tab.id, closingTerminal: true)
            if let existing = fileViews[tab.id] {
                let previousIsLocal = existing.model.place?.isLocal
                if existing.lastFolderGeneration != tab.folderGeneration {
                    existing.lastFolderGeneration = tab.folderGeneration
                    existing.cancelSearch()
                }
                existing.update(state: folder)
                if let backend = tab.makeFileMutationBackend(for: folder.place) {
                    if existing.mutationController == nil
                        || previousIsLocal != folder.place?.isLocal
                    {
                        existing.attachMutationController(FileMutationController(backend: backend))
                    } else {
                        existing.mutationController?.place = folder.place
                    }
                } else if existing.mutationController != nil {
                    existing.detachMutationController()
                }
                if folder.place?.isLocal == false {
                    Task { @MainActor [weak tab, weak existing] in
                        guard let tab, let existing else { return }
                        let refusals = await tab.fileServerRefusals(for: folder.url)
                        guard existing.model.state.url == folder.url else { return }
                        existing.applySessionRefusals(refusals)
                    }
                }
            } else {
                let view = makeFileBrowserView(for: tab, state: folder)
                view.lastFolderGeneration = tab.folderGeneration
                fileViews[tab.id] = view
                pages.add(view, for: tab.id)
            }
        } else if let page = tab.page {
            if let removed = fileViews.removeValue(forKey: tab.id) {
                removed.cancelSearch()
                removed.removeFromSuperview()
            }
            let view: NSView
            if page == .terminal, let existing = tab.terminalPage {
                removeInternalView(for: tab.id, closingTerminal: false)
                bindTerminalCallbacks(of: existing, for: tab)
                view = existing
            } else {
                removeInternalView(for: tab.id, closingTerminal: true)
                let created = InternalPageView.make(
                    page,
                    settings: profile.settings,
                    permissions: profile.permissions,
                    credentials: profile.credentials,
                    history: history,
                    adBlocker: adBlocker,
                    terminalRuntime: browser?.terminalRuntime ?? TerminalRuntime(),
                    show: { [weak tab] in tab?.show($0) }
                )
                if let terminal = created as? TerminalPage {
                    tab.terminalPage = terminal
                    bindTerminalCallbacks(of: terminal, for: tab)
                }
                view = created
            }
            internalViews[tab.id] = view
            pages.add(view, for: tab.id)
        } else {
            removeInternalView(for: tab.id, closingTerminal: true)
            if let removed = fileViews.removeValue(forKey: tab.id) {
                removed.cancelSearch()
                removed.removeFromSuperview()
            }
        }
        guard tab === shown || tab === companion else { return }
        if tab.page == nil && tab.folder == nil {
            tab.viewport.isHidden = false
            guard tab === shown else { return }
            // The document may have replaced the native start page after this window became key.
            if window?.isKeyWindow == true { tab.viewport.windowDidBecomeKey() }
            tab.viewport.resumeFocus()
        } else {
            tab.viewport.suspendFocus()
            tab.viewport.isHidden = true
            internalViews[tab.id]?.isHidden = false
            fileViews[tab.id]?.isHidden = false
        }
    }

    private func makeFileBrowserView(for tab: BrowserTab, state: FileFolderState) -> FileBrowserView {
        let view = FileBrowserView(state: state, searchController: tab.folderSearch)
        view.hooks.onOpen = { [weak tab] url, inNewTab in
            tab?.openFolderEntry(url, inNewTab: inNewTab)
        }
        view.hooks.onDownload = { [weak tab, weak view] urls in
            tab?.downloadFolderSelection(urls, view: view)
        }
        view.hooks.onUploadFiles = { [weak tab, weak view] folderURL in
            tab?.presentUploadPicker(for: folderURL, view: view)
        }
        view.hooks.onDropFiles = { [weak tab, weak view] folderURL, localURLs in
            tab?.uploadFolderEntries(localURLs: localURLs, to: folderURL, view: view)
        }
        view.hooks.onNavigate = { [weak tab] url in
            tab?.open(url)
        }
        view.hooks.onReload = { [weak tab] in
            tab?.reload()
        }
        view.hooks.onDisconnect = { [weak tab] url in
            tab?.disconnectFileServer(for: url)
        }
        view.hooks.onSwitchAccount = { [weak tab] url in
            tab?.switchFileServerAccount(for: url)
        }
        view.hooks.onReadLink = { [weak tab] url in
            await tab?.readLinkTarget(for: url)
        }
        view.hooks.onLiveRefresh = { [weak tab, weak view] url in
            guard let tab else { return nil }
            let listing = await tab.refreshLocalFolderInPlace(url)
            if !url.isFileURL, let view {
                let refusals = await tab.fileServerRefusals(for: url)
                if view.model.state.url == url {
                    view.applySessionRefusals(refusals)
                }
            }
            return listing
        }
        view.hooks.onLoadRefusals = { [weak tab] url in
            await tab?.fileServerRefusals(for: url) ?? [:]
        }
        view.hooks.onStartRecursiveSearch = { [weak tab] url, query in
            tab?.startFolderSearch(in: url, query: query) ?? AsyncStream { $0.finish() }
        }
        if let backend = tab.makeFileMutationBackend(for: state.place) {
            view.attachMutationController(FileMutationController(backend: backend))
        }
        if state.place?.isLocal == false {
            Task { @MainActor [weak tab, weak view] in
                guard let tab, let view else { return }
                let refusals = await tab.fileServerRefusals(for: state.url)
                guard view.model.state.url == state.url else { return }
                view.applySessionRefusals(refusals)
            }
        }
        return view
    }

    func focusFolderSearch(for tab: BrowserTab) {
        fileViews[tab.id]?.focusSearch()
    }

    func fileView(for tab: BrowserTab) -> FileBrowserView? {
        fileViews[tab.id]
    }

    /// Every change to the strip goes through here, so the screen always follows the model.
    func update(_ change: (inout TabStrip) -> Void) {
        change(&strip)
        present()
        refreshStrip()
        browser?.windowSession.record(self)
    }

    /// Bring the screen in line with the strip: the selected tab's page, and beside it the other
    /// page of its split. A page that stays on screen while the selection moves to the other one
    /// is never hidden on the way.
    private func present() {
        let next = paneDropTarget.flatMap { tabs[$0] } ?? selectedTab
        let partner = next.flatMap { strip.split(containing: $0.id)?.partner(of: $0.id) }.flatMap { tabs[$0] }
        let before = [shown, companion].compactMap { $0 }
        let previous = shown
        if let previous, previous !== next { leave(previous) }
        for tab in before where tab !== next && tab !== partner { hide(tab) }
        shown = next
        companion = partner
        refreshPanes()
        if let partner, !before.contains(where: { $0 === partner }) { reveal(partner) }
        guard next !== previous else { return }
        updateFullscreenPresentation()
        updateDocumentVisibility()
        developer.follow(next)
        guard let next else { return }
        if let view = internalViews[next.id] {
            view.isHidden = false
        } else if let view = fileViews[next.id] {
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
        // A request or question that arrived while the tab was behind another opens now.
        presentWaitingRequest()
        tabAsksAboutServer(next)
    }

    /// Take the keyboard and the window's controls from a tab, remembering where its focus was.
    /// Its page keeps its focused element and stays on screen until `hide`.
    private func leave(_ tab: BrowserTab) {
        dismissFindBar()
        // The popover belongs to this tab. Its request keeps waiting behind the tab's dot.
        permissionPanel.close()
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: content(of: tab)) {
            tab.focus = .page
        } else if address.isEditing {
            tab.focus = .address
        }
        linkStatus.hide()
        tab.viewport.suspendFocus()
        tab.viewport.windowDidResignKey()
    }

    /// Take a tab's page off the screen. Hiding a document preserves its focused element.
    private func hide(_ tab: BrowserTab) {
        tab.viewport.setDocumentHidden(true)
        tab.viewport.isHidden = true
        internalViews[tab.id]?.isHidden = true
        fileViews[tab.id]?.isHidden = true
    }

    /// Put the page of the split's other tab on screen. It loads and paints, without the keyboard.
    private func reveal(_ tab: BrowserTab) {
        if let view = internalViews[tab.id] ?? fileViews[tab.id] {
            view.isHidden = false
        } else {
            tab.viewport.isHidden = false
        }
        updateDocumentVisibility()
        tab.loadRestored()
    }

    /// Tell the page area which two pages share it, or that one page has it all. A page in its
    /// own fullscreen session has it all.
    func refreshPanes() {
        // Identifiers are unique in a window, and `page-scroll-bar` is the focused page's.
        shown?.viewport.scroller.setAccessibilityIdentifier("page-scroll-bar")
        companion?.viewport.scroller.setAccessibilityIdentifier("pane-other-scroll-bar")
        guard let shown, let companion, let split = strip.split(containing: shown.id) else {
            pages.panes = nil
            chrome?.findBar?.place()
            return
        }
        func origin(_ tab: BrowserTab) -> String {
            (tab.page == nil && tab.folder == nil ? tab.current?.host(percentEncoded: false) : nil)
                ?? tab.title
        }
        // Two pages of one site are told apart by their titles.
        let sameOrigin = origin(shown) == origin(companion)
        func pane(_ id: TabID) -> PageContainer.Pane {
            let tab = id == shown.id ? shown : companion
            let name = origin(tab)
            return PageContainer.Pane(
                tab: id,
                origin: sameOrigin && name != tab.title && !tab.title.isEmpty
                    ? "\(name) · \(tab.title)" : name,
                title: tab.title
            )
        }
        pages.panes = PageContainer.Panes(
            first: pane(split.first),
            second: pane(split.second),
            axis: split.axis,
            fraction: split.fraction,
            active: shown.id,
            isSolo: shown.isFullscreen && shown.page == nil && shown.folder == nil
        )
        chrome?.findBar?.place()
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

    /// The view that shows the tab's page: its internal page view, folder view, or viewport.
    func content(of tab: BrowserTab) -> NSView {
        internalViews[tab.id] ?? fileViews[tab.id] ?? tab.viewport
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
                    leadingIcon: tab.folder?.chromeIcon,
                    audio: tab.audio,
                    indicator: PermissionCopy.indicator(
                        for: tab.permissions,
                        isShown: tab === shown,
                        shared: tab.sharedSurfaces
                    )
                )
            }
        )
        for case let page as StartPage in internalViews.values { page.stripDidChange() }
    }

    private func refreshControls() {
        toolbar.back.isEnabled = shown?.canGoBack == true
        toolbar.forward.isEnabled = shown?.canGoForward == true
        toolbar.reload.isEnabled = shown?.canReload == true
        bookmarks.refreshStar()
        developer.refreshPrompt()
        refreshPermissionControls()
    }

    // MARK: - TabHost

    func makeAuxiliaryContext() -> AuxiliaryContext? { browser?.makeAuxiliaryContext() }

    func tab(_ tab: BrowserTab, changed change: BrowserTab.Change) {
        browser?.tabsChanged()
        guard tabs[tab.id] === tab else { return }
        if change == .icon || (change == .history && tab.icon != nil),
            let url = tab.current, tab.page == nil, icons[url] !== tab.icon
        {
            icons[url] = tab.icon
            for window in browser?.windows ?? [self] {
                window.bookmarks.bar.refreshIcons()
                window.bookmarks.panel.refreshIcons(for: url)
                for case let page as StartPage in window.internalViews.values { page.refreshIcons() }
            }
        }
        if change == .title || change == .load || change == .audio || change == .icon
            || change == .permissions || change == .page
        {
            refreshStrip()
        }
        if change == .load { developer.network.updateRecording(for: tab) }
        if change == .page { showContent(of: tab) }
        if change == .fullscreen, tab === shown { updateFullscreenPresentation() }
        if change == .title || change == .history { browser?.windowSession.record(self) }
        if tab === shown || tab === companion,
            change == .title || change == .load || change == .history || change == .page
                || change == .fullscreen
        {
            refreshPanes()
        }
        if tab === shown, change == .history { dismissFindBar() }
        guard tab === shown else { return }
        // A navigation or an internal page takes away the page under a hovered link's address.
        if change == .load || change == .history || change == .page { linkStatus.hide() }
        switch change {
        case .title, .load:
            window?.title = tab.title
            if change == .load { refreshControls() }
        case .address:
            address.text = tab.addressText
        case .focus: applyFocus(of: tab)
        case .history: refreshControls()
        case .console: developer.follow(tab)
        case .page:
            refreshPermissionControls()
            developer.followNetwork(of: tab)
        case .network: developer.followNetwork(of: tab)
        case .permissions: permissionsChanged(in: tab)
        case .audio, .icon, .fullscreen: break
        }
    }

    func tab(_ tab: BrowserTab, opensTabFor url: URL, from source: URL, selected: Bool, withOpener: Bool) {
        openTab(beside: tab, selected: selected, showing: nil).open(
            url,
            from: source,
            copyingSessionFrom: withOpener ? tab : nil
        )
    }

    func tabRejectedInput(_ tab: BrowserTab) {
        if tab === shown { onRejectedInput() }
    }

    // MARK: - Window and field

    func closeTerminalSessions() {
        for case let page as TerminalPage in internalViews.values {
            page.close()
        }
        for tab in tabs.values {
            tab.stopTerminal()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let leftoverPickerObservation {
            NotificationCenter.default.removeObserver(leftoverPickerObservation)
        }
        browser?.windowSession.windowWillClose(self)
        let closing = tabs.values
        tabs = [:]
        strip = TabStrip()
        shown = nil
        companion = nil
        closeTerminalSessions()
        internalViews = [:]
        fileViews = [:]
        settingsObservation?.cancel()
        developer.close()
        bookmarks.close()
        downloadsPanel.panel.dismiss()
        permissionPanel.close()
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

    func windowDidChangeOcclusionState(_ notification: Notification) {
        occlusionState = window?.occlusionState ?? []
    }

    func updateDocumentVisibility() {
        let visible = occlusionState.contains(.visible) && !NSApp.isHidden
        shown?.viewport.setDocumentHidden(!visible)
        companion?.viewport.setDocumentHidden(!visible)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let shown, shown.page == nil, shown.folder == nil { shown.viewport.windowDidBecomeKey() }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        let changedByPage = changingPageFullscreen
        changingPageFullscreen = false
        refreshFullscreenViewport()
        if changedByPage { updateFullscreenPresentation() }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        let changedByPage = changingPageFullscreen
        changingPageFullscreen = false
        if changedByPage {
            refreshFullscreenViewport()
            updateFullscreenPresentation()
            return
        }
        guard shown?.isFullscreen == true else { return }
        pageOwnsNativeFullscreen = false
        chrome?.pageFullscreen = false
        refreshFullscreenViewport()
        shown?.viewport.exitFullscreenFromShell()
    }

    /// Native fullscreen transitions temporarily resize AppKit's content
    /// hierarchy. Re-layout after its settled callbacks so the web viewport
    /// receives the final nonzero bounds rather than retaining transition
    /// geometry.
    private func refreshFullscreenViewport() {
        chrome?.needsLayout = true
        chrome?.layoutSubtreeIfNeeded()
        transitioningViewport?.changingFullscreen = false
        transitioningViewport = nil
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        changingPageFullscreen = false
        pageOwnsNativeFullscreen = false
        refreshFullscreenViewport()
        if shown?.isFullscreen == true { shown?.viewport.exitFullscreenFromShell() }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        changingPageFullscreen = false
        refreshFullscreenViewport()
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        WindowChrome.fullScreenOptions
    }

    /// Keep a page's fullscreen session scoped to its selected tab. A browser
    /// fullscreen session that predates the request remains under user control.
    private func updateFullscreenPresentation() {
        let active = shown?.isFullscreen == true && shown?.page == nil && shown?.folder == nil
        chrome?.pageFullscreen = active
        if active { linkStatus.hide() }
        guard let window else { return }
        if active {
            guard !window.styleMask.contains(.fullScreen), !changingPageFullscreen else { return }
            pageOwnsNativeFullscreen = true
        } else {
            guard pageOwnsNativeFullscreen, window.styleMask.contains(.fullScreen), !changingPageFullscreen
            else {
                if !window.styleMask.contains(.fullScreen) { pageOwnsNativeFullscreen = false }
                return
            }
            pageOwnsNativeFullscreen = false
        }
        changingPageFullscreen = true
        transitioningViewport = shown?.viewport
        transitioningViewport?.changingFullscreen = true
        window.toggleFullScreen(nil)
    }

    /// Tab past the toolbar enters the selected page at its first or last control.
    private func moveFocusIntoPage(_ direction: KeyboardNavigation.FocusDirection) -> Bool {
        if let shown, let view = internalViews[shown.id] ?? fileViews[shown.id],
            let first = view.nextValidKeyView,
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
}
