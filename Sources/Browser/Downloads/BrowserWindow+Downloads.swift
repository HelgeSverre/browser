import AppKit
import Interface
import Networking

extension BrowserWindow {
    static let downloadCommands = [
        MenuCommand(
            menu: .window,
            title: "Downloads",
            action: #selector(showDownloads(_:)),
            key: "l",
            modifiers: [.command, .option]
        )
    ]

    @objc func showDownloads(_ sender: Any?) {
        downloadsPanel.toggle()
    }
}
