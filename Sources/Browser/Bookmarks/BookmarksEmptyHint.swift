import AppKit
import Interface
import Profile

/// What the bar shows while it has no bookmarks: how to add one, and the import action.
@MainActor
final class BookmarksEmptyHint: NSView {
    static let text = "No bookmarks yet. Press ⌘D to save this page, or drag a tab here."

    let message = Label(BookmarksEmptyHint.text, style: .label, tone: .secondary)
    let action = BookmarkTextLink("Import bookmarks")

    init() {
        super.init(frame: .zero)
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(action)
        setAccessibilityIdentifier("bookmarks-empty")
        action.setAccessibilityIdentifier("bookmarks-import")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var fittingWidth: CGFloat {
        2 * ItemButtonStyle.padding + message.textWidth + action.fittingWidth
    }

    override func layout() {
        super.layout()
        let size = message.fittingSize
        // The label's cell insets its text by two points.
        message.frame = NSRect(
            x: ItemButtonStyle.padding - 2,
            y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        action.frame = NSRect(
            x: 2 * ItemButtonStyle.padding + message.textWidth,
            y: 0,
            width: action.fittingWidth,
            height: bounds.height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { Self.text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [action] }
}
