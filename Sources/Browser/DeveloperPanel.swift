import AppKit
import Interface
import Profile

/// Where the page and the developer panel go inside the room the window's chrome leaves for the
/// page, as a pure function of that room. Rectangles have their origin at its top left.
///
/// The panel takes its room from the page alone. It sits under the page or at its trailing side,
/// so it is always inside the bookmarks: above a bookmarks bar at the bottom, and with the page
/// between it and a bookmarks panel at the leading side.
struct DeveloperPanelLayout: Equatable {
    typealias Dock = Settings.DeveloperPanelDock

    static let defaultHeight: CGFloat = 400
    static let defaultWidth: CGFloat = 480
    /// The least the panel may be set to.
    static let minimumHeight: CGFloat = 140
    static let minimumWidth: CGFloat = 320
    /// What the page keeps while the panel is dragged larger.
    static let minimumPage = CGSize(width: 240, height: 120)

    var page: CGRect
    var panel: CGRect?

    static func defaultSize(_ dock: Dock) -> CGFloat { dock == .bottom ? defaultHeight : defaultWidth }
    static func minimumSize(_ dock: Dock) -> CGFloat { dock == .bottom ? minimumHeight : minimumWidth }

    /// The panel's height or width for the one the profile stores: its default for a value that is
    /// no size, and never under its minimum.
    static func size(for stored: Double, dock: Dock) -> CGFloat {
        guard stored.isFinite else { return defaultSize(dock) }
        return max(CGFloat(stored), minimumSize(dock))
    }

    /// The size the panel is shown at in a room `extent` long on the panel's axis: what is asked
    /// for, less when the page would fall under its minimum, and never under the panel's own
    /// minimum or over the room there is.
    static func fitted(_ size: CGFloat, dock: Dock, extent: CGFloat) -> CGFloat {
        let keep = dock == .bottom ? minimumPage.height : minimumPage.width
        let most = max(minimumSize(dock), extent - keep)
        return min(max(minimumSize(dock), min(size, most)), max(0, extent))
    }

    /// - Parameter dock: Nil while the panel is closed; the page then takes everything.
    static func frames(in bounds: CGSize, dock: Dock?, size: CGFloat) -> DeveloperPanelLayout {
        let all = CGRect(origin: .zero, size: bounds)
        switch dock {
        case nil:
            return DeveloperPanelLayout(page: all, panel: nil)
        case .bottom:
            let height = fitted(size, dock: .bottom, extent: bounds.height)
            return DeveloperPanelLayout(
                page: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - height),
                panel: CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
            )
        case .side:
            let width = fitted(size, dock: .side, extent: bounds.width)
            return DeveloperPanelLayout(
                page: CGRect(x: 0, y: 0, width: bounds.width - width, height: bounds.height),
                panel: CGRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
            )
        }
    }
}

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

/// The developer panel: a bar with the tool tabs and the panel's own buttons, and under it the
/// tool in front. The Network tab is dimmed while the page in front makes no requests; the tabs
/// that are not built yet are dimmed and say so.
@MainActor
final class DeveloperPanelView: NSView {
    static let barHeight: CGFloat = 36
    static let barPadding = Space.x8
    static let buttonSide = Height.segment
    static let buttonGap = Space.x4
    static let tools = ["Console", "Network", "Elements"]

    static func laterHelp(_ tool: String) -> String { "\(tool) comes in a later version" }
    static let noRequestsHelp = "This page makes no requests"

    /// The tools that are built, by their place among the tabs.
    enum Tool: Int {
        case console, network

        var title: String { self == .console ? "Console" : "Network" }
    }

