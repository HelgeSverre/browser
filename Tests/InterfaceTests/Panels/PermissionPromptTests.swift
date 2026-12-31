import AppKit
import Testing

@testable import Interface

@MainActor
@Suite("Permission prompt", .serialized)
struct PermissionPromptTests {
    private typealias Model = PermissionPromptModel

    private func device(_ label: String, preview: Bool = false, level: Bool = false) -> Model.Device {
        Model.Device(
            label: label,
            options: ["Built-in \(label)", "External \(label)"],
            selected: 0,
            showsPreview: preview,
            showsLevel: level,
            identifier: "device.\(label.lowercased())"
        )
    }

    /// A request for the camera and the microphone, with a preview, a level and the remember box.
    private func askMedia() -> Model {
        var model = Model(
            icon: .camera,
            tone: .ask,
            title: "example.org wants to use your camera and microphone"
        )
        model.width = PermissionPromptStyle.wideWidth
        model.devices = [device("Camera", preview: true), device("Microphone", level: true)]
        model.remember = ("Remember for this site", "Otherwise access ends when you leave the site.")
        model.actions = [
            Model.Action(title: "Don’t Allow", kind: .secondary, identifier: "deny"),
            Model.Action(title: "Allow", kind: .primary, identifier: "allow"),
        ]
        return model
    }

    /// Devices in use, with the button that stops them and the site's answers.
    private func inUse() -> Model {
        var model = Model(
            icon: .camera,
            tone: .live,
            title: "example.org is using your camera and microphone"
        )
        model.width = PermissionPromptStyle.wideWidth
        model.devices = [device("Camera"), device("Microphone", level: true)]
        model.middleActions = [
            Model.Action(
                title: "Stop Camera and Microphone",
                kind: .secondary,
                identifier: "stop"
            )
        ]
        model.permissionsTitle = "Permissions for this site"
        model.permissions = [
            (Icon.camera, "Camera"), (.microphone, "Microphone"), (.location, "Location"),
            (.bell, "Notifications"),
        ].map { icon, label in
            Model.Permission(
                icon: icon,
                label: label,
                options: ["Ask", "Allow", "Block"],
                selected: 0,
                identifier: "permission.\(label.lowercased())"
            )
        }
        return model
    }

    /// The prompt in a window, laid out at its fitting size.
    private func shown(_ model: Model) -> (PermissionPrompt, NSWindow) {
        let window = testWindow()
        let root = ThemeRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        window.contentView = root
        let prompt = PermissionPrompt(model)
        prompt.frame = NSRect(origin: .zero, size: prompt.fittingSize)
        root.addSubview(prompt)
        prompt.layoutSubtreeIfNeeded()
        return (prompt, window)
    }

    private func roles(_ elements: [any NSAccessibilityProtocol]) -> [NSAccessibility.Role?] {
        elements.map { $0.accessibilityRole() }
    }

    private func identifiers(_ elements: [any NSAccessibilityProtocol]) -> [String?] {
        elements.map { $0.accessibilityIdentifier() }
    }

    /// The controls Tab reaches from the first one, until the loop closes.
    private func keyLoop(of prompt: PermissionPrompt) -> [NSView] {
        var views: [NSView] = []
        var next = prompt.firstKeyView
        while let view = next, !views.contains(where: { $0 === view }) {
            views.append(view)
            next = view.nextKeyView
        }
        return views
    }

