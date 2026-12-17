import AppKit
import Interface
import Profile
import Workspace

/// A row of the page's buttons that assistive technology meets as one named group.
@MainActor
final class StartRow: NSView {
    let label: String
    var items: [NSView] = [] {
        didSet {
            for item in oldValue where !items.contains(item) { item.removeFromSuperview() }
            for item in items where item.superview !== self { addSubview(item) }
        }
    }

    init(label: String) {
        self.label = label
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { label }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { items }
}
