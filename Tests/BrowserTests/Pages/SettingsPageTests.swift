import AppKit
import Carbon.HIToolbox
import ConformanceSupport
import Interface
import Networking
import Profile
import Synchronization
import Testing

@testable import Browser

/// The settings page, in the same series as the other AppKit cases.
extension ViewportTests {

    /// A settings page on `store` at a window's page size, in a window of its own with a theme root.
    private func hostedPage(
        _ section: InternalPage.SettingsSection,
        settings store: Store<Settings>,
        permissions: Store<SitePermissions> = UserProfile().permissions,
        credentials: any CredentialStoreBackend = UserProfile().credentials,
        adBlocker: AdBlocker = AdBlocker(
            profile: UserProfile(),
            catalogue: [
                CatalogueList("first", "First", "Ads", "https://lists.example/first.txt"),
                CatalogueList(
                    "second",
                    "Second",
                    "Trackers",
                    "https://lists.example/second.txt",
                    isOnByDefault: false
                ),
            ]
        ),
        links: LinkHandler = LinkHandler(opens: { _ in false }, request: { _ in }, isAvailable: true),
        width: CGFloat = 1280,
        show: @escaping @MainActor (InternalPage) -> Void = { _ in }
    ) throws -> (page: SettingsPage, window: NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 817),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let root = ThemeBridge.installRoot(in: window)
        let history = HistoryController(store: UserProfile().history)
        history.store.record(url: URL(string: "https://example.test/")!, title: "Page")
        let made = InternalPageView.make(
            .settings(section),
            settings: store,
            permissions: permissions,
            credentials: credentials,
            history: history,
            adBlocker: adBlocker,
            show: show
        )
        let page = try #require(made as? SettingsPage)
        page.linkHandler = links
        page.frame = root.bounds
        root.addSubview(page)
        root.layoutSubtreeIfNeeded()
        return (page, window)
    }

    /// The settings page for the tab's current section, put in its window's page area the way the
    /// window puts an internal page there, and showing other sections through the tab.
    private func installedPage(for tab: BrowserTab, settings store: Store<Settings>) throws -> SettingsPage {
        let window = try #require(tab.host as? BrowserWindow)
        let page = try #require(tab.page)
        let made = InternalPageView.make(
            page,
            settings: store,
            permissions: UserProfile().permissions,
            credentials: UserProfile().credentials,
            history: window.history,
            adBlocker: window.adBlocker
        ) { [weak tab] in
            tab?.show($0)
        }
        let view = try #require(made as? SettingsPage)
        let container = try #require(window.content(of: tab).superview as? PageContainer)
        container.add(view, for: tab.id)
        view.isHidden = false
        container.layoutSubtreeIfNeeded()
        return view
    }

    // MARK: The tree automation reads

    /// The element automation finds by `id` below `root`.
    private func element(_ id: String, in root: NSObject) throws -> NSObject {
        func search(_ element: NSObject) -> NSObject? {
            identifier(element) == id ? element : children(of: element).lazy.compactMap(search).first
        }
        return try #require(search(root), "No element \(id)")
    }

    private func press(_ id: String, in root: NSObject) throws {
        let target = try #require(try element(id, in: root) as? NSAccessibilityProtocol)
        #expect(target.accessibilityPerformPress(), "Pressing \(id)")
    }

    private func value(_ id: String, in root: NSObject) throws -> String {
        let target = try #require(try element(id, in: root) as? NSAccessibilityProtocol)
        return target.accessibilityValue().map { "\($0)" } ?? ""
    }

    /// One line per element below `element`: role and subrole, identifier, label and value, indented
    /// by depth.
    private func outline(of element: NSObject, depth: Int = 0) -> [String] {
        children(of: element).flatMap { child -> [String] in
            guard let child = child as? NSObject & NSAccessibilityProtocol else { return [] }
            let role = (child.accessibilityRole()?.rawValue ?? "?").replacingOccurrences(of: "AX", with: "")
            let subrole = child.accessibilitySubrole().map {
                "/" + $0.rawValue.replacingOccurrences(of: "AX", with: "")
            }
            let parts: [String] = [
                role + (subrole ?? ""),
                child.accessibilityIdentifier() ?? "",
                child.accessibilityLabel().map { "'\($0)'" } ?? "",
                child.accessibilityValue().map { "= \($0)" } ?? "",
            ]
            let line =
                String(repeating: "  ", count: depth) + parts.filter { !$0.isEmpty }.joined(separator: " ")
            return [line] + outline(of: child, depth: depth + 1)
        }
    }

    private func arrow(_ key: Int) throws -> NSEvent {
        let character: Int =
            switch key {
            case kVK_UpArrow: NSUpArrowFunctionKey
            case kVK_DownArrow: NSDownArrowFunctionKey
            case kVK_LeftArrow: NSLeftArrowFunctionKey
            default: NSRightArrowFunctionKey
            }
        let text = String(try #require(UnicodeScalar(character)))
        return try keyEvent(text, code: key, modifiers: .function, in: nil)
    }

    // MARK: Tests

    @Test func eachControlWritesTheSettingItShows() throws {
        let store = UserProfile().settings
        let appearance = try hostedPage(.appearance, settings: store)
        for (segment, mode) in [(1, Settings.ColorMode.dark), (0, .light), (2, .system)] {
            try press("setting-color-mode.\(segment)", in: appearance.page)
            #expect(store.value.colorMode == mode)
        }
        for accent in Settings.Accent.allCases.reversed() {
            try press("setting-accent.\(accent.rawValue)", in: appearance.page)
            #expect(store.value.accent == accent)
        }

        let tabs = try hostedPage(.tabs, settings: store)
        try press("setting-compact-tabs", in: tabs.page)
        #expect(store.value.compactTabs)
        try press("setting-group-labels", in: tabs.page)
        #expect(!store.value.showsGroupLabels)
        let newTab = try #require(try element("setting-new-tab-group", in: tabs.page) as? Dropdown)
        #expect(newTab.options == ["In the same group", "At the end of the strip"])
        newTab.choose(1)
        #expect(!store.value.newTabOpensInSameGroup)
        newTab.choose(0)
        #expect(store.value.newTabOpensInSameGroup)

        let bookmarks = try hostedPage(.bookmarks, settings: store)
        let position = try #require(
            try element("setting-bookmarks-position", in: bookmarks.page) as? Dropdown
        )
        #expect(position.options == ["Top", "Side panel", "Bottom", "Hidden"])
        for (index, place) in [(1, Settings.BookmarksPosition.side), (2, .bottom), (3, .hidden), (0, .top)] {
            position.choose(index)
            #expect(store.value.bookmarksPosition == place)
        }
        try press("setting-full-address", in: bookmarks.page)
        #expect(!store.value.showsFullAddress)
        // The page writes only what the user changed.
        #expect(
            store.value.searchTemplate == Settings.defaultSearchTemplate
                && store.value.sidePanelWidth == Settings().sidePanelWidth
        )
    }

    @Test func downloadFolderRejectsMissingPathsAndCanBeReset() throws {
        let store = UserProfile().settings
        let (page, window) = try hostedPage(.downloads, settings: store)
        let field = try #require(page.controls.first?.superview as? TextField)
        let folder = FileManager.default.temporaryDirectory
        field.text = folder.path
        #expect(field.onCommand?(.commit) == true)
        #expect(store.value.downloadDirectory.path == folder.path)
        field.text = folder.appending(path: UUID().uuidString).path
        #expect(field.onCommand?(.commit) == true)
        #expect(field.invalidMessage != nil)
        #expect(store.value.downloadDirectory.path == folder.path)
        field.text = ""
        #expect(field.onCommand?(.commit) == true)
        #expect(field.invalidMessage == nil)
        #expect(store.value.downloadFolder == nil)
        #expect(try value("setting-download-folder", in: page) == URL.downloadsDirectory.path)
        withExtendedLifetime(window) {}
    }

    @Test func aChangeMadeElsewhereMovesEveryControlWithoutWritingBack() throws {
        let store = UserProfile().settings
        let pages = try InternalPage.SettingsSection.allCases.map { try hostedPage($0, settings: store).page }
        // A second settings tab on the same section.
        let twin = try hostedPage(.appearance, settings: store)
        var changes = 0
        let counting = store.observe { _, _ in changes += 1 }
        defer { counting.cancel() }

        store.update {
            $0.colorMode = .dark
            $0.accent = .teal
            $0.compactTabs = true
            $0.showsGroupLabels = false
            $0.newTabOpensInSameGroup = false
            $0.bookmarksPosition = .bottom
            $0.showsFullAddress = false
            $0.searchTemplate = "https://search.example/?q=%s"
        }
        #expect(changes == 1)
        #expect(try value("setting-color-mode", in: pages[0]) == "Dark")
        #expect(try value("setting-color-mode.1", in: pages[0]) == "1")
        #expect(try value("setting-accent", in: pages[0]) == "Teal")
        #expect(try value("setting-accent.teal", in: twin.page) == "1")
        #expect(try value("setting-compact-tabs", in: pages[1]) == "1")
        #expect(try value("setting-group-labels", in: pages[1]) == "0")
        #expect(try value("setting-new-tab-group", in: pages[1]) == "At the end of the strip")
        #expect(try value("setting-bookmarks-position", in: pages[2]) == "Bottom")
        #expect(try value("setting-full-address", in: pages[2]) == "0")
        #expect(try value("setting-search-address", in: pages[3]) == "https://search.example/?q=%s")

        // A control on one page moves the same control on the other, with one change to the store.
        try press("setting-color-mode.0", in: twin.page)
        #expect(changes == 2)
        #expect(store.value.colorMode == .light)
        #expect(try value("setting-color-mode", in: pages[0]) == "Light")
    }

    @Test func aSidePositionChosenElsewhereShowsInTheControlWithoutRewritingTheStore() throws {
        let store = UserProfile().settings
        store.update { $0.bookmarksPosition = .side }
        var changes = 0
        let counting = store.observe { _, _ in changes += 1 }
        defer { counting.cancel() }

        let (page, window) = try hostedPage(.bookmarks, settings: store)
        let position = try #require(try element("setting-bookmarks-position", in: page) as? Dropdown)
        #expect(position.accessibilityValue() as? String == "Side panel")
        #expect(store.value.bookmarksPosition == .side)
        #expect(changes == 0)

        // The toolbar toggle writes the same setting, and the control follows it.
        store.update { $0.bookmarksPosition = .bottom }
        #expect(position.selectedOption == "Bottom")
        position.choose(1)
        #expect(store.value.bookmarksPosition == .side)
        #expect(changes == 2)
        withExtendedLifetime(window) {}
    }

    @Test func choosingAColourModeOrAccentRestylesTheWindowAndThePageAtOnce() throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            NSApp.appearance = nil
        }
        let tab = browser.openTab()
        tab.show(.settings(.appearance))
        let window = try #require(tab.host as? BrowserWindow)
        let nsWindow = try #require(window.window)
        let page = try installedPage(for: tab, settings: browser.profile.settings)
        let item = try #require(page.navigation.items.first)
        #expect(nsWindow.makeFirstResponder(page.navigation))
        // Each pass draws only what a change marked for drawing, as the kit's own probes do.
        func draw() {
            page.displayIfNeeded()
            item.displayIfNeeded()
        }
        draw()

        for (segment, scheme) in [(1, Scheme.dark), (0, .light)] {
            try press("setting-color-mode.\(segment)", in: page)
            #expect(NSApp.appearance?.name == scheme.appearance.name)
            draw()
            let theme = Theme.resolve(scheme: scheme, accent: .blue)
            #expect(page.interfaceTheme == theme)
            #expect(page.layer?.backgroundColor == SettingsPageStyle.background(theme).cgColor)
            #expect(item.applied?.fill == theme.palette.hover)
            #expect(item.applied?.glow == theme.palette.glow)
        }
        // The light page sits on the tile colour, as the kit draws a settings page.
        #expect(
            page.layer?.backgroundColor == Theme.resolve(scheme: .light, accent: .blue).palette.tile.cgColor
        )

        try press("setting-accent.green", in: page)
        #expect(ThemeBridge.root(of: nsWindow)?.accent == .green)
        draw()
        // The focused navigation glows in the new accent.
        #expect(page.interfaceTheme.accent == .green)
        #expect(item.applied?.glow == Theme.resolve(scheme: .light, accent: .green).palette.glow)
        #expect(try value("setting-accent", in: page) == "Green")
    }

    @Test func choosingASectionShowsItInTheTabWithItsAddressAndHistory() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        tab.show(.settings(.appearance))
        let appearance = try installedPage(for: tab, settings: browser.profile.settings)
        #expect(appearance.navigation.accessibilityValue() as? String == "Appearance")

        // The section already shown adds nothing to the history.
        try press("settings-nav-appearance", in: appearance)
        #expect(tab.page == .settings(.appearance))
        try press("settings-nav-tabs", in: appearance)
        #expect(tab.page == .settings(.tabs))
        #expect(tab.current == InternalPage.settings(.tabs).url)
        #expect(tab.addressText == "about:settings/tabs")
        #expect(window.address.text == "about:settings/tabs")
        #expect(tab.title == "Settings")

        // The page for the new section marks it, and the arrow keys step to its neighbours.
        let tabs = try installedPage(for: tab, settings: browser.profile.settings)
        #expect(try value("settings-nav", in: tabs) == "Tabs")
        #expect(tabs.navigation.items.filter(\.state.isSelected).map(\.section) == [.tabs])
        tabs.navigation.keyDown(with: try arrow(kVK_DownArrow))
        #expect(tab.page == .settings(.bookmarks))
        let bookmarks = try installedPage(for: tab, settings: browser.profile.settings)
        bookmarks.navigation.keyDown(with: try arrow(kVK_RightArrow))
        #expect(tab.page == .settings(.search))
        let search = try installedPage(for: tab, settings: browser.profile.settings)
        search.navigation.keyDown(with: try arrow(kVK_LeftArrow))
        #expect(tab.page == .settings(.bookmarks))

        var visited: [InternalPage?] = []
        while tab.canGoBack {
            tab.previous()
            visited.append(tab.page)
        }
        #expect(
            visited == [
                .settings(.search), .settings(.bookmarks), .settings(.tabs), .settings(.appearance), .start,
            ]
        )
    }

    @Test func theArrowKeysAskForTheNeighbouringSectionAndStopAtTheEnds() throws {
        let cases: [(InternalPage.SettingsSection, Int, InternalPage.SettingsSection?)] = [
            (.appearance, kVK_UpArrow, nil), (.appearance, kVK_LeftArrow, nil),
            (.appearance, kVK_DownArrow, .tabs), (.appearance, kVK_RightArrow, .tabs),
            (.tabs, kVK_UpArrow, .appearance), (.tabs, kVK_LeftArrow, .appearance),
            (.tabs, kVK_RightArrow, .bookmarks), (.bookmarks, kVK_DownArrow, .search),
            (.bookmarks, kVK_RightArrow, .search), (.search, kVK_UpArrow, .bookmarks),
            (.search, kVK_DownArrow, .privacy), (.privacy, kVK_UpArrow, .search),
            (.privacy, kVK_RightArrow, .adBlocker), (.adBlocker, kVK_UpArrow, .privacy),
            (.adBlocker, kVK_RightArrow, .history), (.history, kVK_UpArrow, .adBlocker),
            (.history, kVK_RightArrow, .downloads), (.downloads, kVK_LeftArrow, .history),
            (.downloads, kVK_RightArrow, .advanced), (.advanced, kVK_UpArrow, .downloads),
            (.advanced, kVK_RightArrow, nil), (.advanced, kVK_DownArrow, nil),
        ]
        for (section, key, next) in cases {
            var shown: [InternalPage] = []
            let (page, window) = try hostedPage(section, settings: UserProfile().settings) {
                shown.append($0)
            }
            page.navigation.keyDown(with: try arrow(key))
            #expect(shown == (next.map { [.settings($0)] } ?? []), "\(section) with key \(key)")
            withExtendedLifetime(window) {}
        }
    }

    @Test func aSettingChangedOnThePageSurvivesASecondBrowserOnTheSameProfile() throws {
        let directory = profileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try autoreleasepool {
            let first = makeBrowser(profile: UserProfile(location: .directory(directory)))
            let tab = first.openTab()
            tab.show(.settings(.tabs))
            let page = try installedPage(for: tab, settings: first.profile.settings)
            try press("setting-compact-tabs", in: page)
            try press("setting-group-labels", in: page)
            // Closing the last window saves the profile.
            for tab in first.tabs { tab.close() }
        }

        let second = makeBrowser(profile: UserProfile(location: .directory(directory)))
        defer { for tab in second.tabs { tab.close() } }
        #expect(second.profileProblem == nil)
        #expect(second.profile.settings.value.compactTabs)
        #expect(!second.profile.settings.value.showsGroupLabels)
        let tab = second.openTab()
        tab.show(.settings(.tabs))
        let page = try installedPage(for: tab, settings: second.profile.settings)
        #expect(try value("setting-compact-tabs", in: page) == "1")
        #expect(try value("setting-group-labels", in: page) == "0")
    }

    @Test func listsAndSitesAreChosenOnThePage() async throws {
        let adBlocker = AdBlocker(
            profile: UserProfile(),
            catalogue: [CatalogueList("first", "First", "Ads", "https://lists.example/first.txt")]
        )
        let (page, window) = try hostedPage(
            .adBlocker,
            settings: UserProfile().settings,
            adBlocker: adBlocker
        )
        try press("setting-filter-list-first", in: page)
        #expect(adBlocker.choices.value.lists == ["first": false])
        try press("setting-filter-list-first", in: page)
        #expect(adBlocker.choices.value.lists.isEmpty)
        try press("setting-ad-blocker", in: page)
        #expect(!adBlocker.choices.value.isEnabled)

        #expect(adBlocker.add("http://lists.example/own.txt") != nil)
        #expect(adBlocker.add("https://lists.example/first.txt") != nil)
        #expect(adBlocker.add("https://lists.example/own.txt") == nil)
        #expect(adBlocker.add("https://lists.example/own.txt") != nil)
        page.layoutSubtreeIfNeeded()
        let added = try #require(adBlocker.choices.value.addedLists.first)
        try press("setting-added-list-0", in: page)
        #expect(!adBlocker.isUsed(added))
        #expect(adBlocker.choices.value.addedLists == [added])
        try press("setting-added-list-0-remove", in: page)
        #expect(adBlocker.choices.value.addedLists.isEmpty)
        #expect(adBlocker.add(added.absoluteString) == nil)
        #expect(adBlocker.isUsed(added), "A list added again starts on")
        adBlocker.remove(added)

        adBlocker.setBlocks(false, on: "site.example")
        try press("setting-allowed-site-0", in: page)
        #expect(adBlocker.choices.value.allowedSites.isEmpty)

        page.editFilters = { rules, _, answer in answer(rules + "||own.example^") }
        try press("setting-my-filters", in: page)
        let help = { (row: String) in (try self.element(row, in: page) as? SettingsRow)?.help }
        await eventually { (try? help("setting-my-filters-row")) == "1 rule of your own." }
        #expect(try help("setting-my-filters-row") == "1 rule of your own.")
        #expect(await adBlocker.userRules == "||own.example^")
        withExtendedLifetime(window) {}
    }

    @Test func anAddedListTakesItsNameOnceItIsDownloaded() async throws {
        try await withLoopbackServer(reply: { _, _, _ in
            ("200 OK\r\nContent-Type: text/plain", "! Title: Example list\n||ads.example^")
        }) { server in
            let adBlocker = AdBlocker(profile: UserProfile(), catalogue: [])
            let (page, window) = try hostedPage(
                .adBlocker,
                settings: UserProfile().settings,
                adBlocker: adBlocker
            )
            #expect(adBlocker.add(server.absoluteString) == nil)
            let title = { (try? self.element("setting-added-list-0-row", in: page) as? SettingsRow)?.title }
            #expect(title() == server.absoluteString)
            adBlocker.start()
            await eventually { title() == "Example list" }
            #expect(title() == "Example list")
            withExtendedLifetime(window) {}
        }
    }

    @Test func aListShowsItsDownloadBesideItsSwitch() async throws {
        let busy = ("429 Too Many Requests\r\nContent-Type: text/plain", "Later")
        let reply = Mutex(busy)
        try await withLoopbackServer(reply: { _, _, _ in reply.withLock { $0 } }) { server in
            let adBlocker = AdBlocker(
                profile: UserProfile(),
                catalogue: [CatalogueList("first", "First", "Ads", server.absoluteString)]
            )
            let (page, window) = try hostedPage(
                .adBlocker,
                settings: UserProfile().settings,
                adBlocker: adBlocker
            )
            let row = try #require(try element("setting-filter-list-first-row", in: page) as? SettingsRow)
            adBlocker.start()
            await eventually { row.status?.mark == .failed }
            #expect(row.status == SettingsRowStatus("Not downloaded", mark: .failed))
            #expect(row.note?.hasPrefix("The server is busy. Trying again ") == true)

            reply.withLock { $0 = ("200 OK\r\nContent-Type: text/plain", "||ads.example^") }
            adBlocker.updateNow()
            await eventually { row.status == SettingsRowStatus("1 rule") }
            #expect(row.status == SettingsRowStatus("1 rule"))
            #expect(row.note == nil)

            reply.withLock { $0 = busy }
            adBlocker.updateNow()
            await eventually { row.status?.mark == .warning }
            #expect(row.status == SettingsRowStatus("1 rule", mark: .warning))
            #expect(
                row.note?.hasPrefix("Couldn’t update. The server is busy. Using the copy from ") == true
            )
            #expect(row.help == "Ads.")

            try press("setting-ad-blocker", in: page)
            #expect(row.status == nil)
            #expect(row.note == nil)
            withExtendedLifetime(window) {}
        }
    }

    @Test(arguments: InternalPage.SettingsSection.allCases)
    func assistiveTechnologyMeetsTheSectionsThenEachSettingUnderItsGroup(
        section: InternalPage.SettingsSection
    ) throws {
        let (page, window) = try hostedPage(section, settings: UserProfile().settings)
        let selected = InternalPage.SettingsSection.allCases.map { $0 == section ? 1 : 0 }
        let navigation = [
            "RadioGroup settings-nav 'Settings sections' = \(section.title)",
            "  RadioButton settings-nav-appearance 'Appearance' = \(selected[0])",
            "  RadioButton settings-nav-tabs 'Tabs' = \(selected[1])",
            "  RadioButton settings-nav-bookmarks 'Bookmarks' = \(selected[2])",
            "  RadioButton settings-nav-search 'Search' = \(selected[3])",
            "  RadioButton settings-nav-privacy 'Privacy' = \(selected[4])",
            "  RadioButton settings-nav-ad-blocker 'Adblocker' = \(selected[5])",
            "  RadioButton settings-nav-history 'History' = \(selected[6])",
            "  RadioButton settings-nav-downloads 'Downloads' = \(selected[7])",
            "  RadioButton settings-nav-advanced 'Advanced' = \(selected[8])",
            "ScrollArea settings-content '\(section.title)'",
            "  StaticText settings-title = \(section.title)",
        ]
        let content: [String] =
            switch section {
            case .appearance:
                [
                    "  StaticText settings-group-theme-heading 'Theme' = Theme",
                    "  Group settings-group-theme 'Theme'",
                    "    Group setting-color-mode-row 'Colour mode'",
                    "      RadioGroup setting-color-mode 'Colour mode' = Match system",
                    "        RadioButton setting-color-mode.0 'Light' = 0",
                    "        RadioButton setting-color-mode.1 'Dark' = 0",
                    "        RadioButton setting-color-mode.2 'Match system' = 1",
                    "    Group setting-accent-row 'Accent colour'",
                    "      RadioGroup setting-accent 'Accent colour' = Blue",
                ]
                    + Hue.allCases.map { hue in
                        let name = "\(hue)"
                        let value = hue == .blue ? 1 : 0
                        return "        RadioButton setting-accent.\(name) '\(name.capitalized)' = \(value)"
                    }
            case .tabs:
                [
                    "  StaticText settings-group-tab-strip-heading 'Tab strip' = Tab strip",
                    "  Group settings-group-tab-strip 'Tab strip'",
                    "    Group setting-compact-tabs-row 'Compact tabs'",
                    "      CheckBox/Switch setting-compact-tabs 'Compact tabs' = 0",
                    "  StaticText settings-group-tab-groups-heading 'Tab groups' = Tab groups",
                    "  Group settings-group-tab-groups 'Tab groups'",
                    "    Group setting-group-labels-row 'Show group labels'",
                    "      CheckBox/Switch setting-group-labels 'Show group labels' = 1",
                    "    Group setting-new-tab-group-row 'New tab opens'",
                    "      PopUpButton setting-new-tab-group 'New tab opens' = In the same group",
                ]
            case .downloads:
                [
                    "  StaticText settings-group-location-heading 'Location' = Location",
                    "  Group settings-group-location 'Location'",
                    "    Group setting-download-folder-row 'Download folder'",
                    "      TextField setting-download-folder 'Download folder' = \(URL.downloadsDirectory.path)",
                ]
            case .bookmarks:
                [
                    "  StaticText settings-group-toolbar-heading 'Toolbar' = Toolbar",
                    "  Group settings-group-toolbar 'Toolbar'",
                    "    Group setting-bookmarks-position-row 'Bookmarks position'",
                    "      PopUpButton setting-bookmarks-position 'Bookmarks position' = Hidden",
                    "    Group setting-full-address-row 'Show the full address'",
                    "      CheckBox/Switch setting-full-address 'Show the full address' = 1",
                ]
            case .search:
                [
                    "  StaticText settings-group-search-engine-heading 'Search engine' = Search engine",
                    "  Group settings-group-search-engine 'Search engine'",
                    "    Group setting-search-engine-row 'Search engine'",
                    "      PopUpButton setting-search-engine 'Search engine' = \(SearchPreset.defaults[0].name)",
                    "    Group setting-search-address-row 'Search address'",
                    "      TextField setting-search-address 'Search address' = \(Settings.defaultSearchTemplate)",
                ]
            case .privacy:
                [
                    "  StaticText settings-group-when-a-site-asks-heading 'When a site asks' = When a site asks",
                    "  Group settings-group-when-a-site-asks 'When a site asks'",
                    "    Group setting-permission-camera-row 'Camera'",
                    "      PopUpButton setting-permission-camera 'Camera' = Ask",
                    "    Group setting-permission-microphone-row 'Microphone'",
                    "      PopUpButton setting-permission-microphone 'Microphone' = Ask",
                    "    Group setting-permission-location-row 'Location'",
                    "      PopUpButton setting-permission-location 'Location' = Ask",
                    "    Group setting-permission-notifications-row 'Notifications'",
                    "      PopUpButton setting-permission-notifications 'Notifications' = Ask",
                    "    Group setting-permission-clipboard-read-row 'Clipboard'",
                    "      PopUpButton setting-permission-clipboard-read 'Clipboard' = Ask",
                    "    Group setting-permission-midi-row 'MIDI devices'",
                    "      PopUpButton setting-permission-midi 'MIDI devices' = Ask",
                    "    Group setting-permission-midi-sysex-row 'MIDI System Exclusive'",
                    "      PopUpButton setting-permission-midi-sysex 'MIDI System Exclusive' = Ask",
                    "  StaticText settings-group-remembered-sites-heading 'Remembered sites' = Remembered sites",
                    "  Group settings-group-remembered-sites 'Remembered sites'",
                    "    Group setting-remembered-none-row 'No remembered sites'",
                    "  StaticText settings-group-identity-heading 'Identity' = Identity",
                    "  Group settings-group-identity 'Identity'",
                    "    Group setting-user-agent-row 'User agent'",
                    "      PopUpButton setting-user-agent 'User agent' = Browser (default)",
                    "    Group setting-user-agent-text-row 'User agent text'",
                    "      TextField setting-user-agent-text 'User agent text' = \(UserAgentIdentity.browser.userAgent)",
                    "  StaticText settings-group-gemini-heading 'Gemini' = Gemini",
                    "  Group settings-group-gemini 'Gemini'",
                    "    Group setting-gemini-proxy-row 'Gemini proxy'",
                    "      TextField setting-gemini-proxy 'Gemini proxy' = ",
                    // The section is taller than the window.
                    "  ScrollBar settings-scroll-bar 'Vertical scroll bar' = 0",
                ]
            case .adBlocker:
                [
                    "  StaticText settings-group-blocking-heading 'Blocking' = Blocking",
                    "  Group settings-group-blocking 'Blocking'",
                    "    Group setting-ad-blocker-row 'Block ads and trackers'",
                    "      CheckBox/Switch setting-ad-blocker 'Block ads and trackers' = 1",
                    "    Group setting-ad-blocker-update-row 'Updates'",
                    "      Button setting-ad-blocker-update 'Update Now'",
                    "  StaticText settings-group-filter-lists-heading 'Filter lists' = Filter lists",
                    "  Group settings-group-filter-lists 'Filter lists'",
                    "    Group setting-filter-list-first-row 'First'",
                    "      CheckBox/Switch setting-filter-list-first 'First' = 1",
                    "    Group setting-filter-list-second-row 'Second'",
                    "      CheckBox/Switch setting-filter-list-second 'Second' = 0",
                    "    Group setting-add-filter-list-row 'Add a list'",
                    "      TextField setting-add-filter-list 'Add a list' = ",
                    "  StaticText settings-group-my-filters-heading 'My filters' = My filters",
                    "  Group settings-group-my-filters 'My filters'",
                    "    Group setting-my-filters-row 'Rules'",
                    "      Button setting-my-filters 'Edit…'",
                    "  StaticText settings-group-sites-where-ads-are-allowed-heading "
                        + "'Sites where ads are allowed' = Sites where ads are allowed",
                    "  Group settings-group-sites-where-ads-are-allowed 'Sites where ads are allowed'",
                    "    Group setting-allowed-site-none-row 'No sites'",
                ]
            case .history:
                [
                    "  StaticText settings-group-saved-visits-heading 'Saved visits' = Saved visits",
                    "  Group settings-group-saved-visits 'Saved visits'",
                    "    Group setting-clear-history-row 'Browsing history'",
                    "      Button setting-clear-history 'Clear History…'",
                ]
            case .advanced:
                [
                    "  StaticText settings-group-links-from-other-applications-heading "
                        + "'Links from other applications' = Links from other applications",
                    "  Group settings-group-links-from-other-applications 'Links from other applications'",
                    "    Group setting-default-gopher-row 'Gopher links'",
                    "      Button setting-default-gopher 'Set as Default…'",
                    "    Group setting-default-gemini-row 'Gemini links'",
                    "      Button setting-default-gemini 'Set as Default…'",
                    "    Group setting-default-ftp-row 'FTP and SFTP links'",
                    "      Button setting-default-ftp 'Set as Default…'",
                ]
            }
        #expect(outline(of: page) == navigation + content)

        // The navigation reports the shown section as its selection.
        let nav = try element("settings-nav", in: page)
        let selection = (nav as? NSAccessibilityProtocol)?.accessibilitySelectedChildren() ?? []
        #expect(selection.map { identifier($0 as? NSObject) } == ["settings-nav-" + section.rawValue])
        // Each row carries its help.
        let rows = page.controls.compactMap {
            sequence(first: $0, next: \.superview).lazy.compactMap { $0 as? SettingsRow }.first
        }
        #expect(rows.count == page.controls.count)
        for row in rows {
            #expect(row.accessibilityHelp()?.isEmpty == false, "Help for \(row.title)")
        }
        withExtendedLifetime(window) {}
    }

    @Test(arguments: InternalPage.SettingsSection.allCases)
    func tabMovesFromTheSectionsThroughEveryControlAndBack(section: InternalPage.SettingsSection) throws {
        let (page, window) = try hostedPage(section, settings: UserProfile().settings)
        // A window gives the page the keyboard by selecting the view that follows it.
        let first = try #require(page.nextValidKeyView)
        #expect(first === page.navigation)
        #expect(window.makeFirstResponder(first))
        #expect(
            page.navigation.items.map { $0.state.isFocused && $0.state.isSelected }
                == InternalPage.SettingsSection.allCases.map { $0 == section }
        )

        // A text field being edited hands the keyboard to the window's field editor, which edits for it.
        func focused() -> String {
            let editor = window.firstResponder as? NSTextView
            return identifier(
                editor?.isFieldEditor == true ? editor?.delegate as? NSObject : window.firstResponder
            )
        }
        // Tab, as the window or the field editor handles the key.
        func tab() {
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
            } else {
                window.selectNextKeyView(nil)
            }
        }
        var visited: [String] = []
        repeat {
            visited.append(focused())
            tab()
        } while !visited.contains(focused())
        #expect(window.firstResponder === page.navigation)
        let controls: [String] =
            switch section {
            case .appearance: ["setting-color-mode", "setting-accent"]
            case .tabs: ["setting-compact-tabs", "setting-group-labels", "setting-new-tab-group"]
            case .bookmarks: ["setting-bookmarks-position", "setting-full-address"]
            case .search: ["setting-search-engine", "setting-search-address"]
            case .privacy:
                [
                    "setting-permission-camera", "setting-permission-microphone",
                    "setting-permission-location", "setting-permission-notifications",
                    "setting-permission-clipboard-read", "setting-permission-midi",
                    "setting-permission-midi-sysex", "setting-user-agent", "setting-user-agent-text",
                    "setting-gemini-proxy",
                ]
            case .adBlocker:
                // Nothing can be updated while the ad blocker is not running.
                [
                    "setting-ad-blocker", "setting-filter-list-first", "setting-filter-list-second",
                    "setting-add-filter-list", "setting-my-filters",
                ]
            case .history: ["setting-clear-history"]
            case .downloads: ["setting-download-folder"]
            case .advanced: ["setting-default-gopher", "setting-default-gemini", "setting-default-ftp"]
            }
        #expect(visited == ["settings-nav"] + controls)
        // Every control joins the loop whatever the full keyboard access setting.
        window.selectPreviousKeyView(nil)
        #expect(focused() == controls.last)
        #expect(page.navigation.items.allSatisfy { !$0.state.isFocused })
    }

    @Test func theOpenLocationCommandReachesTheAddressFieldFromAFocusedSetting() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        tab.show(.settings(.bookmarks))
        let window = try #require(tab.host as? BrowserWindow)
        let page = try installedPage(for: tab, settings: browser.profile.settings)
        let control = try #require(try element("setting-full-address", in: page) as? NSView)
        #expect(window.window?.makeFirstResponder(control) == true)

        let go = try #require(MenuCommands.mainMenu().main.items.first { $0.title == "Go" }?.submenu)
        let command = try #require(go.items.first { $0.keyEquivalent == "l" })
        #expect(command.keyEquivalentModifierMask == .command)
        // The menu sends the command up the responder chain from whatever has focus.
        #expect(control.tryToPerform(try #require(command.action), with: command))
        #expect(window.window?.firstResponder is NSTextView)
        #expect(tab.focus == .address)
    }

    @Test func theNavigationKeepsItsWidthAndTheContentStopsAtItsWidest() throws {
        let store = UserProfile().settings
        let wide = try hostedPage(.tabs, settings: store, width: 1600).page
        #expect(wide.navigation.frame.origin == NSPoint(x: 40, y: 40))
        #expect(wide.navigation.frame.width == 200)
        #expect(wide.navigation.items.allSatisfy { $0.frame.width == 200 })
        let cards = wide.controls.compactMap { $0.superview?.superview as? Card }
        #expect(!cards.isEmpty && cards.allSatisfy { $0.frame.width == 720 })
        #expect(cards.allSatisfy { $0.convert($0.bounds, to: wide).minX == 40 + 200 + 40 })

        // Too narrow for both side by side, the sections form a row above the content.
        let narrow = try hostedPage(.tabs, settings: store, width: 600).page
        let items = narrow.navigation.items.map { $0.convert($0.bounds, to: narrow) }
        #expect(zip(items, items.dropFirst()).allSatisfy { $0.maxX < $1.minX || $0.maxY < $1.minY })
        let small = try hostedPage(.downloads, settings: store, width: 370).page
        let wrapped = small.navigation.items.map(\.frame)
        #expect(Set(wrapped.map(\.minY)).count > 1)
        #expect(wrapped.allSatisfy { small.navigation.bounds.contains($0) })
        let narrowCards = narrow.controls.compactMap { $0.superview?.superview as? Card }
        #expect(narrowCards.allSatisfy { $0.frame.width == 600 - 2 * 40 })
        #expect(narrowCards.allSatisfy { $0.convert($0.bounds, to: narrow).minY > items[0].maxY })
    }

    @Test func theHistoryMenuReopensAVisitAndSettingsClearsOnlyAfterConfirmation() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "History")?.submenu)
        let delegate = try #require(menu.delegate as? HistoryMenu)
        let show = try #require(menu.item(withTitle: "History"))
        let clear = try #require(menu.item(withTitle: "Clear History…"))
        #expect(show.keyEquivalent == "y")
        #expect(MenuCommands.actionsMenu(in: window).item(withTitle: "History")?.action == show.action)
        #expect(!window.validateMenuItem(clear))

        let history = browser.profile.history
        tab.open(URL(string: "https://example.test/unreachable")!)
        await tab.loading?.value
        tab.open(URL(string: "https://example.test/cancelled")!)
        tab.show(.settings(.tabs))
        #expect(history.value.visits.isEmpty)
        tab.open(URL(string: "https://example.test/start")!)
        await tab.loading?.value
        tab.open(URL(string: "https://example.test/control")!)
        await tab.loading?.value
        #expect(history.value.visits.map(\.title) == ["Control", "First"])
        delegate.fill(menu, from: window)
        #expect(menu.items.suffix(2).map(\.title) == ["Control", "First"])
        #expect(window.validateMenuItem(clear))
        let first = try #require(menu.item(withTitle: "First"))
        #expect(first.accessibilityIdentifier() == "history-visit-2")
        #expect(first.accessibilityHelp()?.contains("https://example.test/start") == true)
        menu.performActionForItem(at: menu.index(of: first))
        await tab.loading?.value
        #expect(tab.current?.path == "/start")

        let settings = window.openTab(beside: tab, showing: .settings(.tabs))
        window.select(tab)
        let showHistory = try #require(show.action)
        #expect(NSApp.sendAction(showHistory, to: window, from: show))
        #expect(window.selectedTab === settings)
        #expect(settings.page == .settings(.history))
        let page = try #require(window.content(of: settings) as? SettingsPage)
        let button = try #require(try element("setting-clear-history", in: page) as? Button)
        #expect(button.isAccessibilityEnabled())
        #expect(button.superview?.accessibilityHelp()?.contains("3 visits") == true)

        var answer: (@MainActor (Bool) -> Void)?
        window.history.confirm = { [weak window] parent, done in
            #expect(parent === window?.window)
            answer = done
        }
        let clearHistory = try #require(clear.action)
        #expect(NSApp.sendAction(clearHistory, to: window, from: clear))
        #expect(history.value.visits.count == 3)
        let cancel = try #require(answer)
        cancel(false)
        #expect(history.value.visits.count == 3)
        answer = nil
        for index in 1...12 {
            history.record(url: URL(string: "https://example.test/\(index)")!, title: "Visit \(index)")
        }
        delegate.fill(menu, from: window)
        #expect(menu.items.last?.title == "First")
        try press("setting-clear-history", in: page)
        let confirm = try #require(answer)
        confirm(true)
        #expect(history.value.visits.isEmpty)
        #expect(!button.isAccessibilityEnabled())
        #expect(!window.validateMenuItem(clear))
        delegate.fill(menu, from: window)
        #expect(menu.item(withTitle: "First") == nil)
        #expect(tab.current?.path == "/start")
        #expect(tab.canGoBack)
    }

    // MARK: Links from other applications

    @Test func aKindOfLinkIsRequestedUntilItOpensHereAndLeavesTheOthersAlone() async throws {
        var mine: Set<String> = ["ftp"]
        var requested: [String] = []
        let links = LinkHandler(
            opens: { mine.contains($0) },
            request: { scheme in
                requested.append(scheme)
                // The user declines the first request.
                if requested.count == 1 { throw CancellationError() }
                mine.insert(scheme)
            },
            isAvailable: true
        )
        let (page, window) = try hostedPage(.advanced, settings: UserProfile().settings, links: links)
        let button = try #require(try element("setting-default-ftp", in: page) as? Button)

        var prompts: [String] = []
        page.confirmDefaultLinks = { name, _, answer in
            prompts.append(name)
            answer(false)
        }

        // Cancel before macOS can change a handler, even if it would apply the request immediately.
        try press("setting-default-gopher", in: page)
        try press("setting-default-gemini", in: page)
        #expect(prompts == ["Gopher", "Gemini"])
        #expect(requested.isEmpty)

        // A rejected system request stops the remaining schemes in the group.
        page.confirmDefaultLinks = { _, _, answer in answer(true) }
        try press("setting-default-ftp", in: page)
        try await waitFor { requested == ["ftpes"] }
        #expect(button.isEnabled)

        try press("setting-default-ftp", in: page)
        try await waitFor { !button.isEnabled }
        #expect(requested == ["ftpes", "ftpes", "ftps", "sftp"])
        try press("setting-default-gopher", in: page)
        try await waitFor { mine.contains("gopher") }
        #expect(requested == ["ftpes", "ftpes", "ftps", "sftp", "gopher"])
        #expect(try #require(try element("setting-default-gemini", in: page) as? Button).isEnabled)
        withExtendedLifetime(window) {}
    }

    // MARK: User agent

    @Test func theUserAgentFollowsThePresetsAndTheTextTypedOverThem() throws {
        let store = UserProfile().settings
        let observation = UserAgentSetting.follow(store)
        defer {
            observation.cancel()
            UserAgentIdentity.use(.browser)
        }
        let (page, window) = try hostedPage(.privacy, settings: store)
        let menu = try #require(try element("setting-user-agent", in: page) as? Dropdown)
        let field = try textField("setting-user-agent-text", in: page)
        func sent() -> String { UserAgentIdentity.current.userAgent }

        menu.choose(2)
        #expect(store.value.userAgent == .firefox)
        #expect(sent() == UserAgentIdentity(.firefox).userAgent && field.text == sent())

        // Text typed over a preset becomes the custom one once it is committed.
        var editor = try type("Example/1.0", into: field, in: window)
        #expect(sent() == UserAgentIdentity(.firefox).userAgent)
        editor.doCommand(by: returnKey)
        #expect(store.value.userAgent == .custom && sent() == "Example/1.0")
        #expect(menu.selectedOption == "Custom")

        // Text that no header can carry is marked, and the last good one stays.
        editor = try type("Eks\u{E9}mpel/1.0", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(field.invalidMessage != nil && sent() == "Example/1.0")
        editor.doCommand(by: escapeKey)
        #expect(field.invalidMessage == nil && field.text == "Example/1.0")

        // A preset leaves the custom text to come back to, and an emptied field means the default.
        menu.choose(1)
        #expect(sent() == UserAgentIdentity(.chrome).userAgent)
        menu.choose(4)
        #expect(sent() == "Example/1.0")
        editor = try type("", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(store.value.userAgent == .browser && sent() == UserAgentIdentity.browser.userAgent)
        #expect(field.text == sent() && menu.selectedOption == "Browser (default)")
    }

    @Test func theGeminiProxyIsSavedOnlyWhenItIsAnAddress() throws {
        let store = UserProfile().settings
        let (page, window) = try hostedPage(.privacy, settings: store)
        let field = try textField("setting-gemini-proxy", in: page)
        for (text, saved) in [("proxy.test:1966", "proxy.test:1966"), ("a/b", "proxy.test:1966"), ("", nil)] {
            try type(text, into: field, in: window).doCommand(by: returnKey)
            #expect(store.value.geminiProxy == saved)
            #expect((field.invalidMessage == nil) == (text != "a/b"))
        }
    }

    @Test func anIdentityIsDeletedAfterConfirmation() throws {
        let credentials = UserProfile().credentials
        for name in ["First", "Second"] {
            let identity = try ClientIdentity(named: name)
            credentials.update { $0.identities.add(identity) }
        }
        let (page, _) = try hostedPage(.privacy, settings: UserProfile().settings, credentials: credentials)
        for (confirms, left) in [(false, ["First", "Second"]), (true, ["Second"])] {
            page.confirmDeletion = { _, _, answer in answer(confirms) }
            try press("setting-identity-0", in: page)
            #expect(credentials.value.identities.identities.map(\.name) == left)
        }
        #expect(!outline(of: page).contains { $0.contains("setting-identity-1") })
    }

    @Test func aSavedPasswordIsListedUntilItIsDeleted() throws {
        let credentials = UserProfile().credentials
        for server in ["ftp://one.test", "sftp://two.test"] {
            credentials.update { $0.save(ServerLogin(user: "name", password: "secret"), for: server) }
        }
        let (page, _) = try hostedPage(.privacy, settings: UserProfile().settings, credentials: credentials)
        try press("setting-login-0", in: page)
        #expect(credentials.value.logins.map(\.server) == ["sftp://two.test"])
        try press("setting-login-0", in: page)
        #expect(credentials.value.logins.isEmpty)
        #expect(!outline(of: page).contains { $0.contains("setting-login") })
    }

    @Test func theKeyboardBringsAControlBelowTheWindowIntoView() throws {
        let credentials = UserProfile().credentials
        for index in 0..<20 {
            credentials.update {
                $0.save(ServerLogin(user: "name", password: "secret"), for: "ftp://\(index).test")
            }
        }
        let (page, window) = try hostedPage(
            .privacy,
            settings: UserProfile().settings,
            credentials: credentials
        )
        let last = try #require(page.controls.last)
        #expect(!last.visibleRect.intersects(last.bounds))
        #expect(window.makeFirstResponder(last))
        #expect(last.visibleRect.contains(last.bounds))
        let first = try #require(page.controls.first)
        #expect(!first.visibleRect.intersects(first.bounds))
        #expect(window.makeFirstResponder(first))
        #expect(first.visibleRect.contains(first.bounds))
    }

    // MARK: Search

    /// The kit field of the search address, found as automation finds its text field: the system
    /// field's cell.
    private func searchField(in page: SettingsPage) throws -> TextField {
        try textField("setting-search-address", in: page)
    }

    private func textField(_ id: String, in page: SettingsPage) throws -> TextField {
        let cell = try #require(try element(id, in: page) as? NSCell)
        return try #require(cell.controlView?.superview as? TextField)
    }

    /// Put the keyboard in `field` and replace its text, as typing does.
    private func type(_ text: String, into field: TextField, in window: NSWindow) throws -> NSTextView {
        try #require(window.makeFirstResponder(field.editor))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return editor
    }

    private var returnKey: Selector { #selector(NSResponder.insertNewline(_:)) }
    private var escapeKey: Selector { #selector(NSResponder.cancelOperation(_:)) }

    @Test func theSearchAddressIsSavedWhenCommittedAndRefusedUnlessItIsATemplate() throws {
        let store = UserProfile().settings
        let (page, window) = try hostedPage(.search, settings: store)
        let field = try searchField(in: page)
        let row = try #require(field.superview?.superview as? SettingsRow)
        let height = row.frame.height
        // The field is wider than the kit's default, so a whole address shows.
        #expect(field.frame.width == 300)
        #expect(field.text == Settings.defaultSearchTemplate && field.placeholder == "search.example/?q=%s")
        #expect(store.value.searchTemplate == Settings.defaultSearchTemplate)

        // Typing saves nothing until Return.
        var editor = try type("https://search.example/find?q=%s", into: field, in: window)
        #expect(store.value.searchTemplate == Settings.defaultSearchTemplate)
        editor.doCommand(by: returnKey)
        #expect(store.value.searchTemplate == "https://search.example/find?q=%s")
        // Without a scheme the address is read over https, and the field shows what was saved.
        editor = try type("search.example/?q=%s", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(store.value.searchTemplate == "https://search.example/?q=%s")
        #expect(field.text == "https://search.example/?q=%s" && field.invalidMessage == nil)

        // Text without %s, or that is no web address once filled in, is marked and not saved. The
        // message is the field's help for assistive technology, and its row makes room for it.
        let refused = [
            ("https://search.example/find", SearchAddressInput.missingQuery),
            ("ftp://search.example/?q=%s", SearchAddressInput.notWebAddress),
            ("https://?q=%s", SearchAddressInput.notWebAddress),
        ]
        for (text, message) in refused {
            editor = try type(text, into: field, in: window)
            editor.doCommand(by: returnKey)
            #expect(field.invalidMessage == message, "\(text)")
            #expect(field.state.isInvalid && field.editor.accessibilityHelp() == message)
            #expect(store.value.searchTemplate == "https://search.example/?q=%s")
        }
        #expect(SearchAddressInput.missingQuery == "Include %s where the search text goes.")
        page.layoutSubtreeIfNeeded()
        #expect(row.frame.height > height && row.bounds.contains(field.convert(field.bounds, to: row)))
        // Typing takes the mark away; Escape puts back the saved address.
        editor.insertText("x", replacementRange: editor.selectedRange())
        #expect(field.invalidMessage == nil && field.editor.accessibilityHelp() == nil)
        page.layoutSubtreeIfNeeded()
        #expect(row.frame.height == height)
        editor.doCommand(by: escapeKey)
        #expect(field.text == "https://search.example/?q=%s")

        // Leaving the field commits what it holds, and an emptied field turns search off.
        _ = try type("https://search.example/?q=%s&lang=en", into: field, in: window)
        #expect(window.makeFirstResponder(nil))
        #expect(store.value.searchTemplate == "https://search.example/?q=%s&lang=en")
        editor = try type("", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(store.value.searchTemplate == nil && field.invalidMessage == nil)
    }

    @Test func choosingASearchPresetUpdatesTheAddressAndCustomOrOffStayInSync() throws {
        let store = UserProfile().settings
        let (page, window) = try hostedPage(.search, settings: store)
        let engine = try #require(try element("setting-search-engine", in: page) as? Dropdown)
        let field = try searchField(in: page)
        let customIndex = SearchPreset.defaults.count
        let offIndex = SearchPreset.defaults.count + 1
        #expect(engine.selectedOption == SearchPreset.defaults[0].name)
        #expect(field.text == SearchPreset.defaults[0].template)

        // Choosing a preset saves its template and updates the address field immediately.
        engine.choose(1)
        #expect(store.value.searchTemplate == SearchPreset.defaults[1].template)
        #expect(field.text == SearchPreset.defaults[1].template)
        #expect(engine.selectedOption == SearchPreset.defaults[1].name)

        // Committing a custom address moves the dropdown to Custom.
        var editor = try type("https://search.example/?q=%s", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(store.value.searchTemplate == "https://search.example/?q=%s")
        #expect(engine.selectedIndex == customIndex && engine.selectedOption == "Custom")

        // Choosing a preset while the field holds invalid text replaces the field and clears the error.
        editor = try type("not a template", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(field.invalidMessage != nil)
        engine.choose(0)
        #expect(store.value.searchTemplate == SearchPreset.defaults[0].template)
        #expect(field.text == SearchPreset.defaults[0].template)
        #expect(field.invalidMessage == nil)
        #expect(engine.selectedIndex == 0)

        // Choosing Off disables search and clears the field; clearing the field also selects Off.
        engine.choose(offIndex)
        #expect(store.value.searchTemplate == nil && field.text.isEmpty)
        #expect(engine.selectedOption == "Off")
        engine.choose(0)
        editor = try type("", into: field, in: window)
        editor.doCommand(by: returnKey)
        #expect(store.value.searchTemplate == nil && engine.selectedOption == "Off")

        // Choosing Custom focuses the address field for typing.
        engine.choose(customIndex)
        #expect(field.isFocused)
        withExtendedLifetime(window) {}
    }

    @Test func aSearchAddressChangedElsewhereShowsUnlessTheUserIsTypingIt() throws {
        let store = UserProfile().settings
        let (page, window) = try hostedPage(.search, settings: store)
        let field = try searchField(in: page)

        store.update { $0.searchTemplate = "https://search.example/?q=%s" }
        #expect(field.text == "https://search.example/?q=%s")
        // A refused entry left in the field gives way to the next saved address.
        _ = try type("words", into: field, in: window)
        #expect(window.makeFirstResponder(nil))
        #expect(field.invalidMessage == SearchAddressInput.missingQuery)
        store.update { $0.searchTemplate = "https://example.org/find?q=%s" }
        #expect(field.text == "https://example.org/find?q=%s" && field.invalidMessage == nil)
        store.update { $0.searchTemplate = nil }
        #expect(field.text.isEmpty)

        // While the user types, the field keeps the typing; leaving it then saves what was typed.
        _ = try type("https://search.example/next?q=%s", into: field, in: window)
        store.update { $0.searchTemplate = "https://example.org/?q=%s" }
        #expect(field.text == "https://search.example/next?q=%s")
        #expect(window.makeFirstResponder(nil))
        #expect(store.value.searchTemplate == "https://search.example/next?q=%s")
    }

    @Test func theSearchSectionFollowsBookmarksInTheNavigationWithAnAddressOfItsOwn() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        tab.show(.settings(.appearance))
        let page = try installedPage(for: tab, settings: browser.profile.settings)
        #expect(page.navigation.items.map(\.section) == InternalPage.SettingsSection.allCases)
        #expect(
            children(of: page.navigation).map(seen)[3]
                == Seen(identifier: "settings-nav-search", role: .radioButton, label: "Search")
        )
        #expect(InternalPage.SettingsSection.search.icon == .search)

        try press("settings-nav-search", in: page)
        #expect(tab.page == .settings(.search))
        #expect(tab.addressText == "about:settings/search")
        #expect(window.address.text == "about:settings/search")
        let search = try installedPage(for: tab, settings: browser.profile.settings)
        #expect(try value("settings-nav", in: search) == "Search")
    }

    @Test func aSavedSearchAddressGivesTheAddressFieldASearchRow() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let host = try #require(window.window)
        tab.show(.settings(.search))
        let page = try installedPage(for: tab, settings: browser.profile.settings)
        let suggestions = window.address.suggestions

        // The default Brave template offers a search row out of the box; clearing it turns suggestions off.
        try typeAddress("garden notes", in: window)
        #expect(suggestions.rows.map(\.kind) == [.search])
        #expect(suggestions.rows.first?.title == "garden notes")

        var editor = try type("", into: try searchField(in: page), in: host)
        editor.doCommand(by: returnKey)
        #expect(browser.profile.settings.value.searchTemplate == nil)
        try typeAddress("garden notes", in: window)
        #expect(!suggestions.isOpen)

        editor = try type("search.example/find?q=%s", into: try searchField(in: page), in: host)
        editor.doCommand(by: returnKey)
        #expect(browser.profile.settings.value.searchTemplate == "https://search.example/find?q=%s")
        try typeAddress("garden notes", in: window)
        #expect(suggestions.rows.map(\.kind) == [.search])
        #expect(suggestions.rows.first?.title == "garden notes")
        suggestions.close()
    }

    // MARK: Theme acceptance

    /// Draws every view below `view` that a change marked for drawing, as the next display pass would.
    /// A view that kept its old colours is not marked, so it keeps them here too.
    private func draw(_ view: NSView) {
        view.displayIfNeeded()
        for child in view.subviews { draw(child) }
    }

    private func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        root.subviews.flatMap { [$0 as? View].compactMap { $0 } + views(type, in: $0) }
    }

    @Test func flippingTheColourModeRestylesTheWholeWindowAtOnce() throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            NSApp.appearance = nil
        }
        let start = browser.openTab()
        let window = try #require(start.host as? BrowserWindow)
        let nsWindow = try #require(window.window)
        let tab = window.openTab(beside: start, showing: .settings(.appearance))
        let page = try installedPage(for: tab, settings: browser.profile.settings)
        let root = try #require(ThemeBridge.root(of: nsWindow))
        // The window colour behind the strip and the toolbar.
        let chrome = try #require(root.subviews.first as? ChromeView)
        let selectedTab = try #require(views(TabItem.self, in: window.tabStrip).first { $0.isSelected })
        let card = try #require(views(Card.self, in: page).first)
        let modes = try #require(try element("setting-color-mode", in: page) as? SegmentedControl)
        let startPage = window.content(of: start)
        draw(root)
        // The field's box is the part with a one-point border.
        let addressBox = try #require(window.address.subviews.first { $0.layer?.borderWidth == 1 })

        for (segment, scheme) in [(1, Scheme.dark), (0, .light), (1, .dark)] {
            try press("setting-color-mode.\(segment)", in: page)
            #expect(browser.profile.settings.value.colorMode == (scheme == .dark ? .dark : .light))
            #expect(NSApp.appearance?.name == scheme.appearance.name)
            #expect(root.theme.scheme == scheme)
            draw(root)
            let theme = Theme.resolve(scheme: scheme, accent: .blue)
            let palette = theme.palette
            #expect(chrome.layer?.backgroundColor == palette.window.cgColor, "Strip and toolbar, \(scheme)")
            #expect(
                selectedTab.layer?.backgroundColor
                    == TabItemStyle.resolve(selectedTab.state, theme).fill.cgColor
            )
            #expect(addressBox.layer?.backgroundColor == palette.field.cgColor, "Address field, \(scheme)")
            #expect(page.layer?.backgroundColor == SettingsPageStyle.background(theme).cgColor)
            #expect(page.navigation.items[0].applied?.fill == palette.hover)
            #expect(card.layer?.backgroundColor == palette.card.cgColor, "Settings card, \(scheme)")
            #expect(modes.layer?.backgroundColor == palette.field.cgColor, "Segmented control, \(scheme)")
            #expect(modes.selectedIndex == segment)
        }

        // The start page behind it was restyled too, and shows the dark page colour when selected.
        window.select(start)
        draw(root)
        #expect(
            startPage.layer?.backgroundColor
                == Theme.resolve(scheme: .dark, accent: .blue).palette.page.cgColor
        )
    }

    @Test func everyWindowSettingsTabAndOpenPanelFollowsTheColourModeAndAccent() throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            NSApp.appearance = nil
        }
        let one = try #require(browser.openTab().host as? BrowserWindow)
        let appearance = try installedPage(
            for: one.openTab(showing: .settings(.appearance)),
            settings: browser.profile.settings
        )
        // A second settings tab in the same window, in the background.
        let twin = try installedPage(
            for: one.openTab(selected: false, showing: .settings(.appearance)),
            settings: browser.profile.settings
        )
        let two = browser.openWindow()
        let tabs = try installedPage(
            for: two.openTab(showing: .settings(.tabs)),
            settings: browser.profile.settings
        )
        let roots = [one, two].compactMap { $0.window.flatMap(ThemeBridge.root(of:)) }
        try #require(roots.count == 2)
        let labels = try #require(try element("setting-group-labels", in: tabs) as? Switch)
        // The open list of a dropdown in the second window.
        let menu = try #require(try element("setting-new-tab-group", in: tabs) as? Dropdown)
        menu.open()
        let panel = try #require(menu.popover)
        defer { menu.close() }
        #expect(panel.isShown)
        let surface = try #require(views(PanelSurface.self, in: panel.root).first)
        // The windows' pass delivers the new scheme to their theme roots, which hand it to the open panel
        // for the panel's own pass.
        func drawAll() {
            for root in roots { draw(root) }
            draw(panel.root)
        }
        drawAll()

        for (segment, scheme) in [(1, Scheme.dark), (0, .light)] {
            try press("setting-color-mode.\(segment)", in: appearance)
            let theme = Theme.resolve(scheme: scheme, accent: .blue)
            #expect(roots.map(\.theme.scheme) == [scheme, scheme])
            drawAll()
            #expect(panel.root.theme.scheme == scheme)
            #expect(
                surface.layer?.backgroundColor == PanelSurfaceStyle.resolve(surface.kind, theme).fill.cgColor
            )
            #expect(tabs.layer?.backgroundColor == SettingsPageStyle.background(theme).cgColor)
            #expect(labels.layer?.backgroundColor == SwitchStyle.resolve(labels.state, theme).fill.cgColor)
            #expect(try value("setting-color-mode", in: twin) == ["Light", "Dark"][segment])
        }

        try press("setting-accent.green", in: twin)
        #expect(roots.map(\.accent) == [.green, .green])
        drawAll()
        #expect(panel.root.theme.accent == .green)
        let green = Theme.resolve(scheme: .light, accent: .green)
        #expect(labels.isOn && labels.layer?.backgroundColor == green.palette.accent.cgColor)
        #expect(try value("setting-accent", in: appearance) == "Green")

        // Match system hands the scheme back to the system, which every window then follows.
        try press("setting-color-mode.2", in: twin)
        #expect(NSApp.appearance == nil)
        let system = Theme.resolve(scheme: Scheme(NSApp.effectiveAppearance), accent: .green)
        #expect(roots.map(\.theme) == [system, system])
        drawAll()
        #expect(panel.root.theme == system)
        #expect(surface.layer?.backgroundColor == system.palette.raised.cgColor)
        #expect(tabs.layer?.backgroundColor == SettingsPageStyle.background(system).cgColor)
        #expect(labels.layer?.backgroundColor == system.palette.accent.cgColor)
    }
}

