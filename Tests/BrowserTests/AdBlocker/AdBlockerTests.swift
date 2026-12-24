import AppKit
import ConformanceSupport
import Foundation
import Networking
import Profile
import Synchronization
import Testing

@testable import Browser

private final class RequestedPaths: Sendable {
    private let paths = Mutex<[String]>([])
    var all: [String] { paths.withLock { $0 } }
    func add(_ path: String) { paths.withLock { $0.append(path) } }
}

extension ViewportTests {
    /// Serves a list, a page with an advertisement and a page that the list blocks.
    private func withAdServer(
        _ body: @MainActor (URL, _ requests: @escaping () -> [String]) async throws -> Void
    ) async throws {
        let log = RequestedPaths()
        try await withLoopbackServer(reply: { line, _, _ in
            let path = String(line.split(separator: " ")[1])
            log.add(path)
            let (type, text) =
                switch path {
                case "/list.txt": ("text/plain", "/ad.gif$image\n/harmful$document\n/offer$popup")
                case "/harmful": ("text/html", "<title>Harmful</title>")
                case "/opener": ("text/html", "<title>Opener</title><script>0</script>")
                default: ("text/html", "<title>Page</title><img src=/ad.gif>")
                }
            return ("200 OK\r\nContent-Type: \(type)", text)
        }) { url in
            try await body(url) { log.all }
        }
    }

    private func adBrowser(_ server: URL, _ profile: UserProfile) async -> Browser {
        let list = CatalogueList(
            "test",
            "Test list",
            "Ads",
            server.appending(path: "list.txt").absoluteString
        )
        let browser = makeBrowser(profile: profile, serving: [], filterCatalogue: [list])
        browser.adBlocker.start()
        await wait { browser.adBlocker.statuses["test"]?.summary != nil }
        return browser
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func theMenuTurnsTheAdBlockerOffForOneSite() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withAdServer { server, requests in
            let browser = await adBrowser(server, UserProfile(location: .directory(directory)))
            defer { for tab in browser.tabs { tab.close() } }
            #expect(FileManager.default.fileExists(atPath: directory.path + "/adblocker/state.json"))
            let (window, tab) = try openWindow(browser)
            tab.open(server)
            await settle(tab)
            await wait { tab.blockedRequests?.total == 1 }
            #expect(tab.blockedRequests?.total == 1)
            #expect(!requests().contains("/ad.gif"))

            let action = #selector(BrowserWindow.toggleAdBlocking(_:))
            let item = try #require(MenuCommands.actionsMenu(in: window).items.first { $0.action == action })
            #expect(window.validateMenuItem(item))
            #expect(item.title == "Block Ads on This Site (1 Blocked)")
            #expect(item.state == .on)

            window.toggleAdBlocking(nil)
            await settle(tab)
            await wait { requests().contains("/ad.gif") }
            #expect(requests().contains("/ad.gif"))
            #expect(window.validateMenuItem(item))
            #expect(item.title == "Block Ads on This Site")
            #expect(item.state == .off)
            #expect(browser.adBlocker.choices.value.allowedSites == ["127.0.0.1"])
        }
    }

    @Test func aBlockedPageOpensAfterTheUserContinues() async throws {
        try await withAdServer { server, requests in
            let browser = await adBrowser(server, UserProfile())
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)
            var questions: [String] = []
            var continues = false
            window.serverPrompts.continueToBlocked = { blocked, list, _, answer in
                questions.append("\(blocked.rule.text) in \(list)")
                answer(continues)
            }
            let harmful = server.appending(path: "harmful")
            tab.open(harmful)
            await settle(tab)
            #expect(questions == ["/harmful$document in Test list"])
            #expect(!requests().contains("/harmful"))

            continues = true
            tab.open(harmful)
            await wait { tab.title == "Harmful" }
            #expect(questions.count == 2)
            #expect(tab.title == "Harmful")
            // The answer ends with this browser and is not a saved choice.
            #expect(browser.adBlocker.choices.value.allowedSites.isEmpty)
        }
    }

    @Test func aWindowThatAScriptOpensForABlockedPageCloses() async throws {
        try await withAdServer { server, requests in
            let browser = await adBrowser(server, UserProfile())
            defer { for tab in browser.tabs { tab.close() } }
            let (window, opener) = try openWindow(browser)
            window.serverPrompts.continueToBlocked = { _, _, _, _ in Issue.record("asked about a window") }
            opener.open(server.appending(path: "opener"))
            await settle(opener)
            // The page waits for messages while a window of its own is open, so the allowed one is last.
            for (path, opens) in [("/offer", false), ("/allowed", true)] {
                // Only a user's key or click lets a page open a window.
                opener.viewport.keyDown(with: try keyEvent("a", code: 0, in: window.window!))
                await opener.viewport.pageTasks?.value
                let console = try #require(await opener.viewport.content.console)
                await opener.viewport.evaluate("window.open('\(path)')", in: console)
                await wait { requests().contains(path) || (!opens && opener.blockedRequests?.total == 1) }
                await wait { browser.tabs.count == (opens ? 2 : 1) }
                #expect(browser.tabs.count == (opens ? 2 : 1))
                #expect(requests().contains(path) == opens)
                #expect(opener.blockedRequests?.total == 1)
            }
            // The same address opens when the user goes there.
            opener.open(server.appending(path: "offer"))
            await wait { requests().contains("/offer") }
            #expect(requests().contains("/offer"))
        }
    }

    @Test(arguments: [(["en-US", "nb-NO"], true), (["da"], true), (["en-NO", "sv-SE"], false), ([], false)])
    func aRegionalListStartsOnForReadersOfItsLanguages(languages: [String], isOn: Bool) throws {
        let lists = CatalogueList.lists(for: languages)
        #expect(try #require(lists.first { $0.id == "nordic" }).isOnByDefault == isOn)
        #expect(
            lists.filter { $0.id != "nordic" } == CatalogueList.lists(for: []).filter { $0.id != "nordic" }
        )
    }

    @Test func listsAgainstConsentPopupsAreOptionalAndCannotAnswerThem() {
        let lists = CatalogueList.standard.filter { $0.section == .consentPopups }
        #expect(lists.map(\.id) == ["easylist-cookie", "consent-walls"])
        for list in lists {
            #expect(!list.isOnByDefault)
            // Without trust the engine drops every rule that could click a button or write a cookie.
            #expect(list.trust == .none)
        }
    }

    @Test func automationAndProfilesInMemoryStartWithoutTheAdBlocker() {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = UserProfile(location: .directory(directory))
        func answer(_ arguments: String..., in profile: UserProfile) -> Bool? {
            AutomationLaunchOptions.parse(["Browser"] + arguments).adBlocking(for: profile)
        }
        #expect(answer(in: saved) == nil)
        #expect(answer(in: UserProfile()) == false)
        #expect(answer("--headless", in: saved) == false)
        #expect(answer("--remote-debugging-port=0", in: saved) == false)
        #expect(answer("--headless", "--ad-blocker", in: saved) == true)
        #expect(answer("--ad-blocker=off", in: saved) == false)
    }
}
