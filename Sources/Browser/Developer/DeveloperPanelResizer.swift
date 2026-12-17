import AppKit
import Interface
import Profile

/// The strip along the panel's inner edge that is dragged to make the panel larger or smaller.
@MainActor
final class DeveloperPanelResizer: NSView {
    static let thickness: CGFloat = 7
    /// How far one step from assistive technology moves the edge.
    static let step: CGFloat = 20

    var dock = DeveloperPanelLayout.Dock.bottom {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    /// The panel's size now, read when a drag starts and by assistive technology.
    var size: () -> CGFloat = { 0 }
    /// Called with the size asked for as the edge moves.
    var onResize: (CGFloat) -> Void = { _ in }
    /// Called when a drag ends, to keep the size.
    var onCommit: () -> Void = {}

    private var drag: (start: NSPoint, size: CGFloat)?

    init() {
        super.init(frame: .zero)
        setAccessibilityIdentifier("developer-panel-resize")
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: dock == .bottom ? .resizeUpDown : .resizeLeftRight)
    }

    /// The size for a pointer that has moved by `delta` in window coordinates since the drag began.
    /// The inner edge is the top of a panel at the bottom and the leading edge of one at the side.
    static func size(from start: CGFloat, movedBy delta: NSPoint, dock: DeveloperPanelLayout.Dock) -> CGFloat
    {
        dock == .bottom ? start + delta.y : start - delta.x
    }

    override func mouseDown(with event: NSEvent) { drag = (event.locationInWindow, size()) }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let delta = NSPoint(
            x: event.locationInWindow.x - drag.start.x,
            y: event.locationInWindow.y - drag.start.y
        )
        onResize(Self.size(from: drag.size, movedBy: delta, dock: dock))
    }

    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        onCommit()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .splitter }
    override func accessibilityLabel() -> String? { "Resize developer panel" }
    override func accessibilityValue() -> Any? { Double(size()) }
    override func isAccessibilityEnabled() -> Bool { true }

    override func accessibilityOrientation() -> NSAccessibilityOrientation {
        dock == .bottom ? .horizontal : .vertical
    }

    override func accessibilityPerformIncrement() -> Bool {
        onResize(size() + Self.step)
        onCommit()
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        onResize(size() - Self.step)
        onCommit()
        return true
    }
}
