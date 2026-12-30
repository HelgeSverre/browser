import AppKit
import Interface
import Networking

extension BrowserWindow {
    /// A label in the address field for how a page arrived.
    enum ServerChip: Equatable {
        case unencryptedGopher
        case identity(ClientIdentity)
        case proxy(String)

        var icon: Icon {
            switch self {
            case .unencryptedGopher: .warningMark
            case .identity: .shield
            case .proxy: .globe
            }
        }

        var title: String {
            switch self {
            case .unencryptedGopher: "Not Secure"
            case .identity(let identity): identity.name
            case .proxy(let host): "Via \(host)"
            }
        }
    }

    func serverChips(for tab: BrowserTab) -> [ServerChip] {
        guard tab.page == nil else { return [] }
        if tab.current?.isGopherAddress == true { return [.unencryptedGopher] }
        guard let visit = tab.gemini else { return [] }
        let identity = visit.identity.flatMap { profile.credentials.value.identities[$0] }
        return [identity.map(ServerChip.identity), visit.proxy.map { .proxy($0.host) }].compactMap { $0 }
    }

    func open(_ chip: ServerChip, of tab: BrowserTab) {
        switch chip {
        case .unencryptedGopher:
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Gopher connections are unencrypted"
            alert.informativeText =
                "Others on the network can read or change the data you exchange with this server."
            alert.beginSheetModal(for: window)
        case .proxy: tab.show(.settings(.privacy))
        case .identity(let identity):
            guard let window, let url = tab.current else { return }
            serverPrompts.stopUsing(identity, url, window) { [profile, weak tab] stops in
                guard stops else { return }
                profile.credentials.update { $0.identities.stopUsing(for: url) }
                tab?.retry(url)
            }
        }
    }

    /// Asks the question of the tab in front. Another tab keeps its question until it is selected.
    func tabAsksAboutServer(_ tab: BrowserTab) {
        guard tab === shown, let window, let question = tab.takeServerQuestion() else { return }
        switch question {
        case .changedCertificate(let change):
            serverPrompts.trust(change, window) { [session, weak tab] accepted in
                guard accepted else { return }
                Task {
                    await session.accept(change)
                    tab?.retry(change.url)
                }
            }
        case .exposedIdentity(let exposure):
            serverPrompts.expose(exposure, window) { [profile, weak tab] accepted in
                guard accepted else { return }
                profile.credentials.update { $0.identities.allowTLS12(for: exposure.url) }
                tab?.retry(exposure.url)
            }
        case .verifyServer(let request, let url, let download):
            serverPrompts.verifyServer(request, window) { [profile, weak tab] accepted in
                guard accepted, let tab else { return }
                profile.credentials.update { $0.trust(request) }
                if download { tab.downloadFolderEntries([url]) } else { tab.retry(url) }
            }
        case .login(let request):
            serverPrompts.logIn(request, window) { [profile, session, weak tab] choice in
                guard let choice else { return }
                if choice.isSaved {
                    profile.credentials.update { $0.save(choice.login, for: request.server) }
                }
                Task {
                    await session.signIn(choice.login, for: request)
                    tab?.retry(request.url)
                }
            }
        case .blocked(let blocked):
            serverPrompts.continueToBlocked(blocked, adBlocker.title(of: blocked.rule.list), window) {
                [adBlocker, weak tab] continues in
                guard continues else { return }
                adBlocker.blocker.continueTo(blocked.url)
                tab?.retry(blocked.url)
            }
        case .identity(let request):
            let identities = profile.credentials.value.identities
            let used = identities.use(for: request.url)?.identity.id
            let choices =
                identities.identities.filter { $0.id == used }
                + identities.identities.filter { $0.id != used }
            serverPrompts.identify(request, choices, window) { [weak self, weak tab] choice in
                if let self, let tab, let choice { use(choice, for: request.url, in: tab) }
            }
        }
    }

    private func use(_ choice: IdentityChoice, for url: URL, in tab: BrowserTab) {
        do {
            let created: ClientIdentity? =
                if case .new(let name) = choice.identity { try ClientIdentity(named: name) } else { nil }
            profile.credentials.update {
                if let created { $0.identities.add(created) }
                let id = if case .existing(let id) = choice.identity { Optional(id) } else { created?.id }
                if let id { $0.identities.use(id, for: url, onWholeServer: choice.onWholeServer) }
            }
            tab.retry(url)
        } catch {
            presentError(error)
        }
    }
}

extension BrowserTab {
    /// Loads the address with what the user just decided, in place if the tab already shows it.
    fileprivate func retry(_ url: URL) {
        if current == url, canReload { reload() } else { open(url) }
    }
}
