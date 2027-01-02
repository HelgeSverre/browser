import AppKit
import Automation
import Networking
import Profile
import Web
import Workspace

/// A tab owns its document and navigation and never touches a window. Only the browsing
/// session is shared.
@MainActor
final class BrowserTab: Hashable {
    /// The outcome of the latest navigation. A failed one leaves the previous page in place.
    enum Load: Equatable {
        case idle, loading
        case failed(String)
    }

    /// Where the keyboard belongs while the tab is selected.
    enum Focus: Equatable {
        case address, page
    }

    enum Change: Equatable {
        case title, load, address, history, focus, page, icon, audio, fullscreen, console, network,
            permissions
    }

    let id: TabID
    let viewport: Viewport
    weak var host: (any TabHost)?
    let session: BrowserSession
    private let profile: UserProfile
    /// Answers every permission question a page in this tab asks.
    let permissions: TabPermissions
    private lazy var mediaCapture = BrowserMediaCapture(permissions: permissions)
    #if DEBUG
        private lazy var testMediaCapture: BrowserTestMediaCapture? =
            BrowserTestMediaCapture.isEnabled ? BrowserTestMediaCapture() : nil
    #endif
    private let downloads: DownloadList
    private var history = NavigationHistory()
    private(set) var context: AuxiliaryContext?
    private(set) var loading: Task<Void, Never>?
    private var previewDraw: Task<Void, Never>?
    private(set) var icon: NSImage?
    private var iconTask: Task<Void, Never>?
    private(set) var progress = Page.LoadProgress.requesting
    private var audioTask: Task<Void, Never>?
    private var observedDocument: ObjectIdentifier?
    private(set) var audio = TabAudio.silent {
        didSet {
            guard audio != oldValue else { return }
            host?.tab(self, changed: .audio)
            BrowserMediaControls.shared.setAudible(audio != .silent, for: ObjectIdentifier(mediaCapture))
        }
    }
    private(set) var isFullscreen = false {
        didSet {
            if isFullscreen != oldValue { host?.tab(self, changed: .fullscreen) }
        }
    }
    var current: URL? { history.current?.url }

    /// The origin of the web page the tab shows, which names the site in permission prompts.
    var site: String? {
        guard page == nil, folder == nil, let current else { return nil }
        return HTTPOrigin(current)?.serialized
    }

    /// The windows and screens a page in this tab shares.
    var sharedSurfaces: [SharedSurface] { mediaCapture.sharedSurfaces }

    /// Whether the site panel offers to share something else.
    var canChangeShared: Bool { mediaCapture.canChangeShared }

    /// Opens the macOS picker so the user can swap what is shared.
    func changeShared() { mediaCapture.changeShared() }

    /// The microphone the page records and the outputs chosen for it.
    var sound: PermissionCopy.Sound { mediaCapture.sound(for: site) }

    /// Ends running capture, as the site panel's Stop button asks.
    func stopCapture(_ capabilities: Set<SiteCapability>) {
        mediaCapture.stop(capabilities)
    }

    /// The tab-local capture gate used by normal and automation navigation.
    var automationMediaCapture: any ScriptMediaCaptureProvider { captureProvider }

    private var captureProvider: any ScriptMediaCaptureProvider {
        #if DEBUG
            if let testMediaCapture { return testMediaCapture }
        #endif
        return mediaCapture
    }
    var canGoBack: Bool { history.previous != nil }
    var canGoForward: Bool { history.next != nil }
    var canReload: Bool { current != nil && context?.isInitialBlank != true }

    private(set) var load = Load.idle {
        didSet { host?.tab(self, changed: .load) }
    }
    /// Travels with the history entry even when a pending navigation changes windows.
    private(set) var committedTitle = "New Tab" {
        didSet { host?.tab(self, changed: .title) }
    }
    var committedWebPage: (url: URL, title: String)? {
        guard let current = savedAddress, current.isNavigable else { return nil }
        return (current, committedTitle)
    }

    /// How the document shown arrived, if a Gemini server sent it.
    private(set) var gemini: GeminiVisit?
    /// What the adblocker stopped on the document shown.
    private(set) var blockedRequests: BlockedRequests?
    /// What the user has to decide before the page can load. The window takes it when it asks.
    private var serverQuestion: ServerQuestion?

    func takeServerQuestion() -> ServerQuestion? {
        defer { serverQuestion = nil }
        return serverQuestion
    }

    private func ask(_ question: ServerQuestion) {
        serverQuestion = question
        host?.tabAsksAboutServer(self)
    }

