import AppKit
import Networking

@main
@MainActor
final class Browser: NSObject, NSApplicationDelegate {
    private let session: BrowserSession
    private(set) var windows: [BrowserWindow] = []
    var tabs: Set<BrowserTab> { Set(windows.flatMap(\.tabs.values)) }

    static let commands = [
        MenuCommand(menu: .file, title: "New Window", action: #selector(newBrowserWindow(_:)), key: "n")
    ]

    init(session: BrowserSession = BrowserSession()) {
        self.session = session
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = Browser()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Until the profile supplies the colour mode, a launch argument may choose it.
        ThemeBridge.apply(ThemeBridge.colorMode(in: CommandLine.arguments))
        let menus = MenuCommands.mainMenu()
        NSApp.mainMenu = menus.main
        NSApp.windowsMenu = menus.window
        let first = openTab()
        NSApp.activate(ignoringOtherApps: true)
        if let input = Self.initialAddress(in: CommandLine.arguments) {
            first.addressText = input
            first.go()
        }
    }

    nonisolated static func initialAddress(in arguments: [String]) -> String? {
        arguments.dropFirst().first { !$0.isEmpty && !$0.hasPrefix("-") }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Open a tab in the window showing `source`, else in the front window, else in a new one.
    @discardableResult
    func openTab(beside source: BrowserTab? = nil, selected: Bool = true) -> BrowserTab {
        let front = windows.first { $0.window?.isMainWindow == true } ?? windows.last
        guard let window = source?.host as? BrowserWindow ?? front else {
            let window = makeWindow()
            let tab = window.openTab()
            show(window)
            return tab
        }
        return window.openTab(beside: source, selected: selected)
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
    @discardableResult
    func moveToNewWindow(_ tab: BrowserTab) -> BrowserWindow? {
        guard let source = tab.host as? BrowserWindow else { return nil }
        let window = makeWindow()
        window.adopt(source.detach(tab), at: 0, select: true)
        show(window)
        return window
    }

    func didClose(_ window: BrowserWindow) {
        windows.removeAll { $0 === window }
    }

    private func makeWindow() -> BrowserWindow {
        let window = BrowserWindow(browser: self, session: session)
        windows.append(window)
        return window
    }

    private func show(_ controller: BrowserWindow) {
        guard let window = controller.window else { return }
        if let anchor = windows.last(where: { $0 !== controller })?.window {
            window.setFrameTopLeftPoint(NSPoint(x: anchor.frame.minX + 24, y: anchor.frame.maxY - 24))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }
}
