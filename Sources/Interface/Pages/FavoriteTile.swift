import AppKit

/// A pinned page: its letter on a hue over its title, or its icon when it has one.
open class FavoriteTile: StartControl {
    public let title: String
    /// The page's address, read as the tile's value and shown in its tooltip.
    public let address: String
    public let hue: Hue
    public var icon: NSImage? {
        didSet {
            picture.image = icon
            picture.isHidden = icon == nil
            square.isHidden = icon != nil
        }
    }
    private let square = NSView()
    private let picture = NSImageView()
    private let letter = Label()
    private let label = Label(style: StartPageStyle.tileText)

    public init(_ title: String, address: String, hue: Hue) {
        self.title = title
        self.address = address
        self.hue = hue
        super.init(frame: .zero)
        square.wantsLayer = true
        letter.fontOverride = .systemFont(ofSize: StartPageStyle.letterSize, weight: .bold)
        letter.text = title.first.map { String($0).uppercased() } ?? ""
        label.text = title
        for text in [letter, label] { text.setAccessibilityElement(false) }
        square.addSubview(letter)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityElement(false)
        addSubview(picture)
        addSubview(square)
        addSubview(label)
        help = "\(title)\n\(address)"
    }

    open override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.letterSide
        square.frame = NSRect(
            x: ((bounds.width - side) / 2).rounded(),
            y: style.tilePadding,
            width: side,
            height: side
        )
        picture.frame = square.frame
        let size = letter.fittingSize
        letter.frame = NSRect(
            x: ((side - size.width) / 2).rounded(),
            y: ((side - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        let width = min(label.textWidth, bounds.width)
        label.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded() - Label.inset,
            y: square.frame.maxY + style.tileGap,
            width: width + 2 * Label.inset,
            height: label.fittingSize.height
        )
    }

    open override func refresh() {
        let theme = interfaceTheme
        apply(StartPageStyle.favorite(interaction, theme), letter: StartPageStyle.letter(hue, theme))
    }

    public func apply(_ appearance: StartPageStyle.Appearance, letter mark: LetterTileAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.tileRadius
        label.ink = appearance.ink
        square.layer?.backgroundColor = mark.fill.cgColor
        square.layer?.cornerRadius = StartPageStyle.letterRadius
        letter.ink = mark.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.tileRadius)
    }

    open override func accessibilityLabel() -> String? { title }
    open override func accessibilityValue() -> Any? { address }
}