    /// Addresses that hold the answer to a sensitive prompt, without fragments.
    private var sensitiveAddresses: Set<Substring> = []
    /// The address to keep after the tab closes. Like the address field, it leaves out a sensitive
    /// answer, so opening it asks again.
    var savedAddress: URL? { current.map(withoutAnswer) }

    private func withoutAnswer(_ url: URL) -> URL {
        guard sensitiveAddresses.contains(url.absoluteString.prefix { $0 != "#" }) else { return url }
        return URL(string: String(url.absoluteString.prefix { $0 != "?" })) ?? url
    }

    var title: String {
        switch load {
        case .idle: committedTitle
        case .loading: "Loading…"
        case .failed(let message): message
        }
    }
    /// The tab's draft of the window's address field.
    var addressText = "" {
        didSet {
            guard addressText != oldValue else { return }
            dismissPreview()
            host?.tab(self, changed: .address)
        }
    }
    /// The host records the user's own focus moves here without being told back.
    /// The tab's requests go through `request(_:)`.
    var focus = Focus.address
    private var addressInteraction: UInt64 = 0
    /// The page the shell draws in place of a document. Nil while the tab shows the web or a folder.
    private(set) var page: InternalPage? {
        didSet {
            if oldValue == .terminal && page != .terminal { stopTerminal() }
            if page != oldValue { host?.tab(self, changed: .page) }
        }
    }
    /// The live terminal view owned by this tab so moving the tab between windows preserves its shell.
    var terminalPage: TerminalPage?
    /// The native folder view state shown in place of a document. Nil while the tab shows the web or an internal page.
    private(set) var folder: FileFolderState? {
        didSet { if folder != oldValue { host?.tab(self, changed: .page) } }
    }
    let folderSearch = FileSearchController()
    private(set) var folderGeneration: UInt64 = 0

    /// The console of the document shown. Nil for a page the shell draws and until a console exists.
    var console: ConsoleFeed? {
        didSet { host?.tab(self, changed: .console) }
    }
    /// The engine's console that `console` reads. A navigation that leaves it in place stayed in
    /// the same document, and the feed stays with it.
    private var documentConsole: PageConsole?

    private func showConsole(of console: PageConsole?) {
        guard console !== documentConsole else { return }
        documentConsole = console
        self.console = console.map { ConsoleFeed($0, viewport: viewport) }
    }

    /// The requests of the tab's documents: the viewport's log as the shell reads it. A test
    /// replaces it with a feed it fills by hand.
    var networkFeed: NetworkFeed {
        didSet { host?.tab(self, changed: .network) }
    }

    /// The requests the developer panel shows for the tab. Nil while the shell draws the page.
    var network: NetworkFeed? { page == nil && folder == nil ? networkFeed : nil }

    init(
        id: TabID = TabID(),
        session: BrowserSession,
        profile: UserProfile,
        downloads: DownloadList,
        automationPermissions: AutomationPermissions = AutomationPermissions()
    ) {
        self.session = session
        self.downloads = downloads
        self.id = id
        self.profile = profile
        permissions = TabPermissions(remembered: profile.permissions, automation: automationPermissions)
        viewport = Viewport(session: session)
        networkFeed = NetworkFeed(viewport.networkLog)
        // A document that was unloaded for an internal page may still report; it no longer owns the tab.
        viewport.onError = { [weak self] error in
            if let self, page == nil, folder == nil { fail(error) }
        }
        viewport.onLink = { [weak self] url, disposition, source in
            self?.follow(url, disposition: disposition, from: source)
        }
        viewport.downloadFolder = { [weak self] in self?.downloadFolder }
        viewport.onDownload = { [downloads, id] in
            downloads.add($0.transfer, from: id, frameID: $0.automationID)
        }
        viewport.mediaMenuHooks.save = { [weak self] in self?.saveResource($0, to: $1) }
        viewport.mediaMenuHooks.saveFolder = { [weak self] in self?.downloadFolder }
        permissions.onChange = { [weak self] in
            guard let self else { return }
            viewport.documentTasksChanged()
            host?.tab(self, changed: .permissions)
        }
        viewport.onDocumentUpdate = { [weak self] update in
            if let self, page == nil, folder == nil { apply(update) }
        }
        viewport.onFullscreenChange = { [weak self] fullscreen in
            guard let self, self.page == nil, self.folder == nil else { return }
            self.isFullscreen = fullscreen
        }
        viewport.onBack = { [weak self] in self?.previous() }
        viewport.onForward = { [weak self] in self?.next() }
        viewport.onFocusExit = { [weak self] in self?.request(.address) }
    }

