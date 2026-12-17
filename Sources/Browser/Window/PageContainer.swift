import AppKit
import Interface
import Networking
import Profile
import Workspace

/// Holds every tab's viewport at the page size, and the view of every tab that shows an internal
/// page. Only the selected tab's content is visible, so a background tab still loads and lays out
/// at the real width.
@MainActor
final class PageContainer: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("page-container")
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Page" }
    override func isAccessibilityEnabled() -> Bool { true }

    /// A view laid over every page, such as the address of a hovered link. Pages are added below it.
    var overlay: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let overlay { addSubview(overlay) }
        }
    }

    /// Add a tab's viewport or internal page view, hidden and filling the page.
    func add(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        content.frame = bounds
        content.isHidden = true
        if let overlay {
            addSubview(content, positioned: .below, relativeTo: overlay)
        } else {
            addSubview(content)
        }
    }
}
