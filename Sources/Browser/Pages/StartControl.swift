import AppKit
import Interface
import Profile
import Workspace

/// A control of the start page. Its labels and marks take no pointer events, so a press anywhere
/// on it reaches it.
@MainActor
class StartControl: KitControl {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    /// Place a label so its text starts at `x` and is centred on `height`, at most `width` wide.
    func place(_ label: Label, x: CGFloat, width: CGFloat, height: CGFloat) {
        let size = label.fittingSize
        let used = min(label.textWidth, max(0, width))
        label.frame = NSRect(
            x: x - Label.inset,
            y: ((height - size.height) / 2).rounded(),
            width: used + 2 * Label.inset,
            height: size.height
        )
    }
}
