import AppKit
import Networking
import Web

/// A native tab owns its document and navigation. Only the browsing session is shared.
@MainActor
final class BrowserTab: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private weak var browser: Browser?
    let viewport: Viewport
    let address = NSTextField()
    private let back = NSButton()
    private let forward = NSButton()
    private var history = NavigationHistory()
    private(set) var loading: Task<Void, Never>?
    var current: URL? { history.current?.url }

    init(browser: Browser, session: BrowserSession) {
        self.browser = browser
        viewport = Viewport(session: session)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 940),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.title = "New Tab"
        window.minSize = NSSize(width: 360, height: 240)
        window.isReleasedWhenClosed = false
        window.tabbingIdentifier = "Browser"
        window.tabbingMode = .preferred
        configureControls(in: window)
        window.initialFirstResponder = address
    }

    required init?(coder: NSCoder) { nil }

    private func configureControls(in window: NSWindow) {
        let refresh = NSButton()
        for (button, symbol, title, selector) in [
            (back, "chevron.left", "Back", #selector(previous)),
            (forward, "chevron.right", "Forward", #selector(next)),
            (refresh, "arrow.clockwise", "Reload", #selector(reload)),
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.bezelStyle = .toolbar
            button.target = self
            button.action = selector
            button.toolTip = title
            button.isEnabled = button === refresh
        }
        address.placeholderString = "Enter a web address"
        address.bezelStyle = .roundedBezel
        address.delegate = self
        address.target = self
        address.action = #selector(go)
        address.lineBreakMode = .byTruncatingTail
        address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [back, forward, refresh, address])
        bar.orientation = .horizontal
        bar.spacing = 6
        let root = NSView()
        window.contentView = root
        for view in [bar, viewport] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            viewport.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            viewport.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            viewport.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        viewport.onError = { [weak self] error in self?.window?.title = error.localizedDescription }
        viewport.onLink = { [weak self] href, disposition in
            self?.follow(href, disposition: disposition)
        }
        viewport.onDocumentUpdate = { [weak self] update in self?.apply(update) }
        viewport.onBack = { [weak self] in self?.previous() }
        viewport.onForward = { [weak self] in self?.next() }
        viewport.onFocusExit = { [weak self] in self?.focus() }
    }

    override func newWindowForTab(_ sender: Any?) {
        browser?.openTab(beside: self)
    }

    @objc func selectTab(_ item: NSMenuItem) {
        guard let group = window?.tabGroup else { return }
        let windows = group.windows
        let index = item.tag == 9 ? windows.count - 1 : item.tag - 1
        if windows.indices.contains(index) { group.selectedWindow = windows[index] }
    }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        loading = nil
        viewport.stop()
        browser?.didClose(self)
    }

    func windowDidResignKey(_ notification: Notification) { viewport.windowDidResignKey() }

    func windowDidBecomeKey(_ notification: Notification) { viewport.windowDidBecomeKey() }

    private func applyHistory(_ snapshot: NavigationHistory) {
        history = snapshot
        back.isEnabled = history.previous != nil
        forward.isEnabled = history.next != nil
    }

    private func apply(_ update: Page.TaskUpdate) {
        if let source = update.sourceEntry, source != history.current { return }
        if let snapshot = update.history {
            let previous = current
            applyHistory(snapshot)
            if address.stringValue == previous?.absoluteString, let current {
                address.stringValue = current.absoluteString
            }
        }
        guard let current else { return }
        if let title = update.title {
            window?.title = title.isEmpty ? current.host ?? current.absoluteString : title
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

    private func follow(_ href: String, disposition: Viewport.LinkDisposition) {
        guard let current, let url = URL(string: href, relativeTo: current)?.absoluteURL,
            url.isWebAddress
        else { return }
        let destination: BrowserTab?
        switch disposition {
        case .currentTab: destination = self
        case .newTab, .backgroundTab:
            destination = browser?.openTab(beside: self, selected: disposition == .newTab)
        }
        destination?.navigate(url, action: .initiatedBy(current))
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let direction: KeyboardNavigation.FocusDirection
        switch selector {
        case #selector(NSResponder.insertTab(_:)): direction = .forward
        case #selector(NSResponder.insertBacktab(_:)): direction = .backward
        default: return false
        }
        guard let frame = viewport.frameData, window?.makeFirstResponder(viewport) == true else {
            return false
        }
        if !frame.focusTargets.isEmpty { viewport.moveFocus(direction) }
        return true
    }

    @objc func focus() { address.selectText(nil) }
    @objc func go() {
        let input = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        guard let url = URL(string: input.contains("://") ? input : "https://" + input) else { return }
        navigate(url)
    }
    @objc func previous() {
        if let entry = history.previous { navigate(entry.url, replacing: entry) }
    }
    @objc func next() {
        if let entry = history.next { navigate(entry.url, replacing: entry) }
    }
    @objc func reload() {
        if let entry = history.current { navigate(entry.url, action: .userReload, replacing: entry) }
    }

    private func navigate(
        _ url: URL,
        action: NavigationAction = .direct,
        replacing entry: NavigationHistory.Entry? = nil
    ) {
        guard url.isWebAddress else {
            NSSound.beep()
            return
        }
        loading?.cancel()
        viewport.pausePageTasks()
        window?.makeFirstResponder(viewport)
        window?.title = "Loading…"
        address.stringValue = url.absoluteString
        window?.contentView?.layoutSubtreeIfNeeded()
        let initialViewport = viewport.layoutViewport
        loading = Task { [weak self, content = viewport.content, history] in
            do {
                let page = try await content.navigate(
                    to: url,
                    action: action,
                    viewport: initialViewport,
                    history: history,
                    replacing: entry
                )
                guard let self, !Task.isCancelled else { return }
                applyHistory(page.history)
                window?.title = page.title.isEmpty ? page.url.host ?? page.url.absoluteString : page.title
                if address.stringValue == url.absoluteString { address.stringValue = page.url.absoluteString }
                viewport.startPage()
            } catch {
                guard let self, !Task.isCancelled else { return }
                viewport.resumePageTasks()
                window?.title = error.localizedDescription
                if let current, address.stringValue == url.absoluteString {
                    address.stringValue = current.absoluteString
                }
            }
        }
    }
}
