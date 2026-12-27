import AppKit
import Interface

/// A window whose title bar holds the tab strip. The system still owns the traffic lights: an
/// empty compact toolbar gives the title bar its height and keeps the lights centred in it.
@MainActor
@objc(ChromeWindow)
final class ChromeWindow: NSWindow {
    /// The view in the title bar that receives the pointer events inside its bounds that are not plain
    /// left clicks: right clicks, control-clicks, presses of the other buttons and scrolling. The
    /// toolbar view over the title bar swallows them before any content view is asked.
    weak var titleBarPointerTarget: NSView?
    private var windowedStripHeight: CGFloat = 0

    /// Field editor commands collapse Return and Shift-Return into the same selector.
    /// Keep the modifiers of the event being dispatched, including direct window dispatch.
    private(set) var keyModifiers: NSEvent.ModifierFlags = []

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let textView = firstResponder as? NSTextView,
            KeyboardNavigation.isCommandHorizontalArrow(event)
        {
            textView.keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let saved = keyModifiers
            keyModifiers = event.modifierFlags
            defer { keyModifiers = saved }
            super.sendEvent(event)
            return
        }
        if [.rightMouseDown, .otherMouseDown, .scrollWheel].contains(event.type) || event.isControlClick,
            let target = titleBarPointerTarget,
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
