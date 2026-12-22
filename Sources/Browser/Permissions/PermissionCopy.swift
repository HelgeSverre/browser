import Interface

/// The words and icons the window uses for permission requests, chips and the site panel.
enum PermissionCopy {
    /// A chip in the address field. `id` tells the window what opening it shows.
    struct Chip: Equatable {
        enum Target: Equatable {
            case request(TabPermissions.Request.ID)
            case site
        }

        let target: Target
        let icons: [Icon]
        let title: String
        let tone: StatusChip.Tone
    }

    /// One selector row of the site panel and what each of its options means.
    struct Row {
        let capability: SiteCapability
        let options: [(title: String, standing: TabPermissions.Standing)]
        let selected: Int
    }

    /// The capabilities whose answer the site panel lists, in the order shown.
    static let listed: [SiteCapability] = [.camera, .microphone, .location, .notifications, .clipboardRead]

    /// The site as a prompt names it: the origin without the scheme of a secure page.
    static func name(of origin: String) -> String {
        origin.hasPrefix("https://") ? String(origin.dropFirst("https://".count)) : origin
    }

    static func icon(for capability: SiteCapability, off: Bool = false) -> Icon {
        switch capability {
        case .camera: off ? .cameraOff : .camera
        case .microphone: off ? .microphoneOff : .microphone
        case .screen: .screen
        case .soundOutput: .speaker
        case .location: .location
        case .notifications: .bell
        case .clipboardRead: .clipboard
        }
    }

    static func noun(for capability: SiteCapability) -> String {
        switch capability {
        case .camera: "camera"
        case .microphone: "microphone"
        case .screen: "screen"
        case .soundOutput: "sound output"
        case .location: "location"
        case .notifications: "notifications"
        case .clipboardRead: "clipboard"
        }
    }

    /// "camera", "camera and microphone", "camera, microphone and location".
    static func list(_ capabilities: [SiteCapability]) -> String {
        let nouns = capabilities.map(noun)
        guard let last = nouns.last, nouns.count > 1 else { return nouns.first ?? "" }
        return nouns.dropLast().joined(separator: ", ") + " and " + last
    }