    deinit {
        audioTask?.cancel()
        context?.close()
    }

    var showsSettings: Bool {
        if case .settings = page { true } else { false }
    }

    /// Whether the tab holds an address from a saved session that it has not loaded yet.
    private(set) var awaitsRestoredLoad = false

    /// Take the address and title a saved session kept for this tab, without loading anything.
    /// The address is the tab's first history entry, so it is saved again and Reload works even
    /// when the tab is never selected or its load fails.
    func restore(_ url: URL, title: String) {
        history.commit(url)
        awaitsRestoredLoad = true
        committedTitle = title.isEmpty ? url.host ?? url.absoluteString : title
        addressText = url.absoluteString
    }

    /// The tab's back and forward list, with the scroll position and state of each entry and the
    /// session storage, as a closed tab leaves it behind for Reopen Closed Tab.
    var navigationHistory: NavigationHistory { history }

    /// Take the history a closed tab left behind, without loading anything: its entries before
    /// and after the one it showed, and that entry as the one to load. A history without entries
    /// is not taken.
    func restore(_ history: NavigationHistory, title: String) {
        guard let entry = history.current else { return }
        self.history = history
        awaitsRestoredLoad = true
        committedTitle = title.isEmpty ? entry.url.host ?? entry.url.absoluteString : title
        addressText = entry.url.absoluteString
    }

    /// Load the restored entry, as going back to it would. The window calls this when the tab is
    /// first selected.
    func loadRestored() {
        guard awaitsRestoredLoad, let entry = history.current else { return }
        visit(entry)
    }

    nonisolated static func == (lhs: BrowserTab, rhs: BrowserTab) -> Bool { lhs === rhs }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    /// Ask the host to close this tab. Without a host, end its loading, terminal and page.
    func close() {
        if let host {
            host.close(self)
            return
        }
        stopTerminal()
        stopDocument()
        if load == .loading { load = .idle }
    }

    func stopTerminal() {
        terminalPage?.clearHostCallbacks()
        terminalPage?.close()
        terminalPage = nil
    }

    private func stopDocument() {
        folderSearch.cancelAndClear()
        loading?.cancel()
        loading = nil
        dismissPreview()
        context?.close()
        context = nil
        mediaCapture.revokeAll()
        permissions.reset()
        #if DEBUG
            testMediaCapture?.revokeAll()
        #endif
        observeDocument(nil)
        viewport.stop()
        documentConsole = nil
        console = nil
    }

    private func observeDocument(_ page: Content.Navigation?) {
        let updates = page?.audio
        if observedDocument != updates?.document {
            observedDocument = updates?.document
            iconTask?.cancel()
            iconTask = nil
            icon = nil
            if let icons = page?.icons {
                iconTask = Task { [weak self] in
                    for await bitmap in icons {
                        guard let self, !Task.isCancelled else { return }
                        icon = bitmap.map { NSImage(cgImage: $0, size: .zero) }
                        host?.tab(self, changed: .icon)
                    }
                }
            }
        }
        audioTask?.cancel()
        audioTask = nil
        audio = .silent
        guard let updates else { return }
        audioTask = Task { [weak self] in
            for await state in updates.states {
                guard let self, !Task.isCancelled else { return }
                audio = state
            }
        }
    }

    func toggleAudioMute() {
        guard let observedDocument, audio != .silent else { return }
        Task { [content = viewport.content] in await content.toggleAudioMute(for: observedDocument) }
    }

    private func request(_ focus: Focus) {
        self.focus = focus
        host?.tab(self, changed: .focus)
    }

    /// An address focus request or edit can supersede the focus transfer from a pending load.
    func recordAddressInteraction() {
        focus = .address
        addressInteraction &+= 1
    }

    private func apply(_ update: Page.TaskUpdate) {
        if let source = update.sourceEntry, source != history.current { return }
        if let snapshot = update.history {
            let previous = current
            history = snapshot
            if let previous, addressText == shownAddress(for: previous), let current {
                addressText = shownAddress(for: current)
            }
            host?.tab(self, changed: .history)
        }
        guard let current else { return }
        if let title = update.title {
            committedTitle = title.isEmpty ? fallbackTitle(for: current) : title
        }
        switch update.navigation {
        case .none: break
        case .navigate(let url, let replace):
            navigate(url, action: .initiatedBy(current), replacing: replace ? history.current : nil)
        case .submit(let form):
            if form.isSensitive {
                sensitiveAddresses.insert(form.url.absoluteString.prefix { $0 != "#" })
            }
            navigate(form.url, action: .submit(form))
        case .reload:
            navigate(current, action: .scriptReload, replacing: history.current)
        case .traverse(let target):
            guard history.contains(target), target.url.isNavigable else { return }
            navigate(target.url, action: .initiatedBy(current), replacing: target)
        }
    }

