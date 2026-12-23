import Interface
import Networking

extension SettingsPage {
    /// The saved passwords, if there are any.
    func savedLogins() -> [(String, [SettingsRow])] {
        let logins = credentials.value.logins
        guard !logins.isEmpty else { return [] }
        let rows = logins.enumerated().map { index, login in
            let button = Button("Delete", kind: .destructive)
            button.keyboardFocus = .always
            button.onPress = { [credentials] in credentials.update { $0.removeLogin(login.id) } }
            return row(
                login.server,
                help: "User name: \(login.user)",
                identifier: "setting-login-\(index)",
                control: button
            )
        }
        return [("Saved passwords", rows)]
    }
}
