import AppKit

public struct SettingsRowAppearance: Hashable, Sendable {
    public let ink, help: RGBA
}

public enum SettingsRowStyle {
    public static let minHeight: CGFloat = 60
    public static let paddingX = Space.x16
    public static let paddingY = Space.x10
    /// Space between the text and the control.
    public static let gap = Space.x24
    /// Space between the title and the help under it.
    public static let lineGap = Space.x2
    public static let text = TextStyle.bodyStrong
    public static let helpText = TextStyle.label

    public static func resolve(_ theme: Theme) -> SettingsRowAppearance {
        SettingsRowAppearance(ink: theme.palette.text, help: theme.palette.text2)
    }
}

/// One setting in a card: its name, help that wraps under it and the control that changes it.
public final class SettingsRow: KitView, HeightForWidth {
    public var title: String {
        didSet { update() }
    }

    public var help: String? {
        didSet { update() }
    }

    /// The control at the end of the row. It keeps its fitting size.
    public var accessory: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let accessory { addSubview(accessory) }
            update()
        }
    }

    private let titleLabel = Label(style: SettingsRowStyle.text)
    private let helpLabel = WrappedLabel(style: SettingsRowStyle.helpText)

    public init(_ title: String, help: String? = nil, accessory: NSView? = nil) {
        self.title = title
        self.help = help
        self.accessory = accessory
        super.init(frame: .zero)
        addSubview(titleLabel)
        addSubview(helpLabel)
        if let accessory { addSubview(accessory) }
        titleLabel.setAccessibilityElement(false)
        update()
    }

    // The row is a group named by its title; the help is its help text and the control its child.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityHelp() -> String? { help }
    public override func accessibilityChildren() -> [Any]? {
        accessory.map { NSAccessibility.unignoredChildren(from: [$0]) } ?? []
    }

    private func update() {
        titleLabel.text = title
        helpLabel.text = help ?? ""
        helpLabel.isHidden = help == nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Room for the text at a row width: what the padding and the control leave.
    private func textWidth(rowWidth: CGFloat) -> CGFloat {
        let style = SettingsRowStyle.self
        let taken = accessory.map { style.gap + $0.fittingSize.width } ?? 0
        return max(0, rowWidth - 2 * style.paddingX - taken)
    }

    private func helpSize(textWidth: CGFloat) -> NSSize {
        help == nil ? .zero : helpLabel.size(forWidth: textWidth + 2 * Label.inset)
    }

    private func textHeight(textWidth: CGFloat) -> CGFloat {
        let title = titleLabel.fittingSize.height
        return help == nil ? title : title + SettingsRowStyle.lineGap + helpSize(textWidth: textWidth).height
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = SettingsRowStyle.self
        let content = max(
            textHeight(textWidth: textWidth(rowWidth: width)),
            accessory?.fittingSize.height ?? 0
        )
        return max(style.minHeight, content + 2 * style.paddingY)
    }

    /// The size that shows the help on one line.
    public override var intrinsicContentSize: NSSize {
        let style = SettingsRowStyle.self
        let helpWidth = help == nil ? 0 : helpLabel.size(forWidth: 10_000).width - 2 * Label.inset
        let width =
            2 * style.paddingX + max(titleLabel.textWidth, helpWidth)
            + (accessory.map { style.gap + $0.fittingSize.width } ?? 0)
        return NSSize(width: ceil(width), height: height(forWidth: ceil(width)))
    }

    public override func layout() {
        super.layout()
        let style = SettingsRowStyle.self
        if let accessory {
            let size = accessory.fittingSize
            accessory.frame = NSRect(
                x: bounds.width - style.paddingX - size.width,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
        }
        let width = textWidth(rowWidth: bounds.width)
        let block = textHeight(textWidth: width)
        let titleSize = titleLabel.fittingSize
        let top = ((bounds.height + block) / 2).rounded()
        titleLabel.frame = NSRect(
            x: style.paddingX - Label.inset,
            y: top - titleSize.height,
            width: min(titleLabel.textWidth, width) + 2 * Label.inset,
            height: titleSize.height
        )
        let helpSize = helpSize(textWidth: width)
        helpLabel.frame = NSRect(
            x: style.paddingX - Label.inset,
            y: top - block,
            width: helpSize.width,
            height: helpSize.height
        )
    }

    public override func refresh() { apply(SettingsRowStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: SettingsRowAppearance) {
        titleLabel.ink = appearance.ink
        helpLabel.ink = appearance.help
    }
}
