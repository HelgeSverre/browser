import AppKit
import Interface
import Networking
import Profile
import Testing
import Workspace

@testable import Browser

@Suite("Start page layout")
struct StartPageLayoutTests {
    private func content(favorites: Int, chips: [CGFloat] = [], emptyHeight: CGFloat = 78)
        -> StartPageLayout.Content
    {
        StartPageLayout.Content(
            favorites: favorites,
            chipWidths: chips,
            emptyHeight: { _ in emptyHeight },
            customizeWidth: 95
        )
    }

    @Test func eachCornerGridIsTheDesignsFadingGridAndTheTopOneIsTheBottomOneTurnedOver() throws {
        let bottom = DotGrid.dots(fanningFrom: .bottomLeft)
        let top = DotGrid.dots(fanningFrom: .topRight)
        // 169 places, of which those farther than 282 points from the corner are too faint.
        #expect(bottom.count == 117 && top.count == 117)
        #expect(bottom.allSatisfy { $0.opacity > DotGrid.cutoff && $0.opacity <= 1 })
        // The dot nearest the corner: 20 points in from both edges, 1 - 28.28 / 300.
        let nearest = try #require(bottom.max { $0.opacity < $1.opacity })
        #expect(nearest == DotGrid.Dot(center: CGPoint(x: 20, y: 300), opacity: 0.91))
        #expect(top.contains(DotGrid.Dot(center: CGPoint(x: 300, y: 20), opacity: 0.91)))
        // The faintest dot still drawn is 278.9 points from the corner: 1 - 278.9 / 300.
        #expect(bottom.map(\.opacity).min() == 0.07)
        for dot in bottom {
            let turned = DotGrid.Dot(
                center: CGPoint(x: DotGrid.side - dot.center.x, y: DotGrid.side - dot.center.y),
                opacity: dot.opacity
            )
            #expect(top.contains(turned))
        }
        // Opacity falls with the distance from the corner the grid fans out from.
        let byDistance = bottom.sorted {
            hypot($0.center.x, 320 - $0.center.y) < hypot($1.center.x, 320 - $1.center.y)
        }
        #expect(byDistance.map(\.opacity) == byDistance.map(\.opacity).sorted(by: >))
    }

