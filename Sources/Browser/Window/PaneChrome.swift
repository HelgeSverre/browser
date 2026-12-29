import AppKit
import Interface
import Workspace

/// The strip at the top of a pane of a split: a grip to drag the pane by, the origin of its page,
/// and a menu button that shows under the pointer or with the keyboard. While only one pane fits,
/// it also offers the other one.
@MainActor
final class PaneCaption: InteractiveView {
    /// The address of the pane's page as its host, or its title when it has none.
    var origin = "" {
        didSet { if origin != oldValue { update() } }
    }
    /// The page's full title, for assistive technology.
    var title = ""
    /// "Left", "Right", "Top" or "Bottom".
    var position = ""
    var isFocused = false {
        didSet { if isFocused != oldValue { update() } }
    }
    /// The origin of the pane that does not fit, which the caption then offers to show.
    var hiddenOrigin: String? {
        didSet { if hiddenOrigin != oldValue { update() } }
    }

    var onMenu: (NSView) -> Void = { _ in }
    var onShowOther: () -> Void = {}
    /// The grip is dragged to a point of the window, or released there. A nil point gives the drag up.
    var onDrag: (NSPoint?, _ released: Bool) -> Void = { _, _ in }

    static let dragThreshold: CGFloat = 4
    private static let escapeKey: UInt16 = 53
    private var escapeMonitor: Any?

    private let grip = IconView(.grip, side: 14)
    private let label = Label(style: .caption)
    let more = IconButton(.more, label: "Pane Menu", size: .mini)
    let other = OtherPaneButton()
    private var pressOrigin: NSPoint?
    private var isDragging = false

    init() {
        super.init(frame: .zero)
        more.opensMenu = true
        more.onPress = { [weak self] in
            guard let self else { return }
            onMenu(more)
        }
        other.onPress = { [weak self] in self?.onShowOther() }
        label.setAccessibilityElement(false)
        for view in [grip, label, other, more] { addSubview(view) }
        update()
    }

    override var isFlipped: Bool { true }

    private func update() {
        label.text = origin
        label.style = isFocused ? .captionStrong : .caption
        other.isHidden = hiddenOrigin == nil
        other.title = hiddenOrigin.map { "Show \($0)" } ?? ""
        needsLayout = true
        needsDisplay = true
    }

    /// The menu button shows under the pointer, while the keyboard is on it and while the caption
    /// is the only way to reach the other pane.
    private var showsMore: Bool {
        interaction.contains(.hovered) || hiddenOrigin != nil || window?.firstResponder === more
    }

    override func layout() {
        super.layout()
        let middle = bounds.midY
        grip.frame = NSRect(x: Space.x6 - 2, y: (middle - 7).rounded(), width: 14, height: 14)
        more.frame = NSRect(
            x: bounds.maxX - Space.x4 - Height.mini,
            y: (middle - Height.mini / 2).rounded(),
            width: Height.mini,
            height: Height.mini
        )
        var end = more.frame.minX - Space.x6
        if hiddenOrigin != nil {
            let width = min(other.intrinsicContentSize.width, max(0, end - grip.frame.maxX - 40))
            other.frame = NSRect(
                x: end - width,
                y: (middle - Height.mini / 2).rounded(),
                width: width,
                height: Height.mini
            )
            end = other.frame.minX - Space.x6
        }
        let start = grip.frame.maxX + Space.x4
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(
            x: start,
            y: (middle - height / 2).rounded(),
            width: max(0, end - start),
            height: height
        )
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        layer?.backgroundColor = palette.window.cgColor
        label.ink = isFocused ? palette.text : palette.text3
        grip.ink = palette.text3
        more.isHidden = !showsMore
    }

    // MARK: Pointer

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is IconButton || hit.isDescendant(of: other) ? hit : self
    }

    override func resetCursorRects() {
        addCursorRect(grip.frame.insetBy(dx: -2, dy: -4), cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        pressOrigin = event.locationInWindow
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressOrigin else { return }
        let point = event.locationInWindow
        if !isDragging {
            guard hypot(point.x - pressOrigin.x, point.y - pressOrigin.y) > Self.dragThreshold else { return }
            isDragging = true
            // The keyboard stays with the page, so Escape is read on its way there.
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == Self.escapeKey, let self, isDragging else { return event }
                giveUpDrag()
                return nil
            }
        }
        onDrag(point, false)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isDragging
        endDrag()
        if wasDragging { onDrag(event.locationInWindow, true) }
    }

    /// Ends a drag of the grip as Escape does: every preview goes, nothing moves and the rest of
    /// the press does nothing.
    func giveUpDrag() {
        guard isDragging else { return }
        endDrag()
        onDrag(nil, false)
    }

    private func endDrag() {
        pressOrigin = nil
        isDragging = false
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    override func rightMouseDown(with event: NSEvent) { onMenu(more) }

    // MARK: Accessibility

    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        "\(position) pane, \(title.isEmpty ? origin : title)" + (isFocused ? ", focused" : "")
    }
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: hiddenOrigin == nil ? [more] : [other, more])
    }
    override func accessibilityPerformShowMenu() -> Bool {
        onMenu(more)
        return true
    }

    /// The button that brings the other pane forward while only one fits.
    final class OtherPaneButton: KitControl {
        var title = "" {
            didSet {
                label.text = title
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
        }

        private let label = Label(style: .caption)
        private let glyph = IconView(.swap, side: 12)

        init() {
            super.init(frame: .zero)
            label.setAccessibilityElement(false)
            addSubview(label)
            addSubview(glyph)
        }

        override var isFlipped: Bool { true }

        override var intrinsicContentSize: NSSize {
            NSSize(
                width: Space.x6 + label.intrinsicContentSize.width + Space.x4 + 12 + Space.x6,
                height: Height.mini
            )
        }

        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

        override func layout() {
            super.layout()
            glyph.frame = NSRect(
                x: bounds.maxX - Space.x6 - 12,
                y: (bounds.midY - 6).rounded(),
                width: 12,
                height: 12
            )
            let height = label.intrinsicContentSize.height
            label.frame = NSRect(
                x: Space.x6,
                y: (bounds.midY - height / 2).rounded(),
                width: max(0, glyph.frame.minX - Space.x4 - Space.x6),
                height: height
            )
        }

        override func refresh() {
            let palette = interfaceTheme.palette
            let hovered = !interaction.isDisjoint(with: [.hovered, .pressed])
            layer?.backgroundColor = (hovered ? palette.hover : palette.surface).cgColor
            layer?.cornerRadius = Radius.mini
            layer?.borderWidth = 1
            layer?.borderColor = palette.border.cgColor
            label.ink = palette.text
            glyph.ink = palette.text2
        }

        override func accessibilityLabel() -> String? { title }
    }
}

