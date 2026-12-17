import AppKit
import Interface

/// A board with the dark scheme on the left and the light scheme on the right.
final class BoardView: NSView {
    let board: Board
    private(set) var halves: [(scheme: Scheme, root: ThemeRoot, canvas: Canvas)] = []

    override var isFlipped: Bool { true }

    init(_ board: Board, accent: Hue = .blue) {
        self.board = board
        super.init(frame: .zero)
        var height: CGFloat = 0
        for (index, scheme) in [Scheme.dark, .light].enumerated() {
            let root = ThemeRoot(accent: accent)
            root.appearance = scheme.appearance
            let canvas = Canvas(frame: NSRect(x: 0, y: 0, width: Board.halfWidth, height: 10))
            root.frame = NSRect(x: CGFloat(index) * Board.halfWidth, y: 0, width: Board.halfWidth, height: 10)
            let backdrop = Swatch { $0.palette.window }
            backdrop.autoresizingMask = [.width, .height]
            backdrop.frame = root.bounds
            root.addSubview(backdrop)
            root.addSubview(canvas)
            addSubview(root)
            board.build(canvas)
            height = max(height, canvas.cursor + Canvas.margin)
            halves.append((scheme, root, canvas))
        }
        for half in halves {
            half.root.setFrameSize(NSSize(width: Board.halfWidth, height: height))
            half.canvas.setFrameSize(half.root.frame.size)
        }
        setFrameSize(NSSize(width: 2 * Board.halfWidth, height: height))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var accent: Hue = .blue {
        didSet { for half in halves { half.root.accent = accent } }
    }
}
