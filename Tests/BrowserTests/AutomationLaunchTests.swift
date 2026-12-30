import AppKit
import Automation
import CoreGraphics
import Foundation
import Networking
import Profile
import Testing

@testable import Browser

@Suite("Automation launch options and live adapter")
struct AutomationLaunchTests {
    // MARK: - CLI Launch Option Parsing

    @Test func defaultsWhenNoAutomationFlagsArePassed() {
        let options = AutomationLaunchOptions.parse(["Browser"])
        #expect(options.remoteDebuggingPort == nil)
        #expect(options.remoteDebuggingAddress == "127.0.0.1")
        #expect(options.headless == false)
        #expect(options.windowSize == nil)
        #expect(options.initialAddress == nil)
    }

    @Test func parsesRemoteDebuggingPortWithEqualsAndSpaceSyntax() {
        let explicit = AutomationLaunchOptions.parse(["Browser", "--remote-debugging-port=9222"])
        #expect(explicit.remoteDebuggingPort == 9222)
        #expect(explicit.initialAddress == nil)

        let ephemeral = AutomationLaunchOptions.parse(["Browser", "--remote-debugging-port", "0"])
        #expect(ephemeral.remoteDebuggingPort == 0)
        #expect(ephemeral.initialAddress == nil)

        let withURL = AutomationLaunchOptions.parse([
            "Browser", "--remote-debugging-port", "9333", "https://example.org/docs",
        ])
        #expect(withURL.remoteDebuggingPort == 9333)
        #expect(withURL.initialAddress == "https://example.org/docs")
    }

    @Test func rejectsInvalidRemoteDebuggingPorts() {
        for args in [
            ["Browser", "--remote-debugging-port=abc"],
            ["Browser", "--remote-debugging-port=-1"],
            ["Browser", "--remote-debugging-port=70000"],
            ["Browser", "--remote-debugging-port="],
            ["Browser", "--remote-debugging-port"],
            ["Browser", "--remote-debugging-port", "not-a-number"],
        ] {
            let options = AutomationLaunchOptions.parse(args)
            #expect(options.remoteDebuggingPort == nil)
            #expect(options.initialAddress == nil)
        }
    }

    @Test func restrictsRemoteDebuggingAddressToLoopback() {
        let ipv6 = AutomationLaunchOptions.parse(["Browser", "--remote-debugging-address=::1"])
        #expect(ipv6.remoteDebuggingAddress == "::1")

        let bracketed = AutomationLaunchOptions.parse([
            "Browser", "--remote-debugging-address", "[::1]",
        ])
        #expect(bracketed.remoteDebuggingAddress == "::1")

        let localhost = AutomationLaunchOptions.parse([
            "Browser", "--remote-debugging-address=localhost",
        ])
        #expect(localhost.remoteDebuggingAddress == "localhost")

        let nonLoopback = AutomationLaunchOptions.parse([
            "Browser", "--remote-debugging-address=0.0.0.0",
        ])
        #expect(nonLoopback.remoteDebuggingAddress == "127.0.0.1")
    }

    @Test func parsesHeadlessVariants() {
        #expect(AutomationLaunchOptions.parse(["Browser", "--headless"]).headless == true)
        #expect(AutomationLaunchOptions.parse(["Browser", "--headless=new"]).headless == true)
        #expect(AutomationLaunchOptions.parse(["Browser", "--headless=old"]).headless == true)
        #expect(AutomationLaunchOptions.parse(["Browser", "--headless=false"]).headless == false)
    }

