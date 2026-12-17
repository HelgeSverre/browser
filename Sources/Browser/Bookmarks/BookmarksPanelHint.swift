import AppKit
import Interface
import Profile

/// What the panel shows while there are no bookmarks: how to add one, over the import action.
@MainActor
final class BookmarksPanelHint: NSView {
    let action = Button("Import bookmarks", kind: .secondary, size: .medium)
    private let message = NSTextField(wrappingLabelWithString: BookmarksEmptyHint.text)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        message.font = TextStyle.compact.font
        message.isSelectable = false
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(action)
        setAccessibilityIdentifier("bookmarks-empty")
        action.setAccessibilityIdentifier("bookmarks-import")
    }

    required init?(coder: NSCoder) { nil }

    var text: String { message.stringValue }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { message.textColor = interfaceTheme.palette.text2.nsColor }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // A text field's cell insets its text by two points on each side.
    private func messageSize(forWidth width: CGFloat) -> NSSize {
        let bounds = NSRect(x: 0, y: 0, width: max(0, width) + 4, height: 10_000)
        let size = message.cell?.cellSize(forBounds: bounds) ?? .zero
        return NSSize(width: bounds.width, height: ceil(size.height))
    }

    /// The height of the text wrapped to a width, the gap and the button.
    func height(forWidth width: CGFloat) -> CGFloat {
        messageSize(forWidth: width).height + BookmarksPanelLayout.hintGap
            + action.intrinsicContentSize.height
    }

    override func layout() {
        super.layout()
        let size = messageSize(forWidth: bounds.width)
        message.frame = NSRect(x: -2, y: 0, width: size.width, height: size.height)
        let button = action.intrinsicContentSize
        action.frame = NSRect(
            x: 0,
            y: size.height + BookmarksPanelLayout.hintGap,
            width: min(button.width, bounds.width),
            height: button.height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [action] }
}
