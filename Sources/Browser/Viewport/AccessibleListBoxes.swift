import AppKit
import Layout

/// Keep accessibility identities stable while a list's selected rows change.
@MainActor
final class AccessibleListBoxes {
    private var elements = [ObjectIdentifier: NSAccessibilityElement]()
    private var selections = [ObjectIdentifier: [ObjectIdentifier]]()
    private(set) var children = [NSAccessibilityElement]()

    func update(_ frame: Frame?, in view: NSView) {
        guard !children.isEmpty || frame?.listBoxes.isEmpty == false else { return }
        var current = [ObjectIdentifier: NSAccessibilityElement]()
        var selected = [ObjectIdentifier: [ObjectIdentifier]]()
        children.removeAll(keepingCapacity: true)
        for box in frame?.listBoxes ?? [] {
            guard let zoom = frame?.request.zoom else { break }
            let list = elements[box.id] ?? NSAccessibilityElement()
            current[box.id] = list
            list.setAccessibilityRole(.list)
            list.setAccessibilityParent(view)
            list.setAccessibilityLabel(box.label)
            list.setAccessibilityEnabled(box.enabled)
            list.setAccessibilityFrameInParentSpace(zoom.viewRect(for: box.rect))
            var chosen = [NSAccessibilityElement]()
            let rows = box.rows.map { row in
                let element = elements[row.id] ?? NSAccessibilityElement()
                current[row.id] = element
                element.setAccessibilityRole(row.group ? .staticText : .row)
                element.setAccessibilityParent(list)
                element.setAccessibilityLabel(row.label)
                element.setAccessibilityFrameInParentSpace(zoom.viewRect(for: row.rect))
                element.setAccessibilityEnabled(row.enabled)
                element.setAccessibilitySelected(row.selected)
                if row.selected { chosen.append(element) }
                return element
            }
            list.setAccessibilityChildren(rows)
            list.setAccessibilitySelectedChildren(chosen)
            list.setAccessibilityValue(chosen.compactMap { $0.accessibilityLabel() }.joined(separator: ", "))
            let ids = box.rows.filter(\.selected).map(\.id)
            selected[box.id] = ids
            children.append(list)
            if let previous = selections[box.id], previous != ids {
                NSAccessibility.post(element: list, notification: .selectedChildrenChanged)
            }
        }
        elements = current
        selections = selected
    }
}
