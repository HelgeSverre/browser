import AppKit

/// One pill of a `PillBar`. Its count, when it has one, is its value to assistive technology, and
/// whether it is the selected one is its selection.
public final class PillButton: KitControl {
    public var option: PillOption {
        didSet {
            guard option != oldValue else { return }
            update()
        }
    }

    public var isSelected = false {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    public let index: Int
    private let size: PillBar.Size
    private let title: Label
    private let count = Label(style: .caption)

    init(_ option: PillOption, index: Int, size: PillBar.Size) {
        self.option = option
        self.index = index
        self.size = size
        title = Label(style: size.text)
        super.init(frame: .zero)
        count.fontOverride = PillBarStyle.countFont
        for label in [title, count] {
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        update()
    }

    private func update() {
        title.text = option.title
        count.text = option.count ?? ""
        count.isHidden = !option.showsCount || count.text.isEmpty
        isEnabled = option.isEnabled
        help = option.help
        invalidateIntrinsicContentSize()
        superview?.invalidateIntrinsicContentSize()
        superview?.needsLayout = true
        needsLayout = true
        needsDisplay = true
    }

    public var state: PillOptionState {
        PillOptionState(isSelected: isSelected, countTone: option.countTone, interaction: interaction)
    }

    public override var intrinsicContentSize: NSSize {
        var width = title.textWidth + 2 * size.padding
        if !count.isHidden { width += PillBarStyle.countGap + count.textWidth }
        return NSSize(width: width, height: size.height)
    }

    public override func layout() {
        super.layout()
        title.place(textX: size.padding, width: title.textWidth, parentHeight: bounds.height)
        count.place(
            textX: size.padding + title.textWidth + PillBarStyle.countGap,
            width: count.textWidth,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { apply(PillBarStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: PillOptionAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = size.radius
        layer?.borderWidth = appearance.outline == nil ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        title.ink = appearance.ink
        count.ink = appearance.count
        alphaValue = appearance.opacity
        setGlow(appearance.glow, cornerRadius: size.radius)
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    public override func accessibilityLabel() -> String? { option.title }
    public override func accessibilityValue() -> Any? { option.count ?? (isSelected ? 1 : 0) }
    public override func isAccessibilitySelected() -> Bool { isSelected }
    public override func accessibilityChildren() -> [Any]? { [] }

    public override func accessibilityIdentifier() -> String {
        superview?.automationIdentifier(suffix: "\(index)") ?? ""
    }
}
