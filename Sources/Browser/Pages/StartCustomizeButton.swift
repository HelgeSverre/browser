import AppKit
import Interface
import Profile
import Workspace

/// The quiet button in the bottom-right corner that opens the settings.
@MainActor
final class StartCustomizeButton: StartControl {
    static let title = "Customize"

    private let icon = IconView(.sliders, side: StartPageStyle.customizeIconSide)
    private let label = Label(StartCustomizeButton.title, style: .label)

    init() {
        super.init(frame: .zero)
        label.setAccessibilityElement(false)
        addSubview(icon)
        addSubview(label)
    }

    override var intrinsicContentSize: NSSize {
        let style = StartPageStyle.self
        return NSSize(
            width: ceil(
                2 * style.customizePadding + style.customizeIconSide + style.customizeGap + label.textWidth
            ),
            height: style.customizeHeight
        )
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.customizeIconSide
        icon.frame = NSRect(
            x: style.customizePadding,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let start = icon.frame.maxX + style.customizeGap
        place(label, x: start, width: bounds.width - start - style.customizePadding, height: bounds.height)
    }

    override func refresh() { apply(StartPageStyle.customize(interaction, interfaceTheme)) }

    func apply(_ appearance: StartPageStyle.Appearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.customizeRadius
        icon.ink = appearance.ink
        label.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.customizeRadius)
    }

    override func accessibilityLabel() -> String? { Self.title }
}
