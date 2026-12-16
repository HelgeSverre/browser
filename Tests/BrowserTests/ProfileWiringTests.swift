import AppKit
import Interface
import Networking
import Profile
import Testing

@testable import Browser

@Suite("Profile location")
struct ProfileLocationTests {
    private let support = URL(fileURLWithPath: "/Library/Support", isDirectory: true)

    private func location(_ arguments: [String], bundle: String? = "org.example.app", suffix: String = "")
        -> ProfileLocation
    {
        Browser.profileLocation(
            arguments: ["Browser"] + arguments,
            bundleIdentifier: bundle,
            applicationSupport: support,
            suffix: suffix
        )
    }

    @Test func aLaunchArgumentThenTheBundleThenMemoryDecideWhereTheProfileLives() {
        #expect(
            location([])
                == .directory(support.appending(path: "org.example.app", directoryHint: .isDirectory))
        )
        #expect(
            location([], suffix: "-dev")
                == .directory(support.appending(path: "org.example.app-dev", directoryHint: .isDirectory))
        )
        #expect(location([], bundle: nil) == .memory)
        let chosen = ProfileLocation.directory(URL(fileURLWithPath: "/work/profile", isDirectory: true))
        #expect(location(["--profile=/work/profile"]) == chosen)
        #expect(location(["https://example.test", "--profile=/work/profile"], bundle: nil) == chosen)
        #expect(location(["--profile="], bundle: nil) == .memory)
        #expect(
            Browser.profileLocation(
                arguments: [],
                bundleIdentifier: "org.example.app",
                applicationSupport: nil
            )
                == .memory
        )
        // The argument is never taken for an address to open.
        #expect(Browser.initialAddress(in: ["Browser", "--profile=/work/profile"]) == nil)
    }

    @Test func developmentBuildsKeepAProfileOfTheirOwn() {
        #if DEBUG
            #expect(Browser.profileSuffix == "-dev")
        #else
            #expect(Browser.profileSuffix.isEmpty)
        #endif
    }
}

