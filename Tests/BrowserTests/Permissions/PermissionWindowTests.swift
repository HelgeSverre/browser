import AppKit
import Interface
import Profile
import Synchronization
import Testing

@testable import Browser

extension ViewportTests {
    private var origin: String { "https://example.test" }

    /// The button of the open permission popover whose identifier ends in `name`.
    private func promptButton(_ name: String, in window: BrowserWindow) throws -> Interface.Button {
        let prompt = try #require(window.permissionPanel.prompt)
        let buttons = ([prompt] + descendants(of: prompt)).compactMap { $0 as? Interface.Button }
        return try #require(buttons.first { $0.accessibilityIdentifier().hasSuffix("." + name) })
    }

    @Test func aRequestWaitsBehindAChipAndItsPromptAnswersIt() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        #expect(window.address.showsSite == false)
        await load("/start", in: tab)
        #expect(window.address.showsSite)
        #expect(window.address.chips.isEmpty)

        let answers = Mutex<[TabPermissions.State]>([])
        tab.permissions.request([.location], origin: origin, hasActivation: true) { state in
            answers.withLock { $0.append(state) }
        }
        await eventually { !window.address.chips.isEmpty }
        #expect(window.address.chips.map(\.title) == ["Location"])
        #expect(window.address.chips.map(\.tone) == [.ask])
        #expect(
            seen(window.address.chips[0])
                == Seen(identifier: "address-chip.0", role: .button, label: "Location")
        )

        window.address.chips[0].performPress()
        let request = try #require(tab.permissions.pending.first)
        #expect(window.permissionPanel.subject == .request(request.id))
        #expect(window.address.chips[0].isOn)
        let prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.title == "example.test wants to know your location")
        // Return presses the focused control, so the keyboard must not start on Allow.
        #expect(prompt.firstKeyView !== (try promptButton("allow", in: window)))

        try promptButton("allow", in: window).performPress()
        #expect(answers.withLock { $0 } == [.granted])
        #expect(window.permissionPanel.subject == nil)
        #expect(window.address.chips.isEmpty)
        #expect(browser.profile.permissions.value.entries.isEmpty, "Remember is off by default.")
        #expect(tab.permissions.state(of: .location, origin: origin) == .granted)
    }

    @Test func aBackgroundTabWaitsWithADotAndCaptureShowsInTheTabAndTheAddressField() async throws {
        let browser = makeBrowser()
        let (window, first) = try openWindow(browser)
        await load("/start", in: first)
        let second = browser.openTab()
        defer { for tab in browser.tabs { tab.close() } }
        #expect(window.selectedTab === second)

        first.permissions.request([.camera], origin: origin, hasActivation: true) { _ in }
        await eventually { !first.permissions.pending.isEmpty }
        #expect(PermissionCopy.indicator(for: first.permissions, isShown: false) == .waiting)
        #expect(window.address.chips.isEmpty, "The tab in front did not ask.")
        #expect(window.permissionPanel.subject == nil)

        window.select(first)
        #expect(window.address.chips.map(\.title) == ["Camera"])
        #expect(PermissionCopy.indicator(for: first.permissions, isShown: true) == .none)

        first.permissions.answer(try #require(first.permissions.pending.first), allow: true, remember: false)
        first.permissions.began(.camera, origin: origin)
        await eventually { window.address.chips.map(\.title) == ["In use"] }
        #expect(window.address.chips.map(\.tone) == [.live])
        #expect(
            PermissionCopy.indicator(for: first.permissions, isShown: true)
                == .capture(.camera, label: "Using the camera")
        )

        // The chip opens the site panel, where the answer for the site can be changed.
        window.address.chips[0].performPress()
        #expect(window.permissionPanel.subject == .site(origin))
        let panel = try #require(window.permissionPanel.prompt)
        #expect(panel.model.title == "example.test is using your camera")
        #expect(panel.model.permissions.first?.options == ["Allowed this time", "Ask", "Allow", "Block"])
        panel.onPermissionChange?(SiteCapability.camera.rawValue, 3)
        #expect(browser.profile.permissions.value.answer(for: .camera, site: origin) == .block)
        #expect(first.permissions.state(of: .camera, origin: origin) == .denied)
    }

    @Test func leavingTheSiteEndsWhatWasAllowedForTheVisitAndARefusalShowsAsBlocked() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        tab.permissions.request([.clipboardRead], origin: origin, hasActivation: true) { _ in }
        await eventually { !tab.permissions.pending.isEmpty }
        tab.permissions.answer(try #require(tab.permissions.pending.first), allow: true, remember: false)
        await load("/two", in: tab)
        #expect(tab.permissions.state(of: .clipboardRead, origin: origin) == .granted, "Same origin.")

        browser.profile.permissions.remember(.block, for: .location, site: origin)
        tab.permissions.request([.location], origin: origin, hasActivation: true) { _ in }
        await eventually { !window.address.chips.isEmpty }
        #expect(window.address.chips.map(\.title) == ["Blocked"])
        #expect(window.address.chips.map(\.tone) == [.quiet])

        tab.show(.start)
        #expect(tab.permissions.state(of: .clipboardRead, origin: origin) == .prompt)
        #expect(window.address.showsSite == false)
        #expect(window.address.chips.isEmpty)
    }

    /// A frame asks in the name of the page it is on, whatever its own origin.
    @Test(arguments: [nil, "", "sandbox='allow-scripts'"])
    func aPageThatAsksForItsLocationReachesTheTabAsAWaitingRequest(frame attributes: String?) async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        let console = try #require(await tab.viewport.content.console)
        let ask = "navigator.geolocation.getCurrentPosition(() => {}, () => {})"
        let script =
            attributes.map {
                """
                document.body.insertAdjacentHTML("beforeend",
                  `<iframe \($0) allow="geolocation *" srcdoc="<script>\(ask)</script>"></iframe>`)
                """
            } ?? ask
        _ = try await tab.viewport.content.evaluateConsole(script, in: console)
        try await waitFor { !tab.permissions.pending.isEmpty }
        let request = try #require(tab.permissions.pending.first)
        #expect(request.capabilities == [.location])
        #expect(request.origin == origin)
        #expect(window.address.chips.map(\.title) == ["Location"])
        tab.permissions.answer(request, allow: false, remember: true)
        #expect(browser.profile.permissions.value.answer(for: .location, site: origin) == .block)
    }

    @Test func answeringOnePromptOpensTheNextAndAFragmentNavigationKeepsBoth() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        window.window?.orderFront(nil)
        for capability in [SiteCapability.location, .clipboardRead] {
            tab.permissions.request([capability], origin: origin, hasActivation: true) { _ in }
        }
        await eventually { tab.permissions.pending.count == 2 }
        await load("/start#part", in: tab)
        let waiting = tab.permissions.pending
        try #require(waiting.map(\.capabilities) == [[.location], [.clipboardRead]])

        window.presentWaitingRequest()
        #expect(window.permissionPanel.subject == .request(waiting[0].id))
        try promptButton("allow", in: window).performPress()
        #expect(window.permissionPanel.subject == .request(waiting[1].id))
        #expect(window.permissionPanel.isShown)
        await load("/two", in: tab)
        #expect(tab.permissions.pending.isEmpty)
        #expect(window.permissionPanel.subject == nil)
    }

    @Test func aWindowThatAPageOpenedAsksInItsOwnTab() async throws {
        let browser = makeBrowser()
        let (window, opener) = try openWindow(browser)
        defer { for tab in browser.tabs { tab.close() } }
        // A page may open a window only after the user acted in it, and only a page with a script is
        // told about a key.
        await load("/two", in: opener)
        opener.viewport.keyDown(with: try keyEvent("a", code: 0, in: try #require(window.window)))
        await opener.viewport.pageTasks?.value
        let console = try #require(await opener.viewport.content.console)
        await opener.viewport.evaluate("window.open('/two')", in: console)
        // Windows that can reach each other wait for messages, so the tasks of this one never end.
        try await waitFor { browser.tabs.contains { $0 !== opener && $0.current?.path == "/two" } }
        let popup = try #require(browser.tabs.first { $0 !== opener })
        let popupConsole = try #require(await popup.viewport.content.console)
        await popup.viewport.evaluate(
            "navigator.geolocation.getCurrentPosition(() => {}, () => {})",
            in: popupConsole
        )
        try await waitFor { !popup.permissions.pending.isEmpty || !opener.permissions.pending.isEmpty }
        #expect(popup.permissions.pending.map(\.origin) == [origin])
        #expect(opener.permissions.pending.isEmpty)
    }
}
