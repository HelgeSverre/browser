import AppKit

/// Shows a view that may need more height than there is, scrolled with the wheel, with the thin
/// thumb of a list at the trailing edge while it does. The pane is not an accessibility element:
/// what it holds is met in its place.
public final class ScrollPane: KitView {
    /// The view scrolled. It is as wide as the pane and as high as it says it needs to be, and
    /// never lower than the pane.
    public let content: NSView
    private let measure: @MainActor (CGFloat) -> CGFloat
    private let thumb = ListPanel.ScrollThumb()
    private var offset: CGFloat = 0

    /// The height the content needs at the pane's width.
    public private(set) var contentHeight: CGFloat = 0

    public init<Content: NSView & HeightForWidth>(_ content: Content) {
        self.content = content
        measure = { [unowned content] width in content.height(forWidth: width) }
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
        addSubview(content)
        addSubview(thumb)
    }

    public override var isFlipped: Bool { true }

    /// How far the content is scrolled up, in points: zero shows its top.
    public var scrollOffset: CGFloat {
        get {
            layoutSubtreeIfNeeded()
            return offset
        }
        set {
            layoutSubtreeIfNeeded()
            offset = ListScrolling.clamp(newValue, content: contentHeight, viewport: bounds.height)
            needsLayout = true
        }
    }

    /// Whether the content needs more height than the pane has.
    public var isScrollable: Bool {
        layoutSubtreeIfNeeded()
        return contentHeight > bounds.height
    }

    /// Measure the content again after what it shows has changed.
    public func contentChanged() { needsLayout = true }

    /// Scrolls no further than needed to show the span from `top` down `height` points of the content.
    public func reveal(top: CGFloat, height: CGFloat) {
        layoutSubtreeIfNeeded()
        scrollOffset = ListScrolling.offset(
            offset,
            revealing: top,
            height: height,
            content: contentHeight,
            viewport: bounds.height
        )
    }

    public override func layout() {
        super.layout()
        contentHeight = measure(bounds.width)
        offset = ListScrolling.clamp(offset, content: contentHeight, viewport: bounds.height)
        content.frame = NSRect(
            x: 0,
            y: -offset,
            width: bounds.width,
            height: max(contentHeight, bounds.height)
        )
        guard
            let geometry = ListScrolling.thumb(
                offset: offset,
                content: contentHeight,
                viewport: bounds.height,
                track: bounds.height - 2 * ListPanelStyle.indicatorMargin,
                minimumLength: ListPanelStyle.indicatorMinimumLength
            )
        else {
            thumb.isHidden = true
            return
        }
        thumb.isHidden = false
        thumb.frame = NSRect(
            x: bounds.width - ListPanelStyle.indicatorMargin - ListPanelStyle.indicatorWidth,
            y: ListPanelStyle.indicatorMargin + geometry.top,
            width: ListPanelStyle.indicatorWidth,
            height: geometry.length
        )
    }

    /// The frame of the scroll indicator, or nil while the content fits.
    var indicatorFrame: NSRect? {
        layoutSubtreeIfNeeded()
        return thumb.isHidden ? nil : thumb.frame
    }

    public override func scrollWheel(with event: NSEvent) {
        guard isScrollable else {
            super.scrollWheel(with: event)
            return
        }
        let delta =
            event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY : event.scrollingDeltaY * CodeText.lineHeight
        scrollOffset -= delta
    }

    // A press on the pane's empty space stays here: passed on, it would drag the window.
    public override func mouseDown(with event: NSEvent) {}

    public override func refresh() { thumb.apply(ListPanelStyle.indicator(interfaceTheme)) }
}
