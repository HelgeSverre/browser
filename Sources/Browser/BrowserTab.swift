import AppKit
import Networking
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
        case title, load, address, history, focus
    }

    let id: TabID
    let viewport: Viewport
    weak var host: (any TabHost)?
    private var history = NavigationHistory()
    private(set) var loading: Task<Void, Never>?
    private(set) var diagnostics: String?
    var current: URL? { history.current?.url }
    var canGoBack: Bool { history.previous != nil }
    var canGoForward: Bool { history.next != nil }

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

    init(id: TabID = TabID(), session: BrowserSession) {
        self.id = id
        viewport = Viewport(session: session)
        viewport.onError = { [weak self] error in self?.fail(error) }
        viewport.onLink = { [weak self] href, disposition in
            self?.follow(href, disposition: disposition)
        }
        viewport.onDocumentUpdate = { [weak self] update in self?.apply(update) }
        viewport.onBack = { [weak self] in self?.previous() }
        viewport.onForward = { [weak self] in self?.next() }
        viewport.onFocusExit = { [weak self] in self?.request(.address) }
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
        viewport.stop()
    }

    private func request(_ focus: Focus) {
        self.focus = focus
        host?.tab(self, changed: .focus)
    }

    private func apply(_ update: Page.TaskUpdate) {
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
        }
    }

    private func follow(_ href: String, disposition: Viewport.LinkDisposition) {
        guard let current, let url = URL(string: href, relativeTo: current)?.absoluteURL,
            url.isWebAddress
        else { return }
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

    func go() {
        let input = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        guard let url = URL(string: input.contains("://") ? input : "https://" + input) else { return }
        navigate(url)
    }
    func previous() {
        if let entry = history.previous { navigate(entry.url, replacing: entry) }
    }
    func next() {
        if let entry = history.next { navigate(entry.url, replacing: entry) }
    }
    func reload() {
        if let entry = history.current { navigate(entry.url, action: .userReload, replacing: entry) }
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
        viewport.pausePageTasks()
        request(.page)
        load = .loading
        title = "Loading…"
        addressText = url.absoluteString
        let width = viewport.bounds.width
        loading = Task { [weak self, content = viewport.content] in
            do {
                let page = try await content.navigate(to: url, action: action, viewportWidth: width)
                guard let self, !Task.isCancelled else { return }
                history.commit(page.url, replacing: entry)
                diagnostics = page.diagnostics
                host?.tab(self, changed: .history)
                load = .idle
                title = page.title.isEmpty ? page.url.host ?? page.url.absoluteString : page.title
                if addressText == url.absoluteString { addressText = page.url.absoluteString }
                viewport.startPage()
            } catch {
                guard let self, !Task.isCancelled else { return }
                viewport.resumePageTasks()
                fail(error)
                if let current, addressText == url.absoluteString {
                    addressText = current.absoluteString
                }
            }
        }
    }
}
