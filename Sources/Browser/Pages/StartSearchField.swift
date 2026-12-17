import AppKit
import Interface
import Profile
import Workspace

/// Looks like a search field, and hands the keyboard to the window's address field when pressed.
@MainActor
final class StartSearchField: StartControl {
    private let icon = IconView(.search, side: StartPageStyle.searchIconSide)
    private let placeholder = Label(StartPageStyle.placeholder)
    private let keycap = Keycap(StartPageStyle.keycap)

    init() {
        super.init(frame: .zero)
        placeholder.fontOverride = .systemFont(ofSize: StartPageStyle.searchTextSize)
        placeholder.setAccessibilityElement(false)
        for part in [icon, placeholder, keycap] as [NSView] { addSubview(part) }
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.searchIconSide
        icon.frame = NSRect(
            x: style.searchPadding,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let cap = keycap.intrinsicContentSize
        keycap.frame = NSRect(
            x: bounds.width - style.searchPadding - cap.width,
            y: ((bounds.height - cap.height) / 2).rounded(),
            width: cap.width,
            height: cap.height
        )
        let start = icon.frame.maxX + style.searchGap
        place(
            placeholder,
            x: start,
            width: keycap.frame.minX - style.searchGap - start,
            height: bounds.height
        )
    }

    override func refresh() { apply(StartPageStyle.search(interaction, interfaceTheme)) }

    func apply(_ appearance: StartPageStyle.SearchAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.searchRadius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.ring.cgColor
        icon.ink = appearance.ink
        placeholder.ink = appearance.ink
        keycap.apply(ink: appearance.ink, ring: appearance.ring)
        setGlow(appearance.glow, cornerRadius: StartPageStyle.searchRadius)
    }

    override func accessibilityLabel() -> String? { StartPageStyle.placeholder }
    override func accessibilityHelp() -> String? { "Moves the keyboard to the address field (⌘L)" }

    /// The shortcut shown at the trailing end, in a thin ring.
    private final class Keycap: NSView {
        private let label: Label

        init(_ text: String) {
            label = Label(text, style: .caption)
            super.init(frame: .zero)
            wantsLayer = true
            label.setAccessibilityElement(false)
            addSubview(label)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(
                width: label.textWidth + 2 * StartPageStyle.keycapPaddingX,
                height: label.fittingSize.height + 2 * StartPageStyle.keycapPaddingY
            )
        }

        override func layout() {
            super.layout()
            let size = label.fittingSize
            label.frame = NSRect(
                x: StartPageStyle.keycapPaddingX - Label.inset,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
        }

        func apply(ink: RGBA, ring: RGBA) {
            label.ink = ink
            layer?.cornerRadius = StartPageStyle.keycapRadius
            layer?.borderWidth = 1
            layer?.borderColor = ring.cgColor
        }
    }
}
