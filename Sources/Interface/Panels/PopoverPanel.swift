import AppKit

/// A kit surface shown in a borderless child window of the window its anchor is in.
///
/// A passive panel never takes keyboard focus: the parent's field keeps it and forwards keys.
/// An interactive panel becomes key and takes text input while the parent stays the main window;
/// it closes when it stops being key, and then gives focus back to the view that had it.
/// An interactive panel opened from another one, such as the list of a dropdown in a prompt, takes
/// key status from it without closing it, and gives it back on closing.
///
/// Both kinds copy the anchor's theme and appearance, because a child window has no ancestor in
/// the window it was opened from.
@MainActor
public final class PopoverPanel: NSObject {
    public enum Mode: Sendable, CaseIterable {
        case passive, interactive
    }

    public let mode: Mode
    /// The panel's content view. It carries the theme copied from the anchor.
    public let root = ThemeRoot()
    public let surface: PanelSurface
    /// The window the surface is shown in.
    public var window: NSPanel { panel }

    /// The view that takes keyboard focus when an interactive panel opens.
    public weak var initialFirstResponder: NSView?

    /// What the panel holds, read by assistive technology. When nil the content's own label is used.
    public var label: String? {
        get { surface.label }
        set { surface.label = newValue }
    }

    /// A stable name by which automation finds the panel's content group in the accessibility tree.
    public var automationIdentifier: String? {
        get { surface.automationIdentifier }
        set { surface.automationIdentifier = newValue }
    }

    /// Called once each time the panel closes, however it was closed.
    public var onDismiss: (() -> Void)?

    /// Called once each time the panel closes, before `onDismiss`, with the reason.
    public var onDismissal: ((PopoverDismissal) -> Void)?

    /// The tallest the panel is shown when its content is `ScrollingContent`; taller content scrolls.
    /// Nil allows the height of the screen's visible area less `screenMargin` above and below.
    public var maximumHeight: CGFloat?

    /// Space kept between a panel of scrolling content and the top and bottom of the screen's
    /// visible area.
    nonisolated public static let screenMargin = Space.x8

    /// Whether a press on the anchor closes the panel like a press anywhere else. By default it is
    /// left to the anchor's owner, which closes or toggles the panel; a panel opened at a point of a
    /// larger view, as a context menu is, sets this.
    public var closesOnAnchorPress = false

    /// Whether the panel stays open when another window takes keyboard focus. A panel that tells
    /// what happens in a window of the system, which takes the focus for itself, sets this.
    public var staysOpenWithoutKey = false

    public private(set) var isShown = false
    /// The edge the panel opened on, after any flip.
    public private(set) var edge = PopoverEdge.below

    private let panel: Window
    private weak var parent: NSWindow?
    private weak var anchor: NSView?
    private weak var savedResponder: NSResponder?
    private var themeObservation: ThemeObservation?
    private var clickMonitor: Any?
    private var closingEventNumber: Int?
    /// The panels that are open, to find those opened from a panel that closes.
    private static let open = NSHashTable<PopoverPanel>.weakObjects()

