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
    /// Space between the status and what stands beside it.
    public static let statusGap = Space.x16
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

    /// A line of its own under the help, such as why something failed.
    public var note: String? {
        didSet { if note != oldValue { update() } }
    }

    /// Shown before the control. Statuses of the rows in a card end at the same place.
    public var status: SettingsRowStatus? {
        didSet { if status != oldValue { update() } }
    }

    /// A lesser control before the status, such as one that removes the row.
    public var aside: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let aside { addSubview(aside) }
            update()
        }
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
    private let noteLabel = WrappedLabel(style: SettingsRowStyle.helpText)
    private let statusView = SettingsRowStatusView()

    public init(_ title: String, help: String? = nil, accessory: NSView? = nil) {
        self.title = title
        self.help = help
        self.accessory = accessory
        super.init(frame: .zero)
        addSubview(titleLabel)
        addSubview(helpLabel)
        addSubview(noteLabel)
        addSubview(statusView)
        if let accessory { addSubview(accessory) }
        titleLabel.setAccessibilityElement(false)
        update()
    }

    // The row is a group named by its title. The help and the note are its help text, and the status and
    // the controls its children.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityHelp() -> String? {
        lines.isEmpty ? nil : lines.map(\.text).joined(separator: " ")
    }
    public override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: trailing.map(\.view).reversed())
    }

    private func update() {
        titleLabel.text = title
        helpLabel.text = help ?? ""
        helpLabel.isHidden = help == nil
        noteLabel.text = note ?? ""
        noteLabel.isHidden = note == nil
        if let status { statusView.status = status }
        statusView.isHidden = status == nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// The texts under the title.
    private var lines: [WrappedLabel] { [helpLabel, noteLabel].filter { !$0.isHidden } }

    /// What stands after the text, from the end of the row, each with the space before the next.
    private var trailing: [(view: NSView, gap: CGFloat)] {
        let status = status == nil ? nil : statusView
        return [accessory, status, aside].compactMap(\.self).map { ($0, SettingsRowStyle.statusGap) }
    }

    /// The width of what stands after the text and the space before it.
    private var trailingWidth: CGFloat {
        let style = SettingsRowStyle.self
        let views = trailing
        guard !views.isEmpty else { return 0 }
        return views.reduce(style.gap - style.statusGap) { $0 + $1.view.fittingSize.width + $1.gap }
    }

    /// Room for the text at a row width: what the padding and the controls leave.
    private func textWidth(rowWidth: CGFloat) -> CGFloat {
        max(0, rowWidth - 2 * SettingsRowStyle.paddingX - trailingWidth)
    }

    private func size(of line: WrappedLabel, textWidth: CGFloat) -> NSSize {
        line.size(forWidth: textWidth + 2 * Label.inset)
    }

    private func textHeight(textWidth: CGFloat) -> CGFloat {
        lines.reduce(titleLabel.fittingSize.height) {
            $0 + SettingsRowStyle.lineGap + size(of: $1, textWidth: textWidth).height
        }
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = SettingsRowStyle.self
        let content = max(
            textHeight(textWidth: textWidth(rowWidth: width)),
            trailing.map(\.view.fittingSize.height).max() ?? 0
        )
        return max(style.minHeight, content + 2 * style.paddingY)
    }

    /// The size that shows the help and the note on one line each.
    public override var intrinsicContentSize: NSSize {
        let style = SettingsRowStyle.self
        let widths = lines.map { $0.size(forWidth: 10_000).width - 2 * Label.inset }
        let width = 2 * style.paddingX + max(titleLabel.textWidth, widths.max() ?? 0) + trailingWidth
        return NSSize(width: ceil(width), height: height(forWidth: ceil(width)))
    }

    public override func layout() {
        super.layout()
        let style = SettingsRowStyle.self
        var end = bounds.width - style.paddingX
        for (view, gap) in trailing {
            let size = view.fittingSize
            view.frame = NSRect(
                x: end - size.width,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            end = view.frame.minX - gap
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
        var bottom = titleLabel.frame.minY
        for line in lines {
            let size = size(of: line, textWidth: width)
            bottom -= style.lineGap + size.height
            line.frame = NSRect(
                x: style.paddingX - Label.inset,
                y: bottom,
                width: size.width,
                height: size.height
            )
        }
    }

    public override func refresh() { apply(SettingsRowStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: SettingsRowAppearance) {
        titleLabel.ink = appearance.ink
        helpLabel.ink = appearance.help
        noteLabel.ink = appearance.help
    }
}
