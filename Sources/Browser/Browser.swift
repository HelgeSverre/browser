import AppKit
import Web

@main
@MainActor
final class Browser: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1280, height: 940),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let address = NSTextField()
    private let viewport = Viewport()
    private var current: URL? { history.current?.url }
    private var loading: Task<Void, Never>?
    private var history = NavigationHistory()
    private let back = NSButton()
    private let forward = NSButton()

    static func main() {
        let app = NSApplication.shared
        let delegate = Browser()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        for (name, items) in [
            (
                "Browser",
                [
                    ("About Browser", "", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                    ("Quit Browser", "q", #selector(NSApplication.terminate(_:))),
                ]
            ),
            (
                "Edit",
                [
                    ("Cut", "x", #selector(NSText.cut(_:))), ("Copy", "c", #selector(NSText.copy(_:))),
                    ("Paste", "v", #selector(NSText.paste(_:))),
                    ("Select All", "a", #selector(NSText.selectAll(_:))),
                ]
            ),
            (
                "Go",
                [
                    ("Open Location", "l", #selector(focus)), ("Reload", "r", #selector(reload)),
                    ("Back", "[", #selector(previous)), ("Forward", "]", #selector(next)),
                ]
            ),
        ] {
            let submenu = NSMenu(title: name)
            menu.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = submenu
            for (title, key, action) in items {
                let item = submenu.addItem(withTitle: title, action: action, keyEquivalent: key)
                if name == "Go" { item.target = self }
            }
        }
        NSApp.mainMenu = menu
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
        viewport.onError = { [weak self] error in self?.window.title = error.localizedDescription }
        viewport.onLink = { [weak self] href in
            if let self, let url = URL(string: href, relativeTo: self.current)?.absoluteURL {
                let action = self.current.map(NavigationAction.initiatedBy) ?? .direct
                self.navigate(url, action: action)
            }
        }
        viewport.onBack = { [weak self] in self?.previous() }
        viewport.onForward = { [weak self] in self?.next() }
        viewport.onFocusExit = { [weak self] in self?.focus() }
        window.title = "Browser"
        window.minSize = NSSize(width: 360, height: 240)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let input = Self.initialAddress(in: CommandLine.arguments) {
            address.stringValue = input
            go()
        } else {
            focus()
        }
    }

    nonisolated static func initialAddress(in arguments: [String]) -> String? {
        arguments.dropFirst().first { !$0.isEmpty && !$0.hasPrefix("-") }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let direction: KeyboardNavigation.FocusDirection
        switch selector {
        case #selector(NSResponder.insertTab(_:)): direction = .forward
        case #selector(NSResponder.insertBacktab(_:)): direction = .backward
        default: return false
        }
        guard let frame = viewport.frameData, window.makeFirstResponder(viewport) else { return false }
        if !frame.focusTargets.isEmpty { viewport.moveFocus(direction) }
        return true
    }

    @objc private func focus() { address.selectText(nil) }
    @objc private func go() {
        let input = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        guard let url = URL(string: input.contains("://") ? input : "https://" + input) else { return }
        navigate(url)
    }
    @objc private func previous() {
        if let entry = history.previous { navigate(entry.url, replacing: entry) }
    }
    @objc private func next() {
        if let entry = history.next { navigate(entry.url, replacing: entry) }
    }
    @objc private func reload() {
        if let entry = history.current { navigate(entry.url, action: .userReload, replacing: entry) }
    }

    private func navigate(
        _ url: URL, action: NavigationAction = .direct, replacing entry: NavigationHistory.Entry? = nil
    ) {
        guard url.isWebAddress else {
            NSSound.beep()
            return
        }
        loading?.cancel()
        window.makeFirstResponder(viewport)
        window.title = "Loading…"
        address.stringValue = url.absoluteString
        loading = Task {
            do {
                let page = try await viewport.content.navigate(
                    to: url, action: action)
                try Task.checkCancellation()
                history.commit(page.url, replacing: entry)
                back.isEnabled = history.previous != nil
                forward.isEnabled = history.next != nil
                window.title = page.title
                address.stringValue = page.url.absoluteString
                #if DEBUG
                address.toolTip = page.diagnostics
                #endif
                viewport.startPage()
            } catch {
                if !Task.isCancelled {
                    window.title = error.localizedDescription
                    if let current { address.stringValue = current.absoluteString }
                }
            }
        }
    }

}
