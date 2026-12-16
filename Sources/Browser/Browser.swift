import AppKit
import Networking

@main
@MainActor
final class Browser: NSObject, NSApplicationDelegate {
    private let session: BrowserSession
    private(set) var tabs: Set<BrowserTab> = []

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
        installMenus()
        let first = openTab()
        NSApp.activate(ignoringOtherApps: true)
        if let input = Self.initialAddress(in: CommandLine.arguments) {
            first.address.stringValue = input
            first.go()
        }
    }

    nonisolated static func initialAddress(in arguments: [String]) -> String? {
        arguments.dropFirst().first { !$0.isEmpty && !$0.hasPrefix("-") }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @discardableResult
    func openTab(beside source: BrowserTab? = nil, selected: Bool = true) -> BrowserTab {
        let tab = BrowserTab(browser: self, session: session)
        tabs.insert(tab)
        guard let window = tab.window else { return tab }
        if let anchor = source?.window {
            anchor.addTabbedWindow(window, ordered: .above)
            if !selected {
                anchor.tabGroup?.selectedWindow = anchor
                return tab
            }
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        if window.tabGroup?.isTabBarVisible == false { window.toggleTabBar(nil) }
        tab.focus()
        return tab
    }

    func didClose(_ tab: BrowserTab) {
        tabs.remove(tab)
    }

    private func installMenus() {
        let main = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let submenu = NSMenu(title: name)
            main.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = submenu
            return submenu
        }

        let app = menu("Browser")
        app.addItem(
            withTitle: "About Browser",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        app.addItem(.separator())
        app.addItem(
            withTitle: "Quit Browser",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        let file = menu("File")
        file.addItem(
            withTitle: "New Tab",
            action: #selector(NSResponder.newWindowForTab(_:)),
            keyEquivalent: "t"
        )
        file.addItem(withTitle: "Close Tab", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = menu("Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let go = menu("Go")
        go.addItem(withTitle: "Open Location", action: #selector(BrowserTab.focus), keyEquivalent: "l")
        go.addItem(withTitle: "Reload", action: #selector(BrowserTab.reload), keyEquivalent: "r")
        go.addItem(withTitle: "Back", action: #selector(BrowserTab.previous), keyEquivalent: "[")
        go.addItem(withTitle: "Forward", action: #selector(BrowserTab.next), keyEquivalent: "]")

        let window = menu("Window")
        for (title, action, key, modifiers) in [
            (
                "Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "{",
                NSEvent.ModifierFlags.control.union(.shift)
            ),
            ("Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "}", .control),
        ] {
            let item = window.addItem(withTitle: title, action: action, keyEquivalent: "\t")
            item.keyEquivalentModifierMask = modifiers
            let alternate = window.addItem(withTitle: title, action: action, keyEquivalent: key)
            alternate.isHidden = true
            alternate.allowsKeyEquivalentWhenHidden = true
        }
        for number in 1...9 {
            let item = window.addItem(
                withTitle: "Select Tab \(number)",
                action: #selector(BrowserTab.selectTab(_:)),
                keyEquivalent: String(number)
            )
            item.tag = number
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }
}
