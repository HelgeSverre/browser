import AppKit
import Interface
import Profile
import Testing
import Workspace

@testable import Browser

/// The shell views, each with what automation sees of the view itself.
enum ShellView: String, CaseIterable, Sendable {
    case tabStrip, toolbar, bookmarksBar, bookmarksPanel, startPage, settingsPage

    var expected: Seen {
        switch self {
        case .tabStrip: Seen(identifier: "tab-strip", role: .tabGroup, label: "Tabs")
        case .toolbar: Seen(identifier: "toolbar", role: .toolbar, label: "Toolbar")
        case .bookmarksBar: Seen(identifier: "bookmarks-bar", role: .group, label: "Bookmarks")
        case .bookmarksPanel: Seen(identifier: "bookmarks-panel", role: .group, label: "Bookmarks")
        case .startPage: Seen(identifier: "start-page", role: .group, label: "New Tab")
        case .settingsPage: Seen(identifier: "settings-page", role: .group, label: "Settings")
        }
    }

    /// Whether the view is a page, met in the window's page area rather than in the window.
    var isPage: Bool { self == .startPage || self == .settingsPage }
}

/// What a window can have open, each a state the window-wide check walks.
enum WindowState: Hashable, Sendable, CaseIterable, CustomTestStringConvertible {
    /// Pinned, loose, grouped and collapsed tabs, the bar and a start page with a favorite and groups.
    case tabs
    /// A folder's list from the bar, and an empty folder's list opened inside it.
    case folderLists
    /// More bookmarks than the bar shows, with the rest open in their list.
    case overflow
    /// A profile with nothing in it: the bar's hint and the start page's empty state.
    case emptyProfile
    /// The side panel, with a folder open.
    case panel
    case emptyPanel
    case suggestions
    case downloads
    case find
    case tabSearch
    /// A tab's menu, opened without a pointer, with its submenu open.
    case tabMenu
    case groupMenu
    case bookmarkMenu
    case windowMenu
    case groupEditor
    case bookmarkEditor
    case tooltip
    case dragPreview
    /// The address of a hovered link over a web page.
    case linkStatus
    case scrollingPage
    /// The developer panel on the Console, over a web page.
    case console
    /// The developer panel on the Network tool, over a web page with requests.
    case network
    /// The same with nothing recorded.
    case networkEmpty
    /// The pane about a selected request, on one of its tabs.
    case networkDetail(NetworkDetail.Tab)
    case settings(InternalPage.SettingsSection)

    static var allCases: [WindowState] {
        [
            .tabs, .folderLists, .overflow, .emptyProfile, .panel, .emptyPanel, .suggestions, .downloads,
            .find, .tabSearch,
            .tabMenu, .groupMenu, .bookmarkMenu, .windowMenu, .groupEditor, .bookmarkEditor, .tooltip,
            .dragPreview, .linkStatus, .scrollingPage, .console, .network, .networkEmpty,
        ] + NetworkDetail.Tab.allCases.map(WindowState.networkDetail)
            + InternalPage.SettingsSection.allCases.map(WindowState.settings)
    }

    var testDescription: String {
        if case .settings(let section) = self { return "settings \(section.rawValue)" }
        if case .networkDetail(let tab) = self { return "network \(tab.title)" }
        return "\(self)"
    }
}

/// The accessibility tree of whole windows, in the same series as the other AppKit cases.
extension ViewportTests {
    /// A window with something in each of its views: a pinned tab, a loose one on the start page,
    /// two in an expanded group and one in a collapsed group; links and folders on the bar and under
    /// the other root, an empty folder among them; a favorite.
    private func populatedWindow(in browser: Browser) async throws -> BrowserWindow {
        try browser.profile.bookmarks.update { tree in
            try tree.add(try link("Alpha", "/start"), to: tree.bar, at: nil)
            let reading = Bookmark(folder: "Reading")
            try tree.add(reading, to: tree.bar, at: nil)
            try tree.add(try link("Gamma", "/next"), to: reading.id, at: nil)
            try tree.add(Bookmark(folder: "Work"), to: reading.id, at: nil)
            try tree.add(try link("Beta", "/control"), to: tree.other, at: nil)
        }
        let pinned = browser.openTab()
        let window = try #require(pinned.host as? BrowserWindow)
        pinned.addressText = "https://example.test/start"
        pinned.go()
        await pinned.loading?.value
        window.pinToFavorites(nil)
        window.run(.pin, on: pinned)
        let loose = window.openTab(beside: pinned)
        let grouped = window.openTab(beside: loose, selected: false)
        let alsoGrouped = window.openTab(beside: grouped, selected: false)
        let collapsed = window.openTab(beside: alsoGrouped, selected: false)
        try #require(window.groupTabs([grouped.id, alsoGrouped.id], name: "Reading", color: .green) != nil)
        let work = try #require(window.groupTabs([collapsed.id], name: "Work", color: .blue))
        #expect(window.toggleGroup(work))
        window.select(loose)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// Presses the item with a title in the open level of a kit menu, as assistive technology does.
    private func press(_ title: String, inLevel depth: Int, of menu: PopupMenu) throws {
        let list = try #require(children(of: menu.levels[depth].panel.surface).first)
        let item = try #require(
            children(of: list).first { seen($0).label == title } as? NSAccessibilityProtocol
        )
        #expect(item.accessibilityPerformPress())
    }

