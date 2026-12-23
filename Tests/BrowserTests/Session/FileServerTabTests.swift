import AppKit
import ConformanceSupport
import Networking
import Profile
import Testing

@testable import Browser

extension ViewportTests {
    @Test func aLoginIsAskedForOnceAndSavedInTheProfile() async throws {
        let profile = UserProfile()
        let login = ServerLogin(user: "name", password: "secret")
        try await withFTPServer(files: ["docs/notes.txt": Data("Hello".utf8)], login: login) { server in
            for isSaved in [false, true] {
                // The second browser starts without what the first one only remembered.
                let browser = makeBrowser(profile: profile, serving: [])
                defer { for tab in browser.tabs { tab.close() } }
                let (window, tab) = try openWindow(browser)
                var questions: [LoginRequired] = []
                window.serverPrompts.logIn = { request, _, answer in
                    questions.append(request)
                    // A sheet never answers before the page is shown.
                    Task { answer(LoginChoice(login: login, isSaved: isSaved)) }
                }
                tab.open(server)
                await settle(tab)
                await eventually { tab.load == .loading }
                await settle(tab)
                #expect(tab.title == "Index of 127.0.0.1/")
                #expect(questions.map(\.url) == [server])
                #expect(tab.current == server)
                #expect(profile.credentials.value.logins.map(\.password) == (isSaved ? ["secret"] : []))
            }
            let browser = makeBrowser(profile: profile, serving: [])
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)
            window.serverPrompts.logIn = { _, _, _ in Issue.record("The saved login should be used") }
            tab.open(server)
            await settle(tab)
            #expect(tab.title == "Index of 127.0.0.1/")
        }
    }

    @Test func aFileServerAddressFromAnotherApplicationOpensDuringAndAfterLaunch() async throws {
        let profile = UserProfile()
        let login = ServerLogin(user: "name", password: "secret")
        try await withFTPServer(files: ["docs/notes.txt": Data("Hello".utf8)], login: login) { server in
            let address = try #require(FileServerAddress(server))
            profile.credentials.update { $0.save(login, for: address.server) }
            let browser = makeBrowser(profile: profile, serving: [])
            defer { for tab in browser.tabs { tab.close() } }
            browser.application(NSApplication.shared, open: [server])
            browser.openInitialWindows(address: nil)
            let window = try #require(browser.windows.first)
            await settle(try #require(window.selectedTab))
            #expect(browser.tabs.map(\.current) == [server])

            let directory = server.appending(path: "docs", directoryHint: .isDirectory)
            browser.application(NSApplication.shared, open: [directory])
            await settle(try #require(window.selectedTab))
            #expect(window.selectedTab?.current == directory)
            #expect(Set(browser.tabs.map(\.current)) == [server, directory])
        }
    }
}