    /// A link in a frame navigates on behalf of the frame's document, not the tab's.
    private func follow(_ url: URL, disposition: Viewport.LinkDisposition, from document: URL?) {
        guard let current, url.isNavigable else { return }
        let source = document ?? current
        switch disposition {
        case .currentTab: navigate(url, action: .initiatedBy(source))
        case .newTab, .backgroundTab, .auxiliaryTab:
            host?.tab(
                self,
                opensTabFor: url,
                from: source,
                selected: disposition != .backgroundTab,
                withOpener: disposition == .auxiliaryTab
            )
        }
    }

    private func fail(_ error: Error) {
        load = .failed(error.localizedDescription)
    }

    /// Load `url`, as a navigation started by the document at `source` when one is given.
    /// Copying a tab's session storage alone does not establish a live window.opener.
    func open(_ url: URL, from source: URL? = nil, copyingSessionFrom tab: BrowserTab? = nil) {
        if let tab, history.current == nil { history = NavigationHistory(opener: tab.history) }
        navigate(url, action: source.map(NavigationAction.initiatedBy) ?? .direct)
    }

    /// The initial about:blank already has its own realm and session storage. Adopt
    /// it once on the document executor, without a fetch or a profile history visit.
    func open(_ context: AuxiliaryContext) async {
        self.context = context
        request(.page)
        let captureProvider = self.captureProvider
        let permissions = self.permissions
        loading = Task { [weak self, content = viewport.content] in
            let installed = await content.installInitialPage(
                in: context,
                mediaCapture: captureProvider,
                permissions: permissions
            )
            guard let page = installed, let self, !Task.isCancelled else { return }
            commit(page, requested: "")
        }
        await loading?.value
    }

    func open(_ request: AuxiliaryNavigation) {
        navigate(request.url, action: .auxiliary(request))
    }

    /// Open what the user typed in the address field. Empty text is ignored.
    func go() {
        let input = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        switch AddressInput.resolve(input, searchTemplate: profile.settings.value.searchTemplate) {
        case .internal(let page): show(page)
        case .web(let url), .search(let url): navigate(url)
        case .invalid: host?.tabRejectedInput(self)
        }
    }
    func previous() {
        if let entry = history.previous { visit(entry) }
    }
    func next() {
        if let entry = history.next { visit(entry) }
    }
    func reload() {
        folderSearch.cancelAndClear()
        if canReload, let entry = history.current { visit(entry, action: .userReload) }
    }

    /// Only the host can revisit a native destination. Web traversal keeps the document when possible.
    private func visit(_ entry: NavigationHistory.Entry, action: NavigationAction = .direct) {
        if let page = InternalPage(url: entry.url) {
            show(page, replacing: entry)
        } else {
            navigate(entry.url, action: action, replacing: entry)
        }
    }

    /// Show a page the shell draws itself. Only the user's own actions reach this: the address
    /// field, commands and history. Documents navigate through `navigate`, which accepts the web only.
    func show(_ page: InternalPage) {
        show(page, replacing: nil)
    }

    private func show(_ page: InternalPage, replacing entry: NavigationHistory.Entry?) {
        isFullscreen = false
        let target = entry ?? (context?.isInitialBlank == true ? history.current : nil)
        stopDocument()
        awaitsRestoredLoad = false
        self.folder = nil
        self.page = page
        history.commit(page.url, replacing: target)
        committedTitle = page.title
        host?.tab(self, changed: .history)
        load = .idle
        addressText = shownAddress(for: page.url)
        // The page's view exists now. The window gives it the keyboard, or keeps the keyboard in the
        // address field when the page has nothing to focus.
        request(.page)
    }

    /// Drop the draft in the address field for the address of the page shown.
    func revertAddress() {
        addressText = current.map(shownAddress(for:)) ?? ""
    }

    /// Updates the committed title of an internal page that reports its own title (such as a terminal).
    func updateInternalTitle(_ title: String) {
        guard let page else { return }
        committedTitle = title.isEmpty ? page.title : title
    }

    /// What the address field shows for a committed address. The start page shows an empty field.
    private func shownAddress(for url: URL) -> String {
        InternalPage(url: url) == .start ? "" : withoutAnswer(url).absoluteString
    }

