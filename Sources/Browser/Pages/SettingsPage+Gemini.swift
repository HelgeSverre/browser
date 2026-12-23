import AppKit
import Interface
import Networking
import Profile

extension SettingsPage {
    /// The proxy, and the identities with the places that know each.
    func geminiRows() -> [SettingsRow] {
        let identities = credentials.value.identities
        return [proxyRow()]
            + identities.identities.enumerated().map { index, identity in
                let places = identities.uses.filter { $0.identity == identity.id }
                    .map {
                        ($0.server.hasSuffix(":1965") ? String($0.server.dropLast(5)) : $0.server) + $0.path
                    }
                let button = Button("Delete…", kind: .destructive)
                button.keyboardFocus = .always
                button.onPress = { [weak self, weak button] in
                    guard let self, let window = button?.window else { return }
                    confirmDeletion(identity, window) { [credentials] confirmed in
                        if confirmed { credentials.update { $0.identities.remove(identity.id) } }
                    }
                }
                return row(
                    identity.name,
                    help: places.isEmpty
                        ? "Not used on any server." : "Used on \(places.joined(separator: ", ")).",
                    identifier: "setting-identity-\(index)",
                    control: button
                )
            }
    }

    static func askToDelete(
        _ identity: ClientIdentity,
        in window: NSWindow,
        answer: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the identity “\(identity.name)”?"
        alert.informativeText =
            "Servers will no longer recognize you by it, and accounts that depend on it cannot be recovered."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete Identity").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
    }

    private func proxyRow() -> SettingsRow {
        let title = "Gemini proxy"
        let field = TextField(store.value.geminiProxy ?? "", label: title)
        let commit: () -> Void = { [weak self, weak field] in
            guard let self, let field else { return }
            let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.isEmpty || GeminiProxy(text) != nil else {
                return mark(field, "Enter a host, or a host and port such as localhost:1965.")
            }
            store.update { $0.geminiProxy = text.isEmpty ? nil : text }
            display(store.value.geminiProxy, in: field)
        }
        field.onCommand = { [weak self, weak field] command in
            guard let self, let field else { return false }
            switch command {
            case .commit: commit()
            case .cancel: display(store.value.geminiProxy, in: field)
            case .moveUp, .moveDown: return false
            }
            return true
        }
        field.onFocusChange = { isFocused in if !isFocused { commit() } }
        return row(
            title,
            help: "A server that fetches Gemini pages for you. It can read and change them, so use only one "
                + "you trust. Leave it empty to connect directly.",
            identifier: "setting-gemini-proxy",
            control: FieldColumn(field),
            keyView: field.editor
        ) { [weak self, weak field] settings in
            guard let self, let field, !field.isFocused else { return }
            display(settings.geminiProxy, in: field)
        }
    }
}
