import AppKit
import Interface
import Networking
import Profile
import Workspace

/// Holds every tab's viewport, and the view of every tab that shows an internal page or a folder.
/// Only the selected tab's content is visible, or the two pages of its split with a caption each
/// and a divider between them. A background tab keeps the whole page area, so it still loads and
/// lays out at a real width.
@MainActor
final class PageContainer: NSView {
    /// One page of a split as the container names it.
    struct Pane: Equatable {
        var tab: TabID
        /// The host of the page's address, or its title when it has none.
        var origin: String
        var title: String
    }

    /// The split the container shows.
    struct Panes: Equatable {
        var first: Pane
        var second: Pane
        var axis: TabSplit.Axis
        /// The first pane's preferred share.
        var fraction: Double
        /// The pane that has the keyboard and the window's controls.
        var active: TabID
        /// Whether the active page has the whole area to itself, without captions, as a page in
        /// its own fullscreen session does.
        var isSolo = false

        var activeSide: SplitLayout.Side { active == second.tab ? .second : .first }
        func pane(_ side: SplitLayout.Side) -> Pane { side == .first ? first : second }
    }

    /// What a held tab would do where it is, drawn over part of the page area.
    struct DropPreview: Equatable {
        /// The part it covers, with its origin at the top left of the page area.
        var frame: CGRect
        var title: String
    }

    var panes: Panes? {
        didSet {
            guard panes != oldValue else { return }
            if panes?.first.tab != oldValue?.first.tab || panes?.second.tab != oldValue?.second.tab
                || panes?.axis != oldValue?.axis
            {
                dragFraction = nil
            }
            arrange()
        }
    }

    var dropPreview: DropPreview? {
        didSet { if dropPreview != oldValue { arrange() } }
    }

    /// A press landed in the pane that is not the active one.
    var onActivate: (TabID) -> Void = { _ in }
    /// The divider was dropped at a new share for the first pane.
    var onFraction: (Double) -> Void = { _ in }
    var onEqualize: () -> Void = {}
    /// Assistive technology moves the divider one step towards the start (-1) or the end (1).
    var onStep: (Int) -> Void = { _ in }
    /// A pane's menu is asked for, to open under a view.
    var onMenu: (TabID, NSView) -> Void = { _, _ in }
    /// A pane is dragged by its grip to a point of the window, or released there.
    var onGripDrag: (TabID, NSPoint?, _ released: Bool) -> Void = { _, _, _ in }

    /// Where the panes are, or nil while the container shows one page.
    private(set) var arrangement: SplitLayout?
    let captions = [PaneCaption(), PaneCaption()]
    let divider = SplitDivider()
    private let preview = PaneDropPreview()
    private var owners: [ObjectIdentifier: TabID] = [:]
    /// The share the divider is held at while it is dragged.
    private var dragFraction: Double?
    private var pressMonitor: Any?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The page of a pane that does not fit waits beside the area at full size.
        clipsToBounds = true
        setAccessibilityIdentifier("page-container")
        for (index, caption) in captions.enumerated() {
            let side: SplitLayout.Side = index == 0 ? .first : .second
            caption.isHidden = true
            caption.setAccessibilityIdentifier(index == 0 ? "pane-first" : "pane-second")
            caption.more.setAccessibilityIdentifier(index == 0 ? "pane-first-menu" : "pane-second-menu")
            caption.other.setAccessibilityIdentifier(
                index == 0 ? "pane-first-show-other" : "pane-second-show-other"
            )
            caption.onMenu = { [weak self] anchor in
                guard let self, let pane = panes?.pane(side) else { return }
                onMenu(pane.tab, anchor)
            }
            caption.onShowOther = { [weak self] in
                guard let self, let panes else { return }
                onActivate(panes.pane(side == .first ? .second : .first).tab)
            }
            caption.onDrag = { [weak self] point, released in
                guard let self, let pane = panes?.pane(side) else { return }
                onGripDrag(pane.tab, point, released)
            }
            addSubview(caption)
        }
        divider.isHidden = true
        divider.onDrag = { [weak self] point, ended in self?.dragDivider(to: point, ended: ended) }
        divider.onEqualize = { [weak self] in self?.onEqualize() }
        divider.onStep = { [weak self] in self?.onStep($0) }
        addSubview(divider)
        preview.isHidden = true
        addSubview(preview)
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Page" }
    override func isAccessibilityEnabled() -> Bool { true }

