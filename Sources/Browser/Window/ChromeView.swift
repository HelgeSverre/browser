import AppKit
import Interface

/// The window's content below the theme root: it paints the window colour, places the strip, the
/// toolbar and the page from `ChromeLayout`, and turns presses on its empty space into drags.
@MainActor
final class ChromeView: NSView {
    private let strip: NSView
    private let toolbar: NSView
    private let pages: NSView
    /// The bookmarks bar. It is in the view only while `position` gives it a place.
    private let bookmarks: NSView?
    /// The bookmarks panel beside the page. It is in the view only while `position` is `.side`.
    private let panel: NSView?
    /// The developer panel. It is in the view only while `developerDock` gives it a place.
    private let developer: NSView?
    private let fullscreenExit = NSButton()
    private static let exitDiameter: CGFloat = 36
    var onExitFullscreen: () -> Void = {}
    var pageFullscreen = false {
        didSet {
            guard pageFullscreen != oldValue else { return }
            if pageFullscreen {
                addSubview(fullscreenExit, positioned: .above, relativeTo: pages)
            } else {
                fullscreenExit.removeFromSuperview()
            }
            needsLayout = true
        }
    }
    /// Where the developer panel is docked inside the page's place, or nil while it is closed.
    var developerDock: DeveloperPanelLayout.Dock? {
        didSet {
            guard developerDock != oldValue else { return }
            placeDeveloper()
            needsLayout = true
        }
    }
    /// The developer panel's height at the bottom or width at the side, before it is fitted.
    var developerSize = DeveloperPanelLayout.defaultHeight {
        didSet { if developerSize != oldValue { needsLayout = true } }
    }
    /// How the page's place is shared between the page and the developer panel.
    private(set) var developerArrangement: DeveloperPanelLayout?
    private let separator = Separator()
    var findBar: FindBar? {
        didSet {
            oldValue?.removeFromSuperview()
            guard let findBar else { return }
            addSubview(findBar)
            findBar.place()
            findBar.layoutSubtreeIfNeeded()
        }
    }
    var panelWidth = ChromeLayout.panelWidth {
        didSet { if panelWidth != oldValue { needsLayout = true } }
    }
    var position = ChromeLayout.Position.hidden {
        didSet {
            placeBookmarks()
            needsLayout = true
        }
    }
    private(set) var arrangement: ChromeLayout?

    init(
        strip: NSView,
        toolbar: NSView,
        pages: NSView,
        bookmarks: NSView? = nil,
        panel: NSView? = nil,
        developer: NSView? = nil
    ) {
        self.strip = strip
        self.toolbar = toolbar
        self.pages = pages
        self.bookmarks = bookmarks
        self.panel = panel
        self.developer = developer
        super.init(frame: .zero)
        wantsLayer = true
        // In reading order, which is also the order assistive technology meets them.
        for view in [strip, toolbar, separator, pages] { addSubview(view) }
        let label = "Exit Full Screen"
        fullscreenExit.isBordered = false
        fullscreenExit.imagePosition = .imageOnly
        fullscreenExit.image = NSImage(
            systemSymbolName: "arrow.down.right.and.arrow.up.left",
            accessibilityDescription: label
        )
        fullscreenExit.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
        fullscreenExit.contentTintColor = .white
        fullscreenExit.wantsLayer = true
        fullscreenExit.layer?.cornerRadius = Self.exitDiameter / 2
        fullscreenExit.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        fullscreenExit.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        fullscreenExit.layer?.borderWidth = 1
        fullscreenExit.toolTip = "Exit Full Screen (Esc)"
        fullscreenExit.setAccessibilityLabel(label)
        fullscreenExit.identifier = NSUserInterfaceItemIdentifier("fullscreen-exit")
        fullscreenExit.setAccessibilityIdentifier("fullscreen-exit")
        fullscreenExit.target = self
        fullscreenExit.action = #selector(exitFullscreen)
    }

    /// Keep the bar or the panel in reading order: before the page when it is above or beside it,
    /// after it when below. Only one of the two is in the view.
    private func placeBookmarks() {
        let position = ChromeLayout.supported(position)
        if position == .side, let panel {
            addSubview(panel, positioned: .below, relativeTo: pages)
        } else {
            panel?.removeFromSuperview()
        }
        if let bookmarks {
            switch position {
            case .top: addSubview(bookmarks, positioned: .below, relativeTo: pages)
            case .bottom: addSubview(bookmarks, positioned: .above, relativeTo: pages)
            case .side, .hidden: bookmarks.removeFromSuperview()
            }
        }
        placeDeveloper()
    }

    /// Keep the developer panel right after the page in reading order, before a bar under them.
    private func placeDeveloper() {
        guard let developer else { return }
        if developerDock == nil {
            developer.removeFromSuperview()
        } else {
            addSubview(developer, positioned: .above, relativeTo: pages)
        }
    }

    required init?(coder: NSCoder) { nil }

    // Find draws above the page but stays next to the toolbar in the reading order.
    override func accessibilityChildren() -> [Any]? {
        if pageFullscreen { return NSAccessibility.unignoredChildren(from: [fullscreenExit, pages]) }
        guard let findBar else { return super.accessibilityChildren() }
        var views = subviews.filter { $0 !== findBar }
        if let index = views.firstIndex(of: toolbar) { views.insert(findBar, at: index + 1) }
        return NSAccessibility.unignoredChildren(from: views)
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let color = interfaceTheme.palette.window
        layer?.backgroundColor = color.cgColor
        window?.backgroundColor = color.nsColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let window = window as? ChromeWindow else { return }
        if pageFullscreen {
            strip.isHidden = true
            toolbar.isHidden = true
            separator.isHidden = true
            bookmarks?.isHidden = true
            panel?.isHidden = true
            developer?.isHidden = true
            findBar?.isHidden = true
            pages.frame = bounds
            let diameter = Self.exitDiameter
            fullscreenExit.frame = CGRect(
                x: max(12, bounds.maxX - diameter - 12),
                y: 12,
                width: diameter,
                height: diameter
            )
            return
        }
        strip.isHidden = false
        toolbar.isHidden = false
        separator.isHidden = false
        bookmarks?.isHidden = false
        panel?.isHidden = false
        developer?.isHidden = false
        findBar?.isHidden = false
        let frames = ChromeLayout.frames(
            size: bounds.size,
            stripHeight: window.stripHeight,
            leadingInset: window.leadingInset,
            position: ChromeLayout.supported(position),
            panelWidth: panelWidth,
            fullScreen: window.isFullScreen
        )
        arrangement = frames
        strip.frame = frames.strip
        toolbar.frame = frames.toolbar
        separator.frame = frames.separator
        // The developer panel takes its room from the page alone.
        let shared = DeveloperPanelLayout.frames(
            in: frames.page.size,
            dock: developer == nil ? nil : developerDock,
            size: developerSize
        )
        developerArrangement = shared
        pages.frame = shared.page.offsetBy(dx: frames.page.minX, dy: frames.page.minY)
        findBar?.place()
        if let frame = shared.panel {
            developer?.frame = frame.offsetBy(dx: frames.page.minX, dy: frames.page.minY)
        }
        if let frame = frames.topBar ?? frames.bottomBar { bookmarks?.frame = frame }
        if let frame = frames.sidePanel { panel?.frame = frame }
    }

    @objc private func exitFullscreen(_ sender: Any?) { onExitFullscreen() }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        WindowChrome.mouseDownOnEmptySpace(event, in: window)
    }
}
