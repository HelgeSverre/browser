import AppKit
import Interface
import Profile

extension BrowserWindow {
    static let developerCommands = [
        MenuCommand(
            menu: .view,
            title: "Show Console",
            action: #selector(toggleConsole(_:)),
            key: "j",
            modifiers: [.command, .option]
        ),
        MenuCommand(menu: .view, title: "Dock Console at the Side", action: #selector(toggleConsoleDock(_:))),
        // ⌘K is the panel's own key while the keyboard is in it, so the menu item carries none.
        MenuCommand(menu: .view, title: "Clear Console", action: #selector(clearConsole(_:))),
    ]

    @objc func toggleConsole(_ sender: Any?) { developer.toggle() }
    @objc func toggleConsoleDock(_ sender: Any?) { developer.toggleDock() }
    @objc func clearConsole(_ sender: Any?) { developer.model.clear() }
}
