import AppKit
import Interface
import Networking

extension SettingsPage {
    /// Which links clicked in other applications open here. Each is a choice of its own, because
    /// another application may open them for someone who browses the web here.
    func advancedGroups() -> [(String, [SettingsRow])] {
        let fileServers = FileServerAddress.Service.allCases.map(\.rawValue)
        return [
            (
                "Links from other applications",
                [
                    defaultLinks("Gopher", schemes: ["gopher"], identifier: "setting-default-gopher"),
                    defaultLinks("Gemini", schemes: ["gemini"], identifier: "setting-default-gemini"),
                    defaultLinks("FTP and SFTP", schemes: fileServers, identifier: "setting-default-ftp"),
                ]
            )
        ]
    }

    private func defaultLinks(_ name: String, schemes: [String], identifier: String) -> SettingsRow {
        let button = Button("Set as Default…")
        button.keyboardFocus = .always
        let row = row("\(name) links", help: "", identifier: identifier, control: button)
        let update: @MainActor () -> Void = { [linkHandler, weak row, weak button] in
            let isDefault = linkHandler.isDefault(for: schemes)
            button?.isEnabled = linkHandler.isAvailable && !isDefault
            row?.help =
                isDefault
                ? "\(name) links from other applications open here."
                : "Open \(name) links from other applications here."
        }
        update()
        button.onPress = { [weak self, weak button] in
            guard let self, let window = button?.window else { return }
            confirmDefaultLinks(name, window) { [linkHandler, weak self] confirmed in
                guard confirmed else { return }
                Task {
                    await linkHandler.makeDefault(for: schemes)
                    update()
                    self?.needsLayout = true
                }
            }
        }
        return row
    }

    /// macOS can change a scheme's handler without asking for confirmation.
    static func askToOpenLinks(
        _ name: String,
        in window: NSWindow,
        answer: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "Make Browser the default for \(name) links?"
        alert.informativeText = "\(name) links you click in other apps will open in Browser."
        alert.addButton(withTitle: "Set as Default")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }
}
