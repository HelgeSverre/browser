import AppKit
import Web

/// AppKit owns arrow navigation, type selection, outside clicks and Escape
/// during tracking. Only an enabled item's action supplies a choice.
@MainActor
final class SelectMenu: NSObject {
    let menu = NSMenu()
    private(set) var current: NSMenuItem?
    private(set) var choice: Int?

    init(_ picker: SelectPicker) {
        super.init()
        menu.autoenablesItems = false
        var group: ObjectIdentifier?
        for (index, option) in picker.options.enumerated() {
            if group != option.groupID, let label = option.groupLabel, !label.isEmpty {
                menu.addItem(.sectionHeader(title: label))
            }
            group = option.groupID
            let item = menu.addItem(withTitle: option.label, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.indentationLevel = group == nil ? 0 : 1
            item.isEnabled = !option.disabled
            if index == picker.selectedIndex {
                item.state = .on
                current = item
            }
        }
    }

    @objc private func choose(_ item: NSMenuItem) {
        choice = item.tag
    }

    func show(at rect: CGRect, in view: NSView) {
        menu.minimumWidth = rect.width
        menu.popUp(positioning: current, at: rect.origin, in: view)
    }
}

extension Frame {
    func pickerBounds(for id: ObjectIdentifier, in documentID: ObjectIdentifier) -> CGRect? {
        guard documentID == focusDocuments[id],
            let target = programmaticFocusTargets.first(where: { $0.id == id })
        else { return nil }
        let visible = target.scrollClip?.intersection(target.bounds) ?? target.bounds
        let rect = request.zoom.viewRect(for: visible).intersection(CGRect(origin: .zero, size: request.size))
        return rect.isEmpty ? nil : rect
    }
}
