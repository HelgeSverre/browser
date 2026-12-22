import Interface
import Networking
import Profile

extension SettingsPage {
    private static let userAgents: [(title: String, value: Settings.UserAgent)] = [
        ("Browser (default)", .browser), ("Chrome", .chrome), ("Firefox", .firefox), ("Safari", .safari),
        ("Custom", .custom),
    ]

    /// The preset user agents, paired with the text that is sent, which can be edited into a custom one.
    func userAgentRows() -> [SettingsRow] {
        func index(_ settings: Settings) -> Int {
            Self.userAgents.firstIndex { $0.value == settings.userAgent } ?? 0
        }
        func sent(_ settings: Settings) -> String { UserAgentSetting.identity(for: settings).userAgent }

        let textTitle = "User agent text"
        let field = TextField(sent(store.value), label: textTitle)
        let menu = Dropdown(
            items: Self.userAgents.map { Dropdown.Option($0.title, separatedBefore: $0.value == .custom) },
            label: "User agent",
            selectedIndex: index(store.value)
        )
        menu.keyboardFocus = .always
        menu.onChange = { [weak self, weak field] index in
            guard let self, let field else { return }
            let choice = Self.userAgents[index].value
            // Without a custom text yet, the text shown is the one to start editing from.
            let text = sent(store.value)
            store.update {
                $0.userAgent = choice
                if choice == .custom, $0.customUserAgent.isEmpty { $0.customUserAgent = text }
            }
            display(sent(store.value), in: field)
            if choice == .custom { _ = field.focus() }
        }

        let commit: () -> Void = { [weak self, weak field] in
            guard let self, let field else { return }
            let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || text == UserAgentIdentity.browser.userAgent {
                store.update { $0.userAgent = .browser }
            } else if text != sent(store.value) {
                guard UserAgentIdentity(custom: text) != nil else {
                    return mark(field, "Use only unaccented letters, digits and punctuation.")
                }
                store.update {
                    $0.userAgent = .custom
                    $0.customUserAgent = text
                }
            }
            display(sent(store.value), in: field)
        }
        field.onCommand = { [weak self, weak field] command in
            guard let self, let field else { return false }
            switch command {
            case .commit: commit()
            case .cancel: display(sent(store.value), in: field)
            case .moveUp, .moveDown: return false
            }
            return true
        }
        field.onFocusChange = { isFocused in if !isFocused { commit() } }
        field.onChange = { [weak self, weak field] _ in
            guard let self, let field else { return }
            mark(field, nil)
        }

        return [
            row(
                "User agent",
                help: "What Browser tells websites it is, on pages loaded from now on. Some sites block a "
                    + "browser that names another one.",
                identifier: "setting-user-agent",
                control: menu
            ) { menu.selectedIndex = index($0) },
            row(
                textTitle,
                help: "Edit it to send your own text, or clear it to use the default.",
                identifier: "setting-user-agent-text",
                control: FieldColumn(field),
                keyView: field.editor
            ) { [weak self, weak field] settings in
                guard let self, let field, !field.isFocused else { return }
                display(sent(settings), in: field)
            },
        ]
    }
}
