import AppKit
import Testing

@testable import Interface

/// Moves time by hand for the tooltip's delays, so no test waits.
@MainActor
final class ManualScheduler: DelayScheduler {
    private(set) var now: TimeInterval = 0
    private var queue: [(id: Int, due: TimeInterval, work: @MainActor () -> Void)] = []
    private var nextID = 0

    /// How many pieces of work wait.
    var waiting: Int { queue.count }

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork {
        let id = nextID
        nextID += 1
        queue.append((id, now + delay, work))
        return DelayedWork { [weak self] in self?.queue.removeAll { $0.id == id } }
    }

    /// Moves time on, running each piece of work that falls due, in order.
    func advance(by seconds: TimeInterval) {
        let end = now + seconds
        // Sums such as 0.59 + 0.01 are not exact.
        while let next = queue.filter({ $0.due <= end + 1e-9 }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) })
        {
            queue.removeAll { $0.id == next.id }
            now = next.due
            next.work()
        }
        now = end
    }
}

/// Tooltips of buttons in a window that is never ordered front. The pointer is replaced by the
/// enter and exit events the buttons' tracking areas would receive, other input by the events the
/// tooltip's monitor would see, and window changes by the notifications AppKit posts.
@MainActor
@Suite("Tooltips", .serialized)
struct TooltipTests {
    private let clock = ManualScheduler()
    private let tooltip: Tooltip

    init() { tooltip = Tooltip(scheduler: clock) }

    /// A window with a row of toolbar buttons and a push button that has no help.
    private struct Host {
        let window: NSWindow
        let back: IconButton
        let reload: IconButton
        let downloads: IconButton
        let save: Button
    }

    private func host() -> Host {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 300, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let root = ThemeRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        root.appearance = Scheme.dark.appearance
        window.contentView = root
        let back = IconButton(.back, label: "Back", shortcut: "⌘[")
        let reload = IconButton(.reload, label: "Reload", shortcut: "⌘R")
        let downloads = IconButton(.download, label: "Downloads", help: "Downloads are not available yet")
        downloads.isEnabled = false
        let save = Button("Save")
        for (index, control) in [back, reload, downloads, save].enumerated() {
            control.frame = NSRect(x: 10 + CGFloat(index) * 34, y: 250, width: 30, height: 30)
            control.tooltip = tooltip
            root.addSubview(control)
        }
        return Host(window: window, back: back, reload: reload, downloads: downloads, save: save)
    }