    private func updateProgress(_ stage: Page.LoadProgress) {
        guard !Task.isCancelled, stage != progress else { return }
        if stage == .requesting { dismissPreview() }
        progress = stage
        host?.tab(self, changed: .load)
    }

    /// Only cover an empty viewport or the start page. A previous web
    /// document, its URL and its interactive surface stay together.
    private func loadingPreview(for url: URL) -> Page.LoadingPreview? {
        guard page == .start || current == nil, host?.selectedTab === self else { return nil }
        return { [weak self] list, scale in
            guard let self, !Task.isCancelled, addressText == shownAddress(for: url),
                host?.selectedTab === self
            else { return }
            previewDraw = Task { [weak self, viewport] in
                guard !Task.isCancelled else { return }
                await viewport.presentLoading(list, scale: scale)
                guard let self, !Task.isCancelled, viewport.hasLoadingPreview else { return }
                if page == .start { page = nil }
            }
        }
    }

    private func dismissPreview() {
        guard let previewDraw else { return }
        previewDraw.cancel()
        self.previewDraw = nil
        viewport.stopLoadingPreview()
        if current == InternalPage.start.url { page = .start }
    }

    private func commit(_ document: Content.Navigation, requested: String?, focusPage: Bool = false) {
        history = document.history
        gemini = document.gemini
        blockedRequests = document.blockedRequests
        // Answers for one visit and granted outputs end when the tab leaves the origin. A navigation
        // within the document keeps what that document asked for.
        if document.console !== documentConsole {
            let origin = HTTPOrigin(document.url)?.serialized
            mediaCapture.left(keeping: origin)
            permissions.committed(origin: origin)
        }
        observeDocument(document)
        showConsole(of: document.console)
        folder = nil
        page = nil
        if focusPage { request(.page) }
        committedTitle =
            document.title.isEmpty ? fallbackTitle(for: document.url) : document.title
        host?.tab(self, changed: .history)
        load = .idle
        if document.url.isNavigable {
            profile.history.record(url: withoutAnswer(document.url), title: committedTitle)
        }
        if addressText == requested { addressText = shownAddress(for: document.url) }
        viewport.startPage()
        // An identity goes to the server that asks, and never through a proxy.
        if let gemini, gemini.reply.kind == .certificateNeeded, gemini.proxy == nil {
            ask(.identity(IdentityRequest(url: document.url, message: gemini.reply.message)))
        }
    }

    func beginAutomationNavigation(address: String) {
        loading?.cancel()
        loading = nil
        dismissPreview()
        awaitsRestoredLoad = false
        viewport.pausePageTasks()
        permissions.navigationBegan()
        progress = .requesting
        load = .loading
        addressText = address
    }

    func commitAutomationNavigation(_ document: Content.Navigation, requested: String) {
        commit(document, requested: requested, focusPage: false)
    }

    func failAutomationNavigation(_ error: Error) {
        keepPage(after: error)
        if let current { addressText = shownAddress(for: current) }
    }

    func finishAutomationNavigation(as download: Download, id: String) {
        finishNavigation(as: download, id: id)
        revertAddress()
    }

    var downloadFolder: URL { downloads.folder(for: profile) }

    @discardableResult
    func queueTransfer(_ transfer: ManagedFileTransfer) -> UUID {
        downloads.add(transfer)
    }

    /// The response was a file, so the page shown before it stays.
    private func finishNavigation(as download: Download, id navigationID: String? = nil) {
        downloads.add(download, from: id, navigationID: navigationID)
        keepPage()
    }

    /// The navigation is over and the page shown before it stays: a document, unless an internal
    /// page is shown. A canceled navigation is no failure. The user may have chosen to stay.
    private func keepPage(after error: Error? = nil) {
        dismissPreview()
        if page == nil && folder == nil { viewport.resumePageTasks() }
        if let error, !(error is CancellationError) { fail(error) } else { load = .idle }
    }

    /// Cancel the navigation that is loading and keep the page shown before it.
    func stopLoading() {
        let pending = loading
        loading = nil
        pending?.cancel()
        guard load == .loading else { return }
        // An automation navigation has no task here and restores the page itself.
        if pending != nil {
            dismissPreview()
            if page == nil && folder == nil { viewport.resumePageTasks() }
            revertAddress()
        }
        load = .idle
    }

    func syncAutomationTitle(_ title: String) {
        if let current {
            committedTitle = title.isEmpty ? fallbackTitle(for: current) : title
        } else if !title.isEmpty {
            committedTitle = title
        }
    }

    private func fallbackTitle(for url: URL) -> String {
        if let host = url.host, !host.isEmpty { return host }
        if url.isFileURL, !url.lastPathComponent.isEmpty { return url.lastPathComponent }
        return url.absoluteString
    }

