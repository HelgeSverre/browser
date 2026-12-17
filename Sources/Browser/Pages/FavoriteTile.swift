import AppKit
import Interface
import Profile
import Workspace

/// A pinned page: its letter on the host's hue over its title. A press opens the page in the start
/// page's own tab; its menu takes it off the start page.
@MainActor
final class FavoriteTile: StartControl {
    let favorite: Favorite
    let title: String
    let hue: Hue
    var onRemove: () -> Void = {}
    private let square = NSView()
    private let picture = NSImageView()
    var icon: NSImage? {
        didSet {
            picture.image = icon
            picture.isHidden = icon == nil
            square.isHidden = icon != nil
        }
    }
    private let letter = Label()
    private let label = Label(style: StartPageStyle.tileText)

    init(_ favorite: Favorite) {
        self.favorite = favorite
        let host = favorite.url.host() ?? favorite.url.absoluteString
        title = favorite.title.isEmpty ? host : favorite.title
        hue = BookmarkLook.hue(for: favorite.url)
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
        help = "\(title)\n\(favorite.url.absoluteString)"
    }

    override func layout() {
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

    override func refresh() {
        let theme = interfaceTheme
        apply(StartPageStyle.favorite(interaction, theme), letter: StartPageStyle.letter(hue, theme))
    }

    func apply(_ appearance: StartPageStyle.Appearance, letter mark: LetterTileAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.tileRadius
        label.ink = appearance.ink
        square.layer?.backgroundColor = mark.fill.cgColor
        square.layer?.cornerRadius = StartPageStyle.letterRadius
        letter.ink = mark.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.tileRadius)
    }

    /// What a right click on the tile offers.
    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let remove = menu.addItem(
            withTitle: "Remove from Favorites",
            action: #selector(removeFromMenu(_:)),
            keyEquivalent: ""
        )
        remove.target = self
        return menu
    }

    @objc private func removeFromMenu(_ sender: Any?) { onRemove() }

    /// A right click or a control-click, which the window hands here.
    override func rightMouseDown(with event: NSEvent) {
        KitMenu.popUpContextMenu(contextMenu(), named: .favorite, with: event, for: self)
    }

    override func accessibilityLabel() -> String? { title }
    override func accessibilityValue() -> Any? { favorite.url.absoluteString }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(name: "Remove from Favorites") { [weak self] in
                self?.onRemove()
                return true
            }
        ]
    }

    override func accessibilityPerformShowMenu() -> Bool {
        KitMenu.popUp(contextMenu(), named: .favorite, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
}

extension FavoriteTile: ContextMenuHost {}