    @Test func theColumnFollowsTheDesign() throws {
        let frames = StartPageLayout.frames(
            size: CGSize(width: 1280, height: 684),
            content: content(favorites: 8, chips: [80, 70, 90])
        )
        #expect(frames.document == CGSize(width: 1280, height: 684))
        #expect(frames.search == CGRect(x: 360, y: 150, width: 560, height: 48))
        #expect(frames.favorites.count == 8)
        #expect(frames.favorites.first == CGRect(x: 360, y: 230, width: 63, height: 83))
        #expect(frames.favorites.last?.maxX == 920)
        #expect(frames.empty == nil)
        // One centred line of chips 32 points under the favorites.
        #expect(frames.chips.map(\.minX) == [512, 600, 678])
        #expect(frames.chips.allSatisfy { $0.minY == 345 && $0.height == 26 })
        #expect(frames.column == CGRect(x: 360, y: 150, width: 560, height: 221))
        #expect(frames.customize == CGRect(x: 1165, y: 640, width: 95, height: 28))

        // Fewer favorites sit in the middle; without any, the empty state takes their place.
        let few = StartPageLayout.frames(
            size: CGSize(width: 1280, height: 684),
            content: content(favorites: 3)
        )
        #expect(few.favorites.map(\.minX) == [538, 609, 680])
        let empty = StartPageLayout.frames(
            size: CGSize(width: 1280, height: 684),
            content: content(favorites: 0, chips: [80])
        )
        #expect(empty.favorites.isEmpty)
        #expect(empty.empty == CGRect(x: 360, y: 230, width: 560, height: 78))
        #expect(empty.chips == [CGRect(x: 600, y: 340, width: 80, height: 26)])

        // A narrow page keeps the side padding, and a short one scrolls.
        let narrow = StartPageLayout.frames(
            size: CGSize(width: 480, height: 400),
            content: content(favorites: 8)
        )
        #expect(narrow.search == CGRect(x: 24, y: 150, width: 432, height: 48))
        #expect(narrow.document == CGSize(width: 480, height: 560))
        #expect(narrow.customize.maxY == 544)
        // Chips that do not fit one line wrap onto centred lines.
        let wrapped = StartPageLayout.chipFrames(widths: [300, 200, 100], x: 0, width: 560, top: 0)
        #expect(
            wrapped == [
                CGRect(x: 26, y: 0, width: 300, height: 26), CGRect(x: 334, y: 0, width: 200, height: 26),
                CGRect(x: 230, y: 34, width: 100, height: 26),
            ]
        )
    }

    @Test(arguments: [900, 1079, 1080, 1280, 1920] as [CGFloat])
    func theGridsSitInTheCornersAndNeverComeNearTheColumn(width: CGFloat) throws {
        for height in [560, 684, 900, 1200] as [CGFloat] {
            for content in [content(favorites: 8, chips: [80, 70, 90]), content(favorites: 0, chips: [120])] {
                let frames = StartPageLayout.frames(
                    size: CGSize(width: width, height: height),
                    content: content
                )
                // The chosen width: below 1080 points the motif is never drawn.
                guard width >= 1080 else {
                    #expect(frames.motif == nil, "\(width)x\(height)")
                    continue
                }
                let motif = try #require(frames.motif, "\(width)x\(height)")
                #expect(motif.topRight == CGRect(x: width - 320, y: 0, width: 320, height: 320))
                #expect(
                    motif.bottomLeft == CGRect(x: 0, y: frames.document.height - 320, width: 320, height: 320)
                )
                for dot in motif.dots {
                    let radius = DotGrid.radius
                    let circle = CGRect(
                        x: dot.x - radius,
                        y: dot.y - radius,
                        width: 2 * radius,
                        height: 2 * radius
                    )
                    #expect(!circle.intersects(frames.column))
                    let reach = radius + StartPageLayout.motifClearance
                    #expect(StartPageLayout.distance(from: dot, to: frames.column) >= reach)
                    #expect(StartPageLayout.distance(from: dot, to: frames.customize) >= reach)
                }
            }
        }
    }

    @Test func aGridThatWouldComeNearTheColumnHidesTheMotif() {
        // At the chosen width the top-right grid just clears the search field.
        let size = CGSize(width: 1080, height: 684)
        #expect(StartPageLayout.frames(size: size, content: content(favorites: 8)).motif != nil)
        // Many lines of chips bring the column's end down to the bottom-left grid.
        let crowded = content(favorites: 8, chips: Array(repeating: 260, count: 20))
        #expect(StartPageLayout.frames(size: size, content: crowded).motif == nil)
    }

    @Test func aHostKeepsItsHueAcrossLaunchesAndHostsSpreadOverTheSixHues() throws {
        // Fixed values: a per-launch seeded hash, as `Hasher` is, would fail these.
        let expected: [(String, Hue)] = [
            ("https://example.org/", .purple), ("https://example.com/a", .green),
            ("https://example.net/b?c", .pink), ("https://docs.example.org/", .blue),
        ]
        for (address, hue) in expected {
            #expect(BookmarkLook.hue(for: try #require(URL(string: address))) == hue, "\(address)")
        }
        let hosts = (1...40).compactMap { URL(string: "https://site\($0).example.org/") }
        let counts = Dictionary(grouping: hosts.map(BookmarkLook.hue), by: { $0 }).mapValues(\.count)
        #expect(counts.count == Hue.allCases.count)
        #expect(counts.values.allSatisfy { $0 >= 3 })
    }

    @Test(arguments: Scheme.allCases)
    func bothSchemesResolveTheDesignsColours(scheme: Scheme) {
        let theme = Theme.resolve(scheme: scheme, accent: .blue)
        let dark = scheme == .dark
        let page = dark ? RGBA(0x111214) : RGBA(0xFFFFFF)
        let tile = dark ? RGBA(0x1C1D21) : RGBA(0xF3F4F6)
        let border = dark ? RGBA(0x34373E) : RGBA(0xCFD2D8)
        let text2 = dark ? RGBA(0xB1B5BD) : RGBA(0x4E5259)
        let text3 = dark ? RGBA(0x8E939D) : RGBA(0x5F636B)
        #expect(StartPageStyle.page(theme) == page)
        #expect(StartPageStyle.dots(theme) == text3)
        #expect(StartPageStyle.message(theme) == text2)
        #expect(
            StartPageStyle.search([], theme)
                == StartPageStyle.SearchAppearance(fill: tile, ring: border, ink: text3, glow: nil)
        )
        #expect(
            StartPageStyle.favorite([], theme)
                == StartPageStyle.Appearance(fill: .clear, ink: text2, glow: nil)
        )
        #expect(
            StartPageStyle.customize([], theme)
                == StartPageStyle.Appearance(fill: .clear, ink: text3, glow: nil)
        )
        // Letters are white on the light scheme's hues in both schemes, as the design's tiles are.
        let letters: [(Hue, UInt32)] = [
            (.blue, 0x2F5FD0), (.orange, 0xB4530A), (.green, 0x1F7A46), (.purple, 0x7445C7),
            (.pink, 0xB93A7A), (.teal, 0x0F7480),
        ]
        for (hue, fill) in letters {
            let letter = StartPageStyle.letter(hue, theme)
            #expect(letter.fill == RGBA(fill) && letter.ink == .white)
        }
        // A chip is its hue at alpha 2E behind the hue's ink.
        let chips: [(Hue, UInt32, UInt32)] =
            dark
            ? [(.blue, 0x8AB4FF, 0xA9C8FF), (.orange, 0xF2A65A, 0xF5BB80), (.green, 0x7DD3A0, 0x9BE0B8)]
            : [(.blue, 0x2F5FD0, 0x1B3A85), (.orange, 0xB4530A, 0x6E3104), (.green, 0x1F7A46, 0x0F4A29)]
        for (hue, solid, ink) in chips {
            let chip = StartPageStyle.chip(hue, [], theme)
            #expect(
                chip
                    == StartPageStyle.Appearance(
                        fill: RGBA(solid, alpha: Double(0x2E) / 255),
                        ink: RGBA(ink),
                        glow: nil
                    )
            )
        }
        // The pointer and the focus glow follow the theme, and the glow follows the accent.
        #expect(StartPageStyle.search(.hovered, theme).fill == theme.palette.hover)
        #expect(
            StartPageStyle.favorite(.hovered, theme)
                == StartPageStyle.Appearance(fill: theme.palette.hover, ink: theme.palette.text, glow: nil)
        )
        let orange = Theme.resolve(scheme: scheme, accent: .orange)
        #expect(StartPageStyle.search(.focused, orange).glow == orange.palette.glow)
        #expect(StartPageStyle.search(.focused, orange).glow != StartPageStyle.search(.focused, theme).glow)
    }
}