    let console: ConsoleToolView
    let network: NetworkToolView
    let tools = PillBar(
        DeveloperPanelView.tools.enumerated().map { index, tool in
            PillOption(
                tool,
                isEnabled: index == 0,
                help: index == 0 ? nil : DeveloperPanelView.laterHelp(tool)
            )
        },
        label: "Developer tools"
    )
    let clear = IconButton(.clear, label: "Clear Console", size: .field, shortcut: "⌘K")
    let dockToggle = IconButton(.dockSide, label: "Dock at the Side", size: .field)
    let close = IconButton(.close, label: "Close Developer Panel", size: .field, shortcut: "⌥⌘J")
    let resizer = DeveloperPanelResizer()
    private let bar = PaletteFill { $0.window }
    private let barRule = PaletteFill { $0.border }
    private let edge = PaletteFill { $0.border }

    var dock = DeveloperPanelLayout.Dock.bottom {
        didSet {
            guard dock != oldValue else { return }
            describeDock()
            needsLayout = true
        }
    }

    /// The tool in front. The Clear button empties it.
    var tool = Tool.console {
        didSet {
            guard tool != oldValue else { return }
            describeTool()
        }
    }

    /// Whether the Network tab can be chosen: the page in front is one that makes requests.
    var networkIsAvailable = false {
        didSet {
            guard networkIsAvailable != oldValue else { return }
            tools.options[Tool.network.rawValue] = PillOption(
                Tool.network.title,
                isEnabled: networkIsAvailable,
                help: networkIsAvailable ? nil : Self.noRequestsHelp
            )
        }
    }

    /// Called for ⌘K while the keyboard is in the panel.
    var onClear: () -> Void = {}

    init(model: ConsoleModel, network: NetworkToolView) {
        console = ConsoleToolView(model: model)
        self.network = network
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("developer-panel")
        tools.setAccessibilityIdentifier("developer-tools")
        clear.setAccessibilityIdentifier("developer-panel-clear")
        dockToggle.setAccessibilityIdentifier("developer-panel-dock")
        close.setAccessibilityIdentifier("developer-panel-close")
        tools.options[Tool.network.rawValue].help = Self.noRequestsHelp
        for view in [bar, barRule, tools, clear, dockToggle, close, console, network, edge, resizer]
            as [NSView]
        {
            addSubview(view)
        }
        describeDock()
        describeTool()
    }

    private func describeTool() {
        tools.selectedIndex = tool.rawValue
        clear.label = "Clear \(tool.title)"
        console.isHidden = tool != .console
        network.isHidden = tool != .network
        needsLayout = true
    }

    required init?(coder: NSCoder) { nil }

    private func describeDock() {
        // The button shows where the panel would go.
        dockToggle.icon = dock == .bottom ? .dockSide : .dockBottom
        dockToggle.label = dock == .bottom ? "Dock at the Side" : "Dock at the Bottom"
        resizer.dock = dock
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = interfaceTheme.palette.page.cgColor }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    // A press on the bar's empty space stays here: passed on, it would drag the window.
    override func mouseDown(with event: NSEvent) {}

    override func layout() {
        super.layout()
        // The inner edge is a rule of its own: along the top at the bottom, at the leading side otherwise.
        let content: NSRect
        if dock == .bottom {
            edge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
            content = NSRect(x: 0, y: 1, width: bounds.width, height: max(0, bounds.height - 1))
            resizer.frame = NSRect(x: 0, y: 0, width: bounds.width, height: DeveloperPanelResizer.thickness)
        } else {
            edge.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
            content = NSRect(x: 1, y: 0, width: max(0, bounds.width - 1), height: bounds.height)
            resizer.frame = NSRect(x: 0, y: 0, width: DeveloperPanelResizer.thickness, height: bounds.height)
        }
        bar.frame = NSRect(x: content.minX, y: content.minY, width: content.width, height: Self.barHeight)
        barRule.frame = NSRect(x: content.minX, y: bar.frame.maxY - 1, width: content.width, height: 1)
        let pills = tools.intrinsicContentSize
        tools.frame = NSRect(
            x: content.minX + Self.barPadding,
            y: bar.frame.minY + ((Self.barHeight - pills.height) / 2).rounded(),
            width: pills.width,
            height: pills.height
        )
        var end = content.maxX - Self.barPadding
        for button in [close, dockToggle, clear] {
            button.frame = NSRect(
                x: end - Self.buttonSide,
                y: bar.frame.minY + ((Self.barHeight - Self.buttonSide) / 2).rounded(),
                width: Self.buttonSide,
                height: Self.buttonSide
            )
            end -= Self.buttonSide + Self.buttonGap
        }
        let under = NSRect(
            x: content.minX,
            y: bar.frame.maxY,
            width: content.width,
            height: max(0, content.maxY - bar.frame.maxY)
        )
        console.frame = under
        network.frame = under
    }

