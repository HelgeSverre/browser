import AppKit
import Interface
import Profile
import Synchronization
import Testing
import Web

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

    @Test func midiPromptsNameTheRequesterAndExplainDeviceReprogrammingOnlyForSysEx() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        let answers = Mutex<[ScriptPermissionState]>([])
        tab.permissions.requestPermission(.init(name: "midi", site: origin, hasTransientActivation: true)) {
            state in
            answers.withLock { $0.append(state) }
        }
        await eventually { !tab.permissions.pending.isEmpty || !answers.withLock { $0.isEmpty } }
        let chip = try #require(window.address.chips.first)
        #expect(seen(chip) == Seen(identifier: "address-chip.0", role: .button, label: "MIDI devices"))
        chip.performPress()
        let prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.title.contains("example.test"))
        #expect(prompt.model.title.contains("MIDI devices"))
        #expect(!prompt.model.details.joined().contains("reprogram"))
        #expect(prompt.firstKeyView !== (try promptButton("allow", in: window)))
        try promptButton("allow", in: window).performPress()
        #expect(answers.withLock { $0 } == [.granted])

        let frame = "https://frame.test"
        tab.permissions.requestPermission(
            .init(name: "midi", site: origin, origin: frame, sysex: true, hasTransientActivation: true)
        ) { state in answers.withLock { $0.append(state) } }
        await eventually { !tab.permissions.pending.isEmpty }
        try #require(window.address.chips.first).performPress()
        let stronger = try #require(window.permissionPanel.prompt)
        #expect(stronger.model.title.contains("frame.test"))
        #expect(stronger.model.title.contains("System Exclusive"))
        #expect(stronger.model.details.joined().contains("example.test"))
        #expect(stronger.model.details.joined().contains("reprogram"))
        try promptButton("allow", in: window).performPress()
        #expect(answers.withLock { $0 } == [.granted, .granted])

        window.showSiteSettings(nil)
        let settings = try #require(window.permissionPanel.prompt)
        let row = try #require(
            settings.model.permissions.first { $0.label.contains("SysEx") && $0.label.contains("frame.test") }
        )
        let ask = try #require(row.options.firstIndex(of: "Ask"))
        settings.onPermissionChange?(row.identifier, ask)
        #expect(tab.permissions.state(of: .midiSysex, origin: origin, embeddedOrigin: frame) == .prompt)
        #expect(tab.permissions.state(of: .midi, origin: origin) == .granted)
    }

    @Test func changingSavedMIDIAccessWakesAnIdlePageAndUpdatesBothStatusesBeforeDispatch() async throws {
        let browser = makeBrowser()
        let (_, tab) = try openWindow(browser)
        defer { tab.close() }
        tab.permissions.set(.allow, for: .midiSysex, origin: origin)
        await load("/start", in: tab)
        let console = try #require(await tab.viewport.content.console)
        await tab.viewport.evaluate(
            """
            Promise.all([false,true].map(sysex => navigator.permissions.query({name:"midi", sysex}))).then(pair => {
              const read = () => pair.map(s => s.state).join();
              document.title = read();
              pair.forEach(s => s.onchange = () => document.title += "|" + read());
            })
            """,
            in: console
        )
        await settle(tab)
        try #require(tab.title == "granted,granted")
        browser.profile.permissions.forget(.midiSysex, site: origin)
        try await waitFor { tab.title != "granted,granted" }
        #expect(tab.title == "granted,granted|prompt,prompt|prompt,prompt")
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

    @Test func aRequestToShareNamesTheSiteHasNothingToAnswerAndARefusalByMacOSCanBeTriedAgain() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        let actions = Mutex<[TabPermissions.SurfaceAction]>([])
        let id = UUID()
        func pickerOpens() {
            tab.permissions.choosingSurface(id, origin: origin) { action in
                actions.withLock { $0.append(action) }
            }
        }

        // While the macOS picker is open the window names the site. The picker is the only consent.
        pickerOpens()
        #expect(window.address.chips.map(\.title) == ["Choosing what to share"])
        #expect(window.address.chips.map(\.tone) == [.ask])
        #expect(PermissionCopy.indicator(for: tab.permissions, isShown: true) == .none)
        window.address.chips[0].performPress()
        var prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.title == "Choose what example.test can see")
        #expect(prompt.model.actions.isEmpty, "The picker is where the user consents and cancels.")
        #expect(prompt.model.middleActions.isEmpty)
        #expect(prompt.model.remember == nil)
        #expect(prompt.model.facts.map(\.label) == ["Microphone", "Speaker", "Computer audio"])
        #expect(prompt.model.facts.map(\.value) == ["Not in use", "System default", "Not shared"])

        // macOS refuses the browser: the open prompt changes and the page keeps waiting.
        tab.permissions.surfaceWithheld(id)
        #expect(window.address.chips.map(\.title) == ["Screen sharing turned off"])
        #expect(window.address.chips.map(\.tone) == [.quiet])
        #expect(prompt.model.title == "Browser can’t share your screen")
        #expect(prompt.model.middleActions.map(\.title) == ["Open System Settings"])
        #expect(prompt.firstKeyView !== (try promptButton("retry", in: window)))
        try promptButton("retry", in: window).performPress()
        #expect(actions.withLock { $0 } == [.retry])
        #expect(tab.permissions.pending.count == 1, "Trying again keeps the request.")

        // The picker opens again, macOS refuses again, and this time the user gives up.
        pickerOpens()
        #expect(window.address.chips.map(\.title) == ["Choosing what to share"])
        tab.permissions.surfaceWithheld(id)
        window.address.chips[0].performPress()
        prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.actions.map(\.title) == ["Not Now", "Try Again"])
        try promptButton("not-now", in: window).performPress()
        #expect(actions.withLock { $0 } == [.retry, .cancel])
        #expect(tab.permissions.pending.isEmpty)
        #expect(window.address.chips.isEmpty, "Giving up leaves no sign of sharing.")
        #expect(window.permissionPanel.subject == nil)
    }

    @Test func aPickerLeftOpenShowsInEveryTabUntilItClosesOrTheUserDismissesIt() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        var leftOpen = true
        var forgotten = 0
        window.isPickerLeftOpen = { leftOpen }
        window.forgetLeftoverPicker = {
            forgotten += 1
            leftOpen = false
        }

        window.leftoverPickerChanged()
        #expect(window.address.chips.map(\.title) == ["macOS picker still open"])
        #expect(window.address.chips.map(\.tone) == [.quiet])
        window.address.chips[0].performPress()
        #expect(window.permissionPanel.subject == .leftoverPicker)
        let prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.title == "The macOS picker is still open")
        #expect(prompt.model.actions.map(\.title) == ["Dismiss"])

        // The user closes the picker: the chip and the notice go by themselves.
        leftOpen = false
        window.leftoverPickerChanged()
        #expect(window.address.chips.isEmpty)
        #expect(window.permissionPanel.subject == nil)

        // macOS did not report the close: the user dismisses the notice.
        leftOpen = true
        window.leftoverPickerChanged()
        window.address.chips[0].performPress()
        try promptButton("forget-picker", in: window).performPress()
        #expect(forgotten == 1)
        #expect(window.address.chips.isEmpty)
        #expect(window.permissionPanel.subject == nil)
    }

    @Test func aPageThatAsksForSoundGetsACheckboxThatIsOffUntilTheUserTurnsItOn() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        let id = UUID()
        tab.permissions.choosingSurface(id, origin: origin, offersAudio: true) { _ in }
        window.address.chips[0].performPress()
        let prompt = try #require(window.permissionPanel.prompt)
        #expect(prompt.model.remember?.title == "Also share computer audio")
        #expect(!prompt.isRemembering)
        #expect(prompt.model.facts.last?.value == "Not shared")
        #expect(!tab.permissions.surfaceSharesAudio(id))

        let box = try #require(descendants(of: prompt).compactMap { $0 as? DetailCheckbox }.first)
        box.performPress()
        #expect(tab.permissions.surfaceSharesAudio(id))
        #expect(prompt.isRemembering)
        #expect(prompt.model.facts.last?.value == "Goes along with what you pick")

        // Sound that goes along shows in the chip and the panel while sharing.
        tab.permissions.surfaceSettled(id)
        let withSound = [SharedSurface(kind: .window, name: "Notes", sound: true)]
        tab.permissions.began(.screen, origin: origin)
        #expect(
            PermissionCopy.chips(for: tab.permissions, site: origin, shared: withSound).map(\.title)
                == ["Sharing a window with sound"]
        )
        let panel = PermissionCopy.sitePanel(
            for: origin,
            live: [.screen],
            refused: [],
            shared: withSound,
            rows: []
        )
        #expect(panel.facts.last?.value == "Shared")
        #expect(panel.remember == nil)
    }

    @Test func sharingDuringACallShowsBothAndEachHasItsOwnStop() async throws {
        let browser = makeBrowser()
        let (window, tab) = try openWindow(browser)
        defer { tab.close() }
        await load("/start", in: tab)
        tab.permissions.began(.microphone, origin: origin)
        tab.permissions.began(.screen, origin: origin)
        await eventually { window.address.chips.count == 2 }
        #expect(window.address.chips.map(\.title) == ["In use", "Sharing"])
        #expect(window.address.chips.map(\.tone) == [.live, .live])

        window.address.chips[1].performPress()
        let panel = try #require(window.permissionPanel.prompt)
        #expect(panel.model.title == "example.test can see what you share and is using your microphone")
        #expect(panel.model.middleActions.map(\.title) == ["Stop Sharing", "Stop Microphone"])
        #expect(panel.model.middleActions.map(\.identifier) == ["stop-sharing", "stop"])
        #expect(panel.model.facts.last?.value == "Not shared")

        // When the share ends the call's devices stay, and so does their sign.
        tab.permissions.ended(.screen, origin: origin)
        await eventually { window.address.chips.count == 1 }
        #expect(window.address.chips.map(\.title) == ["In use"])
        #expect(panel.model.title == "example.test is using your microphone")
        #expect(panel.model.middleActions.map(\.title) == ["Stop Microphone"])
        #expect(panel.model.facts.isEmpty)
    }

    @Test(arguments: [
        (SharedSurface(kind: .window, name: "Notes", owner: "Editor"), "one of your windows", "Notes"),
        (SharedSurface(kind: .window), "one of your windows", "A window"),
        (SharedSurface(kind: .screen), "your screen", "Entire screen"),
        (SharedSurface(kind: .application, name: "Editor"), "one of your apps", "Editor"),
        (SharedSurface(kind: .unknown), "what you share", "A window or screen"),
    ])
    func theSitePanelSaysWhatIsSharedAndWhichSoundGoesAlong(
        surface: SharedSurface,
        seen: String,
        named: String
    ) {
        let sound = PermissionCopy.Sound(microphone: "Headset", outputs: ["Desk speakers", "Headphones"])
        let model = PermissionCopy.sitePanel(
            for: origin,
            live: [.screen],
            refused: [],
            shared: [surface],
            sound: sound,
            rows: []
        )
        #expect(model.title == "example.test can see \(seen)")
        #expect(model.sources.map(\.title) == [named])
        #expect(model.details[0].contains("everything on that screen") == (surface.kind == .screen))
        #expect(model.facts.map(\.value) == ["Headset", "Desk speakers, Headphones", "Not shared"])
        #expect(model.middleActions.map(\.title) == ["Stop Sharing"])
        #expect(model.middleActions.map(\.kind) == [.destructive])

        // One shared surface can be swapped from the panel. The button never stands first.
        let swappable = PermissionCopy.sitePanel(
            for: origin,
            live: [.microphone, .screen],
            refused: [],
            shared: [surface],
            canChangeShared: true,
            sound: sound,
            rows: []
        )
        #expect(
            swappable.middleActions.map(\.title) == [
                "Stop Sharing", "Share Something Else", "Stop Microphone",
            ]
        )
        #expect(swappable.middleActions.map(\.identifier) == ["stop-sharing", "change-share", "stop"])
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
