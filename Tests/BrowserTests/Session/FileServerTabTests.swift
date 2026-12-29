import AppKit
import ConformanceSupport
import Profile
import Testing

@testable import Browser
@testable import Networking

extension ViewportTests {
    @Test func anFTPSCertificateChangeRequiresConsentBeforeRetryingTheSavedLogin() async throws {
        let profile = UserProfile()
        let certificate = try ClientIdentity(named: "loopback.test")
        let controller = FTPServerController()
        let login = ServerLogin(user: "name", password: "secret")
        try await withFTPServer(
            "ftpes",
            files: [:],
            login: login,
            controller: controller,
            certificate: certificate
        ) { url in
            let address = try #require(FileServerAddress(url))
            let previous = FileServerTrustRequired(
                url: url,
                server: address.server,
                expected: nil,
                presented: "previous"
            )
            profile.credentials.update {
                $0.save(login, for: address.server)
                $0.trust(previous)
            }
            let pool = FileServerPool { host, port, security in
                try NetworkStream(host: host, port: port, security: security) { trust, name in
                    guard name == "127.0.0.1",
                        let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
                    else { return false }
                    return ServerCertificate(leaf).fingerprint == certificate.fingerprint
                }
            }
            let session = BrowserSession(savedCookies: [], writeCookies: nil, fileServerPool: pool)
            let browser = Browser(session: session, profile: profile, filterCatalogue: [])
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)
            var questions: [FileServerTrustRequired] = []
            window.serverPrompts.verifyServer = { question, _, answer in
                questions.append(question)
                let accepts = questions.count == 2
                Task { answer(accepts) }
            }
            tab.open(url)
            await settle(tab)
            #expect(questions.first?.expected == previous.presented)
            #expect(questions.first?.presented == certificate.fingerprint)
            #expect(controller.commands.isEmpty)
            #expect(profile.credentials.value.trustedServers[address.server] == previous.presented)
            tab.open(url)
            await settle(tab)
            await eventually { controller.loginCount == 1 }
            await settle(tab)
            #expect(questions.count == 2)
            #expect(profile.credentials.value.trustedServers[address.server] == certificate.fingerprint)
            #expect(tab.title == "127.0.0.1")
        }
    }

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
                #expect(tab.title == "127.0.0.1")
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
            #expect(tab.title == "127.0.0.1")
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
