import Interface

/// The words and icons the window uses for permission requests, chips and the site panel.
enum PermissionCopy {
    /// A chip in the address field. `id` tells the window what opening it shows.
    struct Chip: Equatable {
        enum Target: Equatable {
            case request(TabPermissions.Request.ID)
            case site
            /// The macOS picker that an ended request left open.
            case leftoverPicker
        }

        let target: Target
        let icons: [Icon]
        let title: String
        let tone: StatusChip.Tone
    }

    /// One selector row of the site panel and what each of its options means.
    struct Row {
        let capability: SiteCapability
        let embeddedOrigin: String?
        var identifier: String {
            capability.rawValue + (embeddedOrigin.map { "@" + $0 } ?? "")
        }
        var label: String {
            let title = sentenceCase(noun(for: capability))
            return embeddedOrigin.map { "\(title) · \(name(of: $0))" } ?? title
        }
        let options: [(title: String, standing: TabPermissions.Standing)]
        let selected: Int
    }

    /// The sound that goes to and from a page, as the prompts about sharing state it.
    struct Sound: Equatable {
        /// The microphone the page records. Nil when it records none.
        var microphone: String?
        /// The outputs the user chose for the site. Empty when it plays on the system default.
        var outputs: [String] = []
    }

    /// The capabilities whose answer the site panel lists, in the order shown.
    static let listed: [SiteCapability] = [
        .camera, .microphone, .location, .notifications, .clipboardRead, .midi, .midiSysex,
    ]

    /// The site as a prompt names it: the origin without the scheme of a secure page.
    static func name(of origin: String) -> String {
        origin.hasPrefix("https://") ? String(origin.dropFirst("https://".count)) : origin
    }

    static func icon(for capability: SiteCapability, off: Bool = false) -> Icon {
        switch capability {
        case .camera: off ? .cameraOff : .camera
        case .microphone: off ? .microphoneOff : .microphone
        case .screen: off ? .screenOff : .screen
        case .soundOutput: .speaker
        case .location: .location
        case .notifications: .bell
        case .clipboardRead: .clipboard
        case .midi: .audio
        case .midiSysex: .shield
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
        case .midi: "MIDI devices"
        case .midiSysex: "MIDI SysEx"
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
        case [.midiSysex]: "\(site) wants System Exclusive access to your MIDI devices"
        case [.soundOutput]: "Choose where \(site) plays sound"
        default: "\(site) wants to use your \(list(capabilities))"
        }
    }

