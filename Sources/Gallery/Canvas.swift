import AppKit
import Interface

/// A filled rectangle whose colours follow the theme. The gallery uses it for backdrops and samples.
final class Swatch: NSView {
    private let fill: (Theme) -> RGBA
    private let ring: ((Theme) -> RGBA)?
    private let radius: CGFloat

    init(radius: CGFloat = 0, ring: ((Theme) -> RGBA)? = nil, fill: @escaping (Theme) -> RGBA) {
        self.fill = fill
        self.ring = ring
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let theme = interfaceTheme
        layer?.backgroundColor = fill(theme).cgColor
        layer?.cornerRadius = radius
        layer?.borderWidth = ring == nil ? 0 : 1
        layer?.borderColor = ring?(theme).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A point on a board whose colour is known from the tokens.
struct Probe {
    let name: String
    let view: NSView
    /// Offset from the view's top left corner.
    let offset: NSPoint
    let expected: (Theme) -> RGBA
    /// Whether the view is a filled shape whose size can be measured against the backdrop.
    let measuresSize: Bool
}

/// One scheme's half of a board. Views are placed from the top down with a running cursor.
final class Canvas: NSView {
    static let margin: CGFloat = 28

    private(set) var cursor: CGFloat = Canvas.margin
    private(set) var probes: [Probe] = []

    override var isFlipped: Bool { true }

    var contentWidth: CGFloat { bounds.width - 2 * Canvas.margin }

    func space(_ amount: CGFloat) { cursor += amount }

    func title(_ text: String) {
        add(Label(text, style: .heading), below: 16)
    }

    func section(_ text: String) {
        add(Label(text, style: .labelStrong, tone: .tertiary), below: 8)
    }

    func note(_ text: String) {
        add(Label(text, style: .label, tone: .secondary), below: 8)
    }

    private func add(_ label: Label, below gap: CGFloat) {
        let size = label.fittingSize
        label.frame = NSRect(x: Canvas.margin - 2, y: cursor, width: size.width, height: size.height)
        addSubview(label)
        cursor += size.height + gap
    }

    /// Places views in a row, centred on the tallest, with an optional caption under each.
    /// A view with a frame size keeps it; any other takes its fitting size.
    func row(_ views: [NSView], gap: CGFloat = 10, captions: [String] = [], below: CGFloat = 20) {
        for view in views where view.frame.size == .zero { view.setFrameSize(view.fittingSize) }
        let height = views.map(\.frame.height).max() ?? 0
        var x = Canvas.margin
        var captionHeight: CGFloat = 0
        for (index, view) in views.enumerated() {
            view.setFrameOrigin(NSPoint(x: x, y: cursor + ((height - view.frame.height) / 2).rounded()))
            addSubview(view)
            var width = view.frame.width
            if index < captions.count {
                let caption = Label(captions[index], style: .caption, tone: .tertiary)
                let size = caption.fittingSize
                caption.frame = NSRect(
                    x: x - 2,
                    y: cursor + height + 6,
                    width: size.width,
                    height: size.height
                )
                addSubview(caption)
                width = max(width, size.width - 4)
                captionHeight = size.height + 6
            }
            x += width + gap
        }
        cursor += height + captionHeight + below
    }

    /// Places a view at an explicit position without moving the cursor.
    func place(_ view: NSView, x: CGFloat, y: CGFloat) {
        if view.frame.size == .zero { view.setFrameSize(view.fittingSize) }
        view.setFrameOrigin(NSPoint(x: x, y: y))
        addSubview(view)
    }

    func probe(
        _ name: String,
        _ view: NSView,
        at offset: NSPoint,
        measuresSize: Bool = true,
        expect: @escaping (Theme) -> RGBA
    ) {
        probes.append(
            Probe(name: name, view: view, offset: offset, expected: expect, measuresSize: measuresSize)
        )
    }
}

/// A named gallery page, built once for each scheme.
struct Board: Sendable {
    let name: String
    let build: @MainActor (Canvas) -> Void

    static let halfWidth: CGFloat = 640
    static let all: [Board] = [
        Board(name: "tokens", build: tokens),
        Board(name: "buttons", build: buttons),
        Board(name: "tabs", build: tabs),
        Board(name: "controls", build: controls),
        Board(name: "menus", build: menus),
        Board(name: "settings", build: settings),
        Board(name: "pages", build: pages),
        Board(name: "console", build: console),
        Board(name: "network", build: network),
    ]
}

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
