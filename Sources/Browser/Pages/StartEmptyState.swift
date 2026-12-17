import AppKit
import Interface
import Profile
import Workspace

/// What the page shows instead of favorites on a fresh profile: how to pin one, and the import.
@MainActor
final class StartEmptyState: NSView {
    static let text = "Pages you pin will collect here. Pin the page you are on from the Bookmarks menu."

    let message = WrappedLabel(style: .body, alignment: .center)
    let importButton = Button("Import bookmarks", kind: .secondary)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        message.text = Self.text
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(importButton)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        message.ink = StartPageStyle.message(interfaceTheme)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func messageSize(width: CGFloat) -> NSSize {
        message.size(forWidth: min(StartPageStyle.messageWidth, width) + 2 * Label.inset)
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        messageSize(width: width).height + StartPageStyle.messageGap
            + importButton.intrinsicContentSize.height
    }

    override func layout() {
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
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { Self.text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [importButton] }
}
