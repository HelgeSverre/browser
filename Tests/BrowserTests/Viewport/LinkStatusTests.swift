import AppKit
import Interface
import Testing

@testable import Browser
@testable import Web

@Suite("Link addresses")
struct LinkAddressTests {
    /// A link's address resolved against a document at `https://example.org/guides/start?page=2#top`,
    /// then split into the scheme, the primary text and the rest.
    @Test(
        arguments: [
            // A path, a query and a fragment follow the host.
            (
                "https://example.org/guides/layout?view=single#algorithm", "https://", "example.org",
                "/guides/layout?view=single#algorithm"
            ),
            // The port stays with the host. The user name and password are left out.
            ("https://reader:secret@example.org:8443/inbox", "https://", "example.org:8443", "/inbox"),
            ("http://[::1]:8080/", "http://", "[::1]:8080", "/"),
            // An internationalised host is shown as the address gives it.
            ("https://xn--bcher-kva.example/", "https://", "xn--bcher-kva.example", "/"),
            ("https://example.org", "https://", "example.org", "/"),
            // A relative address is resolved against the document, as a click resolves it.
            ("layout?view=single", "https://", "example.org", "/guides/layout?view=single"),
            ("//cdn.example.org/a", "https://", "cdn.example.org", "/a"),
            ("  ../about \n", "https://", "example.org", "/about"),
            ("%2e./about", "https://", "example.org", "/about"),
            // An empty address is the document itself, without its fragment.
            ("", "https://", "example.org", "/guides/start?page=2"),
            // A script address shows only its scheme, never its code.
            ("javascript:alert(1)", "javascript:", "", ""),
            ("JavaScript:void(0)", "javascript:", "", ""),
            // An address without a host shows what follows its scheme as the primary text.
            ("mailto:hello@example.org", "mailto:", "hello@example.org", ""),
        ]
    )
    func splitsTheResolvedAddress(href: String, scheme: String, host: String, rest: String) throws {
        let base = try #require(URL(string: "https://example.org/guides/start?page=2#top"))
        let url = try #require(DocumentLink(href: href, target: nil, base: base).destination)
        #expect(LinkAddress(url) == LinkAddress(scheme: scheme, host: host, rest: rest))
    }
}

/// The address of a hovered link, in the same series as the other AppKit cases. The pointer is
/// replaced by the events the viewport's tracking area would receive, and the pill's delays end
/// when a test says so.
extension ViewportTests {
    @MainActor
    private struct HoverPage {
        let browser: Browser
        let tab: BrowserTab
        let window: BrowserWindow
        let delays: ManualDelays

        var status: LinkStatus { window.linkStatus }
        var pill: StatusPill { status.pill }
        var viewport: Viewport { tab.viewport }
    }

    private func hoverPage(path: String = "/hover") async throws -> HoverPage {
        let browser = makeBrowser()
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let delays = ManualDelays()
        window.linkStatus.scheduler = delays
        tab.addressText = "https://example.test" + path
        tab.go()
        await tab.loading?.value
        await tab.viewport.drawing?.value
        return HoverPage(browser: browser, tab: tab, window: window, delays: delays)
    }

    /// Moves the pointer to a point in the viewport.
    private func move(_ viewport: Viewport, to point: CGPoint) throws {
        viewport.mouseMoved(
            with: try mouseEvent(.mouseMoved, in: viewport, at: CGRect(origin: point, size: .zero))
        )
    }

    private func guideLink(_ page: HoverPage) throws -> CGPoint {
        let link = try #require(page.viewport.frameData?.links.first { $0.href.hasPrefix("guide") })
        return CGPoint(x: link.rect.midX, y: link.rect.midY)
    }

    /// A point between the two links, over neither.
    private var gap: CGPoint { CGPoint(x: 20, y: 60) }

    @Test func aFrameShowsTheAddressItsLinkOpensAndHidesTheEmbeddingLink() async throws {
        let page = try await hoverPage(path: "/frame")
        defer { for tab in page.browser.tabs { tab.close() } }
        let viewport = page.viewport
        try await waitFor { viewport.frameData?.focusTargets.contains { $0.href == "next" } == true }

        let next = CGPoint(x: 10, y: 10)
        try move(viewport, to: next)
        let address = "https://child.test/docs/guides/next"
        #expect(page.status.address?.text == address)
        try move(viewport, to: CGPoint(x: 10, y: 30))
        #expect(page.status.address?.text == "javascript:")
        // The empty area in the child still covers the link wrapping the frame.
        try move(viewport, to: CGPoint(x: 10, y: 50))
        #expect(page.status.phase == .leaving)

        try click(viewport, at: CGRect(origin: next, size: .zero))
        await viewport.pageTasks?.value
        let opened = try #require(page.browser.tabs.first { $0 !== page.tab })
        await opened.loading?.value
        #expect(opened.current?.absoluteString == address)
        #expect(page.pill.isHidden)
    }

