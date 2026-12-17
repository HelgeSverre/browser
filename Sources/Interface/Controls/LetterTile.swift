import AppKit

public struct LetterTileAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
}

public enum LetterTileStyle {
    /// A tile uses the light scheme's hue with a white letter in both schemes.
    public static func resolve(_ hue: Hue, _ theme: Theme) -> LetterTileAppearance {
        LetterTileAppearance(fill: hue.colors(in: .light).solid, ink: .white)
    }
}

/// A rounded square with one letter: the stand-in for an image that is missing.
public final class LetterTile: KitView {
    public enum Size: Sendable, CaseIterable {
        case small, compact, regular, large

        public var side: CGFloat {
            switch self {
            case .small: 14
            case .compact: 15
            case .regular: 16
            case .large: 32
            }
        }

        public var radius: CGFloat { self == .large ? Radius.field : Radius.glyph }

        public var fontSize: CGFloat {
            switch self {
            case .small, .compact: 9
            case .regular: 10
            case .large: 15
            }
        }
    }

    /// The text the letter is taken from. The first character is shown in upper case.
    public var text: String {
        didSet { update() }
    }

    public var hue: Hue {
        didSet { needsDisplay = true }
    }

    public var size: Size {
        didSet {
            update()
            invalidateIntrinsicContentSize()
        }
    }

    private let letter = Label()

    public init(_ text: String, hue: Hue, size: Size = .regular) {
        self.text = text
        self.hue = hue
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size.side, height: size.side))
        letter.takesPointer = false
        letter.setAccessibilityElement(false)
        addSubview(letter)
        setAccessibilityElement(false)
        update()
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: size.side, height: size.side) }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func update() {
        letter.fontOverride = .systemFont(ofSize: size.fontSize, weight: .bold)
        letter.text = text.first.map { String($0).uppercased() } ?? ""
        needsLayout = true
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        letter.place(textX: 0, width: bounds.width, parentHeight: bounds.height, centered: true)
    }

    public override func refresh() { apply(LetterTileStyle.resolve(hue, interfaceTheme)) }

    public func apply(_ appearance: LetterTileAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = size.radius
        letter.ink = appearance.ink
    }
}