    public init(content: NSView, mode: Mode, kind: PanelSurface.Kind = .menu) {
        self.mode = mode
        surface = PanelSurface(kind, content: content)
        panel = Window(
            contentRect: .zero,
            styleMask: mode == .passive ? [.borderless, .nonactivatingPanel] : [.borderless],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.surface = surface
        panel.allowsKey = mode == .interactive
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The surface draws the kit's own shadow.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.contentView = root
        panel.onEscape = { [weak self] in self?.close(.escape) }
        root.addSubview(surface)
    }

    /// Opens the panel beside `anchor`, or moves it there when it is open. `rect` is the part of the
    /// anchor to open from, in the anchor's coordinates. `width` replaces the content's own width.
    /// Scrolling content taller than the room on the screen is shown shorter and scrolls.
    public func show(
        relativeTo anchor: NSView,
        rect: NSRect? = nil,
        edge: PopoverEdge = .below,
        alignment: PopoverAlignment = .start,
        gap: CGFloat = Space.x4,
        width: CGFloat? = nil
    ) {
        guard let parent = anchor.window else { return }
        adopt(from: anchor)
        var size = surface.fittingSize
        if let width { size.width = width }
        let anchorRect = parent.convertToScreen(anchor.convert(rect ?? anchor.bounds, to: nil))
        let screen =
            (parent.screen ?? NSScreen.main)?.visibleFrame ?? anchorRect.insetBy(dx: -4000, dy: -4000)
        let scrolls = surface.content is ScrollingContent
        let placement = PopoverPlacement.frame(
            size: size,
            anchor: anchorRect,
            edge: edge,
            alignment: alignment,
            gap: gap,
            within: screen,
            maximumHeight: scrolls ? maximumHeight ?? screen.height : nil,
            margin: scrolls ? Self.screenMargin : 0
        )
        self.edge = placement.edge
        size = placement.frame.size
        let margins = PanelSurface.shadowMargins(PanelSurfaceStyle.resolve(surface.kind, root.theme).shadow)
        let frame = NSRect(
            x: placement.frame.minX - margins.left,
            y: placement.frame.minY - margins.bottom,
            width: size.width + margins.left + margins.right,
            height: size.height + margins.top + margins.bottom
        )
        panel.setFrame(frame, display: false)
        root.frame = NSRect(origin: .zero, size: frame.size)
        surface.frame = NSRect(x: margins.left, y: margins.bottom, width: size.width, height: size.height)
        root.layoutSubtreeIfNeeded()

        guard !isShown else { return }
        isShown = true
        closingEventNumber = nil
        self.parent = parent
        self.anchor = anchor
        Self.open.add(self)
        observe(parent: parent, anchor: anchor)
        if mode == .interactive { savedResponder = Self.restorableResponder(of: parent) }
        parent.addChildWindow(panel, ordered: .above)
        if let menu = panel.menuView {
            anchor.setAccessibilityShownMenu(menu)
            NSAccessibility.post(
                element: menu,
                notification: .init(rawValue: kAXMenuOpenedNotification as String)
            )
            // VoiceOver reports the item count on opening a custom menu, but omits its name.
            menu.announceForAccessibility(menu.label, priority: .high)
        }
        if mode == .interactive {
            panel.makeKey()
            if let initialFirstResponder { panel.makeFirstResponder(initialFirstResponder) }
        }
    }

    /// Opens the panel, or closes it when it is open. A press on the anchor that has just closed
    /// the panel by taking key status away does not open it again.
    public func toggle(
        relativeTo anchor: NSView,
        rect: NSRect? = nil,
        edge: PopoverEdge = .below,
        alignment: PopoverAlignment = .start,
        gap: CGFloat = Space.x4,
        width: CGFloat? = nil
    ) {
        if isShown {
            dismiss()
        } else if !wasClosed(by: NSApp.currentEvent) {
            show(relativeTo: anchor, rect: rect, edge: edge, alignment: alignment, gap: gap, width: width)
        }
    }

    /// Whether `event` is the release of the press that closed the panel. A press on the anchor of
    /// an interactive panel closes it by taking key status away, before the anchor sees the press.
    public func wasClosed(by event: NSEvent?) -> Bool {
        guard let closingEventNumber, let event, event.type == .leftMouseUp else { return false }
        return event.eventNumber == closingEventNumber
    }

    /// Closes the panel. An interactive panel gives keyboard focus back to the view that had it.
    public func dismiss() { close(.programmatic) }

    private func close(_ reason: PopoverDismissal) {
        guard isShown else { return }
        isShown = false
        if let event = NSApp.currentEvent, event.type == .leftMouseDown {
            closingEventNumber = event.eventNumber
        }
        NotificationCenter.default.removeObserver(self)
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        themeObservation?.cancel()
        themeObservation = nil
        // A panel opened from this one, such as a menu of one of its rows, closes with it.
        Self.open.remove(self)
        for other in Self.open.allObjects where other.parent === panel { other.close(.parentChanged) }
        let parent = parent
        // When another window took key status, it keeps it.
        let wasKey = panel.isKeyWindow
        if let menu = panel.menuView {
            if anchor?.accessibilityShownMenu() as? NSView === menu { anchor?.setAccessibilityShownMenu(nil) }
            NSAccessibility.post(
                element: menu,
                notification: .init(rawValue: kAXMenuClosedNotification as String)
            )
        }
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if mode == .interactive, let parent {
            if let savedResponder, (savedResponder as? NSView)?.window === parent || savedResponder === parent
            {
                parent.makeFirstResponder(savedResponder)
            }
            if wasKey {
                parent.makeKey()
            } else if reason == .lostKey {
                // Focus went to another window, so the panel this one was opened from has lost it too.
                Self.open.allObjects.first { $0.panel === parent }?.closeUnlessKey()
            }
        }
        savedResponder = nil
        self.parent = nil
        anchor = nil
        onDismissal?(reason)
        onDismiss?()
    }

    /// Whether an interactive panel opened from this one is showing. It holds key status in this
    /// panel's place.
    private var hasInteractiveChild: Bool {
        Self.open.allObjects.contains { $0.parent === panel && $0.mode == .interactive && $0.isShown }
    }

    private func closeUnlessKey() {
        guard mode == .interactive, !panel.isKeyWindow, !hasInteractiveChild else { return }
        close(.lostKey)
    }

    // MARK: Theme

    private func adopt(from anchor: NSView) {
        // The window's appearance reaches the field editor and other system views in the panel.
        panel.appearance = anchor.effectiveAppearance
        root.adopt(anchor.interfaceTheme)
    }

    /// The appearance a view below `root` resolves to: the nearest one set between them, else the root's.
    private static func appearance(of view: NSView, below root: ThemeRoot) -> NSAppearance {
        var current: NSView? = view
        while let view = current, view !== root {
            if let appearance = view.appearance { return appearance }
            current = view.superview
        }
        return root.effectiveAppearance
    }

    // MARK: Dismissal

    private func observe(parent: NSWindow, anchor: NSView) {
        let center = NotificationCenter.default
        switch mode {
        case .passive:
            center.addObserver(
                self,
                selector: #selector(lostKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: parent
            )
            center.addObserver(
                self,
                selector: #selector(parentChanged(_:)),
                name: NSWindow.didMoveNotification,
                object: parent
            )
        case .interactive:
            // Showing the panel makes the parent resign key, so only the panel's own status counts.
            center.addObserver(
                self,
                selector: #selector(lostKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: panel
            )
        }
        for name in [NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(parentChanged(_:)), name: name, object: parent)
        }

        var ancestor: NSView? = anchor
        while let view = ancestor, !(view is ThemeRoot) { ancestor = view.superview }
        let source = ancestor as? ThemeRoot
        themeObservation = source?.observe { [weak self, weak anchor, weak source] theme in
            guard let self, let anchor, let source, self.isShown else { return }
            // The root tells its new theme before AppKit has updated the views below it, the anchor included.
            let appearance = Self.appearance(of: anchor, below: source)
            panel.appearance = appearance
            root.adopt(Theme.resolve(scheme: Scheme(appearance), accent: theme.accent))
        }

        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.pointerWentDown(in: event.window, at: event.locationInWindow)
            return event
        }
    }

    @objc private func lostKey(_ notification: Notification) {
        // A panel opened from this one took key status and gives it back when it closes.
        if mode == .interactive, hasInteractiveChild { return }
        if staysOpenWithoutKey { return }
        close(.lostKey)
    }

    @objc private func parentChanged(_ notification: Notification) { close(.parentChanged) }

    /// What a press of a pointer button does to the panel, wherever in the application it is: in
    /// `pressed` at `location` in that window's coordinates. The panel's monitor calls it.
    func pointerWentDown(in pressed: NSWindow?, at location: NSPoint) {
        guard isShown else { return }
        // A press in a panel opened from this one, such as a submenu, belongs to this panel.
        var window = pressed
        while let current = window, current !== panel { window = current.parent }
        if window === panel {
            if pressed === panel, !surface.frame.contains(location) { close(.outsidePress) }
            return
        }
        // A press on the anchor is left to its owner, which closes or toggles the panel.
        if !closesOnAnchorPress, let anchor, pressed === anchor.window,
            anchor.bounds.contains(anchor.convert(location, from: nil))
        {
            return
        }
        close(.outsidePress)
    }

    /// The parent's first responder in a form that can be made first responder again: a field
    /// editor stands for the field it edits.
    private static func restorableResponder(of window: NSWindow) -> NSResponder? {
        if let editor = window.firstResponder as? NSText, editor.isFieldEditor,
            let field = editor.delegate as? NSView
        {
            return field
        }
        return window.firstResponder
    }

    /// The borderless window. A borderless window refuses key status unless it is told otherwise.
    private final class Window: NSPanel {
        weak var surface: PanelSurface?
        var allowsKey = false
        var onEscape: (() -> Void)?

        override var canBecomeKey: Bool { allowsKey }
        override var canBecomeMain: Bool { false }

        // AppKit announces the child window before its views. A borderless NSPanel would
        // otherwise present as an untitled system dialog, even for a passive menu.
        override func accessibilityTitle() -> String? { surface?.accessibilityLabel() }
        override func accessibilitySubrole() -> NSAccessibility.Subrole? { nil }

        var menuView: ListPanel? {
            surface?.accessibilityChildren()?.lazy.compactMap { $0 as? ListPanel }.first {
                $0.semantics == .menu
            }
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            if surface?.kind == .tooltip { return .helpTag }
            return menuView == nil ? .popover : .menu
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if let textView = firstResponder as? NSTextView,
                event.type == .keyDown,
                event.modifierFlags.intersection([.control, .option, .command, .shift]) == .command,
                event.specialKey == .leftArrow || event.specialKey == .rightArrow
                    || event.keyCode == 123 || event.keyCode == 124
            {
                textView.keyDown(with: event)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func sendEvent(_ event: NSEvent) {
            // Escape closes the panel whatever view has focus in it.
            if event.type == .keyDown, event.keyCode == 53 {
                onEscape?()
            } else {
                super.sendEvent(event)
            }
        }
    }
}
