import AppKit
import Carbon.HIToolbox
import ConformanceSupport
import Networking
import Profile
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
        window.confirmServerIdentity = { _, _, answer in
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
        try await withGeminiServer(as: .second, port: address?.port) { _ in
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
}
