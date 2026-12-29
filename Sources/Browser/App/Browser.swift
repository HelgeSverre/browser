import AppKit
import Automation
import Darwin
import Networking
import Profile
import Web
import Workspace

@main
@MainActor
final class Browser: NSObject, NSApplicationDelegate {
    private let session: BrowserSession
    var browserSession: BrowserSession { session }
    private let launchOptions: AutomationLaunchOptions
    private var automationServer: AutomationServer?
    private var automationStartupTask: Task<Void, Never>?
    private let auxiliaryCommands = AsyncStream.makeStream(of: AuxiliaryCommand.self)
    let icons = PageIcons()
    /// The user's settings, bookmarks and favorites. It is in memory unless `main()` chose a directory.
    let profile: UserProfile
    let downloads = DownloadList()
    let adBlocker: AdBlocker
    let terminalRuntime = TerminalRuntime()
    /// The permission answers an automation client set. Every tab consults them before its own.
    let automationPermissions = AutomationPermissions()
    private(set) var windows: [BrowserWindow] = [] {
        didSet { tabsChanged() }
    }
    /// Remote control learns here that tabs opened, closed or changed their title or address.
    var onTabsChanged: (@MainActor () -> Void)?
    private var reportsTabChange = false
    var tabs: Set<BrowserTab> { Set(windows.flatMap(\.tabs.values)) }
    /// The open windows as the profile saves them for the next launch.
    let windowSession: WindowSession
    /// Tabs dragged from one window to another, or out into a window of their own.
    private(set) lazy var tabTransfer = TabTransfer(browser: self)
    /// The tabs closed in this run, for Reopen Closed Tab.
    var closedTabs = ClosedTabs()
    /// Web addresses the system sent before the first windows opened. Nil once they have opened.
    private var addressesBeforeLaunch: [URL]? = []
    private var themeObservation: Profile.Observation?
    private var userAgentObservation: Profile.Observation?
    private var serverObservations: [Profile.Observation] = []
    private var reportedProfileProblems: Set<StoreFailure> = []
    /// How the user learns that the profile is not saving normally. Called once per kind of problem.
    var onProfileProblem: @MainActor (StoreFailure, NSWindow) -> Void = {
        Browser.showProfileProblem($0, in: $1)
    }

