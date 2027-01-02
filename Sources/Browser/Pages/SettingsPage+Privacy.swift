import AppKit
import Interface
import Profile

extension SettingsPage {
    private static let capabilities: [(SitePermissions.Capability, title: String, help: String)] = [
        (.camera, "Camera", "What a site that has no remembered answer gets."),
        (.microphone, "Microphone", "What a site that has no remembered answer gets."),
        (.location, "Location", "What a site that has no remembered answer gets."),
        (
            .notifications, "Notifications",
            "A site that asks before you click on it gets a quiet request in the address field."
        ),
        (.clipboardRead, "Clipboard", "Pasting yourself never needs an answer."),
        (.midi, "MIDI devices", "Allow sites to send and receive messages with your MIDI devices."),
        (.midiSysex, "MIDI System Exclusive", "System Exclusive messages can reprogram your MIDI devices."),
    ]

    /// What sites get when they ask, and the answers the user asked to keep.
    func privacyGroups() -> [(String, [SettingsRow])] {
        let fallbacks = Self.capabilities.map { capability, title, help in
            let menu = Dropdown(
                ["Ask", "Block"],
                label: title,
                selectedIndex: permissions.value.fallback(for: capability) == .block ? 1 : 0
            )
            menu.keyboardFocus = .always
            menu.onChange = { [permissions] in
                permissions.setFallback($0 == 1 ? .block : .ask, for: capability)
            }
            return row(
                title,
                help: help,
                identifier: "setting-permission-" + capability.rawValue,
                control: menu
            ) { [permissions] _ in
                menu.selectedIndex = permissions.value.fallback(for: capability) == .block ? 1 : 0
            }
        }
        let entries = permissions.value.entries
        guard !entries.isEmpty else {
            let none = SettingsRow(
                "No remembered sites",
                help: "An answer you ask Browser to remember for a site appears here."
            )
            none.automationIdentifier = "setting-remembered-none-row"
            return [("When a site asks", fallbacks), ("Remembered sites", [none])]
        }
        let remembered = entries.enumerated().map { index, entry in
            let title =
                Self.capabilities.first { $0.0 == entry.capability }?.title ?? entry.capability.rawValue
            let site = PermissionCopy.name(of: entry.site)
            let name = entry.embeddedOrigin.map { "\(PermissionCopy.name(of: $0)) on \(site)" } ?? site
            let menu = Dropdown(
                ["Allow", "Block"],
                label: "\(title) on \(name)",
                selectedIndex: entry.answer == .block ? 1 : 0
            )
            menu.keyboardFocus = .always
            menu.onChange = { [permissions] in
                permissions.remember(
                    $0 == 1 ? .block : .allow,
                    for: entry.capability,
                    site: entry.site,
                    embeddedOrigin: entry.embeddedOrigin
                )
            }
            let forget = IconButton(.close, label: "Forget \(title) on \(name)", size: .field, help: "Forget")
            forget.keyboardFocus = .always
            forget.onPress = { [permissions] in
                permissions.forget(entry.capability, site: entry.site, embeddedOrigin: entry.embeddedOrigin)
            }
            forget.automationIdentifier = "setting-remembered-\(index)-forget"
            return row(
                name,
                help: title,
                identifier: "setting-remembered-\(index)",
                control: RemovableControl(menu, remove: forget),
                keyView: menu,
                also: [forget]
            ) { [permissions] _ in
                let answer = permissions.value.answer(
                    for: entry.capability,
                    site: entry.site,
                    embeddedOrigin: entry.embeddedOrigin
                )
                menu.selectedIndex = answer == .block ? 1 : 0
            }
        }
        return [("When a site asks", fallbacks), ("Remembered sites", remembered)]
    }
}

/// The control of a row that can be removed, and the button that removes it. Assistive technology meets
/// the two controls, and the first carries the row's identifier.
@MainActor
final class RemovableControl: NSView {
    private let control: NSView
    private let remove: IconButton

    init(_ control: NSView, remove: IconButton) {
        self.control = control
        self.remove = remove
        super.init(frame: .zero)
        addSubview(control)
        addSubview(remove)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        let first = control.intrinsicContentSize
        let side = remove.intrinsicContentSize.width
        return NSSize(width: first.width + Space.x8 + side, height: max(first.height, side))
    }
    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        let size = remove.intrinsicContentSize
        remove.frame = NSRect(
            x: bounds.width - size.width,
            y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        let height = control.intrinsicContentSize.height
        control.frame = NSRect(
            x: 0,
            y: ((bounds.height - height) / 2).rounded(),
            width: remove.frame.minX - Space.x8,
            height: height
        )
    }

    override func setAccessibilityIdentifier(_ identifier: String?) {
        control.setAccessibilityIdentifier(identifier)
    }
    override func accessibilityIdentifier() -> String { control.accessibilityIdentifier() }
}