/// The start page in a window, in the same series as the other AppKit cases.
extension ViewportTests {
    private func settleTab(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    private func open(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await settleTab(tab)
    }

    private func makeBrowser(profile: UserProfile) -> Browser {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TabPages.self]
        return Browser(session: BrowserSession(configuration: configuration), profile: profile)
    }

    /// The start page a tab shows, laid out.
    private func startPage(of tab: BrowserTab) throws -> StartPage {
        let window = try #require(tab.host as? BrowserWindow)
        let page = try #require(window.content(of: tab) as? StartPage)
        page.layoutSubtreeIfNeeded()
        return page
    }

    private func identifiers(_ elements: [NSObject]) -> [String] { elements.map { seen($0).identifier } }

    private func part(_ identifier: String, of page: StartPage) throws -> NSObject {
        try #require(children(of: page).first { seen($0).identifier == identifier }, "no \(identifier)")
    }

    private func press(_ element: NSObject) {
        #expect((element as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
    }

    @Test func aFreshProfileShowsTheEmptyStateAndTheTreeNamesEveryPartInReadingOrder() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let page = try startPage(of: tab)
        #expect(seen(page) == Seen(identifier: "start-page", role: .group, label: "New Tab"))
        #expect(
            children(of: page).map(seen) == [
                Seen(identifier: "start-search", role: .button, label: "Search or enter address"),
                Seen(identifier: "start-empty", role: .group, label: StartEmptyState.text),
                Seen(identifier: "start-customize", role: .button, label: "Customize"),
            ]
        )
        let empty = try part("start-empty", of: page)
        #expect(
            children(of: empty).map(seen) == [
                Seen(identifier: "start-import", role: .button, label: "Import bookmarks")
            ]
        )
        // The parts belong to the page, not to the scroll view that holds them.
        for element in children(of: page) {
            #expect((element as? NSAccessibilityProtocol)?.accessibilityParent() as? NSView === page)
        }
        // The corner grids are drawn when the window is wide enough for them, which the host's
        // screen decides, and are never in the tree.
        let width = try #require(window.window?.contentView?.frame.width)
        let drawn = width >= StartPageLayout.minimumMotifWidth
        #expect((page.frames?.motif != nil) == drawn)
        func views(in view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + views(in: $0) } }
        let grids = views(in: page).compactMap { $0 as? DotGridView }
        #expect(grids.map(\.corner) == [.topRight, .bottomLeft])
        #expect(grids.allSatisfy { $0.isHidden != drawn && !$0.isAccessibilityElement() })
        func walk(_ element: NSObject) -> [NSObject] { children(of: element).flatMap { [$0] + walk($0) } }
        #expect(!walk(page).contains { $0 is DotGridView })

        // The empty state's button runs the bookmark import.
        var asked = 0
        window.bookmarks.chooseImportFile = { _, done in
            asked += 1
            done(nil)
        }
        press(try #require(children(of: empty).first))
        #expect(asked == 1)
    }

    @Test func pinningThePageAddsATileThatEveryStartPageAndARelaunchShow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "favorites-" + UUID().uuidString,
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let first = makeBrowser(profile: UserProfile(location: .directory(directory)))
            let start = first.openTab()
            let window = try #require(start.host as? BrowserWindow)
            let tab = window.openTab(beside: start)
            let pin = #selector(BrowserWindow.pinToFavorites(_:))
            let unpin = #selector(BrowserWindow.unpinFromFavorites(_:))
            // The pages the shell draws are not pinned.
            #expect(!MenuCommands.isEnabled(pin, in: window) && !MenuCommands.isEnabled(unpin, in: window))
            await open("/start", in: tab)
            #expect(MenuCommands.isEnabled(pin, in: window) && !MenuCommands.isEnabled(unpin, in: window))
            window.pinToFavorites(nil)
            #expect(first.profile.favorites.value.pinned.map(\.title) == ["First"])
            #expect(!MenuCommands.isEnabled(pin, in: window) && MenuCommands.isEnabled(unpin, in: window))
            // Pinning is not bookmarking: the star stays off.
            #expect(!window.address.star.isOn)

            // The start page already open follows the store.
            let page = try startPage(of: start)
            #expect(identifiers(children(of: page)) == ["start-search", "favorites", "start-customize"])
            let row = try part("favorites", of: page)
            #expect(
                children(of: row).map(seen) == [Seen(identifier: "favorite-1", role: .button, label: "First")]
            )
            let tile = try #require(children(of: row).first as? NSAccessibilityProtocol)
            #expect(tile.accessibilityValue() as? String == "https://example.test/start")
            for tab in first.tabs { tab.close() }
        }
        // The first launch lets go of the profile once its window is released.
        var profile = UserProfile(location: .directory(directory))
        for _ in 0..<100 where profile.favorites.failure == .locked {
            await Task.yield()
            profile = UserProfile(location: .directory(directory))
        }
        let second = makeBrowser(profile: profile)
        defer { for tab in second.tabs { tab.close() } }
        #expect(second.profileProblem == nil)
        let page = try startPage(of: second.openTab())
        let row = try part("favorites", of: page)
        #expect(
            children(of: row).map(seen) == [Seen(identifier: "favorite-1", role: .button, label: "First")]
        )
    }

    @Test func aTileOpensItsPageInItsOwnTabAndItsMenuTakesItOff() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let address = try #require(URL(string: "https://example.test/start"))
        let other = try #require(URL(string: "https://example.org/notes"))
        browser.profile.favorites.update {
            $0.pinned = [Favorite(title: "First", url: address), Favorite(title: "", url: other)]
        }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let tab = window.openTab(beside: first)
        let page = try startPage(of: tab)
        let row = try part("favorites", of: page)
        #expect(children(of: row).map { seen($0).label } == ["First", "example.org"])
        #expect(page.tiles.map(\.hue) == [BookmarkLook.hue(for: address), .purple])

        press(try #require(children(of: row).first))
        await settleTab(tab)
        #expect(tab.current == address)
        #expect(tab.title == "First")
        #expect(window.selectedTab === tab && first.current == InternalPage.start.url)
        #expect(window.content(of: tab) === tab.viewport)

        // Unpinning from the menu bar, or from the tile on the other start page.
        #expect(window.pinnedFavorite?.url == address)
        window.unpinFromFavorites(nil)
        #expect(browser.profile.favorites.value.pinned.map(\.url) == [other])
        let remaining = try startPage(of: first)
        let tileMenu = try #require(remaining.tiles.first?.contextMenu())
        #expect(tileMenu.items.map(\.title) == ["Remove from Favorites"])
        let remove = try #require(tileMenu.items.first?.action)
        #expect(NSApp.sendAction(remove, to: tileMenu.items.first?.target, from: tileMenu.items.first))
        #expect(browser.profile.favorites.value.pinned.isEmpty)
        remaining.layoutSubtreeIfNeeded()
        #expect(identifiers(children(of: remaining)) == ["start-search", "start-empty", "start-customize"])

        // Assistive technology removes a tile with its custom action.
        browser.profile.favorites.update { $0.pinned = [Favorite(title: "Notes", url: other)] }
        let action = try #require(remaining.tiles.first?.accessibilityCustomActions()?.first)
        #expect(action.name == "Remove from Favorites")
        #expect(action.handler?() == true)
        #expect(browser.profile.favorites.value.pinned.isEmpty)

        // The tile's menu opens as a kit menu, and its item takes the tile off.
        browser.profile.favorites.update { $0.pinned = [Favorite(title: "Notes", url: other)] }
        defer { KitMenu.dismiss() }
        #expect(remaining.tiles.first?.accessibilityPerformShowMenu() == true)
        let shown = try #require(KitMenu.shown)
        #expect(shown.label == "Favorite" && shown.isShown)
        let list = try #require(children(of: shown.levels[0].panel.surface).first)
        let items = children(of: list)
        #expect(
            items.map { seen($0) } == [
                Seen(
                    identifier: "favorite-menu.remove-from-favorites",
                    role: .menuItem,
                    label: "Remove from Favorites"
                )
            ]
        )
        press(try #require(items.first))
        #expect(KitMenu.shown == nil)
        #expect(browser.profile.favorites.value.pinned.isEmpty)
    }

    @Test func groupChipsFollowTheStripAndAChipSelectsIntoItsGroup() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let start = browser.openTab()
        let window = try #require(start.host as? BrowserWindow)
        let page = try startPage(of: start)
        #expect(!identifiers(children(of: page)).contains("start-groups"))

        let second = window.openTab(beside: start)
        let third = window.openTab(beside: second)
        let reading = try #require(window.groupTabs([second.id, third.id], name: "Reading", color: .green))
        window.select(start)
        #expect(window.toggleGroup(reading))
        page.layoutSubtreeIfNeeded()
        #expect(
            identifiers(children(of: page)) == [
                "start-search", "start-empty", "start-groups", "start-customize",
            ]
        )
        let groups = try part("start-groups", of: page)
        #expect(seen(groups) == Seen(identifier: "start-groups", role: .group, label: "Tab Groups"))
        #expect(
            children(of: groups).map(seen) == [
                Seen(identifier: "start-group-1", role: .button, label: "Reading")
            ]
        )
        #expect((children(of: groups).first as? NSAccessibilityProtocol)?.accessibilityValue() as? Int == 2)

        // The page follows the strip while it is shown.
        window.updateGroup(reading, name: "Work")
        let fourth = window.openTab()
        let later = try #require(window.groupTabs([fourth.id], name: "", color: .orange))
        window.select(start)
        page.layoutSubtreeIfNeeded()
        #expect(children(of: groups).map { seen($0).label } == ["Work", "Orange Group"])
        #expect(page.chips.map(\.group.count) == [2, 1])

        // Pressing a chip opens its group and selects the group's first tab.
        press(try #require(children(of: groups).first))
        #expect(window.strip.selected == second.id)
        #expect(window.strip.groups.first { $0.id == reading }?.isCollapsed == false)

        window.ungroup(reading)
        window.ungroup(later)
        window.select(start)
        page.layoutSubtreeIfNeeded()
        #expect(!identifiers(children(of: page)).contains("start-groups"))
    }

    @Test func theSearchFieldHandsTheKeyboardToTheAddressFieldAndCustomizeOpensSettings() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let start = browser.openTab()
        let window = try #require(start.host as? BrowserWindow)
        let page = try startPage(of: start)
        #expect(window.window?.makeFirstResponder(nil) == true)
        #expect(!window.address.isEditing)
        press(try part("start-search", of: page))
        #expect(window.address.isEditing)
        let editor = try #require(window.window?.firstResponder as? NSTextView)
        #expect(editor.delegate === window.address.keyView)

        press(try part("start-customize", of: page))
        let settings = try #require(window.selectedTab)
        #expect(settings.page == .settings(.appearance))
        #expect(window.strip.tabs.count == 2)
        // A second press, from another start page, selects the same settings tab.
        let other = window.openTab(beside: settings)
        press(try part("start-customize", of: try startPage(of: other)))
        #expect(window.selectedTab === settings)
        #expect(window.strip.tabs.count == 3)
    }

    @Test func tabFromTheAddressFieldGoesThroughTheControlsInReadingOrderAndRoundAgain() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let start = browser.openTab()
        let window = try #require(start.host as? BrowserWindow)
        let host = try #require(window.window)
        let page = try startPage(of: start)
        /// Where Tab goes from the address field, then from each control until it comes round.
        func visited(backward: Bool = false) throws -> [String] {
            // The controls take the keyboard with full keyboard access; the test does not depend on
            // the system setting.
            for control in [page.search, page.empty.importButton, page.customize] + page.tiles + page.chips {
                control.keyboardFocus = .always
            }
            page.layoutSubtreeIfNeeded()
            window.openLocation(nil)
            let editor = try #require(host.firstResponder as? NSTextView)
            editor.doCommand(
                by: backward ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:))
            )
            var names: [String] = []
            while let view = host.firstResponder as? NSView, !names.contains(view.accessibilityIdentifier()),
                names.count < 10
            {
                names.append(view.accessibilityIdentifier())
                host.selectNextKeyView(nil)
            }
            return names
        }
        #expect(try visited() == ["start-search", "start-import", "start-customize"])

        // Favorites and group chips take their places in the order they are read; the empty state
        // goes with its button.
        let second = window.openTab(beside: start)
        await open("/start", in: second)
        window.pinToFavorites(nil)
        let third = window.openTab(beside: second, selected: false)
        try #require(window.groupTabs([second.id, third.id], name: "Reading", color: .green) != nil)
        window.select(start)
        #expect(try visited() == ["start-search", "favorite-1", "start-group-1", "start-customize"])
        // Shift-Tab enters at the end.
        #expect(try visited(backward: true).first == "start-customize")
    }

    @Test(arguments: Scheme.allCases)
    func thePagePaintsItsColoursAndCornerGridsInBothSchemes(scheme: Scheme) throws {
        let theme = Theme.resolve(scheme: scheme, accent: .blue)
        func picture(width: CGFloat) throws -> NSBitmapImageRep {
            let page = StartPage()
            page.appearance = scheme.appearance
            page.frame = NSRect(x: 0, y: 0, width: width, height: 684)
            return try #require(Offscreen.bitmap(of: page))
        }
        let wide = try picture(width: 1280)
        // The page between the column and the grids, and the inside of the search field.
        #expect(wide.rgba(x: 700, y: 100) == StartPageStyle.page(theme))
        #expect(wide.rgba(x: 760, y: 174) == StartPageStyle.search([], theme).fill)
        // The dot nearest the top-right corner is drawn, the space between dots is not.
        #expect(wide.rgba(x: 1259, y: 19) != StartPageStyle.page(theme))
        #expect(wide.rgba(x: 1249, y: 30) == StartPageStyle.page(theme))
        // The same place on a narrower page has no grid.
        let narrow = try picture(width: 1000)
        #expect(narrow.rgba(x: 979, y: 19) == StartPageStyle.page(theme))
        #expect(narrow.rgba(x: 19, y: 663) == StartPageStyle.page(theme))
        #expect(wide.rgba(x: 19, y: 663) != StartPageStyle.page(theme))
    }
}
