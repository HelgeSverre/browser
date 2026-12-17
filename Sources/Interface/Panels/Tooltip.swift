import AppKit

public enum TooltipStyle {
    public static let paddingX = Space.x8
    public static let paddingY = Space.x4
    public static let text = TextStyle.caption
    /// Space between a control and its tooltip.
    public static let gap = Space.x6
    /// The widest a tooltip grows. A longer line is cut off at its end.
    public static let maximumWidth: CGFloat = 360
    /// How long the pointer rests on a control before its tooltip shows.
    public static let delay: TimeInterval = 0.6
    /// How long after a tooltip hides, as the pointer leaves its control, the next one shows at
    /// once: moving along a row of buttons shows each one's tooltip without the whole delay.
    public static let warmPeriod: TimeInterval = 0.5

    public static func resolve(_ theme: Theme) -> RGBA { theme.palette.text }
}

/// Shows one tooltip at a time in a passive panel under a control.
///
/// A kit control with help asks for its tooltip as the pointer enters it. The tooltip shows after
/// `TooltipStyle.delay`, or at once while another has just hidden as the pointer left its control.
/// It hides when the pointer leaves, on any press, scroll or key, when the window stops being key,
/// when the application stops being active and when the control leaves its window or is hidden.
@MainActor
public final class Tooltip: NSObject {
    public static let shared = Tooltip()

    private enum Phase {
        /// No tooltip shows; the next waits the whole delay.
        case idle
        /// The pointer rests on the owner and the delay runs.
        case waiting
        case shown
        /// A tooltip has just hidden as the pointer left its control; the next shows at once.
        case warm
    }

    private let view = TooltipView("")
    private lazy var panel: PopoverPanel = {
        let panel = PopoverPanel(content: view, mode: .passive, kind: .tooltip)
        panel.automationIdentifier = "tooltip"
        view.automationIdentifier = "tooltip.text"
        panel.onDismiss = { [weak self] in self?.panelDidClose() }
        return panel
    }()
    private let scheduler: any DelayScheduler
    private var phase = Phase.idle
    /// The control whose tooltip shows or is about to.
    private weak var owner: (any TooltipOwner)?
    private var pending: DelayedWork?
    private var monitor: Any?
    private weak var watchedWindow: NSWindow?
    private var isClosingPanel = false

    /// A tooltip whose delays are kept by `scheduler`. Kit controls share `shared`.
    public init(scheduler: any DelayScheduler = RunLoopScheduler()) {
        self.scheduler = scheduler
        super.init()
    }

    public var isShown: Bool { panel.isShown }

    /// The window the tooltip is shown in.
    public var window: NSPanel { panel.window }

    /// The text shown, with its shortcut, while the tooltip is shown.
    public var shownText: String? { isShown ? view.accessibilityLabel() : nil }

    /// Shows the tooltip centred under `anchor`, or above it when there is no room below.
    public func show(_ text: String, shortcut: String? = nil, relativeTo anchor: NSView) {
        pending?.cancel()
        pending = nil
        owner = anchor as? TooltipOwner
        open(text, shortcut: shortcut, relativeTo: anchor)
        if isShown, let window = anchor.window {
            phase = .shown
            watch(window)
        } else {
            reset()
        }
    }

    /// Hides the tooltip. The next one waits the whole delay.
    public func hide() { reset() }

    // MARK: Hover

    /// The pointer entered a control that may have a tooltip.
    func pointerEntered(_ control: any TooltipOwner) {
        guard control.tooltipText != nil, control.window != nil else { return }
        switch phase {
        case .shown, .warm: present(for: control)
        case .idle, .waiting: wait(for: control)
        }
    }

    /// The pointer left a control. Leaving one whose tooltip shows keeps the next one quick.
    func pointerExited(_ control: any TooltipOwner) {
        guard owner === control else { return }
        switch phase {
        case .waiting: reset()
        case .shown: cool()
        case .idle, .warm: break
        }
    }

    /// A control left its window or was hidden: its tooltip goes, and does not come back on its own.
    func controlLeft(_ control: any TooltipOwner) {
        if owner === control { reset() }
    }

    /// A control's text changed: its open tooltip shows the new text, or hides when there is none.
    func contentChanged(of control: any TooltipOwner) {
        guard owner === control else { return }
        if control.tooltipText == nil {
            reset()
        } else if phase == .shown {
            present(for: control)
        }
    }

    /// Any press, scroll or key hides the tooltip, as the user is acting rather than looking.
    func handle(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown: reset()
        default: break
        }
    }

    // MARK: Phases

    private func wait(for control: any TooltipOwner) {
        pending?.cancel()
        closePanel()
        owner = control
        phase = .waiting
        if let window = control.window { watch(window) }
        pending = scheduler.schedule(after: TooltipStyle.delay) { [weak self] in self?.delayDidEnd() }
    }

    private func delayDidEnd() {
        pending = nil
        guard phase == .waiting, let owner else { return }
        present(for: owner)
    }

    private func present(for control: any TooltipOwner) {
        pending?.cancel()
        pending = nil
        guard let text = control.tooltipText, let window = control.window else {
            reset()
            return
        }
        owner = control
        open(text, shortcut: control.tooltipShortcut, relativeTo: control)
        guard isShown else {
            reset()
            return
        }
        phase = .shown
        watch(window)
    }

    /// Hides the tooltip as the pointer leaves its control, and keeps the next one quick for a moment.
    private func cool() {
        closePanel()
        owner = nil
        phase = .warm
        pending?.cancel()
        pending = scheduler.schedule(after: TooltipStyle.warmPeriod) { [weak self] in
            guard let self, phase == .warm else { return }
            reset()
        }
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        owner = nil
        phase = .idle
        closePanel()
        unwatch()
    }

    // MARK: The panel

    private func open(_ text: String, shortcut: String?, relativeTo anchor: NSView) {
        closePanel()
        view.text = text
        view.shortcut = shortcut
        panel.window.ignoresMouseEvents = true
        panel.show(relativeTo: anchor, edge: .below, alignment: .center, gap: TooltipStyle.gap)
    }

    private func closePanel() {
        guard panel.isShown else { return }
        isClosingPanel = true
        panel.dismiss()
        isClosingPanel = false
    }

    /// The panel closed by itself, as its window moved, resized or closed.
    private func panelDidClose() {
        guard !isClosingPanel else { return }
        reset()
    }

    // MARK: What hides it

    private func watch(_ window: NSWindow) {
        let center = NotificationCenter.default
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                self?.handle(event)
                return event
            }
            center.addObserver(
                self,
                selector: #selector(stop(_:)),
                name: NSApplication.didResignActiveNotification,
                object: nil
            )
        }
        guard watchedWindow !== window else { return }
        let names = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification]
        if let watchedWindow {
            for name in names { center.removeObserver(self, name: name, object: watchedWindow) }
        }
        watchedWindow = window
        for name in names {
            center.addObserver(self, selector: #selector(stop(_:)), name: name, object: window)
        }
    }

    private func unwatch() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        watchedWindow = nil
    }

    @objc private func stop(_ notification: Notification) { reset() }
}