    /// ⌘K empties the tool in front while the keyboard is in the panel, and is left alone otherwise.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.charactersIgnoringModifiers == "k", hasKeyboard {
            onClear()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Whether the window's first responder is in the panel.
    var hasKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: self)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Developer panel" }
    override func isAccessibilityEnabled() -> Bool { true }

    override func accessibilityChildren() -> [Any]? {
        [tools, clear, dockToggle, close] + (tool == .console ? console.parts : [network]) + [resizer]
    }
}

/// The developer panel of one window: it follows the console of the tab in front, keeps the
/// toolbar button's counts, and shows the panel where the profile says.
@MainActor
final class DeveloperPanelController {
    let model = ConsoleModel()
    let network = NetworkToolController()
    let view: DeveloperPanelView
    /// The tool the user chose. The Console shows in its place while a page makes no requests.
    private var chosenTool = DeveloperPanelView.Tool.console
    /// The window's content, which gives the panel its place beside the page.
    weak var chrome: ChromeView? {
        didSet { apply(profile.settings.value) }
    }
    private weak var window: BrowserWindow?
    private let profile: UserProfile
    private let button: CountButton
    private var observation: Profile.Observation?
    private(set) var isOpen = false
    private(set) var dock = DeveloperPanelLayout.Dock.bottom

    init(window: BrowserWindow, button: CountButton) {
        self.window = window
        self.button = button
        profile = window.profile
        view = DeveloperPanelView(model: model, network: network.view)
        button.target = window
        view.tools.onChange = { [weak self] index in self?.choose(DeveloperPanelView.Tool(rawValue: index)) }
        network.view.onReloadPage = { [weak window] in window?.reload(nil) }
        view.clear.onPress = { [weak self] in self?.clear() }
        view.onClear = { [weak self] in self?.clear() }
        view.dockToggle.onPress = { [weak self] in self?.toggleDock() }
        view.close.onPress = { [weak self] in self?.toggle() }
        view.resizer.size = { [weak self] in self?.shownSize ?? 0 }
        view.resizer.onResize = { [weak self] size in self?.resize(to: size) }
        view.resizer.onCommit = { [weak self] in self?.keepSize() }
        model.onChange = { [weak self] in self?.rowsChanged() }
        apply(profile.settings.value)
        observation = profile.settings.observe { [weak self] _, settings in self?.apply(settings) }
        rowsChanged()
    }

    /// Follow the console of the tab in front, or none when there is no tab.
    func follow(_ tab: BrowserTab?) {
        model.attach(tab?.console)
        followNetwork(of: tab)
    }

    /// Follow the requests of the tab in front. A page the shell draws has none, and the Console
    /// then stands in for the Network tool until a page that makes requests is in front again.
    func followNetwork(of tab: BrowserTab?) {
        network.follow(tab)
        showTool()
    }

    private func choose(_ tool: DeveloperPanelView.Tool?) {
        guard let tool else { return }
        chosenTool = tool
        showTool()
    }

    private func showTool() {
        view.networkIsAvailable = network.isAvailable
        view.tool = chosenTool == .network && !network.isAvailable ? .console : chosenTool
        network.isShowing = isOpen && view.tool == .network
    }

    /// Stop listening to the feed and the profile. The window calls this as it closes.
    func close() {
        observation?.cancel()
        observation = nil
        model.attach(nil)
        network.close()
    }