/// The profile in a running browser, in the same series as the other AppKit cases.
extension ViewportTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "profile-" + UUID().uuidString,
            directoryHint: .isDirectory
        )
    }

    private func makeBrowser(profile: UserProfile, appearance: Settings.ColorMode? = nil) -> Browser {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TabPages.self]
        return Browser(
            session: BrowserSession(configuration: configuration),
            profile: profile,
            appearance: appearance
        )
    }

    @Test func aBrowserKeepsItsProfileInMemoryUnlessGivenADirectory() {
        _ = NSApplication.shared
        #expect(Browser().profile.location == .memory)
        #expect(makeBrowser().profile.location == .memory)
    }

    enum Ending: CaseIterable {
        case quit, closeWindow
    }

    /// One launch that changes settings and ends before any scheduled write has run.
    private func changeSettings(in directory: URL, ending: Ending) {
        let scheduler = ManualWriteScheduler()
        let browser = makeBrowser(profile: UserProfile(location: .directory(directory), scheduler: scheduler))
        var problems = 0
        browser.onProfileProblem = { _, _ in problems += 1 }
        let tab = browser.openTab()
        browser.profile.settings.update {
            $0.accent = .green
            $0.bookmarksPosition = .bottom
            $0.searchTemplate = "https://example.test/next?q=%s"
        }
        switch ending {
        case .quit:
            browser.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        case .closeWindow: tab.close()
        }
        #expect(scheduler.pendingCount == 0)
        #expect(problems == 0)
        for tab in browser.tabs { tab.close() }
    }

    @Test(arguments: Ending.allCases)
    func settingsSurviveARelaunchWithTheSameProfileDirectory(after ending: Ending) throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        autoreleasepool { changeSettings(in: directory, ending: ending) }

        let browser = makeBrowser(profile: UserProfile(location: .directory(directory)))
        defer { for tab in browser.tabs { tab.close() } }
        #expect(browser.profile.location == .directory(directory))
        // The first launch let go of the profile, so this one may write to it.
        #expect(browser.profileProblem == nil)
        let settings = browser.profile.settings.value
        #expect(settings.accent == .green)
        #expect(settings.bookmarksPosition == .bottom)
        #expect(settings.searchTemplate == "https://example.test/next?q=%s")
        let window = try #require(browser.openTab().host as? BrowserWindow)
        #expect(ThemeBridge.root(of: try #require(window.window))?.accent == .green)
        #expect(window.bookmarksPosition == .bottom)
    }

    @Test(arguments: [true, false])
    func aProfileThatCannotSaveIsReportedOnceOnTheFirstWindow(lockHeld: Bool) throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = lockHeld ? UserProfile(location: .directory(directory)) : nil
        if let holder {
            holder.settings.update { $0.accent = .teal }
            holder.flush()
        } else {
            try FileManager.default.createDirectory(
                at: directory.appending(path: "profile.lock"),
                withIntermediateDirectories: true
            )
        }

        let browser = makeBrowser(profile: UserProfile(location: .directory(directory)))
        defer { for tab in browser.tabs { tab.close() } }
        var reports: [(StoreFailure, NSWindow)] = []
        browser.onProfileProblem = { reports.append(($0, $1)) }
        #expect(browser.profileProblem == .locked)
        #expect(reports.isEmpty)
        let window = try #require(browser.openTab().host as? BrowserWindow)
        #expect(reports.map(\.0) == [.locked])
        #expect(reports.first?.1 === window.window)
        // Stored settings are still shown when available.
        #expect(browser.profile.settings.value.accent == (lockHeld ? .teal : Settings().accent))
        browser.openWindow()
        browser.profile.settings.update { $0.accent = .pink }
        browser.windows.last?.close()
        #expect(reports.count == 1)
        for problem in [StoreFailure.locked, .newerVersion, .write, .corrupt] {
            let text = Browser.profileProblemText(problem)
            #expect(!text.title.isEmpty && !text.detail.isEmpty)
        }
        withExtendedLifetime(holder) {}
    }

    @Test(arguments: [false, true])
    func aDelayedSaveFailureReachesTheOpenWindowOnce(afterRecovery: Bool) async throws {
        let directory = temporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: directory) }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        if afterRecovery {
            try Data("broken".utf8).write(to: directory.appending(path: "favorites.json"))
        }
        let scheduler = ManualWriteScheduler()
        let profile = UserProfile(location: .directory(directory), scheduler: scheduler)
        let browser = makeBrowser(profile: profile)
        defer { for tab in browser.tabs { tab.close() } }
        var reports: [(StoreFailure, NSWindow)] = []
        browser.onProfileProblem = { reports.append(($0, $1)) }
        let window = try #require(browser.openTab().host as? BrowserWindow)
        let initial: [StoreFailure] = afterRecovery ? [.corrupt] : []
        let settings = profile.settings
        settings.update { $0.accent = .teal }
        profile.flush()
        #expect(reports.map(\.0) == initial)

        func runWrites() async {
            _ = await Task.detached { scheduler.runPending() }.value
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }

        // Blocking rotation leaves the last saved settings in place, with the window still open.
        let obstruction = directory.appending(path: "settings.json.bak", directoryHint: .isDirectory)
        try manager.createDirectory(at: obstruction, withIntermediateDirectories: false)
        for accent in [Settings.Accent.green, .pink] {
            settings.update { $0.accent = accent }
            await runWrites()
            #expect(settings.failure == .write)
            #expect(reports.map(\.0) == initial + [.write])
            #expect(reports.last?.1 === window.window)
        }
        try manager.removeItem(at: obstruction)
        settings.update { $0.accent = .purple }
        await runWrites()
        #expect(settings.failure == nil)
        #expect(UserProfile(location: .directory(directory)).settings.value.accent == .purple)
        #expect(reports.map(\.0) == initial + [.write])
    }

    @Test func colourModeAndAccentFollowTheSettingsInEveryOpenWindow() throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            NSApp.appearance = nil
        }
        let first = try #require(browser.openTab().host as? BrowserWindow)
        let second = browser.openWindow()
        func accents() -> [Hue?] {
            browser.windows.map { $0.window.flatMap(ThemeBridge.root(of:))?.accent }
        }
        #expect(NSApp.appearance == nil)
        #expect(accents() == [.blue, .blue])

        browser.profile.settings.update { $0.colorMode = .dark }
        #expect(NSApp.appearance?.name == .darkAqua)
        #expect(first.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        browser.profile.settings.update { $0.colorMode = .light }
        #expect(NSApp.appearance?.name == .aqua)
        browser.profile.settings.update { $0.accent = .pink }
        #expect(accents() == [.pink, .pink])
        #expect(first.tabStrip.interfaceTheme.accent == .pink)
        #expect(second.toolbar.interfaceTheme.scheme == .light)
        // A window opened later starts with the same theme.
        browser.openWindow()
        #expect(accents() == [.pink, .pink, .pink])
        browser.profile.settings.update { $0.colorMode = .system }
        #expect(NSApp.appearance == nil)
    }

    @Test func theAppearanceArgumentOutranksTheStoredColourMode() {
        let profile = UserProfile()
        profile.settings.update { $0.colorMode = .dark }
        let browser = makeBrowser(profile: profile, appearance: .light)
        defer { NSApp.appearance = nil }
        #expect(NSApp.appearance?.name == .aqua)
        profile.settings.update {
            $0.colorMode = .system
            $0.accent = .orange
        }
        #expect(NSApp.appearance?.name == .aqua)
        withExtendedLifetime(browser) {}
    }

    @Test func theBookmarksPositionFollowsTheSettingAndThePageGetsItsRoomBack() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let page = try #require(window.content(of: tab).superview).frame
        #expect(window.bookmarksPosition == .top)
        for (setting, shown) in [
            (Settings.BookmarksPosition.bottom, ChromeLayout.Position.bottom), (.hidden, .hidden),
            (.side, .side), (.top, .top),
        ] {
            browser.profile.settings.update { $0.bookmarksPosition = setting }
            #expect(window.bookmarksPosition == shown)
        }
        window.window?.contentView?.layoutSubtreeIfNeeded()
        #expect(window.content(of: tab).superview?.frame == page)
    }
}
