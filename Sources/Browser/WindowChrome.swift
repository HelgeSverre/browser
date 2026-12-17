import AppKit
import Interface

/// A window whose title bar holds the tab strip. The system still owns the traffic lights: an
/// empty compact toolbar gives the title bar its height and keeps the lights centred in it.
@MainActor
final class ChromeWindow: NSWindow {
    /// Receives right clicks and control-clicks inside its bounds, and with them presses of the other
    /// buttons and scrolling. The toolbar view over the title bar swallows right clicks before any
    /// content view is asked, so none of these is left to it.
    weak var rightClickTarget: NSView?
    private var windowedStripHeight: CGFloat = 0

    /// Field editor commands collapse Return and Shift-Return into the same selector.
    /// Keep the modifiers of the event being dispatched, including direct window dispatch.
    private(set) var keyModifiers: NSEvent.ModifierFlags = []

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let saved = keyModifiers
            keyModifiers = event.modifierFlags
            defer { keyModifiers = saved }
            super.sendEvent(event)
            return
        }
        if [.rightMouseDown, .otherMouseDown, .scrollWheel].contains(event.type) || event.isControlClick,
            let target = rightClickTarget,
            !target.isHiddenOrHasHiddenAncestor,
            target.bounds.contains(target.convert(event.locationInWindow, from: nil))
        {
            switch event.type {
            case .otherMouseDown: target.otherMouseDown(with: event)
            case .scrollWheel: target.scrollWheel(with: event)
            default: target.rightMouseDown(with: event)
            }
            return
        }
        if event.type == .rightMouseDown || event.isControlClick,
            let host = contextMenuHost(at: event.locationInWindow)
        {
            host.rightMouseDown(with: event)
            return
        }
        super.sendEvent(event)
    }

    /// The view under a point, or the nearest view around it, that opens a context menu. AppKit asks
    /// only the view under the pointer for a menu on a control-click, and a kit item there takes the
    /// click as a press, so the window hands the click on itself.
    private func contextMenuHost(at point: NSPoint) -> NSView? {
        guard let content = contentView else { return nil }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        while let current = view, !(current is ContextMenuHost) { view = current.superview }
        return view
    }

    /// The empty toolbar only sizes the title bar, so assistive technology does not meet it. The
    /// shell's own toolbar is in the content view.
    override func accessibilityChildren() -> [Any]? {
        super.accessibilityChildren()?.filter { child in
            guard let view = child as? NSView, let content = contentView else { return true }
            return view.isDescendant(of: content) || view.accessibilityRole() != .toolbar
        }
    }

    var isFullScreen: Bool { styleMask.contains(.fullScreen) }

    /// The title-bar height. A full-screen window hides its title bar, so the strip keeps the
    /// height it had before.
    var stripHeight: CGFloat {
        let measured = frame.height - contentLayoutRect.height
        if !isFullScreen, measured > 0 { windowedStripHeight = measured }
        return windowedStripHeight > 0 ? windowedStripHeight : measured
    }

    /// Where content may start after the traffic lights.
    var leadingInset: CGFloat {
        guard let zoom = standardWindowButton(.zoomButton), let container = zoom.superview else {
            return ChromeLayout.edgeInset
        }
        return container.convert(zoom.frame, to: nil).maxX + WindowChrome.spaceAfterButtons
    }
}

/// A view that opens its context menu from `rightMouseDown(with:)`. The window gives it the right
/// clicks and the control-clicks made over it and over everything inside it.
@MainActor
protocol ContextMenuHost: NSView {}

extension NSEvent {
    /// A press of the left button with Control held, which macOS treats as a right click.
    var isControlClick: Bool { type == .leftMouseDown && modifierFlags.contains(.control) }
}

@MainActor
enum WindowChrome {
    static let minimumSize = NSSize(width: 480, height: 600)
    static let spaceAfterButtons: CGFloat = 8
    /// The toolbar hides with the menu bar, so nothing covers the content of a full-screen window.
    static let fullScreenOptions: NSApplication.PresentationOptions = [
        .fullScreen, .autoHideMenuBar, .autoHideToolbar,
    ]

    static func makeWindow(size: NSSize) -> ChromeWindow {
        NSWindow.allowsAutomaticWindowTabbing = false
        let window = ChromeWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let toolbar = NSToolbar(identifier: "chrome")
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        // The system would move the window for a press on a tab as well. Every move goes
        // through `performDrag` from empty space instead.
        window.isMovable = false
        window.minSize = minimumSize
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        return window
    }

    enum DoubleClickAction: Equatable {
        case zoom, miniaturize, none

        /// The action for the system's "double-click a window's title bar" setting.
        init(preference: String?) {
            switch preference {
            case "Minimize": self = .miniaturize
            case "None": self = .none
            default: self = .zoom
            }
        }
    }

    /// A press on empty strip or toolbar space: a double-click follows the system setting, and
    /// anything else may become a window drag.
    static func mouseDownOnEmptySpace(_ event: NSEvent, in window: NSWindow) {
        guard event.clickCount == 2 else {
            window.performDrag(with: event)
            return
        }
        let preference = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        switch DoubleClickAction(preference: preference) {
        case .zoom: window.zoom(nil)
        case .miniaturize: window.miniaturize(nil)
        case .none: break
        }
    }
}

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
            if let findBar { addSubview(findBar, positioned: .above, relativeTo: toolbar) }
            needsLayout = true
            layoutSubtreeIfNeeded()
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
        let frames = ChromeLayout.frames(
            size: bounds.size,
            stripHeight: window.stripHeight,
            leadingInset: window.leadingInset,
            position: ChromeLayout.supported(position),
            panelWidth: panelWidth,
            fullScreen: window.isFullScreen,
            showsFindBar: findBar != nil
        )
        arrangement = frames
        strip.frame = frames.strip
        toolbar.frame = frames.toolbar
        if let frame = frames.findBar { findBar?.frame = frame }
        separator.frame = frames.separator
        // The developer panel takes its room from the page alone.
        let shared = DeveloperPanelLayout.frames(
            in: frames.page.size,
            dock: developer == nil ? nil : developerDock,
            size: developerSize
        )
        developerArrangement = shared
        pages.frame = shared.page.offsetBy(dx: frames.page.minX, dy: frames.page.minY)
        if let frame = shared.panel {
            developer?.frame = frame.offsetBy(dx: frames.page.minX, dy: frames.page.minY)
        }
        if let frame = frames.topBar ?? frames.bottomBar { bookmarks?.frame = frame }
        if let frame = frames.sidePanel { panel?.frame = frame }
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        WindowChrome.mouseDownOnEmptySpace(event, in: window)
    }
}
