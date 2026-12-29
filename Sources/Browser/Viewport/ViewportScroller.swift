import AppKit

/// A standalone AppKit control keeps thumb tracking and accessibility native
/// without letting the system scrollbar preference reserve page width.
@MainActor
final class ViewportScroller: NSScroller {
    private static let trackWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
    var onStep: ((KeyboardNavigation.ScrollCommand) -> Bool)?
    private var hovering = false
    private var tracking = false
    private var fade: Task<Void, Never>?

    init() {
        let width = Self.trackWidth
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: width * 2))
        autoresizingMask = [.minXMargin, .height]
        isHidden = true
        alphaValue = 0
        wantsLayer = true
        setAccessibilityLabel("Vertical scroll bar")
        setAccessibilityIdentifier("page-scroll-bar")
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }

    // Expose a single adjustable scroll bar. The overlay draws no separate arrow buttons.
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityPerformIncrement() -> Bool { onStep?(.lineDown) ?? false }
    override func accessibilityPerformDecrement() -> Bool { onStep?(.lineUp) ?? false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue > 0 ? super.hitTest(point) : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let expanded = hovering || tracking
        let width: CGFloat = expanded ? 9 : 6
        let rect = CGRect(x: bounds.maxX - width - 3, y: knob.minY, width: width, height: knob.height)
        let thumb = NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2)
        let ink =
            knobStyle == .light ? NSColor.white : NSColor(srgbRed: 0.09, green: 0.1, blue: 0.12, alpha: 1)
        ink.withAlphaComponent(expanded ? 0.78 : 0.60).setFill()
        thumb.fill()
        (knobStyle == .light ? NSColor.black : NSColor.white).withAlphaComponent(0.26).setStroke()
        thumb.lineWidth = 1
        thumb.stroke()
    }

    func synchronize(in bounds: CGRect, range: ScrollRange, offset: Double) {
        guard range.end > 0, !bounds.isEmpty else {
            fade?.cancel()
            hovering = false
            isHidden = true
            alphaValue = 0
            return
        }
        let track = bounds.divided(atDistance: Self.trackWidth, from: .maxXEdge).slice
        if frame != track { frame = track }
        isHidden = false
        isEnabled = true
        knobProportion = range.viewportHeight / range.contentHeight
        doubleValue = range.clamped(offset) / range.end
    }

    @discardableResult
    func trackEdge(at point: CGPoint?) -> Bool {
        let inside = !isHidden && point.map(frame.contains) == true
        if hovering != inside {
            hovering = inside
            reveal()
        }
        return inside
    }

    override func mouseDown(with event: NSEvent) {
        tracking = true
        reveal()
        super.mouseDown(with: event)
        tracking = false
        if let window {
            hovering = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
        reveal()
    }

    override func scrollWheel(with event: NSEvent) {
        superview?.scrollWheel(with: event)
    }

    func reveal() {
        guard !isHidden else { return }
        fade?.cancel()
        alphaValue = 1
        needsDisplay = true
        guard !hovering, !tracking else { return }
        fade = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self?.animator().alphaValue = 0
            }
        }
    }
}
