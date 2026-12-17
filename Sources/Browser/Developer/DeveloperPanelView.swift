import AppKit
import Interface
import Profile

/// The developer panel: a bar with the tool tabs and the panel's own buttons, and under it the
/// tool in front. The Network tab is dimmed while the page in front makes no requests; the tabs
/// that are not built yet are dimmed and say so.
@MainActor
final class DeveloperPanelView: NSView {
    static let barHeight: CGFloat = 36
    static let barPadding = Space.x8
    static let buttonSide = Height.segment
    private static let buttonGap = Space.x4
    static let tools = ["Console", "Network", "Elements"]

    private static func laterHelp(_ tool: String) -> String { "\(tool) comes in a later version" }
    private static let noRequestsHelp = "This page makes no requests"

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

    // A part that is not an element itself, such as a field's frame, gives way to what it holds.
    override func accessibilityChildren() -> [Any]? {
        let shown: [NSView] = tool == .console ? console.parts : [network]
        return NSAccessibility.unignoredChildren(from: [tools, clear, dockToggle, close] + shown + [resizer])
    }
}
