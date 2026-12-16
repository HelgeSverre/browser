import AppKit

/// What an item shows before its title.
public enum Leading: Equatable {
    case none
    case icon(Icon)
    /// A tile with the first letter of the text, in a hue.
    case letter(String, Hue)
    case image(NSImage)
}

/// Hosts an item's leading mark at a fixed side. A spinner replaces the mark while loading.
final class LeadingSlot: NSView {
    var leading: Leading = .none {
        didSet { if leading != oldValue { rebuild() } }
    }

    var isLoading = false {
        didSet { if isLoading != oldValue { rebuild() } }
    }

    /// Colour of an icon mark.
    var ink: RGBA? {
        didSet { (content as? IconView)?.ink = ink }
    }

    let side: CGFloat
    private let tile: LetterTile.Size
    private var content: NSView?

    init(side: CGFloat, tile: LetterTile.Size) {
        self.side = side
        self.tile = tile
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Whether the slot takes up room in its item.
    var isOccupied: Bool { isLoading || leading != .none }
    var spinner: Spinner? { content as? Spinner }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func rebuild() {
        content?.removeFromSuperview()
        content = nil
        let view: NSView?
        if isLoading {
            view = Spinner()
        } else {
            switch leading {
            case .none:
                view = nil
            case .icon(let icon):
                let glyph = IconView(icon, side: side)
                glyph.ink = ink
                view = glyph
            case .letter(let text, let hue):
                view = LetterTile(text, hue: hue, size: tile)
            case .image(let image):
                let picture = NSImageView(image: image)
                picture.imageScaling = .scaleProportionallyUpOrDown
                picture.setAccessibilityElement(false)
                view = picture
            }
        }
        if let view {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        content = view
    }
}
