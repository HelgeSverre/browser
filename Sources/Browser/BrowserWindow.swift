import AppKit
import Networking
import Workspace

/// Holds every tab's viewport at the page size. Only the selected one is visible, so a
/// background tab still loads and lays out at the real width.
@MainActor
final class PageContainer: NSView {
    func add(_ viewport: Viewport) {
        viewport.translatesAutoresizingMaskIntoConstraints = true
        viewport.autoresizingMask = [.width, .height]
        viewport.frame = bounds
        viewport.isHidden = true
        addSubview(viewport)
    }
}

/// One window with many tabs. The window owns everything on screen: the strip, the toolbar,
/// the single address field, keyboard focus and the title. Tabs report changes and the window
/// applies them only for the selected tab.
@MainActor
final class BrowserWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSMenuItemValidation,
    TabHost
{
    private weak var browser: Browser?
    private let session: BrowserSession
    private(set) var strip = TabStrip()
    private(set) var tabs: [TabID: BrowserTab] = [:]
    var selectedTab: BrowserTab? { strip.selected.flatMap { tabs[$0] } }
    /// The tab whose viewport is visible. It differs from `selectedTab` only inside `present()`.
    private var shown: BrowserTab?
    let address = NSTextField()
    let tabStrip = PlainTabStrip()
    private let back = NSButton()
    private let forward = NSButton()
    private let pages = PageContainer()
    /// How the user learns that the selected tab refused an address.
    var onRejectedInput: () -> Void = { NSSound.beep() }

    static let commands =
        [
            MenuCommand(menu: .file, title: "New Tab", action: #selector(newTab(_:)), key: "t"),
            .separator(in: .file),
            MenuCommand(menu: .file, title: "Close Tab", action: #selector(closeTab(_:)), key: "w"),
            MenuCommand(
                menu: .file,
                title: "Close Window",
                action: #selector(closeWindow(_:)),
                key: "w",
                modifiers: [.command, .shift]
            ),
            MenuCommand(menu: .go, title: "Open Location", action: #selector(openLocation(_:)), key: "l"),
            MenuCommand(
                menu: .go,
                title: "Reload",
                action: #selector(reload(_:)),
                key: "r",
                isEnabled: { $0.selectedTab?.current != nil }
            ),
            MenuCommand(
                menu: .go,
                title: "Back",
                action: #selector(goBack(_:)),
                key: "[",
                isEnabled: { $0.selectedTab?.canGoBack == true }
            ),
            MenuCommand(
                menu: .go,
                title: "Forward",
                action: #selector(goForward(_:)),
                key: "]",
                isEnabled: { $0.selectedTab?.canGoForward == true }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "\t",
                modifiers: [.control, .shift],
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "{",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "\t",
                modifiers: .control,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "}",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
            MenuCommand(
                menu: .window,
                title: "Move Tab Left",
                action: #selector(moveTabLeft(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: -1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab Right",
                action: #selector(moveTabRight(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: 1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab to New Window",
                action: #selector(moveTabToNewBrowserWindow(_:)),
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
        ]
        + (1...9).map { number in
            MenuCommand(
                menu: .window,
                title: "Select Tab \(number)",
                action: #selector(selectTab(_:)),
                key: String(number),
                tag: number,
                isHiddenAlternate: true
            )
        }

    init(browser: Browser, session: BrowserSession) {
        self.browser = browser
        self.session = session
        NSWindow.allowsAutomaticWindowTabbing = false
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
        window.tabbingMode = .disallowed
        configureControls(in: window)
        window.initialFirstResponder = address
    }

    required init?(coder: NSCoder) { nil }

    private func configureControls(in window: NSWindow) {
        let refresh = NSButton()
        for (button, symbol, title, selector) in [
            (back, "chevron.left", "Back", #selector(goBack(_:))),
            (forward, "chevron.right", "Forward", #selector(goForward(_:))),
            (refresh, "arrow.clockwise", "Reload", #selector(reload(_:))),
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
        address.action = #selector(commitAddress)
        address.lineBreakMode = .byTruncatingTail
        address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tabStrip.onSelect = { [weak self] id in self?.update { $0.select(id) } }
        let bar = NSStackView(views: [back, forward, refresh, address])
        bar.orientation = .horizontal
        bar.spacing = 6
        let root = NSView()
        window.contentView = root
        for view in [tabStrip, bar, pages] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            tabStrip.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            bar.topAnchor.constraint(equalTo: tabStrip.bottomAnchor, constant: 6),
            pages.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            pages.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pages.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pages.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        // A tab added before the window is shown must already see the page size.
        root.layoutSubtreeIfNeeded()
    }

    // MARK: - Tabs

    @discardableResult
    func openTab(beside source: BrowserTab? = nil, selected: Bool = true) -> BrowserTab {
        let tab = BrowserTab(session: session)
        install(tab)
        update { $0.insert(tab.id, after: source?.id, select: selected, placement: .sameGroup) }
        return tab
    }

    func select(_ tab: BrowserTab) {
        update { $0.select(tab.id) }
    }

    /// Remove the tab and end its loading and page. Closing the last tab closes the window.
    func close(_ tab: BrowserTab) {
        guard tabs[tab.id] === tab else { return }
        detach(tab).close()
    }

    /// Take a tab out of this window with its viewport, page, history and page focus intact,
    /// ready for `adopt`. A window left without tabs closes.
    @discardableResult
    func detach(_ tab: BrowserTab) -> BrowserTab {
        guard tabs[tab.id] === tab else { return tab }
        if shown === tab {
            conceal(tab)
            shown = nil
        }
        tabs[tab.id] = nil
        tab.host = nil
        tab.viewport.removeFromSuperview()
        update { _ = $0.remove(tab.id) }
        if tabs.isEmpty { close() }
        return tab
    }

    /// Take in a detached tab so it ends at `index` in the strip, outside every group.
    func adopt(_ tab: BrowserTab, at index: Int, select: Bool) {
        precondition(tab.host == nil, "Detach a tab from its window before another adopts it.")
        install(tab)
        update { strip in
            strip.insert(tab.id, after: nil, select: select, placement: .endOfStrip)
            strip.move(tab.id, to: index, joining: nil)
        }
    }

    private func install(_ tab: BrowserTab) {
        tabs[tab.id] = tab
        tab.host = self
        // Every viewport but the shown one is hidden with its page focus suspended.
        tab.viewport.suspendFocus()
        pages.add(tab.viewport)
    }

    /// Every change to the strip goes through here, so the screen always follows the model.
    private func update(_ change: (inout TabStrip) -> Void) {
        change(&strip)
        present()
        refreshStrip()
    }

    /// Bring the screen in line with the strip's selection.
    private func present() {
        let next = selectedTab
        guard next !== shown else { return }
        if let shown { conceal(shown) }
        shown = next
        guard let next else { return }
        next.viewport.isHidden = false
        if window?.isKeyWindow == true { next.viewport.windowDidBecomeKey() }
        next.viewport.resumeFocus()
        address.stringValue = next.addressText
        window?.title = next.title
        refreshControls()
        applyFocus(of: next)
    }

    /// Hide a tab's viewport without telling its page: the document keeps its focused element.
    private func conceal(_ tab: BrowserTab) {
        if window?.firstResponder === tab.viewport {
            tab.focus = .page
        } else if address.currentEditor() != nil {
            tab.focus = .address
        }
        tab.viewport.suspendFocus()
        tab.viewport.windowDidResignKey()
        tab.viewport.isHidden = true
    }

    private func applyFocus(of tab: BrowserTab) {
        switch tab.focus {
        case .page: window?.makeFirstResponder(tab.viewport)
        case .address: address.selectText(nil)
        }
    }

    private func refreshStrip() {
        tabStrip.show(
            strip.tabs.compactMap { entry in
                tabs[entry.id].map { PlainTabStrip.Item(id: entry.id, title: $0.title) }
            },
            selected: strip.selected
        )
    }

    private func refreshControls() {
        back.isEnabled = shown?.canGoBack == true
        forward.isEnabled = shown?.canGoForward == true
        #if DEBUG
            address.toolTip = shown?.diagnostics
        #endif
    }

    // MARK: - TabHost

    func tab(_ tab: BrowserTab, changed change: BrowserTab.Change) {
        guard tabs[tab.id] === tab else { return }
        if change == .title { refreshStrip() }
        guard tab === shown else { return }
        switch change {
        case .title: window?.title = tab.title
        case .address:
            if address.stringValue != tab.addressText { address.stringValue = tab.addressText }
        case .focus: applyFocus(of: tab)
        case .history, .load: refreshControls()
        }
    }

    func tab(_ tab: BrowserTab, opensTabFor url: URL, from source: URL, selected: Bool) {
        openTab(beside: tab, selected: selected).open(url, from: source)
    }

    func tabRejectedInput(_ tab: BrowserTab) {
        if tab === shown { onRejectedInput() }
    }

    // MARK: - Window and field

    func windowWillClose(_ notification: Notification) {
        let closing = tabs.values
        tabs = [:]
        strip = TabStrip()
        shown = nil
        for tab in closing {
            tab.host = nil
            tab.close()
        }
        browser?.didClose(self)
    }

    func windowDidResignKey(_ notification: Notification) { shown?.viewport.windowDidResignKey() }

    func windowDidBecomeKey(_ notification: Notification) { shown?.viewport.windowDidBecomeKey() }

    func controlTextDidChange(_ notification: Notification) {
        shown?.addressText = address.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let direction: KeyboardNavigation.FocusDirection
        switch selector {
        case #selector(NSResponder.insertTab(_:)): direction = .forward
        case #selector(NSResponder.insertBacktab(_:)): direction = .backward
        default: return false
        }
        guard let viewport = shown?.viewport, let frame = viewport.frameData,
            window?.makeFirstResponder(viewport) == true
        else { return false }
        if !frame.focusTargets.isEmpty { viewport.moveFocus(direction) }
        return true
    }

    @objc private func commitAddress() { shown?.go() }

    // MARK: - Commands

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        MenuCommands.isEnabled(item.action, in: self)
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        guard let index = strip.tabs.firstIndex(where: { $0.id == strip.selected }) else { return false }
        return strip.tabs.indices.contains(index + offset)
    }

    /// Step the selected tab past its neighbour, into that neighbour's group if it has one.
    private func moveSelectedTab(by offset: Int) {
        guard canMoveSelectedTab(by: offset), let id = strip.selected,
            let index = strip.tabs.firstIndex(where: { $0.id == id })
        else { return }
        update { $0.move(id, to: index + offset, joining: $0.tabs[index + offset].group) }
    }

    @objc func newTab(_ sender: Any?) { openTab(beside: shown) }
    @objc func closeTab(_ sender: Any?) {
        if let shown { close(shown) }
    }
    @objc func closeWindow(_ sender: Any?) { window?.performClose(sender) }
    @objc func showNextTab(_ sender: Any?) { update { $0.selectAdjacent(1) } }
    @objc func showPreviousTab(_ sender: Any?) { update { $0.selectAdjacent(-1) } }
    @objc func selectTab(_ item: NSMenuItem) { update { $0.select(ordinal: item.tag) } }
    @objc func moveTabLeft(_ sender: Any?) { moveSelectedTab(by: -1) }
    @objc func moveTabRight(_ sender: Any?) { moveSelectedTab(by: 1) }
    @objc func moveTabToNewBrowserWindow(_ sender: Any?) {
        if tabs.count > 1, let shown { browser?.moveToNewWindow(shown) }
    }
    @objc func openLocation(_ sender: Any?) {
        shown?.focus = .address
        address.selectText(nil)
    }
    @objc func reload(_ sender: Any?) { shown?.reload() }
    @objc func goBack(_ sender: Any?) { shown?.previous() }
    @objc func goForward(_ sender: Any?) { shown?.next() }
}
