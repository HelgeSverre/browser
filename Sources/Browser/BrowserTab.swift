import AppKit
import Networking
import Profile
import Web
import Workspace

/// What a tab needs from the window showing it. The tab changes only its own state and reports
/// it here; the host decides whether anything on screen moves.
@MainActor
protocol TabHost: AnyObject {
    func tab(_ tab: BrowserTab, changed change: BrowserTab.Change)
    func tab(_ tab: BrowserTab, opensTabFor url: URL, from source: URL, selected: Bool)
    /// The tab refused an address. Only a selected tab may tell the user.
    func tabRejectedInput(_ tab: BrowserTab)
    func close(_ tab: BrowserTab)
}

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
        case title, load, address, history, focus, page, audio, console, network
    }

    let id: TabID
    let viewport: Viewport
    weak var host: (any TabHost)?
    private let profile: UserProfile
    private let downloads: DownloadList
    private var history = NavigationHistory()
    private(set) var loading: Task<Void, Never>?
    private(set) var icon: NSImage?
    private(set) var progress = Page.LoadProgress.requesting
    private var audioTask: Task<Void, Never>?
    private var audioDocument: ObjectIdentifier?
    private(set) var audio = TabAudio.silent {
        didSet { if audio != oldValue { host?.tab(self, changed: .audio) } }
    }
    var current: URL? { history.current?.url }
    var canGoBack: Bool { history.previous != nil }
    var canGoForward: Bool { history.next != nil }

    /// A download restores the displayed document even if it superseded another pending navigation.
    private var titleBeforeLoad = "New Tab"

    private(set) var load = Load.idle {
        didSet { host?.tab(self, changed: .load) }
    }
    private(set) var title = "New Tab" {
        didSet { host?.tab(self, changed: .title) }
    }
    /// The tab's draft of the window's address field.
    var addressText = "" {
        didSet { if addressText != oldValue { host?.tab(self, changed: .address) } }
    }
    /// The host records the user's own focus moves here without being told back.
    /// The tab's requests go through `request(_:)`.
    var focus = Focus.address
    private var addressInteraction: UInt64 = 0
    /// The page the shell draws in place of a document. Nil while the tab shows the web.
    private(set) var page: InternalPage? {
        didSet { if page != oldValue { host?.tab(self, changed: .page) } }
    }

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
    var network: NetworkFeed? { page == nil ? networkFeed : nil }

    init(id: TabID = TabID(), session: BrowserSession, profile: UserProfile, downloads: DownloadList) {
        self.downloads = downloads
        self.id = id
        self.profile = profile
        viewport = Viewport(session: session)
        networkFeed = NetworkFeed(viewport.networkLog)
        // A document that was unloaded for an internal page may still report; it no longer owns the tab.
        viewport.onError = { [weak self] error in
            if let self, page == nil { fail(error) }
        }
        viewport.onLink = { [weak self] href, disposition in
            self?.follow(href, disposition: disposition)
        }
        viewport.onDocumentUpdate = { [weak self] update in
            if let self, page == nil { apply(update) }
        }
        viewport.onBack = { [weak self] in self?.previous() }
        viewport.onForward = { [weak self] in self?.next() }
        viewport.onFocusExit = { [weak self] in self?.request(.address) }
    }

    deinit { audioTask?.cancel() }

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
        self.title = title.isEmpty ? url.host ?? url.absoluteString : title
        addressText = url.absoluteString
    }

    /// Load the restored address. The window calls this when the tab is first selected.
    func loadRestored() {
        guard awaitsRestoredLoad, let entry = history.current else { return }
        navigate(entry.url, replacing: entry)
    }

    nonisolated static func == (lhs: BrowserTab, rhs: BrowserTab) -> Bool { lhs === rhs }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    /// Ask the host to close this tab. Without a host, end its loading and page.
    func close() {
        if let host {
            host.close(self)
            return
        }
        loading?.cancel()
        loading = nil
        if load == .loading { load = .idle }
        observeAudio(nil)
        viewport.stop()
        documentConsole = nil
        console = nil
    }

    private func observeAudio(_ updates: AudioUpdates?) {
        audioTask?.cancel()
        audioTask = nil
        audioDocument = updates?.document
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
        guard let audioDocument, audio != .silent else { return }
        Task { [content = viewport.content] in await content.toggleAudioMute(for: audioDocument) }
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
            if let previous, addressText == Self.addressText(for: previous), let current {
                addressText = Self.addressText(for: current)
            }
            host?.tab(self, changed: .history)
        }
        guard let current else { return }
        if let title = update.title {
            self.title = title.isEmpty ? current.host ?? current.absoluteString : title
        }
        switch update.navigation {
        case .none: break
        case .navigate(let url, let replace):
            navigate(url, action: .initiatedBy(current), replacing: replace ? history.current : nil)
        case .reload:
            navigate(current, action: .scriptReload, replacing: history.current)
        case .traverse(let target):
            guard history.contains(target), target.url.isWebAddress else { return }
            navigate(target.url, action: .initiatedBy(current), replacing: target)
        }
    }

    /// The address a link in the tab's document opens.
    func destination(of href: String) -> URL? {
        current.flatMap { Self.destination(of: href, from: $0) }
    }

    /// The address a link opens from a document at `base`. Spaces and control characters around the
    /// link's address are ignored, and an empty one is the document itself without its fragment, as
    /// the URL standard parses them.
    nonisolated static func destination(of href: String, from base: URL) -> URL? {
        let trimmed = href.trimmingCharacters(in: CharacterSet(charactersIn: "\u{0}"..."\u{20}"))
        guard !trimmed.isEmpty else {
            var components = URLComponents(url: base, resolvingAgainstBaseURL: true)
            components?.fragment = nil
            return components?.url
        }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    private func follow(_ href: String, disposition: Viewport.LinkDisposition) {
        guard let current, let url = destination(of: href), url.isWebAddress else { return }
        switch disposition {
        case .currentTab: navigate(url, action: .initiatedBy(current))
        case .newTab, .backgroundTab:
            host?.tab(self, opensTabFor: url, from: current, selected: disposition == .newTab)
        }
    }

    private func fail(_ error: Error) {
        load = .failed(error.localizedDescription)
        title = error.localizedDescription
    }

    /// Load `url`, as a navigation started by the document at `source` when one is given.
    func open(_ url: URL, from source: URL? = nil) {
        navigate(url, action: source.map(NavigationAction.initiatedBy) ?? .direct)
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
        if let entry = history.current { visit(entry, action: .userReload) }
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
        loading?.cancel()
        loading = nil
        awaitsRestoredLoad = false
        // Unloading ends the document's tasks and timers, so it can no longer retitle the tab.
        observeAudio(nil)
        viewport.stop()
        icon = nil
        documentConsole = nil
        console = nil
        self.page = page
        history.commit(page.url, replacing: entry)
        host?.tab(self, changed: .history)
        load = .idle
        title = page.title
        addressText = Self.addressText(for: page.url)
        // The page's view exists now. The window gives it the keyboard, or keeps the keyboard in the
        // address field when the page has nothing to focus.
        request(.page)
    }

    /// Drop the draft in the address field for the address of the page shown.
    func revertAddress() {
        addressText = current.map(Self.addressText(for:)) ?? ""
    }

    /// What the address field shows for a committed address. The start page shows an empty field.
    private static func addressText(for url: URL) -> String {
        InternalPage(url: url) == .start ? "" : url.absoluteString
    }

    private func updateProgress(_ stage: Page.LoadProgress) {
        guard !Task.isCancelled, stage != progress else { return }
        progress = stage
        host?.tab(self, changed: .load)
    }

    private func navigate(
        _ url: URL,
        action: NavigationAction = .direct,
        replacing entry: NavigationHistory.Entry? = nil
    ) {
        guard url.isWebAddress else {
            host?.tabRejectedInput(self)
            return
        }
        loading?.cancel()
        awaitsRestoredLoad = false
        viewport.pausePageTasks()
        // An internal page stays in front, with the keyboard, until the document has loaded.
        if page == nil { request(.page) }
        if load != .loading { titleBeforeLoad = title }
        progress = .requesting
        load = .loading
        let folder = profile.settings.value.downloadDirectory
        title = "Loading…"
        addressText = url.absoluteString
        let startingAddressInteraction = addressInteraction
        let initialViewport = viewport.initialLayoutViewport
        loading = Task { [weak self, content = viewport.content, history] in
            do {
                let page = try await content.navigate(
                    to: url,
                    action: action,
                    viewport: initialViewport,
                    history: history,
                    replacing: entry,
                    downloadFolder: folder
                ) { [weak self] stage in
                    await self?.updateProgress(stage)
                }
                guard let self, !Task.isCancelled else { return }
                self.history = page.history
                icon = page.icon.map { NSImage(cgImage: $0, size: .zero) }
                observeAudio(page.audio)
                showConsole(of: page.console)
                if self.page != nil {
                    let shouldFocusPage = addressInteraction == startingAddressInteraction
                    self.page = nil
                    if shouldFocusPage { request(.page) }
                }
                host?.tab(self, changed: .history)
                load = .idle
                title = page.title.isEmpty ? page.url.host ?? page.url.absoluteString : page.title
                profile.history.record(url: page.url, title: title)
                if addressText == url.absoluteString { addressText = page.url.absoluteString }
                viewport.startPage()
            } catch let transfer as Page.DownloadStarted {
                guard let self, !Task.isCancelled else {
                    transfer.download.cancel()
                    return
                }
                downloads.add(transfer.download)
                load = .idle
                title = titleBeforeLoad
                if addressText == url.absoluteString { revertAddress() }
                if page == nil { viewport.resumePageTasks() }
            } catch {
                guard let self, !Task.isCancelled else { return }
                // The page that stays in place is a document unless an internal page is shown.
                if self.page == nil { viewport.resumePageTasks() }
                fail(error)
                if let current, addressText == url.absoluteString {
                    addressText = Self.addressText(for: current)
                }
            }
        }
    }
}