    @Test func ignoresCommonAutomationFlagsWhenResolvingInitialAddress() {
        let flagsOnly = [
            "Browser",
            "--headless=new",
            "--remote-debugging-port=9222",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-gpu",
            "--user-data-dir=/tmp/browser-profile",
            "--window-size=1280,720",
            "--remote-debugging-pipe",
        ]
        let parsedFlagsOnly = AutomationLaunchOptions.parse(flagsOnly)
        #expect(parsedFlagsOnly.headless == true)
        #expect(parsedFlagsOnly.remoteDebuggingPort == 9222)
        #expect(parsedFlagsOnly.windowSize == CGSize(width: 1280, height: 720))
        #expect(parsedFlagsOnly.initialAddress == nil)
        #expect(Browser.initialAddress(in: flagsOnly) == nil)

        let withAddress = flagsOnly + ["--user-data-dir", "/tmp/another", "https://example.org/app"]
        #expect(Browser.initialAddress(in: withAddress) == "https://example.org/app")

        #expect(Browser.initialAddress(in: ["Browser", "example.org"]) == "example.org")
        #expect(
            Browser.initialAddress(in: ["Browser", "--remote-debugging-port", "0", "example.org"])
                == "example.org"
        )
    }

    @Test func startupOnlyOpensAnExplicitAddress() {
        #expect(Browser.initialAddress(in: ["Browser"]) == nil)
        #expect(Browser.initialAddress(in: ["Browser", "-psn_0_123", ""]) == nil)
        for address in ["example.org", "https://example.net/docs?x=3#part"] {
            #expect(Browser.initialAddress(in: ["Browser", address]) == address)
        }
    }

    @Test func parsesProfileAppearanceEndOfOptionsAndMacOSLaunchTokens() {
        let parsed = AutomationLaunchOptions.parse([
            "Browser",
            "-psn_0_123",
            "-hardwareAccelerated",
            "--profile", "/work/profile",
            "--appearance", "dark",
            "--headless",
            "--",
            "https://example.org/start",
        ])
        #expect(parsed.profilePath == "/work/profile")
        #expect(parsed.appearance == .dark)
        #expect(parsed.headless == true)
        #expect(parsed.initialAddress == "https://example.org/start")

        let invalidOverrides = AutomationLaunchOptions.parse([
            "Browser",
            "--profile=/work/profile",
            "--profile=",
            "--appearance=dark",
            "--appearance=sepia",
            "--remote-debugging-port=9222",
            "--remote-debugging-port=abc",
        ])
        #expect(invalidOverrides.profilePath == nil)
        #expect(invalidOverrides.appearance == nil)
        #expect(invalidOverrides.remoteDebuggingPort == nil)
    }

    // MARK: - Live BrowserAutomationAdapter

    @MainActor
    private static func makeTestBrowser() -> Browser {
        NSApplication.shared.applicationIconImage = NSImage(
            systemSymbolName: "globe",
            accessibilityDescription: nil
        )
        return Browser(session: TabPages.session(), profile: UserProfile())
    }

    @Suite("Live BrowserAutomationAdapter", .serialized)
    @MainActor
    struct LiveAdapterTests {
        @Test func managesTargetsWithoutModifyingChrome() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }

            let initialTab = browser.openTab()
            let adapter = BrowserAutomationAdapter(browser: browser)

            let initialTargets = await adapter.listTargets()
            #expect(initialTargets.count == 1)
            #expect(initialTargets.first?.id == initialTab.id.raw.uuidString)

            let created = try await adapter.createTarget(
                url: "data:text/html,<title>Second%20Tab</title><p>Hello</p>",
                width: 800,
                height: 600,
                userContextId: nil
            )
            #expect(created.title == "Second Tab")

            let targetsAfterCreate = await adapter.listTargets()
            #expect(targetsAfterCreate.count == 2)

            try await adapter.activateTarget(initialTab.id.raw.uuidString)
            let window = try #require(initialTab.host as? BrowserWindow)
            #expect(window.selectedTab === initialTab)

            try await adapter.closeTarget(created.id)
            let targetsAfterClose = await adapter.listTargets()
            #expect(targetsAfterClose.count == 1)
            #expect(targetsAfterClose.first?.id == initialTab.id.raw.uuidString)
        }

        /// What a client learns when the user opens, navigates, moves and closes a tab.
        @Test(.timeLimit(.minutes(1))) func reportsWhatTheUserDoes() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let first = browser.openTab()
            let adapter = BrowserAutomationAdapter(browser: browser)
            let selected = (first.host as? BrowserWindow)?.selectedTab
            var events = await adapter.events().makeAsyncIterator()
            #expect((first.host as? BrowserWindow)?.selectedTab === selected && browser.tabs == [first])

            let tab = browser.openTab()
            let id = tab.id.raw.uuidString
            guard case .targetCreated(let info) = await events.next() else {
                Issue.record("The new tab was not reported")
                return
            }
            #expect(info.id == id)
            _ = await adapter.listTargets()
            tab.addressText = "https://example.test/next"
            tab.go()
            var seen: [String] = []
            while !seen.contains("load"), let event = await events.next() {
                switch event {
                case .frameNavigated(id, let frame):
                    seen.append("frame")
                    #expect(frame.url == "https://example.test/next")
                case .executionContextCreated(id, _, _, _, _): seen.append("context")
                case .domContentLoaded(id, _, _, _): seen.append("content")
                case .loadEventFired(id, _, _, _): seen.append("load")
                case .targetDestroyed, .targetCreated: Issue.record("Unexpected \(event)")
                default: break
                }
            }
            #expect(seen == ["frame", "context", "content", "load"])

            tab.addressText = "about:settings/privacy"
            tab.go()
            seen = []
            while !seen.contains("load"), let event = await events.next() {
                switch event {
                case .executionContextDestroyed(id, _): seen.append("destroyed")
                case .frameNavigated(id, let frame):
                    seen.append("frame")
                    #expect(frame.url == "about:settings/privacy")
                case .loadEventFired(id, _, _, _): seen.append("load")
                case .executionContextCreated(id, _, _, _, _): Issue.record("Settings has no scripts")
                default: break
                }
            }
            #expect(seen == ["destroyed", "frame", "load"])
            _ = try await adapter.navigate(
                targetId: id,
                url: "https://example.test/next",
                frameId: nil,
                waitUntil: .complete
            )

            _ = browser.moveToNewWindow(tab)
            let title = try await adapter.evaluate(
                targetId: id,
                frameId: nil,
                expression: "location.pathname",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(title.result.value == .string("/next"))
            tab.close()
            while let event = await events.next() {
                if case .targetCreated = event { Issue.record("A moved tab is not new") }
                if case .targetDestroyed(let closed) = event {
                    #expect(closed == id)
                    break
                }
            }
            await #expect(throws: AutomationError.targetNotFound(id)) {
                _ = try await adapter.frameTree(targetId: id)
            }
        }

        /// The window draws the page too, at its own size.
        @Test func aChosenViewportHoldsWhileTheWindowDraws() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let id = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            _ = try await adapter.navigate(
                targetId: id,
                url: "https://example.test/next",
                frameId: nil,
                waitUntil: .complete
            )
            func width() async throws -> JSONValue? {
                try await adapter.evaluate(
                    targetId: id,
                    frameId: nil,
                    expression: "innerWidth",
                    awaitPromise: false,
                    returnByValue: true,
                    objectGroup: nil
                ).result.value
            }
            let request = FrameRequest(size: CGSize(width: 640, height: 480), scale: 1, scroll: 0)
            let content = tab.viewport.content
            let chosen = AutomationViewportOverride(width: 200, height: 100)
            func drawWindow() async throws {
                let frame = try await content.frame(for: request, target: nil)
                let image = try #require(frame?.image)
                #expect(image.width == 640)
                #expect(image.height == 480)
            }
            try await adapter.setViewport(targetId: id, override: chosen)
            try await drawWindow()
            #expect(try await width() == .int(200))
            try await adapter.setViewport(targetId: id, override: nil)
            try await drawWindow()
            #expect(try await width() != .int(200))
        }

        /// The page chooses its layout while it loads.
        @Test(.timeLimit(.minutes(1))) func aChosenViewportHoldsWhenTheUserNavigates() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let id = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            var events = await adapter.events().makeAsyncIterator()
            let chosen = AutomationViewportOverride(width: 200, height: 100)
            try await adapter.setViewport(targetId: id, override: chosen)
            _ = try await adapter.addPreloadScript(targetId: nil, source: "window.early = innerWidth")
            tab.addressText = "https://example.test/next"
            tab.go()
            while let event = await events.next() {
                if case .loadEventFired(id, _, "https://example.test/next", _) = event { break }
            }
            let early = try await adapter.evaluate(
                targetId: id,
                frameId: nil,
                expression: "early",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(early.result.value == .int(200))
        }

        @Test func navigatingToASettingsAddressShowsTheSettingsPage() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            func open(_ address: String) async throws -> AutomationNavigateResult {
                try await adapter.navigate(
                    targetId: targetId,
                    url: address,
                    frameId: nil,
                    waitUntil: .complete
                )
            }
            _ = try await open("https://example.test/next")
            let result = try await open("about:settings/privacy")
            #expect(result.url == "about:settings/privacy")
            #expect(tab.page == .settings(.privacy))
            #expect(tab.title == "Settings")
            #expect(try await adapter.frameTree(targetId: targetId).url == "about:settings/privacy")

            try await adapter.reload(targetId: targetId, ignoreCache: false)
            #expect(tab.page == .settings(.privacy))

            try await adapter.traverseHistory(targetId: targetId, delta: -1)
            #expect(tab.page == nil)
            #expect(tab.current?.path == "/next")
            try await adapter.traverseHistory(targetId: targetId, delta: 1)
            #expect(tab.page == .settings(.privacy))
        }

        @Test func aDeclinedPromptKeepsThePageWithoutAnError() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            func open(_ address: String) async throws {
                _ = try await adapter.navigate(
                    targetId: targetId,
                    url: address,
                    frameId: nil,
                    waitUntil: .complete
                )
            }
            func expectDraft() {
                #expect(tab.page == nil)
                #expect(tab.load == .idle)
                #expect(tab.title == "Draft")
                #expect(tab.addressText == "https://example.test/draft")
            }
            let events = await adapter.events()
            let client = Task {
                var answers = [false, false, false, true].makeIterator()
                for await event in events {
                    guard case .dialogOpening = event, let accept = answers.next() else { continue }
                    // The event comes just before the dialog can take an answer.
                    while !Task.isCancelled {
                        do {
                            try await adapter.handleDialog(
                                targetId: targetId,
                                accept: accept,
                                promptText: nil
                            )
                            break
                        } catch { await Task.yield() }
                    }
                }
            }
            defer { client.cancel() }

            try await open("https://example.test/draft")
            for kind in [AutomationMouseEvent.Kind.pressed, .released] {
                try await adapter.dispatchMouseEvent(
                    targetId: targetId,
                    event: AutomationMouseEvent(kind: kind, x: 10, y: 10, button: "left")
                )
            }
            for address in ["https://example.test/next", "about:settings/privacy"] {
                await #expect(throws: AutomationError.navigationFailed("Navigation canceled")) {
                    try await open(address)
                }
                expectDraft()
            }
            tab.addressText = "https://example.test/next"
            tab.go()
            await tab.loading?.value
            expectDraft()

            try await open("about:settings/privacy")
            #expect(tab.page == .settings(.privacy))
            // Each attempt to leave asked the document once, and pagehide fired only on leaving.
            try await open("https://example.test/next")
            let summary = try await adapter.evaluate(
                targetId: targetId,
                frameId: nil,
                expression: "[localStorage.asked, localStorage.hidden].join('|')",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(summary.result.value == .string("4|hide"))

            // Closing a tab also fires pagehide without prompting.
            let closingTab = browser.openTab()
            let closingId = closingTab.id.raw.uuidString
            _ = try await adapter.navigate(
                targetId: closingId,
                url: "https://example.test/draft",
                frameId: nil,
                waitUntil: .complete
            )
            closingTab.close()
            var hiddenAfterClose = summary.result.value
            for _ in 0..<50 {
                let result = try await adapter.evaluate(
                    targetId: targetId,
                    frameId: nil,
                    expression: "localStorage.hidden",
                    awaitPromise: false,
                    returnByValue: true,
                    objectGroup: nil
                )
                hiddenAfterClose = result.result.value
                if hiddenAfterClose == .string("hide,hide") { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(hiddenAfterClose == .string("hide,hide"))
        }

        @Test func aDocumentCannotOpenTheSettingsPage() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            _ = try await adapter.navigate(
                targetId: targetId,
                url: "data:text/html,<title>Links</title><body style=\"margin:0\">"
                    + "<a href=\"about:settings/privacy\" style=\"display:block;height:50px\">Settings</a>",
                frameId: nil,
                waitUntil: .complete
            )
            for kind in [AutomationMouseEvent.Kind.pressed, .released] {
                try await adapter.dispatchMouseEvent(
                    targetId: targetId,
                    event: AutomationMouseEvent(kind: kind, x: 10, y: 10, button: "left")
                )
            }
            #expect(tab.page == nil)
            #expect(tab.title == "Links")
        }

        @Test func clickingALinkInAFrameNavigatesTheFrame() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            _ = try await adapter.navigate(
                targetId: targetId,
                url: "https://example.test/framed",
                frameId: nil,
                waitUntil: .complete
            )
            func waitForFrame(at path: String) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while try await adapter.frameTree(targetId: targetId).children.first?.url
                    != "https://example.test" + path
                {
                    try #require(ContinuousClock.now < deadline)
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try await waitForFrame(at: "/framed-links")
            for kind in [AutomationMouseEvent.Kind.pressed, .released] {
                try await adapter.dispatchMouseEvent(
                    targetId: targetId,
                    event: AutomationMouseEvent(kind: kind, x: 10, y: 10, button: "left")
                )
            }
            try await waitForFrame(at: "/next")
            #expect(tab.current?.path == "/framed")
        }

        @Test func aLinkFromAnotherSitesFrameSendsNoStrictCookies() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }
            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)
            func open(_ path: String) async throws {
                _ = try await adapter.navigate(
                    targetId: targetId,
                    url: "https://example.test" + path,
                    frameId: nil,
                    waitUntil: .complete
                )
            }
            try await open("/strict")
            try await open("/cookies")
            #expect(tab.title == "strict=1")
            try await open("/strict")
            let deadline = ContinuousClock.now + .seconds(5)
            while try await adapter.frameTree(targetId: targetId).children.first?.url
                != "https://other.test/strict-link"
            {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            for kind in [AutomationMouseEvent.Kind.pressed, .released] {
                try await adapter.dispatchMouseEvent(
                    targetId: targetId,
                    event: AutomationMouseEvent(kind: kind, x: 10, y: 10, button: "left")
                )
            }
            #expect(tab.current?.path == "/cookies")
            #expect(tab.title == "missing")
        }

        @Test func evaluatesJSInspectsDOMAccessibilityAndCapturesScreenshot() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }

            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)

            let html =
                "<!doctype html><html><head><title>Adapter Test</title></head>"
                + "<body><main><h1>Welcome</h1><button id=\"go\">Submit</button></main></body></html>"
            let navResult = try await adapter.navigate(
                targetId: targetId,
                url: "data:text/html,\(html)",
                frameId: nil,
                waitUntil: .complete
            )
            #expect(navResult.frameId == targetId)
            #expect(tab.committedTitle == "Adapter Test")

            // Runtime.evaluate
            let sum = try await adapter.evaluate(
                targetId: targetId,
                frameId: nil,
                expression: "20 + 22",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(sum.exceptionDetails == nil)
            #expect(sum.result.value == .int(42))

            // DOM.getDocument + querySelector + getOuterHTML + setAttributeValue
            let document = try await adapter.getDocument(targetId: targetId, depth: 3, pierce: false)
            #expect(document.nodeName == "#document")
            let buttonId = try #require(
                try await adapter.querySelector(
                    targetId: targetId,
                    nodeId: document.nodeId,
                    selector: "#go"
                )
            )
            let outerHTML = try await adapter.getOuterHTML(
                targetId: targetId,
                nodeId: buttonId,
                backendNodeId: nil,
                objectId: nil
            )
            #expect(outerHTML.contains("Submit"))

            try await adapter.setAttributeValue(
                targetId: targetId,
                nodeId: buttonId,
                name: "data-ready",
                value: "yes"
            )
            let attrs = try await adapter.getAttributes(targetId: targetId, nodeId: buttonId)
            #expect(attrs.contains("data-ready"))
            #expect(attrs.contains("yes"))

            // Runtime.callFunctionOn resolved DOM node
            let resolved = try await adapter.resolveNode(
                targetId: targetId,
                nodeId: buttonId,
                backendNodeId: nil,
                objectGroup: "test"
            )
            let labelEval = try await adapter.callFunctionOn(
                targetId: targetId,
                frameId: nil,
                functionDeclaration: "function() { return this.textContent; }",
                objectId: resolved.objectId,
                arguments: [],
                awaitPromise: false,
                returnByValue: true,
                objectGroup: "test"
            )
            #expect(labelEval.result.value == .string("Submit"))

            // Accessibility tree
            let axNodes = try await adapter.getFullAXTree(
                targetId: targetId,
                depth: nil,
                frameId: nil
            )
            #expect(!axNodes.isEmpty)
            let buttons = try await adapter.queryAXTree(
                targetId: targetId,
                nodeId: nil,
                backendNodeId: nil,
                objectId: nil,
                accessibleName: "Submit",
                role: "button"
            )
            #expect(buttons.count == 1)
            #expect(buttons.first?.name == "Submit")

            // Layout metrics & Screenshot (PNG + JPEG)
            let metrics = try await adapter.layoutMetrics(targetId: targetId)
            #expect(metrics.viewportWidth > 0)
            #expect(metrics.viewportHeight > 0)

            let png = try await adapter.captureScreenshot(
                targetId: targetId,
                options: AutomationScreenshotOptions(format: .png)
            )
            #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

            let jpeg = try await adapter.captureScreenshot(
                targetId: targetId,
                options: AutomationScreenshotOptions(format: .jpeg, quality: 75)
            )
            #expect(jpeg.prefix(2) == Data([0xFF, 0xD8]))

            // Cookies on live BrowserSession
            try await adapter.setCookie(
                targetId: targetId,
                cookie: AutomationCookie(name: "sid", value: "abc", domain: "example.org"),
                url: "https://example.org/"
            )
            let cookies = try await adapter.getCookies(
                targetId: targetId,
                urls: ["https://example.org/"]
            )
            #expect(cookies.contains { $0.name == "sid" && $0.value == "abc" })
            try await adapter.clearCookies(targetId: targetId)
            let cleared = try await adapter.getCookies(
                targetId: targetId,
                urls: ["https://example.org/"]
            )
            #expect(cleared.isEmpty)
        }

        @Test func keepsMediaCapturePromptForCDPNavigation() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }

            let tab = browser.openTab()
            let adapter = BrowserAutomationAdapter(browser: browser)
            let targetId = tab.id.raw.uuidString
            #expect(
                tab.automationMediaCapture.permissionState(
                    for: .video,
                    requester: .init(site: "https://example.test", origin: "https://example.test")
                ) == "prompt"
            )

            _ = try await adapter.navigate(
                targetId: targetId,
                url: "https://capture.example.test/",
                frameId: nil,
                waitUntil: .complete
            )
            let result = try await adapter.evaluate(
                targetId: targetId,
                frameId: nil,
                expression: "navigator.permissions.query({ name: 'camera' }).then(status => status.state)",
                awaitPromise: true,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(result.exceptionDetails == nil)
            #expect(result.result.value == .string("prompt"))
        }

        @Test func tracksAndTraversesNavigationHistory() async throws {
            let browser = AutomationLaunchTests.makeTestBrowser()
            defer { for tab in browser.tabs { tab.close() } }

            let tab = browser.openTab()
            let targetId = tab.id.raw.uuidString
            let adapter = BrowserAutomationAdapter(browser: browser)

            _ = try await adapter.navigate(
                targetId: targetId,
                url: "https://example.test/start",
                frameId: nil,
                waitUntil: .complete
            )
            _ = try await adapter.evaluate(
                targetId: targetId,
                frameId: nil,
                expression: "sessionStorage.note = 'first'",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            _ = try await adapter.navigate(
                targetId: targetId,
                url: "data:text/html,<title>Page%20Two</title><p>Two</p>",
                frameId: nil,
                waitUntil: .complete
            )

            let history = try await adapter.navigationHistory(targetId: targetId)
            #expect(history.entries.count == 2)
            #expect(history.currentIndex == 1)

            try await adapter.traverseHistory(targetId: targetId, delta: -1)
            let afterBack = try await adapter.navigationHistory(targetId: targetId)
            #expect(afterBack.currentIndex == 0)
            #expect(tab.committedTitle == "First")
            let stored = try await adapter.evaluate(
                targetId: targetId,
                frameId: nil,
                expression: "sessionStorage.note",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(stored.result.value == .string("first"))
        }
    }
}