    private func navigate(
        _ url: URL,
        action: NavigationAction = .direct,
        replacing entry: NavigationHistory.Entry? = nil
    ) {
        guard url.isNavigable else {
            host?.tabRejectedInput(self)
            return
        }
        isFullscreen = false
        if context == nil { context = host?.makeAuxiliaryContext() }
        let pendingAddress: String?
        if case .auxiliary(let request) = action {
            guard context?.isCurrent(request) == true else { return }
            // The opener can navigate this tab while its address field holds a draft.
            pendingAddress = focus == .address ? nil : shownAddress(for: url)
        } else {
            context?.cancelPendingNavigation()
            pendingAddress = shownAddress(for: url)
        }
        loading?.cancel()
        serverQuestion = nil
        dismissPreview()
        awaitsRestoredLoad = false
        viewport.pausePageTasks()
        // Transfer focus from an internal page or folder view only after a successful load.
        let startedOnNativePage = page != nil || folder != nil
        if !startedOnNativePage, pendingAddress != nil { request(.page) }
        permissions.navigationBegan()
        progress = .requesting
        load = .loading
        let folder = downloadFolder
        if let pendingAddress { addressText = pendingAddress }
        let startingAddressInteraction = addressInteraction
        let initialViewport = viewport.initialLayoutViewport
        let initialScreen = viewport.initialScreenMetrics
        let initialWindowMetrics = viewport.initialWindowMetrics
        let preferences = viewport.clientHintPreferences
        let preview = loadingPreview(for: url)
        let captureProvider = self.captureProvider
        let permissions = self.permissions
        let historyTarget: NavigationHistory.Entry? =
            entry
            ?? ((action == .userReload || action == .scriptReload || context?.isInitialBlank == true)
                ? history.current : nil)
        loading = Task { [weak self, content = viewport.content, history, context] in
            do {
                let page = try await content.navigate(
                    to: url,
                    action: action,
                    environment: Page.HostEnvironment(
                        viewport: initialViewport,
                        screen: initialScreen,
                        windowMetrics: initialWindowMetrics,
                        preferences: preferences,
                        downloadFolder: folder,
                        mediaCapture: captureProvider,
                        permissions: permissions,
                        midiDevices: CoreMIDIDevices()
                    ),
                    history: history,
                    context: context,
                    replacing: entry,
                    preview: preview
                ) { [weak self] stage in
                    await self?.updateProgress(stage)
                }
                guard let self, !Task.isCancelled else { return }
                previewDraw?.cancel()
                previewDraw = nil
                let focusPage = startedOnNativePage && addressInteraction == startingAddressInteraction
                commit(page, requested: pendingAddress, focusPage: focusPage)
            } catch let transfer as Page.DownloadStarted {
                guard let self, !Task.isCancelled else {
                    transfer.download.cancel()
                    return
                }
                finishNavigation(as: transfer.download)
                if addressText == pendingAddress { revertAddress() }
            } catch let loadedFolder as Page.FolderLoaded {
                guard let self, !Task.isCancelled else { return }
                previewDraw?.cancel()
                previewDraw = nil
                let focusPage = !startedOnNativePage || addressInteraction == startingAddressInteraction
                commitFolder(
                    .loaded(url: loadedFolder.url, listing: loadedFolder.listing),
                    replacing: historyTarget,
                    requested: pendingAddress,
                    focusPage: focusPage
                )
            } catch {
                guard let self, !Task.isCancelled else { return }
                if let blocked = error as? ContentBlocked, blocked.closesWindow {
                    dismissPreview()
                    host?.close(self)
                    return
                }
                if await handleFolderError(
                    error,
                    for: url,
                    replacing: historyTarget,
                    requested: pendingAddress
                ) {
                    return
                }
                keepPage(after: error)
                switch error {
                case let change as ServerCertificateChanged: ask(.changedCertificate(change))
                case let exposure as IdentityWouldBeExposed: ask(.exposedIdentity(exposure))
                case let request as FileServerTrustRequired:
                    ask(.verifyServer(request, retry: url, download: false))
                case let request as LoginRequired: ask(.login(request))
                case let blocked as ContentBlocked: ask(.blocked(blocked))
                default: break
                }
                if let current, addressText == pendingAddress {
                    addressText = shownAddress(for: current)
                }
            }
        }
    }

    // MARK: - Native Folder View