    private func apply(_ settings: Settings) {
        let wasOpen = isOpen
        isOpen = settings.developerPanelIsOpen
        dock = settings.developerPanelDock
        if wasOpen, !isOpen, view.hasKeyboard { view.window?.makeFirstResponder(nil) }
        view.dock = dock
        chrome?.developerSize = DeveloperPanelLayout.size(
            for: dock == .bottom ? settings.developerPanelHeight : settings.developerPanelWidth,
            dock: dock
        )
        chrome?.developerDock = isOpen ? dock : nil
        chrome?.layoutSubtreeIfNeeded()
        button.isOn = isOpen
        // Requests are recorded only while the panel is open.
        if wasOpen, !isOpen { network.stopRecording() }
        showTool()
    }

    /// The size the panel is shown at now.
    var shownSize: CGFloat {
        guard let frame = chrome?.developerArrangement?.panel else { return 0 }
        return dock == .bottom ? frame.height : frame.width
    }

    private func rowsChanged() {
        view.console.reload()
        let counts = ConsoleModel.counts(of: model.rows)
        button.errors = counts.errors
        button.warnings = counts.warnings
        button.label = Self.buttonLabel(errors: counts.errors, warnings: counts.warnings)
    }

    static func buttonLabel(errors: Int, warnings: Int) -> String {
        func count(_ number: Int, _ noun: String) -> String? {
            number > 0 ? "\(number) \(noun)\(number == 1 ? "" : "s")" : nil
        }
        return (["Developer panel"] + [count(errors, "error"), count(warnings, "warning")].compactMap { $0 })
            .joined(separator: ", ")
    }

    // MARK: Actions

    /// Open the panel, or close it. The change goes to the profile, so every window follows it.
    func toggle() {
        let opens = !isOpen
        profile.settings.update { $0.developerPanelIsOpen = opens }
        guard opens else { return }
        if view.tool == .network { network.view.focus() } else { view.console.focus() }
    }

    func toggleDock() {
        let next: DeveloperPanelLayout.Dock = dock == .bottom ? .side : .bottom
        profile.settings.update { $0.developerPanelDock = next }
    }

    /// Empty the tool in front.
    func clear() {
        if view.tool == .network { network.clear() } else { model.clear() }
    }

    /// Show the panel at a size while its edge is dragged. The size is kept when the drag ends.
    func resize(to size: CGFloat) {
        chrome?.developerSize = max(size, DeveloperPanelLayout.minimumSize(dock))
        chrome?.layoutSubtreeIfNeeded()
    }

    /// Store the size the panel is shown at, which is the size asked for fitted to the window.
    func keepSize() {
        let size = Double(shownSize)
        guard isOpen, size > 0 else { return }
        let dock = dock
        profile.settings.update {
            if dock == .bottom { $0.developerPanelHeight = size } else { $0.developerPanelWidth = size }
        }
    }

    /// The state of the panel's menu items. Nil for an item that is not the panel's.
    func validate(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(BrowserWindow.toggleConsole(_:)):
            item.title = isOpen ? "Hide Console" : "Show Console"
            return true
        case #selector(BrowserWindow.toggleConsoleDock(_:)):
            item.title = dock == .bottom ? "Dock Console at the Side" : "Dock Console at the Bottom"
            return true
        case #selector(BrowserWindow.clearConsole(_:)):
            return model.feed != nil
        default:
            return nil
        }
    }
}

extension BrowserWindow {
    static let developerCommands = [
        MenuCommand(
            menu: .view,
            title: "Show Console",
            action: #selector(toggleConsole(_:)),
            key: "j",
            modifiers: [.command, .option]
        ),
        MenuCommand(menu: .view, title: "Dock Console at the Side", action: #selector(toggleConsoleDock(_:))),
        // ⌘K is the panel's own key while the keyboard is in it, so the menu item carries none.
        MenuCommand(menu: .view, title: "Clear Console", action: #selector(clearConsole(_:))),
    ]

    @objc func toggleConsole(_ sender: Any?) { developer.toggle() }
    @objc func toggleConsoleDock(_ sender: Any?) { developer.toggleDock() }
    @objc func clearConsole(_ sender: Any?) { developer.model.clear() }
}
