import AppKit

/// What the page shows instead of favorites on a fresh profile: how to pin one, and the import.
public final class StartEmptyState: KitView {
    public static let text =
        "Pages you pin will collect here. Pin the page you are on from the Bookmarks menu."

    public let message = WrappedLabel(style: .body, alignment: .center)
    public let importButton = Button("Import bookmarks", kind: .secondary)

    public init() {
        super.init(frame: .zero)
        message.text = Self.text
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(importButton)
    }

    public override var isFlipped: Bool { true }

    public override func refresh() {
        message.ink = StartPageStyle.message(interfaceTheme)
    }

    private func messageSize(width: CGFloat) -> NSSize {
        message.size(forWidth: min(StartPageStyle.messageWidth, width) + 2 * Label.inset)
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        messageSize(width: width).height + StartPageStyle.messageGap
            + importButton.intrinsicContentSize.height
    }

    public override func layout() {
        super.layout()
        let size = messageSize(width: bounds.width)
        message.frame = NSRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: 0,
            width: size.width,
            height: size.height
        )
        let button = importButton.intrinsicContentSize
        importButton.frame = NSRect(
            x: ((bounds.width - button.width) / 2).rounded(),
            y: message.frame.maxY + StartPageStyle.messageGap,
            width: button.width,
            height: button.height
        )
    }

    // A group named by its sentence, holding the import button.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { Self.text }
    public override func isAccessibilityEnabled() -> Bool { true }
    public override func accessibilityChildren() -> [Any]? { [importButton] }
}
