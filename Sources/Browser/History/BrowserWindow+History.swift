import AppKit
import Profile

extension BrowserWindow {
    static let historyCommands = [
        MenuCommand(menu: .history, title: "History", action: #selector(showHistory(_:)), key: "y"),
        MenuCommand(
            menu: .history,
            title: "Clear History…",
            action: #selector(clearHistory(_:)),
            isEnabled: { $0.history.canClear }
        ),
    ]

    @objc func showHistory(_ sender: Any?) { showSettings(section: .history) }

    @objc func clearHistory(_ sender: Any?) {
        if let window { history.askToClear(in: window) }
    }

    @objc func openVisit(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { selectedTab?.open(url) }
    }
}
