import AppKit

/// A tab group of the window: its name in its colour, then how many tabs it holds.
public final class GroupChip: StartControl {
    public let title: String
    public let count: Int
    public let hue: Hue
    private let name = Label(style: .labelStrong)
    private let number = Label(style: .label)

    public init(_ title: String, count: Int, hue: Hue) {
        self.title = title
        self.count = count
        self.hue = hue
        super.init(frame: .zero)
        name.text = title
        number.text = "\(count)"
        for text in [name, number] {
            text.setAccessibilityElement(false)
            addSubview(text)
        }
    }

    public override var intrinsicContentSize: NSSize {
        let style = StartPageStyle.self
        return NSSize(
            width: ceil(2 * style.chipPadding + name.textWidth + style.chipGap + number.textWidth),
            height: style.chipHeight
        )
    }

    public override func layout() {
        super.layout()
        let style = StartPageStyle.self
        place(name, x: style.chipPadding, width: name.textWidth, height: bounds.height)
        let start = style.chipPadding + name.textWidth + style.chipGap
        place(number, x: start, width: bounds.width - start - style.chipPadding, height: bounds.height)
    }

    public override func refresh() { apply(StartPageStyle.chip(hue, interaction, interfaceTheme)) }

    public func apply(_ appearance: StartPageStyle.Appearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.chipRadius
        name.ink = appearance.ink
        number.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.chipRadius)
    }

    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityValue() -> Any? { count }
}
