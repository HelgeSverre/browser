import AppKit

public enum IconTileStyle {
    public static let side = Height.control
    public static let radius = Radius.control
    public static let icon: CGFloat = 17

    public static func resolve(_ tone: StatusTone, _ theme: Theme) -> StatusToneAppearance {
        StatusToneStyle.resolve(tone, theme)
    }
}

/// A rounded tile with an icon in a tone, at the head of a prompt. It is decoration.
public final class IconTile: KitView {
    public typealias Tone = StatusTone

    public var icon: Icon {
        didSet { glyph.icon = icon }
    }

    public var tone: Tone {
        didSet { if tone != oldValue { needsDisplay = true } }
    }

    private let glyph: IconView

    public init(_ icon: Icon, tone: Tone = .ask) {
        self.icon = icon
        self.tone = tone
        glyph = IconView(icon, side: IconTileStyle.icon)
        super.init(frame: NSRect(x: 0, y: 0, width: IconTileStyle.side, height: IconTileStyle.side))
        addSubview(glyph)
        setAccessibilityElement(false)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: IconTileStyle.side, height: IconTileStyle.side)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        glyph.frame = bounds
    }

    public override func refresh() { apply(IconTileStyle.resolve(tone, interfaceTheme)) }

    public func apply(_ appearance: StatusToneAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = IconTileStyle.radius
        glyph.ink = appearance.ink
    }
}