    static func sentenceCase(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// What the site wants, as the title of a prompt.
    static func question(_ capabilities: [SiteCapability], site: String) -> String {
        switch capabilities {
        case [.location]: "\(site) wants to know your location"
        case [.notifications]: "\(site) wants to send you notifications"
        case [.clipboardRead]: "\(site) wants to read your clipboard"
        case [.soundOutput]: "Choose where \(site) plays sound"
        default: "\(site) wants to use your \(list(capabilities))"
        }
    }

    /// The prompt for a waiting request. `devices` names the connected inputs per capability, with the
    /// chosen one's index. `withheld` lists the capabilities macOS has turned off for the browser.
    static func prompt(
        for request: TabPermissions.Request,
        devices: [SiteCapability: (names: [String], selected: Int)],
        withheld: [SiteCapability]
    ) -> PermissionPromptModel {
        let site = name(of: request.origin)
        let capabilities = request.capabilities
        guard withheld.isEmpty else {
            var model = PermissionPromptModel(
                icon: icon(for: withheld[0], off: true),
                tone: .quiet,
                title: "Browser can’t use the \(list(withheld))"
            )
            model.details = [
                "macOS has \(list(withheld)) access turned off for Browser. "
                    + "\(site) keeps waiting until you turn it on or close this."
            ]
            model.actions = [
                .init(title: "Not Now", kind: .secondary, identifier: "not-now"),
                .init(title: "Open System Settings", kind: .primary, identifier: "open-system-settings"),
            ]
            return model
        }
        var model = PermissionPromptModel(
            icon: icon(for: capabilities[0]),
            tone: .ask,
            title: question(capabilities, site: site)
        )
        if case .choice(let options, let selected) = request.kind {
            model.details = ["The site learns only the output you choose."]
            model.choices = options.map { .init(title: $0, detail: "") }
            model.selectedChoice = selected
            model.actions = [
                .init(title: "Cancel", kind: .secondary, identifier: "deny"),
                .init(title: "Use Output", kind: .primary, identifier: "use"),
            ]
            return model
        }
        model.devices = capabilities.compactMap { capability in
            guard let choice = devices[capability], !choice.names.isEmpty else { return nil }
            return .init(
                label: sentenceCase(noun(for: capability)),
                options: choice.names,
                selected: choice.selected,
                showsPreview: capability == .camera,
                showsLevel: capability == .microphone,
                identifier: capability.rawValue
            )
        }
        if !model.devices.isEmpty { model.width = 368 }
        switch capabilities {
        case [.location]: model.details = ["It gets the location of this Mac, as reported by macOS."]
        case [.notifications]: model.details = ["Your answer is remembered. You can change it in Settings."]
        case [.clipboardRead]: model.details = ["It sees what you copied last."]
        default: break
        }
        if capabilities.contains(where: { $0.stored != nil && !$0.isAlwaysRemembered }) {
            let ends =
                capabilities.contains(where: { $0 == .camera || $0 == .microphone })
                ? "Otherwise access ends when capture stops or you leave the site."
                : "Otherwise access ends when you leave the site."
            model.remember = (title: "Remember for this site", detail: ends)
        }
        model.actions = [
            .init(title: "Don’t Allow", kind: .secondary, identifier: "deny"),
            .init(title: "Allow", kind: .primary, identifier: "allow"),
        ]
        return model
    }

    /// The selector rows of the site panel for `origin`.
    static func rows(for origin: String, in permissions: TabPermissions) -> [Row] {
        listed.map { capability in
            let standing = permissions.standing(of: capability, origin: origin)
            var options: [(title: String, standing: TabPermissions.Standing)] = [
                ("Ask", .ask), ("Allow", .allowed), ("Block", .blocked),
            ]
            // An answer for this visit is shown as it is and cannot be chosen again.
            if standing == .allowedThisVisit { options.insert(("Allowed this time", standing), at: 0) }
            if standing == .blockedThisVisit { options.insert(("Blocked this time", standing), at: 0) }
            return Row(
                capability: capability,
                options: options,
                selected: options.firstIndex { $0.standing == standing } ?? 0
            )
        }
    }

    /// The site panel: what runs now, a way to stop it, and the site's answers.
    static func sitePanel(
        for origin: String,
        live: [SiteCapability],
        refused: [SiteCapability],
        sharedSurface: String?,
        rows: [Row]
    ) -> PermissionPromptModel {
        let site = name(of: origin)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        var model: PermissionPromptModel
        if !inputs.isEmpty {
            model = PermissionPromptModel(
                icon: icon(for: inputs[0]),
                tone: .live,
                title: "\(site) is using your \(list(inputs))"
            )
            let title = "Stop " + inputs.map { sentenceCase(noun(for: $0)) }.joined(separator: " and ")
            model.middleAction = .init(title: title, kind: .secondary, identifier: "stop")
        } else if live.contains(.screen) {
            model = PermissionPromptModel(icon: .screen, tone: .live, title: "\(site) can see what you share")
            model.details = ["You chose it in the macOS picker. The site sees nothing else on your screen."]
            model.sources = [
                .init(title: sharedSurface ?? "A window or screen", detail: "Shared from this Mac")
            ]
            model.middleAction = .init(title: "Stop Sharing", kind: .destructive, identifier: "stop")
        } else if !refused.isEmpty {
            model = PermissionPromptModel(
                icon: icon(for: refused[0], off: true),
                tone: .quiet,
                title: "\(sentenceCase(list(refused))) blocked on \(site)"
            )
            model.details = [
                "The page was refused without a prompt. A change applies the next time the page asks."
            ]
        } else {
            model = PermissionPromptModel(icon: .sliders, tone: .quiet, title: "Permissions for \(site)")
        }
        model.permissionsTitle = "Permissions for this site"
        model.permissions = rows.map { row in
            .init(
                icon: icon(for: row.capability),
                label: sentenceCase(noun(for: row.capability)),
                options: row.options.map(\.title),
                selected: row.selected,
                identifier: row.capability.rawValue
            )
        }
        if live.isEmpty { model.actions = [.init(title: "Done", kind: .primary, identifier: "done")] }
        return model
    }

    /// The chips the address field shows for a tab on `site`.
    @MainActor static func chips(for permissions: TabPermissions, site: String?) -> [Chip] {
        var chips: [Chip] = []
        let live = permissions.live.map(\.capability)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        if !inputs.isEmpty {
            chips.append(
                Chip(target: .site, icons: inputs.map { icon(for: $0) }, title: "In use", tone: .live)
            )
        }
        if live.contains(.screen) {
            chips.append(Chip(target: .site, icons: [.screen], title: "Sharing", tone: .live))
        }
        for request in permissions.pending {
            chips.append(
                Chip(
                    target: .request(request.id),
                    icons: request.capabilities.map { icon(for: $0) },
                    title: request.isQuiet
                        ? "Allow \(list(request.capabilities))?" : sentenceCase(list(request.capabilities)),
                    tone: request.isQuiet ? .quiet : .ask
                )
            )
        }
        if let site, live.isEmpty {
            let refused = permissions.refused(for: site)
            if !refused.isEmpty {
                chips.append(
                    Chip(
                        target: .site,
                        icons: refused.map { icon(for: $0, off: true) },
                        title: "Blocked",
                        tone: .quiet
                    )
                )
            }
        }
        return chips
    }

    /// What a tab item shows for the tab: running capture, or a request waiting in a tab that is not
    /// in front.
    @MainActor static func indicator(for permissions: TabPermissions, isShown: Bool) -> TabIndicator {
        let live = permissions.live.map(\.capability)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        if let first = inputs.first {
            return .capture(icon(for: first), label: "Using the \(list(inputs))")
        }
        if live.contains(.screen) { return .capture(.screen, label: "Sharing a window or screen") }
        if !isShown, permissions.pending.contains(where: { !$0.isQuiet }) { return .waiting }
        return .none
    }
}