    @Test func aRequestForDevicesShowsItsPartsInOrder() throws {
        let (prompt, _) = shown(askMedia())
        #expect(!prompt.isAccessibilityElement())
        #expect(prompt.accessibilityLabel() == "example.org wants to use your camera and microphone")
        // A surface takes the prompt's title as its name and the prompt's parts as its own.
        let surface = PanelSurface(.popover, content: prompt)
        #expect(surface.accessibilityLabel() == prompt.accessibilityLabel())

        let parts = elements(of: surface)
        #expect(
            roles(parts) == [
                .staticText, .popUpButton, .image, .popUpButton, .levelIndicator, .checkBox, .button, .button,
            ]
        )
        #expect(
            identifiers(parts) == [
                "permission-prompt.title", "permission-prompt.device.camera",
                "permission-prompt.device.camera.preview", "permission-prompt.device.microphone",
                "permission-prompt.device.microphone.level", "permission-prompt.remember",
                "permission-prompt.deny", "permission-prompt.allow",
            ]
        )
        #expect(parts[0].accessibilityValue() as? String == prompt.model.title)
        #expect(
            parts.dropFirst().map { $0.accessibilityLabel() } == [
                "Camera", "Live camera preview", "Microphone", "Input level", "Remember for this site",
                "Don’t Allow", "Allow",
            ]
        )
        #expect(parts[1].accessibilityValue() as? String == "Built-in Camera")
        // The parts are met from the top down.
        let frames = parts.compactMap { ($0 as? NSView)?.frame ?? ($0 as? NSCell)?.controlView?.frame }
        #expect(frames.count == parts.count)
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.minY < $1.minY || $0.minX < $1.minX })

        // Tab goes through every control in that order and back to the first, which is no button.
        let loop = keyLoop(of: prompt)
        #expect(
            loop.map { $0.accessibilityIdentifier() } == [
                "permission-prompt.device.camera", "permission-prompt.device.microphone",
                "permission-prompt.remember", "permission-prompt.deny", "permission-prompt.allow",
            ]
        )
        #expect(loop.last?.nextKeyView === loop.first)
        #expect(loop.allSatisfy { $0.canBecomeKeyView })
    }

    @Test func devicesInUseShowTheStopButtonAndTheSitesAnswers() throws {
        let (prompt, _) = shown(inUse())
        let parts = elements(of: prompt)
        #expect(
            roles(parts) == [
                .staticText, .popUpButton, .popUpButton, .levelIndicator, .button, .staticText,
                .popUpButton, .popUpButton, .popUpButton, .popUpButton,
            ]
        )
        #expect(
            identifiers(parts) == [
                "permission-prompt.title", "permission-prompt.device.camera",
                "permission-prompt.device.microphone", "permission-prompt.device.microphone.level",
                "permission-prompt.stop", "permission-prompt.permissions",
                "permission-prompt.permission.camera",
                "permission-prompt.permission.microphone", "permission-prompt.permission.location",
                "permission-prompt.permission.notifications",
            ]
        )
        #expect(parts[4].accessibilityLabel() == "Stop Camera and Microphone")
        #expect(parts[5].accessibilityValue() as? String == "Permissions for this site")
        #expect(
            parts[6...].map { $0.accessibilityLabel() } == [
                "Camera", "Microphone", "Location", "Notifications",
            ]
        )
        #expect(!prompt.isRemembering)

        let loop = keyLoop(of: prompt)
        #expect(loop.map { $0.accessibilityIdentifier() } == identifiers(parts.filter { $0 is KitControl }))
        #expect(loop.count == 7)

        // The stop button is as wide as the prompt's content, and the selectors are the design's size.
        let stop = try #require(parts[4] as? Button)
        // 368 less the padding of 16 on each side.
        #expect(stop.frame.width == 336)
        #expect(stop.frame.height == 32)
        let answer = try #require(parts[6] as? Dropdown)
        #expect(answer.frame.size == NSSize(width: 150, height: 28))
        #expect(answer.frame.maxX == 352)
        let camera = try #require(parts[1] as? Dropdown)
        #expect(
            camera.frame == NSRect(x: 16 + 84 + 8, y: camera.frame.minY, width: 368 - 32 - 92, height: 30)
        )

        // A new prefix renames every part.
        prompt.automationPrefix = "site-panel"
        #expect(identifiers(elements(of: prompt)).allSatisfy { $0?.hasPrefix("site-panel.") == true })
    }

    @Test func pressesAndChoicesReachTheOwner() throws {
        let (prompt, window) = shown(askMedia())
        var actions: [String] = []
        var devices: [String] = []
        prompt.onAction = { actions.append($0) }
        prompt.onDeviceChange = { devices.append("\($0)=\($1)") }
        let parts = elements(of: prompt)
        let microphone = try #require(parts[3] as? Dropdown)
        microphone.choose(1)
        #expect(devices == ["device.microphone=1"])
        // The model follows the choice, so a later change of the model keeps it.
        #expect(prompt.model.devices[1].selected == 1)

        let remember = try #require(parts[5] as? DetailCheckbox)
        #expect(!prompt.isRemembering)
        #expect(remember.accessibilityPerformPress())
        #expect(prompt.isRemembering)

        // Return answers nothing while no button has focus: not with the checkbox focused, where it
        // changes the box, and not with nothing focused.
        #expect(window.makeFirstResponder(remember))
        window.sendEvent(try key("\r", code: 36, in: window))
        #expect(!prompt.isRemembering)
        window.sendEvent(try key("\r", code: 36, in: window))
        #expect(prompt.isRemembering)
        #expect(window.makeFirstResponder(microphone))
        prompt.keyDown(with: try key("\r", code: 36, in: window))
        #expect(actions.isEmpty)

        // A button answers when it is pressed, or has focus when Return is.
        let deny = try #require(parts[6] as? Button)
        let allow = try #require(parts[7] as? Button)
        #expect(allow.accessibilityPerformPress())
        #expect(window.makeFirstResponder(deny))
        window.sendEvent(try key("\r", code: 36, in: window))
        #expect(actions == ["allow", "deny"])

        // A new model keeps the checkbox's answer and the control in use.
        var changed = prompt.model
        changed.devices[0].options.append("Desk Camera")
        prompt.model = changed
        #expect(prompt.isRemembering)
        #expect((window.firstResponder as? NSView)?.accessibilityIdentifier() == "permission-prompt.deny")
        #expect(elements(of: prompt).count == parts.count)

        var answers: [String] = []
        var choices: [Int] = []
        var model = inUse()
        model.choices = [
            Model.Choice(title: "System default", detail: "Built-in Speakers"),
            Model.Choice(title: "Headphones", detail: ""),
        ]
        let other = PermissionPrompt(model)
        other.onAction = { actions.append($0) }
        other.onPermissionChange = { answers.append("\($0)=\($1)") }
        other.onChoiceChange = { choices.append($0) }
        let others = elements(of: other)
        let list = try #require(others.compactMap { $0 as? RadioList }.first)
        #expect(list.accessibilityIdentifier() == "permission-prompt.choices")
        list.select(1)
        #expect(choices == [1])
        #expect(other.model.selectedChoice == 1)
        let location = try #require(others.compactMap { $0 as? Dropdown }.first { $0.label == "Location" })
        location.choose(2)
        #expect(answers == ["permission.location=2"])
        #expect(other.model.permissions[2].selected == 2)
        #expect(others.compactMap { $0 as? Button }.first?.accessibilityPerformPress() == true)
        #expect(actions == ["allow", "deny", "stop"])
    }

    @Test func theFirstControlIsNeverAnAllowingButton() {
        var model = Model(icon: .microphoneOff, tone: .quiet, title: "Browser can’t use the microphone")
        #expect(PermissionPrompt(model).firstKeyView == nil)
        model.actions = [Model.Action(title: "Open System Settings", kind: .primary, identifier: "settings")]
        #expect(PermissionPrompt(model).firstKeyView == nil)
        model.actions.insert(Model.Action(title: "Not Now", kind: .secondary, identifier: "later"), at: 0)
        #expect(PermissionPrompt(model).firstKeyView?.accessibilityIdentifier() == "permission-prompt.later")
        // Whatever the order of the buttons.
        model.actions.reverse()
        #expect(PermissionPrompt(model).firstKeyView?.accessibilityIdentifier() == "permission-prompt.later")
        model.remember = ("Remember for this site", "")
        #expect(PermissionPrompt(model).firstKeyView is DetailCheckbox)
    }

    @Test(arguments: ["Built-in Microphone", String(repeating: "Conference room microphone ", count: 4)])
    func factsAreReadAsNameAndValueAndALongValueIsCutBesideItsName(device: String) throws {
        var model = Model(icon: .screen, tone: .live, title: "example.org can see one of your windows")
        model.factsTitle = "Sound"
        model.facts = [
            Model.Fact(icon: .microphone, label: "Microphone", value: device, identifier: "sound.microphone"),
            Model.Fact(
                icon: .audio,
                label: "Computer audio",
                value: "Not shared",
                identifier: "sound.computer"
            ),
        ]
        model.middleActions = [
            Model.Action(title: "Stop Sharing", kind: .destructive, identifier: "stop-sharing"),
            Model.Action(title: "Stop Microphone", kind: .secondary, identifier: "stop"),
        ]
        let (prompt, _) = shown(model)
        let parts = elements(of: prompt)
        #expect(roles(parts) == [.staticText, .staticText, .staticText, .staticText, .button, .button])
        #expect(
            identifiers(parts) == [
                "permission-prompt.title", "permission-prompt.facts", "permission-prompt.sound.microphone",
                "permission-prompt.sound.computer", "permission-prompt.stop-sharing",
                "permission-prompt.stop",
            ]
        )
        #expect(parts[1].accessibilityValue() as? String == "Sound")
        #expect(parts[2].accessibilityLabel() == "Microphone")
        #expect(parts[2].accessibilityValue() as? String == device, "A value cut on screen is read whole.")

        // The name is shown whole. The value ends at the trailing edge and never reaches the name.
        let row = try #require(parts[2] as? NSView)
        #expect(row.frame.minX == 16)
        #expect(row.frame.width == 312)
        let labels = row.subviews.compactMap { $0 as? Label }
        let name = try #require(labels.first { $0.text == "Microphone" })
        let value = try #require(labels.first { $0.text == device })
        #expect(name.frame.width == name.fittingSize.width)
        #expect(value.frame.maxX == row.bounds.width + Label.inset)
        #expect(value.frame.minX >= name.frame.maxX + 12 - 2 * Label.inset)
        #expect(value.frame.width <= value.fittingSize.width)

        // The buttons that stop a capture are stacked, each as wide as the prompt's content.
        let buttons = parts.compactMap { $0 as? Button }
        #expect(buttons.map(\.frame.width) == [312, 312])
        #expect(buttons[0].frame.maxY + 8 == buttons[1].frame.minY)
        #expect(keyLoop(of: prompt).count == 2, "Facts take no keyboard focus.")
    }

    @Test func theHeightFollowsTheModelAndTheWidth() throws {
        var model = Model(icon: .location, tone: .ask, title: "example.org wants to know your location")
        #expect(model.width == 344)
        // The tile alone: 32 between the padding of 16 above and below.
        #expect(PermissionPrompt(model).fittingSize == NSSize(width: 344, height: 64))
        model.actions = [Model.Action(title: "Allow", kind: .primary, identifier: "allow")]
        // A row of buttons adds the gap of 14 and its height of 32.
        let plain = PermissionPrompt(model).fittingSize.height
        #expect(plain == 110)
        model.details = ["It gets the location of this Mac, as reported by macOS."]
        let detailed = PermissionPrompt(model).fittingSize.height
        #expect(detailed > plain)
        model.details.append("An answer is kept until you leave the site.")
        #expect(PermissionPrompt(model).fittingSize.height > detailed)
        model.sources = [Model.Source(title: "Quarterly plan", detail: "Window in another app")]
        let prompt = PermissionPrompt(model)
        let withSource = prompt.fittingSize.height
        #expect(withSource > detailed + 76)
        let source = try #require(
            elements(of: prompt).first { $0.accessibilityIdentifier() == "permission-prompt.source.0" }
        )
        #expect(source.accessibilityRole() == .staticText)
        #expect(source.accessibilityValue() as? String == "Quarterly plan, Window in another app")
        // Setting the model changes the size the owner shows the prompt at.
        prompt.model = Model(icon: .location, tone: .ask, title: "example.org wants to know your location")
        #expect(prompt.fittingSize.height == 64)

        // Buttons too long to sit side by side are stacked, none cut off.
        var long = Model(icon: .screen, tone: .live, title: "Sharing")
        long.actions = ["first", "second"].map {
            Model.Action(
                title: String(repeating: "A long title ", count: 3) + $0,
                kind: .secondary,
                identifier: $0
            )
        }
        let (stacked, _) = shown(long)
        let buttons = elements(of: stacked).compactMap { $0 as? Button }
        #expect(buttons.map(\.frame.width) == [312, 312])
        #expect(buttons[0].frame.maxY + 8 == buttons[1].frame.minY)
        #expect(stacked.bounds.height == buttons[1].frame.maxY + 16)
    }

    @Test func thePreviewSlotShowsTheOwnersViewAndTheMeterItsLevel() throws {
        let (prompt, _) = shown(askMedia())
        let slot = try #require(elements(of: prompt)[2] as? NSView)
        // Under the selector and as wide, at 16:9.
        #expect(slot.frame.width == 244)
        #expect(slot.frame.height == 137)
        #expect(slot.frame.minX == 108)
        #expect(slot.subviews.isEmpty)
        let camera = NSView()
        prompt.previewView = camera
        prompt.layoutSubtreeIfNeeded()
        #expect(camera.superview === slot)
        #expect(camera.frame == slot.bounds)
        // A new model keeps the owner's view in the new slot.
        prompt.model = askMedia()
        let rebuilt = try #require(elements(of: prompt)[2] as? NSView)
        #expect(camera.superview === rebuilt)
        prompt.previewView = nil
        #expect(camera.superview == nil)

        prompt.layoutSubtreeIfNeeded()
        let meter = try #require(elements(of: prompt)[4] as? LevelMeter)
        #expect(meter.frame.height == 4)
        prompt.setLevel(0.6, forDevice: "device.microphone")
        #expect(meter.level == 0.6)
        prompt.setLevel(0.9, forDevice: "device.camera")
        prompt.setLevel(0.9, forDevice: "missing")
        #expect(meter.level == 0.6)
    }

    @Test(arguments: StyleTests.themes)
    func theStyleUsesThePaletteAndItsTextIsReadable(theme: Theme) {
        let palette = theme.palette
        let look = PermissionPromptStyle.resolve(theme)
        #expect(
            look
                == PermissionPromptAppearance(
                    title: palette.text,
                    detail: palette.text2,
                    label: palette.text2,
                    heading: palette.textMenu,
                    rule: palette.outline,
                    slotFill: palette.field,
                    slotRing: palette.outline,
                    silhouette: palette.track,
                    thumbnailFill: palette.raised,
                    thumbnailInk: palette.textMenu,
                    permissionIcon: palette.text2
                )
        )
        let surface = PanelSurfaceStyle.resolve(.popover, theme).fill
        for (ink, what) in [
            (look.title, "title"), (look.detail, "detail"), (look.label, "label"), (look.heading, "heading"),
        ] {
            #expect(ink.contrast(against: surface) >= 4.5, "\(what)")
        }
        // A source's name and kind are read on the slot's fill, and its icon on the thumbnail.
        #expect(look.title.contrast(against: look.slotFill) >= 4.5)
        #expect(look.detail.contrast(against: look.slotFill) >= 4.5)
        #expect(look.thumbnailInk.contrast(against: look.thumbnailFill) >= 3)
        #expect(look.permissionIcon.contrast(against: surface) >= 3)
        #expect(PermissionPromptStyle.padding == 16 && PermissionPromptStyle.gap == 14)
        #expect(PermissionPromptStyle.title.size == 13.5 && PermissionPromptStyle.title.weight == .semibold)
        #expect(PermissionPromptStyle.detail.size == 12)
        #expect(PermissionPromptStyle.deviceLabelWidth == 84)
        #expect(PermissionPromptStyle.permissionSelectorWidth == 150)
        #expect([PermissionPromptStyle.width, PermissionPromptStyle.wideWidth] == [344, 368])
    }
}
