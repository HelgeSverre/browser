import AppKit

/// What a row says beside its control: a count, work in progress or a problem.
public struct SettingsRowStatus: Hashable, Sendable {
    public enum Mark: Hashable, Sendable, CaseIterable {
        case busy, warning, failed
    }

    public var text: String
    public var mark: Mark?

    public init(_ text: String, mark: Mark? = nil) {
        self.text = text
        self.mark = mark
    }
}

public struct SettingsRowStatusAppearance: Hashable, Sendable {
    public let ink, mark: RGBA
}

public enum SettingsRowStatusStyle {
    public static let text = TextStyle.label
    public static let icon: CGFloat = 13
    public static let spinner: CGFloat = 12
    public static let gap = Space.x6

    /// The text stays quiet unless nothing works. The mark alone tells of a lesser problem.
    public static func resolve(
        _ mark: SettingsRowStatus.Mark?,
        _ theme: Theme
    ) -> SettingsRowStatusAppearance {
        let palette = theme.palette
        return switch mark {
        case nil, .busy: SettingsRowStatusAppearance(ink: palette.text3, mark: palette.text3)
        case .warning: SettingsRowStatusAppearance(ink: palette.text3, mark: palette.warning)
        case .failed: SettingsRowStatusAppearance(ink: palette.error, mark: palette.error)
        }
    }
}

/// Draws the status of a settings row.
final class SettingsRowStatusView: KitView {
    var status = SettingsRowStatus("") {
        didSet { if status != oldValue { update() } }
    }

    private let label = Label(style: SettingsRowStatusStyle.text)
    private let icon = IconView(.warningMark, side: SettingsRowStatusStyle.icon)
    private let spinner = Spinner(side: SettingsRowStatusStyle.spinner)

    init() {
        super.init(frame: .zero)
        let text = SettingsRowStatusStyle.text
        // Digits of one width keep the counts of a card in columns.
        label.fontOverride = .monospacedDigitSystemFont(ofSize: text.size, weight: text.weight)
        for view in [label, icon, spinner] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        update()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { status.text }

    private var markSide: CGFloat? {
        switch status.mark {
        case nil: nil
        case .busy: SettingsRowStatusStyle.spinner
        case .warning, .failed: SettingsRowStatusStyle.icon
        }
    }

    private func update() {
        label.text = status.text
        spinner.isHidden = status.mark != .busy
        spinner.isAnimating = status.mark == .busy
        icon.isHidden = status.mark != .warning && status.mark != .failed
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
        refresh()
    }

    override var intrinsicContentSize: NSSize {
        let mark = markSide.map { $0 + SettingsRowStatusStyle.gap } ?? 0
        return NSSize(width: mark + label.textWidth, height: label.fittingSize.height)
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0
        if let side = markSide {
            let frame = NSRect(x: 0, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
            if status.mark == .busy { spinner.frame = frame } else { icon.frame = frame }
            x = side + SettingsRowStatusStyle.gap
        }
        label.place(textX: x, width: bounds.width - x, parentHeight: bounds.height)
    }

    override func refresh() {
        let appearance = SettingsRowStatusStyle.resolve(status.mark, interfaceTheme)
        label.ink = appearance.ink
        icon.ink = appearance.mark
        spinner.apply(SpinnerAppearance(track: interfaceTheme.palette.border, arc: appearance.mark))
    }
}
