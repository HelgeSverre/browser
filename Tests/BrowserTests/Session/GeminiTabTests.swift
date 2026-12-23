import AppKit
import Carbon.HIToolbox
import ConformanceSupport
import Networking
import Profile
import Synchronization
import Testing

@testable import Browser

extension ViewportTests {
    @Test func theAnswerToASensitivePromptIsNeitherShownNorSaved() async throws {
        try await withGeminiServer { request in
            let isAnswered = String(decoding: request, as: UTF8.self).contains("?secret")
            return ServerReply(isAnswered ? "20 text/plain\r\nWelcome" : "11 Password\r\n")
        } run: { server in
            let browser = makeBrowser(serving: [])
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)
            let address = server.absoluteString + "login"
            tab.addressText = address
            tab.go()
            await settle(tab)
            let viewport = tab.viewport
            let field = try #require(viewport.frameData?.programmaticFocusTargets.first)
            try click(viewport, at: field.bounds)
            // The page moves the focus before the field takes text.
            await eventually { viewport.selectedRange().location != NSNotFound }
            await settle(tab)
            viewport.insertText("secret", replacementRange: NSRange(location: NSNotFound, length: 0))
            viewport.keyDown(with: try keyEvent("\r", code: kVK_Return, in: window.window))
            await settle(tab)
            #expect(tab.current?.absoluteString == address + "?secret")
            #expect(tab.addressText == address)
            #expect(tab.committedWebPage?.url.absoluteString == address)
            #expect(window.snapshot(after: nil).pages.map { $0.url?.absoluteString } == [address])
            let visits = browser.profile.history.value.visits
            #expect(!visits.isEmpty && visits.allSatisfy { $0.url.absoluteString == address })
        }
    }

    @Test func aChangedCertificateLoadsOnlyAfterTheUserAcceptsIt() async throws {
        let browser = makeBrowser(serving: [])
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        var accepts = false
        var questions = 0
        window.serverPrompts.trust = { _, _, answer in
            questions += 1
            answer(accepts)
        }
        var address: URL?
        try await withGeminiServer { _ in
            ServerReply("20 text/gemini\r\n# First")
        } run: { url in
            address = url
            tab.open(url)
            await settle(tab)
        }
        #expect(tab.title == "First")
        try await withGeminiServer(port: address?.port) { _ in
            ServerReply("20 text/gemini\r\n# Second")
        } run: { url in
            tab.open(url)
            await settle(tab)
            #expect(questions == 1)
            accepts = true
            tab.open(url)
            await settle(tab)
            await eventually { tab.load == .loading }
            await settle(tab)
            #expect(questions == 2)
            #expect(tab.title == "Second")
        }
    }

    @Test func anIdentityIsChosenOnceAndThenSentUntilTheUserStops() async throws {
        let profile = UserProfile()
        let browser = makeBrowser(profile: profile, serving: [])
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        var questions: [IdentityRequest] = []
        window.serverPrompts.identify = { request, _, _, answer in
            questions.append(request)
            // The first question is canceled. A sheet never answers before the page is shown.
            let choice =
                questions.count == 1
                ? nil : IdentityChoice(identity: .new(name: "Reader"), onWholeServer: false)
            Task { answer(choice) }
        }
        window.serverPrompts.stopUsing = { _, _, _, answer in answer(true) }
        let requests = Mutex(0)
        try await withGeminiServer { _ in
            let count = requests.withLock {
                $0 += 1
                return $0
            }
            return ServerReply(count < 3 ? "60 Members only\r\n" : "20 text/gemini\r\n# Welcome")
        } run: { server in
            tab.open(server)
            await settle(tab)
            #expect(questions == [IdentityRequest(url: server, message: "Members only")])
            #expect(profile.credentials.value.identities.identities.isEmpty && window.address.chips.isEmpty)

            tab.reload()
            await eventually { tab.title == "Welcome" }
            await settle(tab)
            #expect(questions.count == 2)
            let identity = try #require(profile.credentials.value.identities.use(for: server)?.identity)
            #expect(tab.gemini?.identity == identity.id)
            #expect(window.address.chips.map(\.title) == ["Reader"])

            window.open(.identity(identity), of: tab)
            await eventually { window.address.chips.isEmpty }
            #expect(tab.gemini?.identity == nil)
            #expect(profile.credentials.value.identities.uses.isEmpty)
            #expect(profile.credentials.value.identities.identities == [identity])
        }
    }

    @Test func aPageFromAProxyNamesIt() async throws {
        let profile = UserProfile()
        let browser = makeBrowser(profile: profile, serving: [])
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        try await withGeminiServer { _ in
            ServerReply("20 text/gemini\r\n# Relayed")
        } run: { server in
            profile.settings.update { $0.geminiProxy = "127.0.0.1:\(server.port ?? 0)" }
            tab.open(try #require(URL(string: "gemini://example.test/")))
            await settle(tab)
            #expect(tab.title == "Relayed")
            #expect(window.address.chips.map(\.title) == ["Via 127.0.0.1"])
        }
    }
}