    /// A view laid over every page, such as the address of a hovered link. Pages are added below it.
    var overlay: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let overlay { addSubview(overlay) }
        }
    }

    /// Add a tab's viewport, internal page view or folder view, hidden. It fills the page area, or
    /// its tab's pane while the tab is in the shown split.
    func add(_ content: NSView, for tab: TabID) {
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = []
        owners[ObjectIdentifier(content)] = tab
        content.frame = frame(for: tab)
        content.isHidden = true
        addSubview(content, positioned: .below, relativeTo: captions[0])
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        owners[ObjectIdentifier(subview)] = nil
    }

    /// Where a tab's page is: its pane below the caption, or the whole page area.
    ///
    /// While only one pane of the shown split fits, or the active page has the area to itself, the
    /// other page keeps the area's size just outside it. It stays live and laid out at that size,
    /// and is in place the moment it is brought forward.
    func frame(for tab: TabID) -> CGRect {
        guard let panes, let arrangement else { return bounds }
        let side: SplitLayout.Side? =
            tab == panes.first.tab ? .first : tab == panes.second.tab ? .second : nil
        guard let side else { return bounds }
        guard arrangement.pane(side) != nil else {
            // The size of the page that is shown, so bringing this one forward lays nothing out again.
            let other: SplitLayout.Side = side == .first ? .second : .first
            let shown = panes.isSolo ? bounds : arrangement.content(other).map(placed) ?? bounds
            return shown.offsetBy(dx: bounds.width + 1, dy: 0)
        }
        return panes.isSolo ? bounds : arrangement.content(side).map(placed) ?? bounds
    }

    /// The pane a point of the container is in, for the tab shown there.
    func pane(at point: NSPoint) -> TabID? {
        guard let panes, let side = arrangement?.side(at: layoutPoint(point)) else { return nil }
        return panes.pane(side).tab
    }

    /// A point of the container measured from the top left, as `SplitLayout` has it.
    func layoutPoint(_ point: NSPoint) -> CGPoint {
        isFlipped ? point : CGPoint(x: point.x, y: bounds.height - point.y)
    }

    /// A rectangle of `SplitLayout` in the container's own coordinates.
    private func placed(_ rect: CGRect) -> CGRect {
        isFlipped
            ? rect
            : CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        arrange()
    }

    private func arrange() {
        arrangement = panes.map { panes in
            let whole = CGRect(origin: .zero, size: bounds.size)
            return panes.isSolo
                ? SplitLayout(
                    first: panes.activeSide == .first ? whole : nil,
                    second: panes.activeSide == .second ? whole : nil,
                    divider: nil,
                    fraction: panes.fraction
                )
                : SplitLayout.frames(
                    in: bounds.size,
                    axis: panes.axis,
                    fraction: dragFraction ?? panes.fraction,
                    active: panes.activeSide
                )
        }
        for view in subviews {
            guard let tab = owners[ObjectIdentifier(view)] else { continue }
            let target = frame(for: tab)
            if view.frame != target { view.frame = target }
        }
        for (index, caption) in captions.enumerated() {
            let side: SplitLayout.Side = index == 0 ? .first : .second
            guard let panes, !panes.isSolo, let arrangement, let frame = arrangement.caption(side) else {
                caption.isHidden = true
                continue
            }
            let pane = panes.pane(side)
            caption.origin = pane.origin
            caption.title = pane.title
            caption.position =
                panes.axis == .sideBySide
                ? (side == .first ? "Left" : "Right") : (side == .first ? "Top" : "Bottom")
            caption.isFocused = panes.active == pane.tab
            caption.hiddenOrigin =
                arrangement.isCollapsed ? panes.pane(side == .first ? .second : .first).origin : nil
            caption.frame = placed(frame)
            caption.isHidden = false
        }
        if let panes, let line = arrangement?.divider {
            let grow = (SplitLayout.dividerTarget - SplitLayout.divider) / 2
            divider.axis = panes.axis
            divider.fraction = arrangement?.fraction ?? panes.fraction
            divider.frame = placed(
                panes.axis == .sideBySide ? line.insetBy(dx: -grow, dy: 0) : line.insetBy(dx: 0, dy: -grow)
            )
            divider.isHidden = false
        } else {
            divider.isHidden = true
        }
        divider.isQuiet = dropPreview != nil
        if let dropPreview {
            preview.title = dropPreview.title
            preview.frame = placed(
                dropPreview.frame.insetBy(dx: PaneDropPreview.inset, dy: PaneDropPreview.inset)
            )
            preview.isHidden = false
        } else {
            preview.isHidden = true
        }
    }

    // MARK: Divider

    private func dragDivider(to point: NSPoint, ended: Bool) {
        guard let panes else { return }
        let local = layoutPoint(convert(point, from: nil))
        dragFraction = SplitLayout.fraction(
            forDividerAt: panes.axis == .sideBySide ? local.x : local.y,
            in: bounds.size,
            axis: panes.axis
        )
        arrange()
        guard ended else { return }
        let applied = arrangement?.fraction ?? panes.fraction
        dragFraction = nil
        onFraction(applied)
    }

    // MARK: Activation

    /// A press in the pane that is not active makes it the active one before the press is
    /// delivered, so the same click also does its work in the page.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
        pressMonitor = nil
        guard window != nil else { return }
        pressMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            if let self, event.window === window {
                activatePane(at: convert(event.locationInWindow, from: nil))
            }
            return event
        }
    }

    /// Makes the pane at a point of the container the active one, when it is not already.
    func activatePane(at point: NSPoint) {
        guard !isHiddenOrHasHiddenAncestor, bounds.contains(point), let panes, let tab = pane(at: point),
            tab != panes.active
        else { return }
        onActivate(tab)
    }
}
