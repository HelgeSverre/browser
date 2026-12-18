import AppKit

/// A `KitView` that follows the pointer and can be pressed.
open class InteractiveView: KitView {
    /// Replaces the live pointer state when set.
    public var interactionOverride: InteractionOverride? {
        didSet { needsDisplay = true }
    }

    /// The state read from pointer events.
    public internal(set) var liveInteraction: InteractionOverride = [] {
        didSet { if liveInteraction != oldValue { needsDisplay = true } }
    }

    /// The state the style is resolved for.
    public var interaction: InteractionOverride { interactionOverride ?? liveInteraction }

    private var tracking: NSTrackingArea?

    /// Extra tracking options a subclass needs, such as `.mouseMoved`.
    open var trackingOptions: NSTrackingArea.Options { [] }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let base: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]
        let area = NSTrackingArea(rect: .zero, options: base.union(trackingOptions), owner: self)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) { liveInteraction.insert(.hovered) }
    public override func mouseExited(with event: NSEvent) { liveInteraction.remove(.hovered) }

    public override func mouseDown(with event: NSEvent) { liveInteraction.insert(.pressed) }

    public override func mouseDragged(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            liveInteraction.insert(.pressed)
        } else {
            liveInteraction.remove(.pressed)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        guard liveInteraction.contains(.pressed) else { return }
        liveInteraction.remove(.pressed)
        pressed(at: convert(event.locationInWindow, from: nil))
    }

    /// Called when a press ends inside the view.
    open func pressed(at point: NSPoint) {}

    public override func isAccessibilityElement() -> Bool { true }
    /// A plain view reports no enabled state of its own, which assistive technology reads as
    /// disabled, so a view that takes presses says it is enabled.
    public override func isAccessibilityEnabled() -> Bool { true }
}