/// The line between the panes of a split. A press within a few points of it drags it, and a
/// double click gives both panes the same room.
@MainActor
final class SplitDivider: InteractiveView {
    var axis = TabSplit.Axis.sideBySide {
        didSet {
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }
    /// The first pane's share, for assistive technology.
    var fraction = 0.5
    /// While a tab is held over the page area the divider keeps its resting look under the pointer.
    var isQuiet = false {
        didSet { if isQuiet != oldValue { needsDisplay = true } }
    }

    /// The pointer drags the divider to a point of the window. `ended` is the release.
    var onDrag: (NSPoint, _ ended: Bool) -> Void = { _, _ in }
    var onEqualize: () -> Void = {}
    /// Assistive technology moves the divider one step towards the start (-1) or the end (1).
    var onStep: (Int) -> Void = { _ in }

    private let line = CALayer()
    private var isDragging = false {
        didSet { needsDisplay = true }
    }

    init() {
        super.init(frame: .zero)
        layer?.addSublayer(line)
        setAccessibilityIdentifier("split-divider")
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        let lit = isDragging || (interaction.contains(.hovered) && !isQuiet)
        let thickness: CGFloat = lit ? 3 : SplitLayout.divider
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.backgroundColor = (lit ? palette.accent : palette.border).cgColor
        line.frame =
            axis == .sideBySide
            ? CGRect(
                x: ((bounds.width - thickness) / 2).rounded(.down),
                y: 0,
                width: thickness,
                height: bounds.height
            )
            : CGRect(
                x: 0,
                y: ((bounds.height - thickness) / 2).rounded(.down),
                width: bounds.width,
                height: thickness
            )
        CATransaction.commit()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .sideBySide ? .resizeLeftRight : .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onEqualize()
            return
        }
        isDragging = true
    }

    override func mouseDragged(with event: NSEvent) {
        if isDragging { onDrag(event.locationInWindow, false) }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        onDrag(event.locationInWindow, true)
    }

    // MARK: Accessibility

    override func accessibilityRole() -> NSAccessibility.Role? { .splitter }
    override func accessibilityLabel() -> String? { "Pane divider" }
    override func accessibilityOrientation() -> NSAccessibilityOrientation {
        axis == .sideBySide ? .vertical : .horizontal
    }
    override func accessibilityValue() -> Any? { fraction }
    override func accessibilityMinValue() -> Any? { TabSplit.fractions.lowerBound }
    override func accessibilityMaxValue() -> Any? { TabSplit.fractions.upperBound }
    override func accessibilityPerformIncrement() -> Bool {
        onStep(1)
        return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        onStep(-1)
        return true
    }
}

/// The tint over the part of the page area a held tab would take, with what a drop does there.
@MainActor
final class PaneDropPreview: KitView {
    static let inset: CGFloat = 6

    var title = "" {
        didSet {
            label.text = title
            needsLayout = true
        }
    }

    private let pill = NSView()
    private let label = Label(style: .labelStrong)

    init() {
        super.init(frame: .zero)
        pill.wantsLayer = true
        pill.addSubview(label)
        addSubview(pill)
        setAccessibilityElement(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let text = label.intrinsicContentSize
        let size = NSSize(width: min(bounds.width, text.width + 2 * Space.x10), height: Height.barItem)
        pill.frame = NSRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        label.frame = NSRect(
            x: Space.x10,
            y: ((size.height - text.height) / 2).rounded(),
            width: max(0, size.width - 2 * Space.x10),
            height: text.height
        )
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        layer?.backgroundColor = palette.accent.cgColor.copy(alpha: 0.18)
        layer?.borderColor = palette.accent.cgColor
        layer?.borderWidth = 1.5
        layer?.cornerRadius = Radius.control
        pill.layer?.backgroundColor = palette.accent.cgColor
        pill.layer?.cornerRadius = Radius.item
        label.ink = palette.onAccent
    }
}