    /// Opens what `state` has open, in a window of its own, and returns that window.
    private func open(_ state: WindowState, in browser: Browser) async throws -> BrowserWindow {
        switch state {
        case .emptyProfile:
            return try #require(browser.openTab().host as? BrowserWindow)
        case .emptyPanel:
            browser.profile.settings.update { $0.bookmarksPosition = .side }
            return try #require(browser.openTab().host as? BrowserWindow)
        case .overflow:
            let window = try #require(browser.openTab().host as? BrowserWindow)
            let bar = window.bookmarks.bar
            // However wide the window is, the bar runs out of room.
            var count = 0
            while bar.overflow.isHidden, count < 400 {
                try browser.profile.bookmarks.update { tree in
                    for _ in 0..<20 {
                        count += 1
                        let url = try #require(URL(string: "https://example.test/page\(count)"))
                        try tree.add(Bookmark(title: "Bookmark \(count)", url: url), to: tree.bar, at: nil)
                    }
                }
            }
            #expect(bar.overflow.accessibilityPerformPress())
            return window
        default:
            break
        }
        let window = try await populatedWindow(in: browser)
        let strip = window.tabStrip
        let bookmarks = window.bookmarks
        let tree = browser.profile.bookmarks.value
        let alpha = try #require(tree.children(of: tree.bar).first?.id)
        let readingGroup = try #require(window.strip.groups.first?.id)
        let selected = try #require(window.selectedTab?.id)
        switch state {
        case .tabs, .emptyProfile, .emptyPanel, .overflow:
            break
        case .folderLists:
            browser.profile.settings.update { $0.bookmarksPosition = .top }
            let folder = try #require(bookmarks.bar.visibleItems.first { $0.title == "Reading" })
            #expect(folder.accessibilityPerformShowMenu())
            let level = try #require(bookmarks.bar.folders.levels.first)
            let row = try #require(children(of: level.list).first { seen($0).label == "Work" })
            #expect((row as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
            let menus = bookmarks.bar.folders.levels.map(\.panel.window)
            #expect(menus.map { $0.accessibilityTitle() } == ["Reading", "Work"])
            #expect(menus.allSatisfy { $0.accessibilityRole() == .menu && $0.accessibilitySubrole() == nil })
        case .panel:
            browser.profile.settings.update { $0.bookmarksPosition = .side }
            let row = try #require(
                children(of: bookmarks.panel.tree).first { seen($0).label == "Reading" }
                    as? NSAccessibilityProtocol
            )
            #expect(row.accessibilityPerformPress())
        case .suggestions:
            try typeAddress("example", in: window)
            #expect(window.address.suggestions.isOpen)
        case .downloads:
            window.showDownloads(nil)
            #expect(window.downloadsPanel.panel.isShown)
        case .find:
            let pinned = try #require(window.tabs.values.first { window.strip.isPinned($0.id) })
            window.select(pinned)
            window.findInPage(nil)
            #expect(window.chrome?.findBar != nil)
        case .tabSearch:
            window.searchTabs(nil)
        case .tabMenu:
            let tab = try #require(strip.item(for: selected))
            #expect(tab.accessibilityPerformShowMenu())
            let menu = try await openedMenu()
            try press("Add to Group", inLevel: 0, of: menu)
            #expect(menu.levels.count == 2)
        case .groupMenu:
            let group = try #require(children(of: strip).first { seen($0).identifier == "tab-group-1" })
            #expect((group as? NSAccessibilityProtocol)?.accessibilityPerformShowMenu() == true)
            let menu = try await openedMenu()
            try press("Colour", inLevel: 0, of: menu)
        case .bookmarkMenu:
            browser.profile.settings.update { $0.bookmarksPosition = .top }
            let item = try #require(bookmarks.bar.item(for: alpha))
            KitMenu.popUp(bookmarks.menu(for: alpha), named: .bookmark, at: .zero, in: item)
            try press("Move to", inLevel: 0, of: await openedMenu())
        case .windowMenu:
            #expect(window.toolbar.more.accessibilityPerformPress())
        case .groupEditor:
            window.editGroup(readingGroup)
        case .bookmarkEditor:
            bookmarks.edit(alpha)
        case .tooltip:
            let reload = window.toolbar.reload
            Tooltip.shared.show(try #require(reload.help), shortcut: reload.shortcut, relativeTo: reload)
        case .dragPreview:
            let item = try #require(strip.item(for: selected))
            let frame = try #require(window.window?.frame)
            browser.tabTransfer.preview.show(
                item,
                frame: CGRect(
                    x: frame.midX,
                    y: frame.midY,
                    width: item.frame.width,
                    height: item.frame.height
                ),
                over: window.window
            )
        case .linkStatus, .scrollingPage:
            let web = window.openTab()
            web.addressText = state == .linkStatus ? "https://example.test/links" : "https://example.test/tab"
            web.go()
            await web.loading?.value
            await web.viewport.drawing?.value
            if state == .scrollingPage {
                web.viewport.scroll(by: 100)
                await web.viewport.drawing?.value
                let scroller = web.viewport.scroller
                #expect(!scroller.isHidden)
                #expect(scroller.doubleValue > 0 && scroller.doubleValue < 1)
                #expect((scroller.accessibilityValue() as? NSNumber)?.doubleValue == scroller.doubleValue)
                let before = scroller.doubleValue
                #expect(scroller.accessibilityPerformIncrement())
                await web.viewport.drawing?.value
                #expect(scroller.doubleValue > before)
                #expect(scroller.accessibilityPerformDecrement())
                await web.viewport.drawing?.value
                #expect(scroller.doubleValue == before)
                break
            }
            let link = try #require(web.viewport.frameData?.links.first)
            web.viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: web.viewport, at: link.rect))
            #expect(window.linkStatus.phase == .shown)
        case .console:
            let web = window.openTab()
            web.addressText = "https://example.test/links"
            web.go()
            await web.loading?.value
            window.toggleConsole(nil)
            let panel = window.developer.view
            #expect(panel.tool == .console && panel.superview != nil)
        case .network, .networkEmpty, .networkDetail:
            let web = window.openTab()
            web.addressText = "https://example.test/links"
            web.go()
            await web.loading?.value
            let network = FakeNetwork()
            let requests = network.loadSamplePage()
            web.networkFeed = network.feed()
            window.toggleConsole(nil)
            let panel = window.developer.view
            panel.tools.select(DeveloperPanelView.Tool.network.rawValue)
            #expect(panel.tool == .network && panel.superview != nil)
            if state == .networkEmpty { window.developer.clear() }
            if case .networkDetail(let tab) = state {
                panel.network.table.select(AnyHashable(requests[3]))
                panel.network.detail.tabs.select(tab.rawValue)
                #expect(!panel.network.detail.isHidden && panel.network.detail.tab == tab)
            }
        case .settings(let section):
            window.showSettings()
            try #require(window.selectedTab).show(.settings(section))
        }
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// What assistive technology meets in a window and in the panels open over it, each with the
    /// element it was met under. The system's own window buttons are left out: they are found by
    /// their subroles, and AppKit names them.
    private func elementsMet(in window: NSWindow) -> [(element: NSObject, parent: NSObject)] {
        let systemButtons: Set<NSAccessibility.Subrole> = [
            .closeButton, .minimizeButton, .zoomButton, .fullScreenButton,
        ]
        func walk(_ parent: NSObject) -> [(element: NSObject, parent: NSObject)] {
            children(of: parent).flatMap { child -> [(element: NSObject, parent: NSObject)] in
                let subrole = (child as? NSAccessibilityProtocol)?.accessibilitySubrole()
                if let subrole, systemButtons.contains(subrole) { return [] }
                return [(child, parent)] + walk(child)
            }
        }
        let panels = (window.childWindows ?? []).filter(\.isVisible)
        return walk(window) + panels.flatMap(elementsMet)
    }

    /// The faults automation and assistive technology would meet in a window, one line each.
    private func faults(in window: NSWindow, besides decoration: [NSObject] = []) -> [String] {
        let pressable: Set<NSAccessibility.Role> = [
            .button, .menuButton, .radioButton, .checkBox, .menuItem, .popUpButton, .row, .cell,
        ]
        var faults: [String] = []
        func checkPanels(over parent: NSWindow) {
            for child in parent.childWindows ?? [] where child.isVisible && child.isAccessibilityElement() {
                if child.accessibilitySubrole() == .systemDialog
                    || child.accessibilityTitle()?.isEmpty != false
                {
                    faults.append("Unnamed or misclassified panel: \(child)")
                }
                checkPanels(over: child)
            }
        }
        checkPanels(over: window)
        let met = elementsMet(in: window)
        for (object, parent) in met {
            guard let element = object as? NSObject & NSAccessibilityProtocol else {
                faults.append("\(object) is no accessibility element")
                continue
            }
            let shown = seen(element)
            // A static text is named by the text it holds.
            let name = [
                element.accessibilityLabel(), element.accessibilityTitle(),
                shown.role == .staticText ? element.accessibilityValue().map { "\($0)" } : nil,
            ]
            if shown.role == nil { faults.append("\(shown): no role") }
            if !name.contains(where: { $0?.isEmpty == false }) { faults.append("\(shown): no name") }
            if shown.identifier.isEmpty { faults.append("\(shown): no identifier") }
            let reported = element.accessibilityParent().flatMap { NSAccessibility.unignoredAncestor(of: $0) }
            if reported as? NSObject !== parent { faults.append("\(shown): not a child of \(seen(parent))") }
            // An element that says it is disabled must also refuse a press.
            if let role = shown.role, pressable.contains(role), !element.isAccessibilityEnabled(),
                element.accessibilityPerformPress()
            {
                faults.append("\(shown): reads as disabled but takes a press")
            }
            if decoration.contains(where: { $0 === object }) || object is DotGridView
                || object is BookmarkDropIndicator || object is Separator || object is GroupLine
                || object is StatusPill
            {
                faults.append("\(shown): decoration in the tree")
            }
        }
        let names = met.map { seen($0.element).identifier }.filter { !$0.isEmpty }
        let repeated = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys
        faults += repeated.sorted().map { "\($0): used more than once" }
        return faults
    }

    @Test(arguments: ShellView.allCases)
    func eachShellViewIsANamedPartOfTheWindowWithEveryElementInItNamed(view: ShellView) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let window = try await populatedWindow(in: browser)
        let shown: NSView
        switch view {
        case .tabStrip: shown = window.tabStrip
        case .toolbar: shown = window.toolbar
        case .bookmarksBar:
            browser.profile.settings.update { $0.bookmarksPosition = .top }
            shown = window.bookmarks.bar
        case .bookmarksPanel:
            browser.profile.settings.update { $0.bookmarksPosition = .side }
            shown = window.bookmarks.panel
        case .startPage: shown = window.content(of: try #require(window.selectedTab))
        case .settingsPage:
            window.showSettings()
            shown = window.content(of: try #require(window.selectedTab))
        }
        let host = try #require(window.window)
        host.contentView?.layoutSubtreeIfNeeded()

        #expect(seen(shown) == view.expected)
        // It is met in the window, or in the window's page area when it is a page.
        let container = try #require(descendants(of: host).first { seen($0).identifier == "page-container" })
        let parent = shown.accessibilityParent().flatMap { NSAccessibility.unignoredAncestor(of: $0) }
        #expect(parent as? NSObject === (view.isPage ? container : host))
        #expect(children(of: view.isPage ? container : host).contains { $0 === shown })
        // Every element in it has a role and a name.
        let elements = descendants(of: shown)
        #expect(!elements.isEmpty)
        for element in elements {
            let item = element as? NSAccessibilityProtocol
            let name = item?.accessibilityLabel() ?? item?.accessibilityTitle() ?? ""
            let text = item?.accessibilityRole() == .staticText ? item?.accessibilityValue() as? String : nil
            #expect(item?.accessibilityRole() != nil, "\(seen(element))")
            #expect(!name.isEmpty || text?.isEmpty == false, "\(seen(element))")
        }
    }

    @Test(arguments: WindowState.allCases)
    func everyElementAWindowShowsIsNamedOnceEnabledAsItActsAndFreeOfDecoration(state: WindowState)
        async throws
    {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer {
            KitMenu.dismiss()
            Tooltip.shared.hide()
            browser.tabTransfer.preview.hide()
        }
        let window = try await open(state, in: browser)
        let host = try #require(window.window)
        // The picture of a dragged tab is decoration, however much it looks like a tab.
        let preview = browser.tabTransfer.preview
        #expect(preview.isShown == (state == .dragPreview))
        #expect(faults(in: host, besides: [preview.item]) == [])
        #expect(elementsMet(in: host).count > 10)
    }
}