    @Test func aClickInAFrameNavigatesTheFrameUnlessItNamesTheTabOrANewOne() async throws {
        let page = try await hoverPage(path: "/framed")
        defer { for tab in page.browser.tabs { tab.close() } }
        let viewport = page.viewport
        func focusTargets() -> [String] { viewport.frameData?.focusTargets.compactMap(\.href) ?? [] }
        try await waitFor { focusTargets() == ["/next", "/two"] }
        let plain = CGRect(x: 10, y: 10, width: 0, height: 0)

        try click(viewport, at: plain, modifiers: .command)
        try await waitFor { page.browser.tabs.count == 2 }
        let opened = try #require(page.browser.tabs.first { $0 !== page.tab })
        await opened.loading?.value
        #expect(opened.current?.path == "/next")
        #expect(focusTargets() == ["/next", "/two"])

        try click(viewport, at: plain)
        try await waitFor { focusTargets().isEmpty }
        #expect(page.tab.current?.path == "/framed")
        #expect(page.browser.tabs.count == 2)

        // The frame added nothing to the tab's history, so one step back leaves the page.
        page.tab.previous()
        await page.tab.loading?.value
        #expect(page.tab.current?.path != "/framed")
        page.tab.next()
        await page.tab.loading?.value
        try await waitFor { focusTargets() == ["/next", "/two"] }
        try click(viewport, at: CGRect(x: 10, y: 30, width: 0, height: 0))
        try await waitFor { page.tab.current?.path == "/two" }
    }

    @Test func hoveringALinkShowsTheAddressItOpensAtTheBottomOfThePage() async throws {
        let page = try await hoverPage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let pill = page.pill
        let area = try #require(pill.superview)
        #expect(pill.isHidden)

        try move(page.viewport, to: try guideLink(page))
        #expect(page.status.phase == .shown)
        #expect(!pill.isHidden)
        #expect(pill.alphaValue == 1)
        // The address as a click would open it, resolved against the page.
        #expect(
            [pill.prefix, pill.primary, pill.tail] == [
                "https://", "example.test", "/guide/layout?view=single#top",
            ]
        )
        // Six in from the bottom leading corner of the page area, at most half of it wide.
        let widest = (area.bounds.width / 2 - 6).rounded(.down)
        #expect(pill.frame == NSRect(x: 6, y: 6, width: min(pill.fittingSize.width, widest), height: 24))
        // Above every page, also one added later, and under nothing but the panels over the window.
        let other = page.window.openTab(selected: false)
        #expect(area.subviews.last === pill)
        other.close()

        // Following the pointer to the next link shows that one, with nothing waiting.
        try move(page.viewport, to: CGPoint(x: 20, y: 200))
        #expect(page.status.address?.text == "mailto:hello@example.test")
        #expect([pill.prefix, pill.primary, pill.tail] == ["mailto:", "hello@example.test", ""])
        #expect(page.delays.delays.isEmpty)

        // With the bookmarks bar at the bottom, the pill stays in the page area, above the bar.
        page.browser.profile.settings.update { $0.bookmarksPosition = .bottom }
        let bar = page.window.bookmarks.bar
        #expect(!bar.isHidden)
        #expect(pill.convert(pill.bounds, to: nil).minY >= bar.convert(bar.bounds, to: nil).maxY + 6)

