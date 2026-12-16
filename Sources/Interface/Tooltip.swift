import AppKit

public enum TooltipStyle {
    public static let paddingX = Space.x8
    public static let paddingY = Space.x4
    public static let text = TextStyle.caption
    /// Space between a control and its tooltip.
    public static let gap = Space.x6

    public static func resolve(_ theme: Theme) -> RGBA { theme.palette.text }
}

/// The text of a tooltip: the name of an action, and its shortcut when it has one. It is the content
/// of a tooltip `PanelSurface`.
public final class TooltipView: KitView {
    public var text: String {
        didSet { update() }
    }

    public var shortcut: String? {
        didSet { update() }
    }

    private let label = Label(style: TooltipStyle.text)

    public init(_ text: String, shortcut: String? = nil) {
        self.text = text
        self.shortcut = shortcut
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(label)
        update()
    }

    private func update() {
        label.text = shortcut.map { "\(text)  \($0)" } ?? text
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(
            width: label.textWidth + 2 * TooltipStyle.paddingX,
            height: label.fittingSize.height + 2 * TooltipStyle.paddingY
        )
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // The tooltip is one piece of help text; the label inside it is not read a second time.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    public override func accessibilityLabel() -> String? { label.text }
    public override func accessibilityValue() -> Any? { label.text }

    public override func layout() {
        super.layout()
        label.place(
            textX: TooltipStyle.paddingX,
            width: bounds.width - 2 * TooltipStyle.paddingX,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { label.ink = TooltipStyle.resolve(interfaceTheme) }
}

/// Shows one tooltip at a time in a passive panel under a control.
@MainActor
public final class Tooltip {
    public static let shared = Tooltip()

    private let view = TooltipView("")
    private lazy var panel = PopoverPanel(content: view, mode: .passive, kind: .tooltip)

    public init() {}

    public var isShown: Bool { panel.isShown }

    /// The window the tooltip is shown in.
    public var window: NSPanel { panel.window }

    /// Shows the tooltip centred under `anchor`, or above it when there is no room below.
    public func show(_ text: String, shortcut: String? = nil, relativeTo anchor: NSView) {
        panel.dismiss()
        view.text = text
        view.shortcut = shortcut
        panel.window.ignoresMouseEvents = true
        panel.show(relativeTo: anchor, edge: .below, alignment: .center, gap: TooltipStyle.gap)
    }

    public func hide() { panel.dismiss() }
}