    /// Commits a native folder state (loaded listing or folder error state) into history and tab chrome.
    func commitFolder(
        _ state: FileFolderState,
        replacing entry: NavigationHistory.Entry? = nil,
        requested: String? = nil,
        focusPage: Bool = true
    ) {
        folderSearch.cancelAndClear()
        folderGeneration &+= 1
        isFullscreen = false
        loading = nil
        dismissPreview()
        context?.close()
        context = nil
        mediaCapture.revokeAll()
        permissions.reset()
        #if DEBUG
            testMediaCapture?.revokeAll()
        #endif
        observeDocument(nil)
        viewport.stop()
        documentConsole = nil
        console = nil
        awaitsRestoredLoad = false
        page = nil
        folder = state
        history.commit(state.url, replacing: entry)
        committedTitle = state.folderName
        host?.tab(self, changed: .history)
        load = .idle
        if case .loaded = state, state.url.isNavigable {
            profile.history.record(url: withoutAnswer(state.url), title: committedTitle)
        }
        if requested == nil || addressText == requested {
            addressText = shownAddress(for: state.url)
        }
        if focusPage { request(.page) }
    }

    private func handleFolderError(
        _ error: Error,
        for url: URL,
        replacing entry: NavigationHistory.Entry?,
        requested: String?
    ) async -> Bool {
        if case LocalFileError.macOSProtected = error {
            let canonical = LocalFileListing.canonicalDirectoryURL(for: url)
            let name = FileFolderState.folderName(for: canonical, place: nil)
            commitFolder(
                .macOSPrivate(url: canonical, folderName: name),
                replacing: entry,
                requested: requested
            )
            return true
        }
        if case LocalFileError.permissionDenied = error {
            let canonical = LocalFileListing.canonicalDirectoryURL(for: url)
            let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
            let parent = place.parentURL(of: canonical)
            let parentName = parent.map { FileFolderState.folderName(for: $0, place: place) }
            commitFolder(
                .refused(
                    url: canonical,
                    place: place,
                    folderName: FileFolderState.folderName(for: canonical, place: place),
                    parentURL: parent,
                    parentName: parentName,
                    message: nil
                ),
                replacing: entry,
                requested: requested
            )
            return true
        }
        if let urlError = error as? URLError, url.isFileServerAddress {
            if urlError.code == .noPermissionsToReadFile {
                let place = await session.fileServerPlace(for: url)
                let parent = place?.parentURL(of: url)
                let parentName = parent.map { FileFolderState.folderName(for: $0, place: place) }
                let quote = urlError.localizedDescription.isEmpty ? nil : urlError.localizedDescription
                commitFolder(
                    .refused(
                        url: url,
                        place: place,
                        folderName: FileFolderState.folderName(for: url, place: place),
                        parentURL: parent,
                        parentName: parentName,
                        message: quote
                    ),
                    replacing: entry,
                    requested: requested
                )
                return true
            }
            let isConnectionLost: Bool =
                switch urlError.code {
                case .networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet:
                    true
                default:
                    false
                }
            if isConnectionLost {
                let host = url.host(percentEncoded: false) ?? url.absoluteString
                if let existing = folder, existing.url == url, let previous = existing.listing {
                    commitFolder(
                        .connectionLost(
                            url: url,
                            previous: previous,
                            host: host,
                            message: urlError.localizedDescription
                        ),
                        replacing: history.current,
                        requested: requested,
                        focusPage: false
                    )
                    return true
                }
                if url.path.isEmpty || url.absoluteString.hasSuffix("/") {
                    commitFolder(
                        .connectionLost(
                            url: url,
                            previous: nil,
                            host: host,
                            message: urlError.localizedDescription
                        ),
                        replacing: entry,
                        requested: requested
                    )
                    return true
                }
            }
        }
        return false
    }

    func openFolderEntry(_ url: URL, inNewTab: Bool) {
        if inNewTab {
            host?.tab(
                self,
                opensTabFor: url,
                from: current ?? url,
                selected: true,
                withOpener: false
            )
        } else {
            open(url)
        }
    }

    /// Saves a resource of the shown document as the file the user chose, whatever type the server
    /// gives it. The transfer is in the downloads list from the start, so a request that fails
    /// before any response shows there as failed and can be tried again.
    func saveResource(_ url: URL, to file: URL) {
        queueTransfer(makeSaveTransfer(of: url, to: file))
    }

