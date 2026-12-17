import AppKit

public enum CheckboxStyle {
    public static let side: CGFloat = 18
    public static let radius = Radius.mini
    public static let mark: CGFloat = 13
    public static let ringWidth: CGFloat = 1.5
    /// Space between the box and the title.
    public static let gap = Space.x8
    public static let text = TextStyle.body

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
        resolveMark(state, theme)
    }
}

/// A box that is checked or not.
public final class Checkbox: MarkControl {
    public var isChecked: Bool {
        didSet { needsDisplay = true }
    }

    /// Called after the user changes the box.
    public var onChange: ((Bool) -> Void)?

    private let check = IconView(.check, side: CheckboxStyle.mark)

    public init(_ label: String, isChecked: Bool = false, showsTitle: Bool = false) {
        self.isChecked = isChecked
        super.init(label: label, showsTitle: showsTitle)
        box.addSubview(check)
    }

    override var isMarked: Bool { isChecked }

    public override func layout() {
        super.layout()
        check.frame = box.bounds
    }

    public override func refresh() { apply(CheckboxStyle.resolve(state, interfaceTheme)) }

    public override func apply(_ appearance: MarkAppearance) {
        super.apply(appearance)
        check.isHidden = !isChecked
        check.ink = appearance.mark
    }

    public override func performPress() {
        guard isEnabled else { return }
        isChecked.toggle()
        onChange?(isChecked)
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
}
