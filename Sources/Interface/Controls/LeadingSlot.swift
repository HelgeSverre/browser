import AppKit

/// Hosts an item's leading mark at a fixed side. A spinner replaces the mark while loading.
final class LeadingSlot: NSView {
    var leading: Leading = .none {
        didSet { if leading != oldValue { updateMark() } }
    }

    var isLoading = false {
        didSet { if isLoading != oldValue { updateSpinner() } }
    }

    /// Colour of an icon mark.
    var ink: RGBA? {
        didSet { (mark as? IconView)?.ink = ink }
    }

    let side: CGFloat
    private let tile: LetterTile.Size
    private var mark: NSView?
    private(set) var spinner: Spinner?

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

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateSpinner() {
        mark?.isHidden = isLoading
        if isLoading {
            let indicator = Spinner()
            spinner = indicator
            install(indicator)
        } else {
            spinner?.removeFromSuperview()
            spinner = nil
        }
    }

    private func updateMark() {
        let view: NSView?
        switch leading {
        case .none:
            view = nil
        case .icon(let icon):
            let glyph = IconView(icon, side: side)
            glyph.ink = ink
            view = glyph
        case .letter(let text, let hue):
            // Replacing the text field on each title change accumulates AppKit layout observations.
            if let current = mark as? LetterTile {
                current.text = text
                current.hue = hue
                return
            }
            view = LetterTile(text, hue: hue, size: tile)
        case .image(let image):
            let picture = NSImageView(image: image)
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.setAccessibilityElement(false)
            view = picture
        }
        mark?.removeFromSuperview()
        mark = view
        if let view {
            view.isHidden = isLoading
            install(view)
        }
    }

    private func install(_ view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }
}