    private func makeSaveTransfer(of url: URL, to file: URL) -> ManagedFileTransfer {
        let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
        let folder = file.deletingLastPathComponent().lastPathComponent
        let task = Task { [session, current] in
            defer { continuation.finish() }
            if url.isFileURL {
                // A local file is copied; there is no server to wait for.
                do {
                    let files = FileManager.default
                    if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
                    try files.copyItem(at: url, to: file)
                    continuation.yield(.completed(destination: file, bytes: nil, summary: "Saved"))
                } catch {
                    continuation.yield(.failed(error.localizedDescription))
                }
                return
            }
            continuation.yield(.waiting(detail: "Waiting for \(url.host() ?? url.absoluteString)"))
            do {
                guard let download = try await session.download(url, to: file, from: current) else {
                    continuation.yield(.failed("The server sent no file"))
                    return
                }
                await withTaskCancellationHandler {
                    for await state in download.updates {
                        switch state {
                        case .receiving(let bytes, let total):
                            continuation.yield(
                                .active(bytes: bytes, total: total, itemsDone: 0, itemsTotal: 1, detail: nil)
                            )
                        case .saved(let saved):
                            continuation.yield(.completed(destination: saved, bytes: nil, summary: "Saved"))
                        case .cancelled:
                            continuation.yield(.cancelled(summary: "Cancelled"))
                        case .failed(let message):
                            continuation.yield(.failed(message))
                        }
                    }
                } onCancel: {
                    download.cancel()
                }
            } catch  where error is CancellationError || (error as? URLError)?.code == .cancelled {
                continuation.yield(.cancelled(summary: "Cancelled"))
            } catch {
                continuation.yield(.failed(error.localizedDescription))
            }
        }
        return ManagedFileTransfer(
            kind: .download,
            title: file.lastPathComponent,
            destinationLabel: folder,
            url: url,
            tab: id,
            updates: stream,
            cancel: { task.cancel() },
            retry: { [weak self, id] in
                if let self { return makeSaveTransfer(of: url, to: file) }
                let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
                continuation.yield(.cancelled(summary: "Cancelled"))
                continuation.finish()
                return ManagedFileTransfer(
                    kind: .download,
                    title: file.lastPathComponent,
                    destinationLabel: folder,
                    url: url,
                    tab: id,
                    updates: stream,
                    cancel: {}
                )
            }
        )
    }

    func downloadFolderEntries(_ urls: [URL]) {
        let targetFolder = downloadFolder
        for url in urls {
            Task { [weak self, session, downloads, id] in
                do {
                    if let download = try await session.downloadFileServerFile(at: url, to: targetFolder) {
                        downloads.add(download, from: id)
                    }
                } catch let request as FileServerTrustRequired {
                    self?.ask(.verifyServer(request, retry: url, download: true))
                } catch let request as LoginRequired {
                    self?.ask(.login(request))
                } catch {
                    self?.fail(error)
                }
            }
        }
    }

    func switchFileServerAccount(for url: URL) {
        Task { [weak self, session] in
            if let request = await session.forgetFileServerLogin(for: url) {
                self?.ask(.login(request))
            }
        }
    }

    func disconnectFileServer(for url: URL) {
        Task { [weak self, session] in
            await session.disconnectFileServer(for: url)
            guard let self, let currentFolder = self.folder, currentFolder.url == url else { return }
            let host =
                currentFolder.place?.serverHost ?? url.host(percentEncoded: false) ?? url.absoluteString
            self.commitFolder(
                .connectionLost(url: url, previous: currentFolder.listing, host: host, message: nil),
                replacing: self.history.current,
                requested: nil,
                focusPage: false
            )
        }
    }

    func readLinkTarget(for url: URL) async -> Data? {
        try? await session.fileServerReadLink(for: url)
    }

    /// Starts a cancellable recursive search rooted at `url` (local POSIX or pooled remote BFS).
    func startFolderSearch(in url: URL, query: String) -> AsyncStream<FileSearchEvent> {
        if url.isFileURL {
            return LocalFileSearch.search(in: url, query: query)
        }
        let session = self.session
        return FileServerSearch.search(in: url, query: query) { dirURL in
            try await session.listFileServerEntries(at: dirURL).listing
        }
    }

    func refreshLocalFolderInPlace(_ url: URL) async -> FileListing? {
        if url.isFileURL {
            return await Task.detached(priority: .utility) {
                try? LocalFileListing.readDirectory(at: url)
            }.value
        }
        guard let (_, listing) = try? await session.listFileServerDirectory(at: url) else {
            return nil
        }
        return listing
    }

    func fileServerRefusals(for url: URL) async -> [FileAction: String] {
        guard !url.isFileURL else { return [:] }
        return await session.fileServerRefusals(for: url)
    }

    func makeFileServerMutationBackend() -> FileServerMutations {
        session.makeFileServerMutations()
    }
}
