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
                let browser = makeBrowser(serving: [], profile: profile)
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
            let browser = makeBrowser(serving: [], profile: profile)
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)
            window.serverPrompts.logIn = { _, _, _ in Issue.record("The saved login should be used") }
            tab.open(server)
            await settle(tab)
            #expect(tab.title == "Index of 127.0.0.1/")
        }
    }
}
