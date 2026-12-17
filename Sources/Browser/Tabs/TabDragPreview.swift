import AppKit
import Interface
import Workspace

/// The picture of a tab held outside every strip, in a small window that follows the pointer.
///
/// It is decoration: it takes neither the pointer nor the keyboard, and assistive technology does
/// not meet it. The command "Move Tab to New Window" is what moves a tab without a pointer.
@MainActor
final class TabDragPreview {
    /// The item drawn. It mirrors the dragged tab's item.
    let item = TabItem("")
    private let root = ThemeRoot()
    private let panel: Panel
    private weak var parent: NSWindow?
    private(set) var isShown = false
    /// Where the picture was last put, in screen coordinates.
    private(set) var frame = CGRect.zero
    var window: NSWindow { panel }

    init() {
        panel = Panel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let content = Decoration()
        panel.contentView = content
        root.autoresizingMask = [.width, .height]
        item.autoresizingMask = [.width, .height]
        item.isSelected = true
        content.addSubview(root)
        root.addSubview(item)
    }

    /// Draws `source` at `frame`, a rectangle of the screen, above the window it is dragged from.
    func show(_ source: TabItem, frame: CGRect, over parent: NSWindow?) {
        item.title = source.title
        item.leading = source.leading
        item.isLoading = source.isLoading
        item.progress = source.progress
        item.isAudible = source.isAudible
        item.isMuted = source.isMuted
        item.isPinned = source.isPinned
        self.frame = frame
        panel.setFrame(frame, display: false)
        root.frame = NSRect(origin: .zero, size: frame.size)
        item.frame = root.bounds
        guard !isShown else { return }
        isShown = true
        // A child window has no ancestor in the window it is shown over, so it copies the theme.
        panel.appearance = source.effectiveAppearance
        root.adopt(source.interfaceTheme)
        self.parent = parent
        parent?.addChildWindow(panel, ordered: .above)
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        parent?.removeChildWindow(panel)
        parent = nil
        panel.orderOut(nil)
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityChildren() -> [Any]? { [] }
    }

    /// Holds the picture and keeps it from assistive technology.
    private final class Decoration: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityChildren() -> [Any]? { [] }
    }
}
