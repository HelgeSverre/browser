import AppKit
import Interface

/// Shows the shell's popup menus as kit menus.
///
/// A menu is still described as an `NSMenu`: items with a target, an action and a represented
/// object, enabled by the target's `validateMenuItem`. That is the description the menu bar uses
/// too, so each command has one table and one enabling rule. This reads the description when the
/// menu opens and turns it into the kit's own items; choosing one sends the item's action with the
/// item as the sender, as AppKit does.
@MainActor
enum KitMenu {
    /// What a menu is called: by assistive technology, and by automation.
    struct Name: Equatable {
        var label: String
        var identifier: String

        static let window = Name(label: "Menu", identifier: "window-menu")
        static let tab = Name(label: "Tab", identifier: "tab-menu")
        static let pane = Name(label: "Pane", identifier: "pane-menu")
        static let tabGroup = Name(label: "Tab Group", identifier: "tab-group-menu")
        static let bookmark = Name(label: "Bookmark", identifier: "bookmark-menu")
        static let favorite = Name(label: "Favorite", identifier: "favorite-menu")
        static let video = Name(label: "Video", identifier: "video-menu")
        static let audio = Name(label: "Audio", identifier: "audio-menu")
    }

    /// The open menu. One shows at a time.
    private(set) static var shown: PopupMenu?
    private static var source: (name: Name, menu: NSMenu)?

    // MARK: Showing

    /// Opens a menu at the pointer of a right click or a control-click on `view`.
    static func popUpContextMenu(_ menu: NSMenu, named name: Name, with event: NSEvent, for view: NSView) {
        popUp(menu, named: name, at: view.convert(event.locationInWindow, from: nil), in: view)
    }

    /// Opens a menu with its top leading corner at a point of `view`. A menu without items is not
    /// shown.
    static func popUp(_ menu: NSMenu, named name: Name, at point: NSPoint, in view: NSView) {
        present(menu, named: name, from: view) { $0.show(at: point, in: view) }
    }

    /// Opens a menu under a button, or closes it when it is that button's menu that is open.
    static func toggle(_ menu: @autoclosure () -> NSMenu, named name: Name, under button: NSView) {
        if let shown, shown.isShown, source?.name == name {
            shown.dismiss()
            return
        }
        present(menu(), named: name, from: button) { $0.show(relativeTo: button, alignment: .end) }
    }

    static func dismiss() { shown?.dismiss() }

    /// A control in a menu changed its value. Revalidate the commands without closing the panel.
    static func refresh(_ menu: NSMenu?, from view: NSView?) {
        guard let source, source.menu === menu else { return }
        shown?.refresh(elements(of: source.menu, from: view, identifier: source.name.identifier))
    }

    private static func present(
        _ menu: NSMenu,
        named name: Name,
        from view: NSView,
        show: (PopupMenu) -> Void
    ) {
        shown?.dismiss()
        let elements = elements(of: menu, from: view, identifier: name.identifier)
        guard !elements.isEmpty else { return }
        let popup = PopupMenu(elements, label: name.label)
        popup.automationIdentifier = name.identifier
        popup.onDismiss = { [weak popup] in
            guard shown === popup else { return }
            shown = nil
            source = nil
        }
        shown = popup
        source = (name, menu)
        show(popup)
        if !popup.isShown {
            shown = nil
            source = nil
        }
    }

    // MARK: Reading a menu

    /// The kit's items for the visible items of a menu, enabled and checked as AppKit would show
    /// them. An item's subtitle is the value shown at its end. `view` is where the menu opens: an action without a target goes up the responder chain
    /// of its window. A custom view at the top becomes the menu header. Item names extend the menu's
    /// identifier with the item's accessibility identifier or its title in lower case with dashes.
    static func elements(of menu: NSMenu, from view: NSView?, identifier: String) -> [MenuElement] {
        menu.delegate?.menuNeedsUpdate?(menu)
        var names: [String: Int] = [:]
        var built: [MenuElement] = []
        for (index, item) in menu.items.enumerated() where !item.isHidden {
            guard !item.isSeparatorItem else {
                built.append(.separator)
                continue
            }
            if built.isEmpty, let header = item.view {
                built.append(.header(header))
                continue
            }
            let id = item.accessibilityIdentifier()
            var name = "\(identifier).\(id.isEmpty ? slug(item.title) : id)"
            // A second item with the same title is told apart by its place among them.
            names[name, default: 0] += 1
            if let count = names[name], count > 1 { name += "-\(count)" }
            let target = target(of: item, from: view)
            let submenu = item.submenu.map { elements(of: $0, from: view, identifier: name) }
            // Validation comes first: it may set the item's check.
            let isEnabled = submenu.map { !$0.isEmpty && item.isEnabled } ?? validate(item, target)
            built.append(
                .item(
                    MenuItem(
                        id: index,
                        title: item.title,
                        trailing: item.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                        shortcut: shortcut(of: item),
                        isChecked: item.state == .on,
                        isEnabled: isEnabled,
                        indentation: item.indentationLevel,
                        submenu: submenu,
                        identifier: name,
                        action: { [weak target] in
                            guard let action = item.action, let target else { return }
                            NSApplication.shared.sendAction(action, to: target, from: item)
                        }
                    )
                )
            )
        }
        return built
    }

    /// Who an item's action goes to: its target, or the first in the responder chain of the window
    /// the menu opens in that answers to the action, then the application and its delegate.
    static func target(of item: NSMenuItem, from view: NSView?) -> AnyObject? {
        guard let action = item.action else { return nil }
        if let target = item.target { return target }
        var responder: NSResponder? = view?.window?.firstResponder ?? view
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        let application = NSApplication.shared
        let rest: [AnyObject?] = [view?.window?.delegate, application, application.delegate]
        return rest.compactMap { $0 }.first { $0.responds(to: action) }
    }

    /// Whether an item can be chosen: it has someone to send its action to, who does not refuse it.
    private static func validate(_ item: NSMenuItem, _ target: AnyObject?) -> Bool {
        guard let target else { return false }
        if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(item) }
        if let validator = target as? NSUserInterfaceValidations {
            return validator.validateUserInterfaceItem(item)
        }
        return true
    }

    /// An item's key equivalent as the menu bar writes it, such as "⇧⌘B".
    static func shortcut(of item: NSMenuItem) -> String? {
        let key = item.keyEquivalent
        guard let first = key.unicodeScalars.first else { return nil }
        var flags = item.keyEquivalentModifierMask
        let name: String
        switch first.value {
        case 0x09: name = "⇥"
        case 0x0D, 0x03: name = "↩"
        case 0x08, 0x7F: name = "⌫"
        case 0x1B: name = "⎋"
        case 0x20: name = "Space"
        case 0xF700: name = "↑"
        case 0xF701: name = "↓"
        case 0xF702: name = "←"
        case 0xF703: name = "→"
        default:
            // A capital letter as the key means Shift.
            if key != key.lowercased() { flags.insert(.shift) }
            name = key.uppercased()
        }
        let marks: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
        ]
        return marks.filter { flags.contains($0.0) }.map(\.1).joined() + name
    }

    /// A title as part of an identifier: its letters and digits in lower case, joined by dashes.
    static func slug(_ title: String) -> String {
        let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.isEmpty ? "item" : words.joined(separator: "-")
    }
}