        // A same-document URL change can change a relative link without changing its layout.
        let evaluate = try #require(page.tab.console?.evaluate)
        await evaluate("history.replaceState(null, '', '/chapter/start')")
        await page.viewport.drawing?.value
        try move(page.viewport, to: try guideLink(page))
        #expect(page.status.address?.text == "https://example.test/chapter/guide/layout?view=single#top")
    }

    @Test func leavingALinkHidesTheAddressAfterAMoment() async throws {
        let page = try await hoverPage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let pill = page.pill
        try move(page.viewport, to: try guideLink(page))

        try move(page.viewport, to: gap)
        #expect(page.status.phase == .leaving)
        #expect(!pill.isHidden)
        #expect(page.delays.delays == [StatusPillStyle.hideDelay])
        #expect(StatusPillStyle.hideDelay == 0.15)
        // Coming back before the delay ends keeps it, with nothing waiting.
        try move(page.viewport, to: try guideLink(page))
        #expect(page.status.phase == .shown)
        #expect(page.delays.delays.isEmpty)

        try move(page.viewport, to: gap)
        page.delays.end()
        #expect(page.status.phase == .fading)
        #expect(!pill.isHidden)
        #expect(page.delays.delays == [StatusPillStyle.fadeDuration])
        page.delays.end()
        #expect(page.status.phase == .hidden)
        #expect(pill.isHidden)
        #expect(pill.alphaValue == 1)

        // Entering a link while it fades shows it again at once.
        try move(page.viewport, to: try guideLink(page))
        try move(page.viewport, to: gap)
        page.delays.end()
        try move(page.viewport, to: try guideLink(page))
        #expect(page.status.phase == .shown)
        #expect(pill.alphaValue == 1)
        #expect(page.delays.delays.isEmpty)
    }

    @Test func aTabSwitchANavigationAndAnInternalPageHideTheAddressAtOnce() async throws {
        let page = try await hoverPage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let pill = page.pill
        let guide = try guideLink(page)

        try move(page.viewport, to: guide)
        let other = page.window.openTab()
        #expect(pill.isHidden)
        #expect(page.delays.delays.isEmpty)
        // A tab in the background shows nothing.
        try move(page.viewport, to: CGPoint(x: guide.x + 1, y: guide.y))
        #expect(pill.isHidden)
        page.window.select(page.tab)
        #expect(pill.isHidden)
        other.close()

        try move(page.viewport, to: guide)
        #expect(!pill.isHidden)
        page.tab.addressText = "https://example.test/hover?again"
        page.tab.go()
        #expect(pill.isHidden)
        #expect(page.delays.delays.isEmpty)
        await page.tab.loading?.value
        await page.viewport.drawing?.value

        try move(page.viewport, to: try guideLink(page))
        #expect(!pill.isHidden)
        page.tab.show(.start)
        #expect(pill.isHidden)
        #expect(page.delays.delays.isEmpty)
    }

    @Test func theAddressMovesToTheTrailingCornerWhenThePointerIsWhereItWouldBe() async throws {
        let page = try await hoverPage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let pill = page.pill
        let area = try #require(pill.superview)
        try move(page.viewport, to: CGPoint(x: area.bounds.midX, y: 200))
        let leading = pill.frame
        #expect(leading.minX == 6)

        // The pointer, still over the link filling the page, moves to where the pill is.
        let corner = page.viewport.convert(NSPoint(x: leading.minX + 4, y: leading.midY), from: area)
        try move(page.viewport, to: corner)
        #expect(page.status.phase == .shown)
        #expect(
            pill.frame
                == NSRect(x: area.bounds.maxX - 6 - leading.width, y: 6, width: leading.width, height: 24)
        )

        try move(page.viewport, to: CGPoint(x: area.bounds.midX, y: 200))
        #expect(pill.frame == leading)
    }

    @Test func pointerEventsReachThePageUnderTheAddress() async throws {
        let page = try await hoverPage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let pill = page.pill
        try move(page.viewport, to: try guideLink(page))
        #expect(!pill.isHidden)

        let host = try #require(page.window.window)
        let root = try #require(host.contentView)
        let inWindow = pill.convert(NSPoint(x: pill.bounds.midX, y: pill.bounds.midY), to: nil)
        let target = root.hitTest(root.superview?.convert(inWindow, from: nil) ?? inWindow)
        #expect(target === page.viewport)

        let point = page.viewport.convert(inWindow, from: nil)
        let spot = CGRect(origin: point, size: .zero)
        try #require(target).mouseDown(with: try mouseEvent(.leftMouseDown, in: page.viewport, at: spot))
        try #require(target).mouseUp(with: try mouseEvent(.leftMouseUp, in: page.viewport, at: spot))
        await page.viewport.pageTasks?.value
        #expect(page.tab.title == "down \(Int(point.x.rounded())) \(Int(point.y.rounded()))")
    }
}