    private func pointer(_ type: NSEvent.EventType, _ view: NSView) throws -> NSEvent {
        try #require(
            NSEvent.enterExitEvent(
                with: type,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: view.window?.windowNumber ?? 0,
                context: nil,
                eventNumber: 0,
                trackingNumber: 0,
                userData: nil
            )
        )
    }

    private func enter(_ control: KitControl) throws {
        control.mouseEntered(with: try pointer(.mouseEntered, control))
    }
    private func exit(_ control: KitControl) throws {
        control.mouseExited(with: try pointer(.mouseExited, control))
    }

    private func mouse(_ type: NSEvent.EventType, in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: 5, y: 5),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
    }

    /// Shows a control's tooltip the way the pointer does: it enters and rests for the delay.
    private func rest(on control: KitControl) throws {
        try enter(control)
        clock.advance(by: TooltipStyle.delay)
    }

    @Test func showsUnderItsButtonAfterTheDelayAndNotBefore() throws {
        let host = host()
        try enter(host.reload)
        #expect(!tooltip.isShown)
        clock.advance(by: 0.59)
        #expect(!tooltip.isShown)
        clock.advance(by: 0.01)
        #expect(tooltip.isShown)
        #expect(tooltip.shownText == "Reload  ⌘R")
        #expect(tooltip.window.parent === host.window)
        #expect(tooltip.window.ignoresMouseEvents && !tooltip.window.canBecomeKey)

        // Centred on the button, six points below it, or above it near the bottom of the screen.
        let surface = try #require(
            tooltip.window.contentView?.subviews.compactMap { $0 as? PanelSurface }.first
        )
        let frame = tooltip.window.convertToScreen(surface.frame)
        let anchor = host.window.convertToScreen(host.reload.convert(host.reload.bounds, to: nil as NSView?))
        #expect(abs(frame.midX - anchor.midX) <= 0.5)
        #expect(frame.maxY == anchor.minY - 6 || frame.minY == anchor.maxY + 6)

        try exit(host.reload)
        #expect(!tooltip.isShown)
        // A button with nothing to say shows nothing.
        clock.advance(by: 5)
        try enter(host.save)
        clock.advance(by: 5)
        #expect(!tooltip.isShown)
        #expect(clock.waiting == 0)
    }

    /// What hides a tooltip. Only leaving keeps the next one quick.
    enum Trigger: CaseIterable, Sendable {
        case exit, press, rightPress, scroll, key, resignKey, resignActive, windowCloses, leavesWindow,
            isHidden

        var keepsTheNextQuick: Bool { self == .exit }
    }

    private func pull(_ trigger: Trigger, on host: Host) throws {
        let control = host.reload
        switch trigger {
        case .exit: try exit(control)
        case .press: control.mouseDown(with: try mouse(.leftMouseDown, in: host.window))
        case .rightPress: tooltip.handle(try mouse(.rightMouseDown, in: host.window))
        case .scroll:
            let wheel = try #require(
                CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 1,
                    wheel1: -4,
                    wheel2: 0,
                    wheel3: 0
                )
            )
            tooltip.handle(try #require(NSEvent(cgEvent: wheel)))
        case .key:
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: host.window.windowNumber,
                    context: nil,
                    characters: "a",
                    charactersIgnoringModifiers: "a",
                    isARepeat: false,
                    keyCode: 0
                )
            )
            tooltip.handle(key)
        case .resignKey:
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
        case .resignActive:
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        case .windowCloses:
            NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: host.window)
        case .leavesWindow: control.removeFromSuperview()
        case .isHidden: control.isHidden = true
        }
    }

    @Test(arguments: Trigger.allCases)
    func hides(on trigger: Trigger) throws {
        let host = host()
        try rest(on: host.reload)
        #expect(tooltip.isShown)
        try pull(trigger, on: host)
        #expect(!tooltip.isShown)

        // The neighbour's tooltip comes at once only after the pointer left the last one.
        try enter(host.back)
        #expect(tooltip.isShown == trigger.keepsTheNextQuick)
        clock.advance(by: TooltipStyle.delay)
        #expect(tooltip.shownText == "Back  ⌘[")
        try exit(host.back)
        clock.advance(by: TooltipStyle.warmPeriod)

        // It does not come back as time passes, and the next one waits the whole delay.
        let again = self.host()
        try rest(on: again.reload)
        try pull(trigger, on: again)
        clock.advance(by: 2 * TooltipStyle.delay)
        #expect(!tooltip.isShown)
        try enter(again.back)
        #expect(!tooltip.isShown)
        try exit(again.back)

        // The same while the delay runs: the tooltip never shows.
        let third = self.host()
        try enter(third.reload)
        clock.advance(by: 0.3)
        try pull(trigger, on: third)
        clock.advance(by: 2 * TooltipStyle.delay)
        #expect(!tooltip.isShown)
        #expect(clock.waiting == 0)
    }

    @Test func movingAlongARowShowsEachTooltipAtOnce() throws {
        let host = host()
        try rest(on: host.reload)
        try exit(host.reload)
        #expect(!tooltip.isShown)
        try enter(host.back)
        #expect(tooltip.shownText == "Back  ⌘[")

        // The next button may hear the pointer before the last one hears it leave. A disabled button
        // shows its tooltip too.
        try enter(host.downloads)
        #expect(tooltip.shownText == "Downloads are not available yet")
        try exit(host.back)
        #expect(tooltip.shownText == "Downloads are not available yet")

        // Passing over a button without help keeps the row quick for a moment only.
        try exit(host.downloads)
        try enter(host.save)
        #expect(!tooltip.isShown)
        clock.advance(by: 0.2)
        try enter(host.reload)
        #expect(tooltip.shownText == "Reload  ⌘R")
        try exit(host.reload)
        clock.advance(by: TooltipStyle.warmPeriod)
        try enter(host.back)
        #expect(!tooltip.isShown)
        clock.advance(by: TooltipStyle.delay)
        #expect(tooltip.shownText == "Back  ⌘[")

        // Before any tooltip shows, moving on starts the delay again for the new button.
        try exit(host.back)
        clock.advance(by: TooltipStyle.warmPeriod)
        try enter(host.reload)
        clock.advance(by: 0.4)
        try exit(host.reload)
        try enter(host.back)
        clock.advance(by: 0.4)
        #expect(!tooltip.isShown)
        clock.advance(by: 0.2)
        #expect(tooltip.shownText == "Back  ⌘[")

        // Also when the new button hears the pointer before the last one hears it leave.
        try exit(host.back)
        clock.advance(by: TooltipStyle.warmPeriod)
        try enter(host.reload)
        clock.advance(by: 0.4)
        try enter(host.back)
        try exit(host.reload)
        clock.advance(by: 0.4)
        #expect(!tooltip.isShown)
        clock.advance(by: 0.2)
        #expect(tooltip.shownText == "Back  ⌘[")
    }

    @Test func oneTooltipShowsAtATime() throws {
        let first = host()
        let second = host()
        try rest(on: first.reload)
        #expect(tooltip.window.parent === first.window)
        // The pointer reaches a button in another window before the first hears it leave.
        try enter(second.back)
        #expect(tooltip.shownText == "Back  ⌘[")
        #expect(tooltip.window.parent === second.window)
        #expect(first.window.childWindows?.isEmpty ?? true)
        #expect(second.window.childWindows?.count == 1)
        // Every kit control shares one tooltip unless given another.
        #expect(IconButton(.plus, label: "New tab").tooltip === Tooltip.shared)
        #expect(Button("Save").tooltip === Tooltip.shared)
    }

    @Test func aShownTooltipFollowsItsText() throws {
        let host = host()
        try rest(on: host.reload)
        host.reload.shortcut = "⌘⇧R"
        #expect(tooltip.shownText == "Reload  ⌘⇧R")
        host.reload.label = "Reload page"
        #expect(tooltip.shownText == "Reload page  ⌘⇧R")
        host.reload.help = "Load the page again"
        #expect(tooltip.shownText == "Load the page again  ⌘⇧R")
        // A push button without help has no tooltip; taking the help away hides it.
        let save = host.save
        save.help = "Write the file"
        try enter(save)
        #expect(tooltip.shownText == "Write the file")
        save.help = nil
        #expect(!tooltip.isShown)
    }

    @Test func helpIsReadAsAccessibilityHelpAndNeverAsASystemTooltip() throws {
        let host = host()
        // An icon button's tooltip falls back to its label, which is already its name.
        #expect(host.reload.tooltipText == "Reload")
        #expect(host.reload.accessibilityHelp() == "⌘R")
        #expect(host.downloads.accessibilityHelp() == "Downloads are not available yet")
        #expect(host.save.accessibilityHelp() == nil)
        host.back.help = "Go back one page"
        #expect(host.back.accessibilityHelp() == "Go back one page, ⌘[")

        // Setting the system tooltip sets the help instead, so no second tooltip appears.
        host.save.toolTip = "Write the file"
        #expect(host.save.help == "Write the file")
        #expect(host.save.toolTip == "Write the file")
        #expect(host.save.accessibilityHelp() == "Write the file")
        typealias Getter = @convention(c) (NSView, Selector) -> NSString?
        let selector = #selector(getter: NSView.toolTip)
        let system = unsafeBitCast(
            try #require(class_getMethodImplementation(NSView.self, selector)),
            to: Getter.self
        )
        for control in [host.back, host.reload, host.downloads, host.save] as [NSView] {
            #expect(system(control, selector) == nil)
        }
    }

    @Test func theTooltipIsOneStaticTextInItsOwnWindow() throws {
        let host = host()
        try rest(on: host.reload)
        let root = try #require(tooltip.window.contentView)
        let surface = try #require(root.subviews.compactMap { $0 as? PanelSurface }.first)
        #expect(surface.accessibilityRole() == .group)
        #expect(surface.accessibilityIdentifier() == "tooltip")
        let content = try #require(surface.accessibilityChildren() as? [NSView])
        #expect(content.count == 1)
        let text = try #require(content.first as? TooltipView)
        #expect(text.isAccessibilityElement())
        #expect(text.accessibilityRole() == .staticText)
        #expect(text.accessibilityLabel() == "Reload  ⌘R")
        #expect(text.accessibilityValue() as? String == "Reload  ⌘R")
        #expect(text.accessibilityIdentifier() == "tooltip.text")
        // The lines are drawn by labels whose cells would otherwise be read a second time.
        #expect(NSAccessibility.unignoredChildren(from: text.accessibilityChildren() ?? []).isEmpty)
        #expect(surface.accessibilityLabel() == "Reload  ⌘R")
    }

    @Test func aTooltipCanHaveSeveralLinesAndAWidthItStopsAt() {
        let one = TooltipView("Grid layout")
        let two = TooltipView("Grid layout\nexample.org/css/grid", shortcut: "⌘1")
        let line = Label("Grid layout", style: .caption).fittingSize.height
        #expect(one.fittingSize.height == line + 8)
        #expect(two.fittingSize.height == 2 * line + 8)
        #expect(two.accessibilityLabel() == "Grid layout\nexample.org/css/grid  ⌘1")
        two.frame = NSRect(origin: .zero, size: two.fittingSize)
        two.layoutSubtreeIfNeeded()
        let labels = two.subviews.compactMap { $0 as? Label }
        #expect(labels.map(\.text) == ["Grid layout  ⌘1", "example.org/css/grid"])
        #expect(labels.map(\.frame.minY) == [4 + line, 4])
        let long = TooltipView(String(repeating: "example.org/a/long/address/", count: 30))
        #expect(long.fittingSize.width == TooltipStyle.maximumWidth)
    }

    @Test func timingAndLookFollowTheKit() {
        #expect(TooltipStyle.delay == 0.6)
        #expect(TooltipStyle.warmPeriod == 0.5)
        #expect(TooltipStyle.gap == 6)
        #expect(TooltipStyle.paddingX == 8 && TooltipStyle.paddingY == 4)
        #expect(TooltipStyle.text == .caption && TooltipStyle.text.size == 11.5)
        #expect(TooltipStyle.maximumWidth == 360)
    }

    @Test func theRunLoopSchedulerRunsWorkThatIsNotCancelled() {
        let scheduler = RunLoopScheduler()
        var ran: [String] = []
        let kept = scheduler.schedule(after: 0.01) { ran.append("kept") }
        let dropped = scheduler.schedule(after: 0.01) { ran.append("dropped") }
        dropped.cancel()
        let deadline = Date(timeIntervalSinceNow: 2)
        while ran.isEmpty, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        #expect(ran == ["kept"])
        kept.cancel()
    }
}