    static let commands = [
        MenuCommand(menu: .app, title: "Settings…", action: #selector(showSettings(_:)), key: ","),
        MenuCommand(
            menu: .app,
            title: "Set as Default Browser…",
            action: #selector(setAsDefaultBrowser(_:))
        ),
        .separator(in: .app),
        MenuCommand(menu: .file, title: "New Window", action: #selector(newBrowserWindow(_:)), key: "n"),
    ]

    /// - Parameter appearance: A colour mode that replaces the profile's setting, for debugging.
    init(
        session: BrowserSession? = nil,
        profile: UserProfile = UserProfile(),
        appearance: Settings.ColorMode? = nil,
        launchOptions: AutomationLaunchOptions = AutomationLaunchOptions(),
        filterCatalogue: [CatalogueList] = CatalogueList.standard
    ) {
        self.session = session ?? Self.makeSession(profile: profile)
        self.profile = profile
        adBlocker = AdBlocker(profile: profile, catalogue: filterCatalogue)
        adBlocker.attach(to: self.session)
        self.launchOptions = launchOptions
        windowSession = WindowSession(profile: profile)
        super.init()
        Task { [weak self, stream = auxiliaryCommands.stream] in
            for await command in stream { await self?.perform(command) }
        }
        profile.onWriteFailure = { [weak self] in
            self?.reportProfileProblem(self?.profile.credentials.failure ?? .write)
        }
        themeObservation = ThemeBridge.follow(profile.settings, override: appearance) { [weak self] in
            self?.windows.compactMap(\.window) ?? []
        }
        userAgentObservation = UserAgentSetting.follow(profile.settings)
        serverObservations = ServerSetting.follow(profile, for: self.session)
    }

    deinit { auxiliaryCommands.continuation.finish() }

    func makeAuxiliaryContext() -> AuxiliaryContext {
        AuxiliaryContext { [commands = auxiliaryCommands.continuation] in commands.yield($0) }
    }

    /// Keep the initial document ahead of its navigations. Loads run independently so a
    /// later command can replace or cancel them, even after a tab moves between windows.
    private func perform(_ command: AuxiliaryCommand) async {
        switch command {
        case .open(let context):
            guard !context.isClosed, let id = context.openerID,
                let source = tabs.first(where: { $0.context?.id == id }),
                let window = source.host as? BrowserWindow
            else {
                context.close()
                return
            }
            let child = window.openTab(beside: source, showing: nil)
            await child.open(context)
        case .navigate(let context, let request):
            tabs.first { $0.context === context }?.open(request)
        case .close(let context):
            tabs.first { $0.context === context }?.close()
        }
    }

    static func main() {
        let launchOptions = AutomationLaunchOptions.parse(CommandLine.arguments)
        WebJITMode.setDefault(launchOptions.jitMode)
        let location = profileLocation(
            path: launchOptions.profilePath,
            bundleIdentifier: launchOptions.headless ? nil : Bundle.main.bundleIdentifier,
            applicationSupport: FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )
            .first
        )
        let profile = UserProfile(location: location)
        if launchOptions.headless {
            runHeadless(options: launchOptions, profile: profile)
        }
        let app = NSApplication.shared
        let delegate = Browser(
            profile: profile,
            appearance: launchOptions.appearance,
            launchOptions: launchOptions
        )
        app.delegate = delegate
        delegate.adBlocker.start(override: launchOptions.adBlocking(for: profile))
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func makeSession(profile: UserProfile) -> BrowserSession {
        let snapshot = profile.openSnapshot("cookies", default: [Cookie]())
        let servers = profile.openSnapshot("servers", default: KnownServers())
        return BrowserSession(
            storageDirectory: profile.storageDirectory,
            isReadOnly: profile.isReadOnly,
            savedCookies: snapshot.value,
            writeCookies: snapshot.write,
            knownServers: servers.value,
            writeKnownServers: servers.write
        )
    }

    private nonisolated static func writeStderr(_ line: String) {
        fputs(line + "\n", stderr)
        fflush(stderr)
    }

    private nonisolated static func resolveHeadlessInitialURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "about:blank" }
        if let url = URL(string: trimmed), url.scheme != nil {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private nonisolated static func runHeadless(options: AutomationLaunchOptions, profile: UserProfile)
        -> Never
    {
        let (shutdownStream, shutdownContinuation) = AsyncStream<Bool>.makeStream()
        let signalQueue = DispatchQueue(label: "browser.headless.signals")
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        sigterm.setEventHandler { shutdownContinuation.yield(false) }
        sigint.setEventHandler { shutdownContinuation.yield(false) }
        sigterm.resume()
        sigint.resume()

        Task.detached {
            let (defaultSession, storageDirectory, isReadOnly, downloadFolder, adBlocker) =
                await MainActor.run {
                    let session = makeSession(profile: profile)
                    let adBlocker = AdBlocker(profile: profile)
                    adBlocker.attach(to: session)
                    adBlocker.start(override: options.adBlocking(for: profile))
                    ServerSetting.apply(profile, to: session)
                    let folder = profile.settings.value.downloadDirectory
                    return (session, profile.storageDirectory, profile.isReadOnly, folder, adBlocker)
                }
            let viewport = options.windowSize ?? CGSize(width: 1280, height: 800)
            let host = HeadlessBrowserHost(
                defaultViewport: viewport,
                defaultSession: defaultSession,
                downloadFolder: downloadFolder,
                sessionFactory: {
                    let session = BrowserSession(
                        storageDirectory: storageDirectory,
                        isReadOnly: isReadOnly,
                        persistsLocalStorage: false,
                        savedCookies: [],
                        writeCookies: nil
                    )
                    adBlocker.attach(to: session)
                    return session
                },
                setAdBlocking: { isOn in await adBlocker.setOverride(isOn) },
                mediaCaptureFactory: {
                    #if DEBUG
                        if BrowserTestMediaCapture.isEnabled { return BrowserTestMediaCapture() }
                    #endif
                    return nil
                }
            )
            let hostEvents = await host.events()
            let closeWatcher = Task {
                for await _ in hostEvents {}
                shutdownContinuation.yield(true)
            }

            let initialURL = options.initialAddress.map(resolveHeadlessInitialURL) ?? "about:blank"
            do {
                _ = try await host.createTarget(
                    url: initialURL,
                    width: nil,
                    height: nil,
                    userContextId: nil
                )
            } catch {
                if initialURL != "about:blank" {
                    _ = try? await host.createTarget(
                        url: "about:blank",
                        width: nil,
                        height: nil,
                        userContextId: nil
                    )
                }
            }

            var server: AutomationServer?
            if let port = options.remoteDebuggingPort {
                let candidate = AutomationServer.makeDefault(
                    backend: host,
                    host: options.remoteDebuggingAddress,
                    port: port
                )
                do {
                    _ = try await candidate.start()
                    server = candidate
                    await publishPort(of: candidate, in: profile)
                    if let devtoolsURL = await candidate.webSocketDebuggerURL {
                        writeStderr("DevTools listening on \(devtoolsURL)")
                    }
                    if let bidiURL = await candidate.bidiWebSocketURL {
                        writeStderr("WebDriver BiDi listening on \(bidiURL)")
                    }
                } catch {
                    writeStderr("Failed to start automation server: \(error)")
                    closeWatcher.cancel()
                    await host.closeBrowser()
                    sigterm.cancel()
                    sigint.cancel()
                    exit(1)
                }
            }

            var iterator = shutdownStream.makeAsyncIterator()
            let closedByClient = await iterator.next() ?? false
            closeWatcher.cancel()
            if closedByClient {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let server {
                await server.stop()
            }
            await host.closeBrowser()
            await profile.flush()
            sigterm.cancel()
            sigint.cancel()
            exit(0)
        }

        dispatchMain()
    }

    /// Development builds keep their own profile, apart from the installed build's.
    #if DEBUG
        nonisolated static let profileSuffix = "-dev"
    #else
        nonisolated static let profileSuffix = ""
    #endif

    /// Where the profile lives: the `--profile=<directory>` launch argument, else a directory named
    /// after the bundle in Application Support, else memory for a build that runs outside a bundle.
    nonisolated static func profileLocation(
        arguments: [String],
        bundleIdentifier: String?,
        applicationSupport: URL?,
        suffix: String = profileSuffix
    ) -> ProfileLocation {
        profileLocation(
            path: AutomationLaunchOptions.parse(arguments).profilePath,
            bundleIdentifier: bundleIdentifier,
            applicationSupport: applicationSupport,
            suffix: suffix
        )
    }

    nonisolated static func profileLocation(
        path: String?,
        bundleIdentifier: String?,
        applicationSupport: URL?,
        suffix: String = profileSuffix
    ) -> ProfileLocation {
        if let path, !path.isEmpty {
            let expanded = NSString(string: path).expandingTildeInPath
            return .directory(URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL)
        }
        guard let bundleIdentifier, let applicationSupport else { return .memory }
        return .directory(
            applicationSupport.appending(path: bundleIdentifier + suffix, directoryHint: .isDirectory)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menus = MenuCommands.mainMenu()
        NSApp.mainMenu = menus.main
        NSApp.windowsMenu = menus.window
        openInitialWindows(address: launchOptions.initialAddress)
        NSApp.activate(ignoringOtherApps: true)
        startAutomationServerIfNeeded()
    }

    /// Another instance that has the profile open keeps its own port file there.
    private static func publishPort(of server: AutomationServer, in profile: UserProfile) async {
        guard case .directory(let folder) = profile.location, !profile.isReadOnly else { return }
        do {
            try await server.publishPort(in: folder)
        } catch {
            writeStderr("Failed to write DevToolsActivePort: \(error)")
        }
    }

    private func startAutomationServerIfNeeded() {
        guard let port = launchOptions.remoteDebuggingPort, automationServer == nil else { return }
        let adapter = BrowserAutomationAdapter(browser: self) {
            NSApp.terminate(nil)
        }
        let server = AutomationServer.makeDefault(
            backend: adapter,
            host: launchOptions.remoteDebuggingAddress,
            port: port
        )
        automationServer = server
        automationStartupTask = Task { [weak self] in
            do {
                _ = try await server.start()
                if let profile = self?.profile { await Self.publishPort(of: server, in: profile) }
                if let devtoolsURL = await server.webSocketDebuggerURL {
                    Self.writeStderr("DevTools listening on \(devtoolsURL)")
                }
                if let bidiURL = await server.bidiWebSocketURL {
                    Self.writeStderr("WebDriver BiDi listening on \(bidiURL)")
                }
            } catch {
                Self.writeStderr("Failed to start automation server: \(error)")
                self?.automationServer = nil
            }
        }
    }

    func applicationDidHide(_ notification: Notification) {
        for window in windows { window.updateDocumentVisibility() }
    }

    func applicationDidUnhide(_ notification: Notification) {
        for window in windows { window.updateDocumentVisibility() }
    }

    /// The window the user last used: the main one, or the frontmost while another application is
    /// active and none is main.
    var frontWindow: BrowserWindow? {
        windows.first { $0.window?.isMainWindow == true }
            ?? NSApp.orderedWindows.lazy.compactMap { ordered in
                self.windows.first { $0.window === ordered }
            }.first
            ?? windows.last
    }

    /// The system sends the links opened in other applications here, those that launched the browser
    /// before `applicationDidFinishLaunching`.
    func application(_ application: NSApplication, open urls: [URL]) {
        let addresses = urls.filter(\.isNavigable)
        if addressesBeforeLaunch == nil {
            open(addresses)
        } else {
            addressesBeforeLaunch?.append(contentsOf: addresses)
        }
    }

    /// Open each address in a new tab of the front window, and select the first.
    private func open(_ addresses: [URL]) {
        guard let first = addresses.first else { return }
        let tab = openTab(showing: nil)
        tab.open(first)
        for address in addresses.dropFirst() { openTab(selected: false, showing: nil).open(address) }
        let window = (tab.host as? BrowserWindow)?.window
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    /// Open the windows the last session saved, or one window with a start tab when it saved none.
    /// An address given at launch loads in that start tab, or in a new tab of the front restored
    /// window. Addresses the system sent during launch open after them, in place of the start tab.
    func openInitialWindows(address: String?) {
        let restored = windowSession.restore { snapshot in
            let window = makeWindow()
            window.restore(snapshot)
            let screens = NSScreen.screens.map(\.visibleFrame)
            show(
                window,
                frame: WindowSession.placement(
                    of: snapshot.frame,
                    on: screens,
                    minimum: WindowChrome.minimumSize
                )
            )
            return window
        }
        let addresses = addressesBeforeLaunch ?? []
        addressesBeforeLaunch = nil
        if let address {
            let tab = openTab()
            tab.addressText = address
            tab.go()
        } else if restored.isEmpty, addresses.isEmpty {
            openTab()
        }
        open(addresses)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        windowSession.isTerminating = true
        let server = automationServer
        automationServer = nil
        automationStartupTask?.cancel()
        automationStartupTask = nil
        let pending = session.downloadTransfers.cancelForTermination {
            if let server {
                Task {
                    await server.stop()
                    sender.reply(toApplicationShouldTerminate: true)
                }
            } else {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        if pending {
            return .terminateLater
        }
        if let server {
            Task {
                await server.stop()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }

    nonisolated static func initialAddress(in arguments: [String]) -> String? {
        AutomationLaunchOptions.parse(arguments).initialAddress
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        for window in windows { window.closeTerminalSessions() }
        automationStartupTask?.cancel()
        automationStartupTask = nil
        if let server = automationServer {
            automationServer = nil
            Task { await server.stop() }
        }
        profile.flush()
    }

    /// Open a tab in the window showing `source`, else in the front window, else in a new one.
    /// - Parameter page: What the tab shows first. Nil leaves it empty for a caller that loads an
    ///   address at once.
    @discardableResult
    func openTab(
        beside source: BrowserTab? = nil,
        selected: Bool = true,
        showing page: InternalPage? = .start
    ) -> BrowserTab {
        guard let window = source?.host as? BrowserWindow ?? frontWindow else {
            let window = makeWindow()
            let tab = window.openTab(showing: page)
            show(window)
            return tab
        }
        return window.openTab(beside: source, selected: selected, showing: page)
    }

    /// Open a window holding one new tab.
    @discardableResult
    func openWindow() -> BrowserWindow {
        let window = makeWindow()
        window.openTab()
        show(window)
        return window
    }

    @objc func newBrowserWindow(_ sender: Any?) {
        openWindow()
    }

    /// Move a tab into a window of its own, keeping its page and history.
    /// - Parameter frame: Where the window goes. Nil places it by the last one.
    @discardableResult
    func moveToNewWindow(_ tab: BrowserTab, frame: NSRect? = nil) -> BrowserWindow? {
        guard let source = tab.host as? BrowserWindow else { return nil }
        let window = makeWindow()
        window.adopt(source.detach(tab), at: 0, select: true)
        show(window, frame: frame)
        return window
    }

    /// Move a tab into another window's strip, keeping its page and history, and bring that
    /// window to the front with the tab selected. A window left without tabs closes.
    /// - Parameters:
    ///   - index: Where the tab ends in that strip.
    ///   - group: The group of that strip it joins, if any.
    func move(_ tab: BrowserTab, to window: BrowserWindow, at index: Int, joining group: GroupID? = nil) {
        guard let source = tab.host as? BrowserWindow, source !== window else { return }
        window.adopt(source.detach(tab), at: index, select: true, joining: group)
        window.window?.makeKeyAndOrderFront(nil)
    }

    /// Show the settings page in the front window, opening a window when there is none.
    @objc func showSettings(_ sender: Any?) {
        guard let front = frontWindow else {
            let window = makeWindow()
            window.openTab(showing: .settings(.appearance))
            show(window)
            return
        }
        front.showSettings()
    }

    /// Reports once all changes of this turn are done, so a tab that moves to another window does not
    /// look closed.
    func tabsChanged() {
        guard onTabsChanged != nil, !reportsTabChange else { return }
        reportsTabChange = true
        Task {
            reportsTabChange = false
            onTabsChanged?()
        }
    }

    func didClose(_ window: BrowserWindow) {
        windows.removeAll { $0 === window }
        profile.flush()
        reportProfileProblem()
    }

    /// The most important problem among the profile's stores: read-only states first.
    var profileProblem: StoreFailure? {
        let failures = [
            profile.settings.failure, profile.bookmarks.failure, profile.favorites.failure,
            windowSession.failure,
            profile.history.failure, profile.permissions.failure, profile.credentials.failure,
        ]
        let order: [StoreFailure] = [.locked, .newerVersion, .credentials, .write, .corrupt]
        return order.first { failures.contains($0) }
    }

    /// A notice at launch must not hide a later save failure.
    private func reportProfileProblem(_ failure: StoreFailure? = nil) {
        guard let problem = failure ?? profileProblem,
            let window = frontWindow?.window,
            reportedProfileProblems.insert(problem).inserted
        else { return }
        onProfileProblem(problem, window)
    }

    nonisolated static func profileProblemText(_ problem: StoreFailure) -> (title: String, detail: String) {
        switch problem {
        case .locked:
            (
                "Some profile data is read-only",
                "Browser couldn’t get exclusive access. Changes to the affected data will be lost when you quit."
            )
        case .credentials:
            (
                "Saved credentials are unavailable",
                "Check Keychain access and the profile folder, then restart Browser. Changes to passwords and identities may be lost when you quit."
            )
        case .newerVersion:
            (
                "This profile was saved by a newer Browser",
                "Bookmarks and settings are shown, and changes made here are not saved."
            )
        case .write:
            (
                "The profile could not be saved",
                "Changes are kept until you quit, and saving is tried again at the next change."
            )
        case .corrupt:
            (
                "Part of the profile could not be read",
                "The unreadable file was set aside, and a backup or the defaults were loaded instead."
            )
        }
    }

    /// A sheet on the window, which leaves the window and the application running.
    private static func showProfileProblem(_ problem: StoreFailure, in window: NSWindow) {
        let text = profileProblemText(problem)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.detail
        alert.beginSheetModal(for: window)
    }

    private func makeWindow() -> BrowserWindow {
        let window = BrowserWindow(browser: self, session: session, profile: profile)
        tabTransfer.connect(window)
        windows.append(window)
        return window
    }

    /// - Parameter frame: Where a restored or torn-off window goes. Nil places a new window by the
    ///   last one.
    private func show(_ controller: BrowserWindow, frame: NSRect? = nil) {
        guard let window = controller.window else { return }
        if let frame {
            window.setFrame(frame, display: false)
        } else if let anchor = windows.last(where: { $0 !== controller })?.window {
            window.setFrameTopLeftPoint(NSPoint(x: anchor.frame.minX + 24, y: anchor.frame.maxY - 24))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        reportProfileProblem()
    }
}
