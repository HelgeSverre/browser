import AppKit

/// An `NSControl` with no cell. It inherits target-action, enabling and the key loop; the kit draws
/// the title, image, focus glow and pressed state. A shell view subclasses it for a control the kit
/// does not draw, overriding `refresh()` to apply its own resolved style. A control with `help` shows
/// the kit tooltip.
open class KitControl: NSControl, ThemeFollowing, TooltipOwner {
    /// Replaces the live pointer, focus and enabled state when set.
    public var interactionOverride: InteractionOverride? {
        didSet { needsDisplay = true }
    }

    /// The state read from pointer and focus events.
    public internal(set) var liveInteraction: InteractionOverride = [] {
        didSet { if liveInteraction != oldValue { needsDisplay = true } }
    }

    /// The state the style is resolved for.
    public var interaction: InteractionOverride {
        if let interactionOverride { return interactionOverride }
        return isEnabled ? liveInteraction : liveInteraction.union(.disabled)
    }

    /// Called on a press, before the target receives the action.
    public var onPress: (() -> Void)?

    /// When the control joins the key loop.
    public var keyboardFocus = KeyboardFocus.fullKeyboardAccess

    /// Text the kit tooltip shows when the pointer rests on the control, such as "Reload". It is
    /// also the control's accessibility help. A disabled control shows its tooltip too.
    public var help: String? {
        didSet { if help != oldValue { tooltip.contentChanged(of: self) } }
    }

    /// The keys that run the control's action, such as "⌘R", shown after the help.
    public var shortcut: String? {
        didSet { if shortcut != oldValue { tooltip.contentChanged(of: self) } }
    }

    /// The kit shows its own tooltip and never the system's, so this is the same as `help`.
    open override var toolTip: String? {
        get { help }
        set { help = newValue }
    }

    /// The tooltip the help shows in. Every control shares one, so only one shows at a time.
    var tooltip = Tooltip.shared

    /// What the tooltip shows, or nil for no tooltip.
    var tooltipText: String? { help }
    var tooltipShortcut: String? { shortcut }

    // A control without a cell has nowhere to keep these, so they are stored here.
    private weak var storedTarget: AnyObject?
    private var storedAction: Selector?
    private var storedEnabled = true
    private var tracking: NSTrackingArea?
    // The ring exists from the start: a view added during a display pass joins the layer tree a pass late.
    private let glow = GlowView()

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        focusRingType = .none
        glow.isHidden = true
        addSubview(glow)
    }

    // A control clips by default and ignores the setter, which would cut off the focus glow.
    public override var clipsToBounds: Bool {
        get { false }
        set {}
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var target: AnyObject? {
        get { storedTarget }
        set { storedTarget = newValue }
    }

    public override var action: Selector? {
        get { storedAction }
        set { storedAction = newValue }
    }

    public override var isEnabled: Bool {
        get { storedEnabled }
        set {
            storedEnabled = newValue
            if !newValue { liveInteraction.remove(.pressed) }
            needsDisplay = true
        }
    }

    public override var wantsUpdateLayer: Bool { true }
    public override func updateLayer() { refresh() }

    /// Resolves the style for the current state and theme and applies it. Tests may call it directly.
    open func refresh() {}

    public func themeDidChange() { needsDisplay = true }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        needsDisplay = true
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    public override var fittingSize: NSSize { intrinsicContentSize }

    /// Runs the press: the closure, then the target's action.
    public func performPress() {
        guard isEnabled else { return }
        onPress?()
        if let action { NSApplication.shared.sendAction(action, to: target, from: self) }
    }

    /// Shows or hides the glow outside the control's edge. The glow is a view of its own, because
    /// AppKit owns the sublayers of a view that has subviews.
    /// `rect` is the part of the control the glow surrounds; nil means all of it.
    public func setGlow(_ color: RGBA?, cornerRadius: CGFloat, around rect: NSRect? = nil) {
        guard let color else {
            glow.isHidden = true
            return
        }
        let ring = glow
        ring.isHidden = false
        ring.frame = (rect ?? bounds).insetBy(dx: -focusGlowWidth, dy: -focusGlowWidth)
        ring.layer?.cornerRadius = cornerRadius + focusGlowWidth
        ring.layer?.borderWidth = focusGlowWidth
        ring.layer?.borderColor = color.cgColor
    }

    // MARK: Pointer and keys

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) {
        liveInteraction.insert(.hovered)
        tooltip.pointerEntered(self)
    }

    public override func mouseExited(with event: NSEvent) {
        liveInteraction.remove(.hovered)
        tooltip.pointerExited(self)
    }

    public override func mouseDown(with event: NSEvent) {
        tooltip.hide()
        if isEnabled { liveInteraction.insert(.pressed) }
    }

    // A control that leaves its window or is hidden hears no exit, so its tooltip goes here.
    open override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window { tooltip.controlLeft(self) }
    }

    open override func viewDidHide() {
        super.viewDidHide()
        tooltip.controlLeft(self)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            liveInteraction.insert(.pressed)
        } else {
            liveInteraction.remove(.pressed)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        guard liveInteraction.contains(.pressed) else { return }
        liveInteraction.remove(.pressed)
        performPress()
    }

    public override var acceptsFirstResponder: Bool {
        isEnabled && keyboardFocus.isAvailable
    }

    // AppKit asks a control's cell whether Tab may reach it, and a kit control has none.
    public override var canBecomeKeyView: Bool {
        acceptsFirstResponder && !isHiddenOrHasHiddenAncestor
    }

    public override func becomeFirstResponder() -> Bool {
        liveInteraction.insert(.focused)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        liveInteraction.remove(.focused)
        return true
    }

    public override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.charactersIgnoringModifiers == "\r" {
            performPress()
        } else {
            super.keyDown(with: event)
        }
    }

    // MARK: Accessibility

    // NSControl normally routes accessibility focus to its cell. This control draws itself.
    public override var accessibilityFocusedUIElement: Any? { self }
    public override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .button }
    public override func isAccessibilityEnabled() -> Bool { isEnabled }

    /// The help and the shortcut. An icon button's label is its name already, so it is not repeated.
    open override func accessibilityHelp() -> String? {
        let parts = [help == accessibilityLabel() ? nil : help, shortcut].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    public override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performPress()
        return true
    }
}
