import AppKit
import Interface

@MainActor
extension Board {
    /// The chips of the address field, the marks of a tab, and the prompt for every kind of request.
    static func permissions(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")

        canvas.section("Status chips: asking, in use, quiet")
        let asking = StatusChip(icons: [.camera, .microphone], title: "Camera and microphone", tone: .ask)
        let live = StatusChip(icons: [.camera, .microphone], title: "In use", tone: .live)
        let quiet = StatusChip(icons: [.cameraOff, .microphoneOff], title: "Blocked", tone: .quiet)
        canvas.row([asking, live, quiet], gap: 12, below: 12)
        let hovered = StatusChip(icons: [.location], title: "Location", tone: .ask)
        hovered.interactionOverride = .hovered
        let open = StatusChip(icons: [.screen], title: "Sharing a window", tone: .live)
        open.isOn = true
        let focused = StatusChip(icons: [.bell], title: "Allow notifications?", tone: .quiet)
        focused.interactionOverride = .focused
        let clipboard = StatusChip(icons: [.clipboard], title: "Clipboard", tone: .ask)
        canvas.row(
            [hovered, open, focused, clipboard],
            gap: 12,
            captions: ["Hover", "Panel open", "Focused", "Clipboard read"]
        )
        canvas.probe("chip.ask", asking, at: NSPoint(x: 4, y: 11)) {
            StatusToneStyle.resolve(.ask, $0).fill.composited(over: $0.palette.window)
        }
        canvas.probe("chip.live", live, at: NSPoint(x: 4, y: 11)) {
            StatusToneStyle.resolve(.live, $0).fill.composited(over: $0.palette.window)
        }
        canvas.probe("chip.quiet", quiet, at: NSPoint(x: 4, y: 11)) { $0.palette.hover }

        canvas.section("Tab indicators: capture and waiting, then in an item that shows only its mark")
        func tab(_ title: String, _ hue: Hue, width: CGFloat = 168, _ configure: (TabItem) -> Void) -> TabItem
        {
            let item = TabItem(title, leading: .letter(title, hue))
            item.interactionOverride = []
            configure(item)
            item.setFrameSize(NSSize(width: width, height: TabItemStyle.height))
            return item
        }
        let narrow = TabItemStyle.pinnedWidth
        canvas.row(
            [
                tab("Team call", .pink) {
                    $0.isSelected = true
                    $0.indicator = .capture(.camera, label: "Using the camera and microphone")
                },
                tab("Team call", .pink) {
                    $0.indicator = .capture(.microphone, label: "Using the microphone")
                },
                tab("Store finder", .teal) { $0.indicator = .waiting },
            ],
            gap: 12,
            captions: ["Camera, active", "Microphone", "Waiting"]
        )
        canvas.row(
            [
                tab("Team call", .pink, width: narrow) {
                    $0.isPinned = true
                    $0.indicator = .capture(.screen, label: "Sharing a window")
                },
                tab("Store finder", .teal, width: narrow) {
                    $0.isPinned = true
                    $0.indicator = .waiting
                },
            ],
            gap: 12,
            captions: ["Capture", "Waiting"]
        )

        for scene in scenes() {
            canvas.section(scene.name)
            let prompt = PermissionPrompt(scene.model)
            for device in scene.model.devices where device.showsLevel {
                prompt.setLevel(0.44, forDevice: device.identifier)
            }
            let surface = canvas.surface(prompt, kind: .popover, x: Canvas.margin, y: canvas.cursor)
            canvas.space(surface.frame.height + 24)
            canvas.probe("prompt.\(scene.name)", surface, at: NSPoint(x: 8, y: 8), measuresSize: false) {
                $0.palette.raised
            }
        }

        canvas.section("Parts: icon tiles, level meter, checkbox with detail")
        let meter = LevelMeter(level: 0.7)
        meter.setFrameSize(NSSize(width: 160, height: LevelMeterStyle.height))
        let checked = DetailCheckbox(
            "Remember for this site",
            detail: "Kept until you change it.",
            isChecked: true
        )
        canvas.row(
            [
                IconTile(.camera, tone: .ask), IconTile(.screen, tone: .live),
                IconTile(.cameraOff, tone: .quiet), meter, checked,
            ],
            gap: 16
        )
        canvas.probe("meter.fill", meter, at: NSPoint(x: 20, y: 2), measuresSize: false) {
            $0.hue(.green).solid
        }
        canvas.probe("meter.track", meter, at: NSPoint(x: 140, y: 2), measuresSize: false) {
            $0.palette.track
        }
    }

