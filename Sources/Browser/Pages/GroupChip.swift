import AppKit
import Interface
import Profile
import Workspace

/// A tab group of the window: its name in its colour, then how many tabs it holds.
@MainActor
final class GroupChip: StartControl {
    let group: StartPageGroup
    private let name = Label(style: .labelStrong)
    private let count = Label(style: .label)

    init(_ group: StartPageGroup) {
        self.group = group
        super.init(frame: .zero)
        name.text = group.title
        count.text = "\(group.count)"
        for text in [name, count] {
            text.setAccessibilityElement(false)
            addSubview(text)
        }
    }

    override var intrinsicContentSize: NSSize {
        let style = StartPageStyle.self
        return NSSize(
            width: ceil(2 * style.chipPadding + name.textWidth + style.chipGap + count.textWidth),
            height: style.chipHeight
        )
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        place(name, x: style.chipPadding, width: name.textWidth, height: bounds.height)
        let start = style.chipPadding + name.textWidth + style.chipGap
        place(count, x: start, width: bounds.width - start - style.chipPadding, height: bounds.height)
    }

    override func refresh() {
        apply(StartPageStyle.chip(ThemeBridge.hue(group.color), interaction, interfaceTheme))
    }

    func apply(_ appearance: StartPageStyle.Appearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.chipRadius
        name.ink = appearance.ink
        count.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.chipRadius)
    }

    override func accessibilityLabel() -> String? { group.title }
    override func accessibilityValue() -> Any? { group.count }
}