    /// The prompt for a waiting request. `devices` names the connected inputs per capability, with the
    /// chosen one's index. `withheld` lists the capabilities macOS has turned off for the browser.
    @MainActor static func prompt(
        for request: TabPermissions.Request,
        devices: [SiteCapability: (names: [String], selected: Int)],
        withheld: [SiteCapability],
        sound: Sound = Sound()
    ) -> PermissionPromptModel {
        let site = name(of: request.origin)
        let capabilities = request.capabilities
        if case .surface(let stage) = request.kind {
            return sharing(
                stage,
                site: site,
                sound: sound,
                audio: request.offersAudio ? request.sharesAudio : nil
            )
        }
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
        case [.midi]: model.details = ["It can send messages to your MIDI devices and receive what you play."]
        case [.midiSysex]:
            model.details = [
                "System Exclusive (SysEx) messages can reprogram your MIDI devices. Only allow sites you trust."
            ]
        default: break
        }
        if request.scope.embeddedOrigin != nil {
            model.details.insert("This request comes from a frame on \(name(of: request.scope.site)).", at: 0)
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

    /// The request to share a window or screen. It has nothing to answer: the user consents by
    /// picking in the macOS picker and cancels by closing it, which the browser cannot do for them.
    /// So this names the site and states which sound goes along. When macOS refuses the browser, it
    /// offers the way to System Settings and another try.
    static func sharing(
        _ stage: TabPermissions.Request.SurfaceStage,
        site: String,
        sound: Sound,
        audio: Bool? = nil
    ) -> PermissionPromptModel {
        var model: PermissionPromptModel
        switch stage {
        case .choosing:
            model = PermissionPromptModel(icon: .screen, tone: .ask, title: "Choose what \(site) can see")
            model.details = [
                "Pick a window or screen in the macOS picker, or close the picker to cancel. "
                    + "The site sees only what you pick, until you stop sharing."
            ]
            model.factsTitle = soundTitle
            model.facts = facts(for: sound, sharesComputerAudio: audio == true)
            // The page asked for the computer's sound. It goes along only when the user turns it on,
            // for this request alone; the choice is read when the picker closes.
            if let audio {
                model.remember = (
                    title: "Also share computer audio",
                    detail: "The site hears what this Mac plays, your call included, until you stop sharing."
                )
                model.isRemembering = audio
                // Nothing is shared yet, so the row says what the next pick brings.
                if audio, let last = model.facts.indices.last {
                    model.facts[last].value = "Goes along with what you pick"
                }
            }
        case .withheld:
            model = PermissionPromptModel(
                icon: .screenOff,
                tone: .quiet,
                title: "Browser can’t share your screen"
            )
            model.details = [
                "macOS has screen recording turned off for Browser. "
                    + "\(site) keeps waiting until you try again or close this.",
                "macOS may ask you to reopen Browser after you turn it on.",
            ]
            model.middleActions = [
                .init(title: "Open System Settings", kind: .secondary, identifier: "open-system-settings")
            ]
            model.actions = [
                .init(title: "Not Now", kind: .secondary, identifier: "not-now"),
                .init(title: "Try Again", kind: .primary, identifier: "retry"),
            ]
        }
        return model
    }

    /// What to do about a macOS picker left open by a request that ended, as on a reload. The
    /// browser cannot close it, and until it is closed a click on a window picks that window.
    static func leftoverPicker() -> PermissionPromptModel {
        var model = PermissionPromptModel(
            icon: .screen,
            tone: .quiet,
            title: "The macOS picker is still open"
        )
        model.details = [
            "The page that asked to share is gone, so nothing you pick there is shared.",
            "To close it, press Cancel in the picker bar at the top of the screen. "
                + "If the picker is already gone, dismiss this.",
        ]
        model.actions = [.init(title: "Dismiss", kind: .secondary, identifier: "forget-picker")]
        return model
    }

    static let soundTitle = "Sound"

    /// Which sound goes along with sharing: the microphone and the speaker stay as the page set them
    /// up, and what the computer plays is never part of a shared window or screen.
    static func facts(for sound: Sound, sharesComputerAudio: Bool = false) -> [PermissionPromptModel.Fact] {
        [
            .init(
                icon: sound.microphone == nil ? .microphoneOff : .microphone,
                label: "Microphone",
                value: sound.microphone ?? "Not in use",
                identifier: "sound.microphone"
            ),
            .init(
                icon: .speaker,
                label: "Speaker",
                value: sound.outputs.isEmpty ? "System default" : sound.outputs.joined(separator: ", "),
                identifier: "sound.speaker"
            ),
            .init(
                icon: sharesComputerAudio ? .audio : .muted,
                label: "Computer audio",
                value: sharesComputerAudio ? "Shared" : "Not shared",
                identifier: "sound.computer"
            ),
        ]
    }

    /// What the site sees, after "can see".
    private static func seen(_ surfaces: [SharedSurface]) -> String {
        guard surfaces.count == 1 else { return "what you share" }
        return switch surfaces[0].kind {
        case .window: "one of your windows"
        case .screen: "your screen"
        case .application: "one of your apps"
        case .unknown: "what you share"
        }
    }

    /// What is shared, after "Sharing".
    private static func shared(_ surfaces: [SharedSurface]) -> String {
        guard surfaces.count == 1 else { return "" }
        let what =
            switch surfaces[0].kind {
            case .window: " a window"
            case .screen: " a screen"
            case .application: " an app"
            case .unknown: ""
            }
        return what + (surfaces[0].sound ? " with sound" : "")
    }

    private static func source(_ surface: SharedSurface) -> PermissionPromptModel.Source {
        switch surface.kind {
        case .window:
            .init(
                title: surface.name ?? "A window",
                detail: surface.owner.map { "Window in \($0)" } ?? "Window on this Mac"
            )
        case .screen: .init(title: "Entire screen", detail: "Everything on one display")
        case .application: .init(title: surface.name ?? "An app", detail: "Every window of this app")
        case .unknown: .init(title: "A window or screen", detail: "Shared from this Mac")
        }
    }

    /// The selector rows of the site panel for `origin`.
    static func rows(for origin: String, in permissions: TabPermissions) -> [Row] {
        func row(_ capability: SiteCapability, frame: String? = nil) -> Row {
            let standing = permissions.standing(of: capability, origin: origin, embeddedOrigin: frame)
            var options: [(title: String, standing: TabPermissions.Standing)] = [
                ("Ask", .ask), ("Allow", .allowed), ("Block", .blocked),
            ]
            // An answer for this visit is shown as it is and cannot be chosen again.
            if standing == .allowedThisVisit { options.insert(("Allowed this time", standing), at: 0) }
            if standing == .blockedThisVisit { options.insert(("Blocked this time", standing), at: 0) }
            return Row(
                capability: capability,
                embeddedOrigin: frame,
                options: options,
                selected: options.firstIndex { $0.standing == standing } ?? 0
            )
        }
        return listed.map { row($0) }
            + permissions.embeddedOrigins(on: origin).flatMap { frame in
                [row(.midi, frame: frame), row(.midiSysex, frame: frame)]
            }
    }

    /// The site panel: what runs now, a way to stop it, and the site's answers.
    static func sitePanel(
        for origin: String,
        live: [SiteCapability],
        refused: [SiteCapability],
        shared: [SharedSurface] = [],
        canChangeShared: Bool = false,
        sound: Sound = Sound(),
        rows: [Row]
    ) -> PermissionPromptModel {
        let site = name(of: origin)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        let stopInputs = PermissionPromptModel.Action(
            title: "Stop " + inputs.map { sentenceCase(noun(for: $0)) }.joined(separator: " and "),
            kind: .secondary,
            identifier: "stop"
        )
        var model: PermissionPromptModel
        if live.contains(.screen) {
            // Sharing comes first: it shows more than a camera does. Each capture has its own stop.
            let using = inputs.isEmpty ? "" : " and is using your \(list(inputs))"
            model = PermissionPromptModel(
                icon: .screen,
                tone: .live,
                title: "\(site) can see \(seen(shared))\(using)"
            )
            model.details = [
                shared.contains { $0.kind == .screen }
                    ? "You chose it in the macOS picker. The site sees everything on that screen, "
                        + "notifications included."
                    : "You chose it in the macOS picker. The site sees nothing else on your screen."
            ]
            model.sources = shared.isEmpty ? [source(SharedSurface(kind: .unknown))] : shared.map(source)
            model.factsTitle = soundTitle
            model.facts = facts(for: sound, sharesComputerAudio: shared.contains { $0.sound })
            model.middleActions = [
                .init(title: "Stop Sharing", kind: .destructive, identifier: "stop-sharing")
            ]
            if canChangeShared {
                model.middleActions.append(
                    .init(title: "Share Something Else", kind: .secondary, identifier: "change-share")
                )
            }
            if !inputs.isEmpty { model.middleActions.append(stopInputs) }
        } else if !inputs.isEmpty {
            model = PermissionPromptModel(
                icon: icon(for: inputs[0]),
                tone: .live,
                title: "\(site) is using your \(list(inputs))"
            )
            model.middleActions = [stopInputs]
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
        if rows.contains(where: { $0.embeddedOrigin != nil }) { model.width = 448 }
        model.permissions = rows.map { row in
            .init(
                icon: icon(for: row.capability),
                label: row.label,
                options: row.options.map(\.title),
                selected: row.selected,
                identifier: row.identifier
            )
        }
        if live.isEmpty { model.actions = [.init(title: "Done", kind: .primary, identifier: "done")] }
        return model
    }

    /// The chips the address field shows for a tab on `site`.
    @MainActor static func chips(
        for permissions: TabPermissions,
        site: String?,
        shared: [SharedSurface] = [],
        pickerLeftOpen: Bool = false
    ) -> [Chip] {
        var chips: [Chip] = []
        // The picker belongs to no tab any more, so every tab says that it is still open.
        if pickerLeftOpen {
            chips.append(
                Chip(
                    target: .leftoverPicker,
                    icons: [.screen],
                    title: "macOS picker still open",
                    tone: .quiet
                )
            )
        }
        let live = permissions.live.map(\.capability)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        if !inputs.isEmpty {
            chips.append(
                Chip(target: .site, icons: inputs.map { icon(for: $0) }, title: "In use", tone: .live)
            )
        }
        if live.contains(.screen) {
            chips.append(
                Chip(target: .site, icons: [.screen], title: "Sharing" + self.shared(shared), tone: .live)
            )
        }
        for request in permissions.pending {
            if case .surface(let stage) = request.kind {
                // The macOS picker is open, or macOS refused the browser.
                chips.append(
                    stage == .choosing
                        ? Chip(
                            target: .request(request.id),
                            icons: [.screen],
                            title: "Choosing what to share",
                            tone: .ask
                        )
                        : Chip(
                            target: .request(request.id),
                            icons: [.screenOff],
                            title: "Screen sharing turned off",
                            tone: .quiet
                        )
                )
                continue
            }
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
    @MainActor static func indicator(
        for permissions: TabPermissions,
        isShown: Bool,
        shared: [SharedSurface] = []
    ) -> TabIndicator {
        let live = permissions.live.map(\.capability)
        let inputs = live.filter { $0 == .camera || $0 == .microphone }
        if let first = inputs.first {
            return .capture(icon(for: first), label: "Using the \(list(inputs))")
        }
        if live.contains(.screen) {
            let what = self.shared(shared)
            return .capture(.screen, label: "Sharing" + (what.isEmpty ? " a window or screen" : what))
        }
        if !isShown, permissions.pending.contains(where: { !$0.isQuiet }) { return .waiting }
        return .none
    }
}