extension ViewportTests {
    @Test func theWindowShowsTheSettingsPageAndGivesItTheKeyboard() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        // The start page has nothing to focus, so the keyboard stays in the address field.
        #expect(window.window?.firstResponder is NSTextView)

        browser.showSettings(nil)
        let tab = try #require(window.selectedTab)
        let page = try #require(window.content(of: tab) as? SettingsPage)
        #expect(page.section == .appearance)
        #expect(window.window?.firstResponder === page.navigation)

        // Choosing a section replaces the page, and the keyboard stays in the sections.
        try press("settings-nav-bookmarks", in: page)
        let bookmarks = try #require(window.content(of: tab) as? SettingsPage)
        #expect(bookmarks !== page && bookmarks.section == .bookmarks)
        #expect(page.superview == nil)
        #expect(window.window?.firstResponder === bookmarks.navigation)

        // Tab past the toolbar enters the page at its sections, and Shift-Tab at its last control.
        window.openLocation(nil)
        #expect(window.toolbar.onLeave(.forward))
        #expect(window.window?.firstResponder === bookmarks.navigation)
        window.openLocation(nil)
        #expect(window.toolbar.onLeave(.backward))
        #expect(window.window?.firstResponder === bookmarks.controls.last)

        // Another tab's start page leaves the keyboard in the address field again.
        window.select(first)
        #expect(window.window?.firstResponder is NSTextView)
        window.select(tab)
        #expect(window.window?.firstResponder === bookmarks.navigation)
    }
}
