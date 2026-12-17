import AppKit

public enum RadioStyle {
    public static let side = CheckboxStyle.side
    public static let dot: CGFloat = 7
    public static let ringWidth = CheckboxStyle.ringWidth
    public static let gap = CheckboxStyle.gap
    public static let text = CheckboxStyle.text

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
        resolveMark(state, theme)
    }
}

/// One choice of several. The owner clears the other choices when one is selected.
public final class Radio: MarkControl {
    public var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    /// Called when the user selects this choice. It is not called for a choice that is already selected.
    public var onSelect: (() -> Void)?

    private let dot = NSView()

    public init(_ label: String, isSelected: Bool = false, showsTitle: Bool = false) {
        self.isSelected = isSelected
        super.init(label: label, showsTitle: showsTitle)
        dot.wantsLayer = true
        box.addSubview(dot)
    }

    override var isMarked: Bool { isSelected }
    override var boxRadius: CGFloat { RadioStyle.side / 2 }

    public override func layout() {
        super.layout()
        let inset = (RadioStyle.side - RadioStyle.dot) / 2
        dot.frame = box.bounds.insetBy(dx: inset, dy: inset)
    }

    public override func refresh() { apply(RadioStyle.resolve(state, interfaceTheme)) }

    public override func apply(_ appearance: MarkAppearance) {
        super.apply(appearance)
        dot.isHidden = !isSelected
        dot.layer?.backgroundColor = appearance.mark.cgColor
        dot.layer?.cornerRadius = RadioStyle.dot / 2
    }

    public override func performPress() {
        guard isEnabled else { return }
        if !isSelected {
            isSelected = true
            onSelect?()
        }
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
}