    private struct Scene {
        let name: String
        let model: PermissionPromptModel
    }

    /// The prompts of the design, by its scene names.
    private static func scenes() -> [Scene] {
        typealias Model = PermissionPromptModel
        let answers = ["Ask", "Allowed this time", "Allow", "Block"]
        let remember = "Remember for this site"
        let ask = [
            Model.Action(title: "Don’t Allow", kind: .secondary, identifier: "deny"),
            Model.Action(title: "Allow", kind: .primary, identifier: "allow"),
        ]
        func camera(preview: Bool) -> Model.Device {
            Model.Device(
                label: "Camera",
                options: ["Built-in Camera", "External Camera"],
                selected: 0,
                showsPreview: preview,
                showsLevel: false,
                identifier: "camera"
            )
        }
        let microphone = Model.Device(
            label: "Microphone",
            options: ["Built-in Microphone", "Headset"],
            selected: 0,
            showsPreview: false,
            showsLevel: true,
            identifier: "microphone"
        )
        func permission(_ icon: Icon, _ label: String, _ answer: String) -> Model.Permission {
            Model.Permission(
                icon: icon,
                label: label,
                options: answers,
                selected: answers.firstIndex(of: answer) ?? 0,
                identifier: "permission.\(label.lowercased())"
            )
        }

        var media = Model(
            icon: .camera,
            tone: .ask,
            title: "example.org wants to use your camera and microphone"
        )
        media.width = PermissionPromptStyle.wideWidth
        media.devices = [camera(preview: true), microphone]
        media.remember = (remember, "Otherwise access ends when the call stops or you leave the site.")
        media.actions = ask

        var location = Model(icon: .location, tone: .ask, title: "example.org wants to know your location")
        location.details = ["It gets the location of this Mac, as reported by macOS."]
        location.remember = (remember, "Otherwise access ends when you leave the site.")
        location.actions = ask

        var system = Model(icon: .microphoneOff, tone: .quiet, title: "Browser can’t use the microphone")
        system.details = [
            "macOS has microphone access turned off for Browser. example.org keeps waiting until you turn "
                + "it on or close this."
        ]
        system.actions = [
            Model.Action(title: "Not Now", kind: .secondary, identifier: "later"),
            Model.Action(title: "Open System Settings", kind: .primary, identifier: "settings"),
        ]

        var inUse = Model(
            icon: .camera,
            tone: .live,
            title: "example.org is using your camera and microphone"
        )
        inUse.width = PermissionPromptStyle.wideWidth
        inUse.devices = [camera(preview: false), microphone]
        inUse.middleActions = [
            Model.Action(
                title: "Stop Camera and Microphone",
                kind: .secondary,
                identifier: "stop"
            )
        ]
        inUse.permissionsTitle = "Permissions for this site"
        inUse.permissions = [
            permission(.camera, "Camera", "Allowed this time"),
            permission(.microphone, "Microphone", "Allowed this time"),
            permission(.location, "Location", "Ask"),
            permission(.bell, "Notifications", "Block"),
        ]

        func sound(microphone: String?) -> [Model.Fact] {
            [
                Model.Fact(
                    icon: microphone == nil ? .microphoneOff : .microphone,
                    label: "Microphone",
                    value: microphone ?? "Not in use",
                    identifier: "sound.microphone"
                ),
                Model.Fact(
                    icon: .speaker,
                    label: "Speaker",
                    value: "System default",
                    identifier: "sound.speaker"
                ),
                Model.Fact(
                    icon: .muted,
                    label: "Computer audio",
                    value: "Not shared",
                    identifier: "sound.computer"
                ),
            ]
        }

        // The macOS picker is open. The prompt names the site and has nothing to answer.
        var choose = Model(icon: .screen, tone: .ask, title: "Choose what example.org can see")
        choose.details = [
            "Pick a window or screen in the macOS picker, or close the picker to cancel. "
                + "The site sees only what you pick, until you stop sharing."
        ]
        choose.factsTitle = "Sound"
        choose.facts = sound(microphone: nil)

        // The page asked for the computer's sound: one checkbox, off until the user turns it on.
        var chooseSound = choose
        chooseSound.remember = (
            "Also share computer audio",
            "The site hears what this Mac plays, your call included, until you stop sharing."
        )

        var denied = Model(icon: .screenOff, tone: .quiet, title: "Browser can’t share your screen")
        denied.details = [
            "macOS has screen recording turned off for Browser. example.org keeps waiting until you try "
                + "again or close this.",
            "macOS may ask you to reopen Browser after you turn it on.",
        ]
        denied.middleActions = [
            Model.Action(title: "Open System Settings", kind: .secondary, identifier: "settings")
        ]
        denied.actions = [
            Model.Action(title: "Not Now", kind: .secondary, identifier: "later"),
            Model.Action(title: "Try Again", kind: .primary, identifier: "retry"),
        ]

        var screen = Model(icon: .screen, tone: .live, title: "example.org can see one of your windows")
        screen.details = ["You chose it in the macOS picker. The site sees nothing else on your screen."]
        screen.sources = [Model.Source(title: "Quarterly plan", detail: "Window in Slides")]
        screen.factsTitle = "Sound"
        screen.facts = sound(microphone: nil)
        screen.middleActions = [
            Model.Action(title: "Stop Sharing", kind: .destructive, identifier: "stop-sharing"),
            Model.Action(title: "Share Something Else", kind: .secondary, identifier: "change-share"),
        ]

        // Sharing during a call, with a device name too long for its row.
        var call = Model(
            icon: .screen,
            tone: .live,
            title: "example.org can see your screen and is using your microphone"
        )
        call.details = [
            "You chose it in the macOS picker. The site sees everything on that screen, notifications "
                + "included."
        ]
        call.sources = [Model.Source(title: "Entire screen", detail: "Everything on one display")]
        call.factsTitle = "Sound"
        call.facts = sound(microphone: "Conference room ceiling microphone array, left channel")
        call.middleActions = [
            Model.Action(title: "Stop Sharing", kind: .destructive, identifier: "stop-sharing"),
            Model.Action(title: "Share Something Else", kind: .secondary, identifier: "change-share"),
            Model.Action(title: "Stop Microphone", kind: .secondary, identifier: "stop"),
        ]

        var blocked = Model(
            icon: .cameraOff,
            tone: .quiet,
            title: "Camera and microphone are blocked on example.org"
        )
        blocked.details = [
            "You chose Don’t Allow and Remember for this site, so the page was refused without a prompt. "
                + "A change applies the next time the page asks."
        ]
        blocked.permissionsTitle = "Permissions for this site"
        blocked.permissions = [
            permission(.camera, "Camera", "Block"), permission(.microphone, "Microphone", "Block"),
        ]
        blocked.actions = [Model.Action(title: "Done", kind: .primary, identifier: "done")]

        // The design's "quiet" scene is a chip alone; opened, it asks as any other request does.
        var notifications = Model(
            icon: .bell,
            tone: .ask,
            title: "example.org wants to send you notifications"
        )
        notifications.details = ["An answer here is kept until you change it in Settings."]
        notifications.actions = ask

        var output = Model(icon: .speaker, tone: .ask, title: "Choose where example.org plays sound")
        output.details = ["The site learns only the output you choose."]
        output.choices = [
            Model.Choice(title: "System default", detail: "Built-in Speakers"),
            Model.Choice(title: "External Display", detail: "Connected by USB-C"),
            Model.Choice(title: "Headphones", detail: "Connected by Bluetooth"),
        ]
        output.actions = [
            Model.Action(title: "Cancel", kind: .secondary, identifier: "cancel"),
            Model.Action(title: "Use Output", kind: .primary, identifier: "use"),
        ]

        return [
            Scene(name: "ask-media", model: media), Scene(name: "ask-location", model: location),
            Scene(name: "system", model: system), Scene(name: "in-use", model: inUse),
            Scene(name: "share-choose", model: choose), Scene(name: "share-audio", model: chooseSound),
            Scene(name: "share-denied", model: denied),
            Scene(name: "screen", model: screen), Scene(name: "share-call", model: call),
            Scene(name: "blocked", model: blocked),
            Scene(name: "quiet", model: notifications), Scene(name: "output", model: output),
        ]
    }
}
