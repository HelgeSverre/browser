import AppKit
import Interface
import Profile

struct NavigationItemState: Hashable {
    var isSelected = false
    var isHovered = false
    var isPressed = false
    /// The navigation has keyboard focus; only the selected item shows it.
    var isFocused = false
}

struct NavigationItemAppearance: Hashable {
    let fill, ink: RGBA
    let text: TextStyle
    let glow: RGBA?
}

enum NavigationItemStyle {
    static let height = Height.control
    static let gap = Space.x2
    static let padding = Space.x10
    static let radius = Radius.control
    static let icon: CGFloat = 16
    fileprivate static let iconGap = Space.x10

    /// The shown section is a filled row in the text colour; the others are quieter until pressed.
    static func resolve(_ state: NavigationItemState, _ theme: Theme) -> NavigationItemAppearance {
        let palette = theme.palette
        let glow = state.isFocused && state.isSelected ? palette.glow : nil
        if state.isSelected || state.isPressed {
            return NavigationItemAppearance(
                fill: palette.hover,
                ink: palette.text,
                text: state.isSelected ? .bodyStrong : .body,
                glow: glow
            )
        }
        return NavigationItemAppearance(
            fill: .clear,
            ink: state.isHovered ? palette.text : palette.text2,
            text: .body,
            glow: glow
        )
    }
}

/// One section in the settings navigation: its mark and name on a rounded row that is filled while the
/// section is shown.
@MainActor
final class NavigationItem: NSView, ThemeFollowing {
    let section: InternalPage.SettingsSection
    var state = NavigationItemState() {
        didSet { if state != oldValue { needsDisplay = true } }
    }
    var onPress: () -> Void = {}

    private let icon: IconView
    private let label: Label
    private let glow = NSView()
    private var tracking: NSTrackingArea?

    init(_ section: InternalPage.SettingsSection) {
        self.section = section
        icon = IconView(section.icon, side: NavigationItemStyle.icon)
        label = Label(section.title, style: .body)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        glow.wantsLayer = true
        glow.isHidden = true
        glow.setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        addSubview(glow)
        addSubview(icon)
        addSubview(label)
        setAccessibilityIdentifier("settings-nav-" + section.rawValue)
    }

    required init?(coder: NSCoder) { nil }

    // The focus glow lies outside the row. AppKit clips a layer-backed view here and ignores the setter.
    override var clipsToBounds: Bool {
        get { false }
        set {}
    }

    /// The width that shows the whole name in the selected weight, so selecting an item moves nothing.
    var fittingWidth: CGFloat {
        let style = NavigationItemStyle.self
        let name = NSAttributedString(string: section.title, attributes: [.font: TextStyle.bodyStrong.font])
        return 2 * style.padding + style.icon + style.iconGap + ceil(name.size().width)
    }

    override func layout() {
        super.layout()
        let style = NavigationItemStyle.self
        icon.frame = NSRect(
            x: style.padding,
            y: ((bounds.height - style.icon) / 2).rounded(),
            width: style.icon,
            height: style.icon
        )
        let textX = icon.frame.maxX + style.iconGap
        label.place(textX: textX, width: bounds.width - textX - style.padding, parentHeight: bounds.height)
        glow.frame = bounds.insetBy(dx: -focusGlowWidth, dy: -focusGlowWidth)
    }

    // MARK: Look

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { apply(NavigationItemStyle.resolve(state, interfaceTheme)) }

    /// What the latest `apply` drew.
    private(set) var applied: NavigationItemAppearance?

    func apply(_ appearance: NavigationItemAppearance) {
        let style = NavigationItemStyle.self
        applied = appearance
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = style.radius
        label.style = appearance.text
        label.ink = appearance.ink
        icon.ink = appearance.ink
        glow.isHidden = appearance.glow == nil
        glow.layer?.cornerRadius = style.radius + focusGlowWidth
        glow.layer?.borderWidth = focusGlowWidth
        glow.layer?.borderColor = appearance.glow?.cgColor
    }

    func themeDidChange() { needsDisplay = true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Pointer

    /// The whole row takes the pointer, its name and mark included.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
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

    override func mouseEntered(with event: NSEvent) { state.isHovered = true }
    override func mouseExited(with event: NSEvent) { state.isHovered = false }
    override func mouseDown(with event: NSEvent) { state.isPressed = true }

    override func mouseDragged(with event: NSEvent) {
        state.isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard state.isPressed else { return }
        state.isPressed = false
        onPress()
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { section.title }
    override func accessibilityValue() -> Any? { state.isSelected ? 1 : 0 }
    override func isAccessibilitySelected() -> Bool { state.isSelected }
    /// A plain view would read as disabled, and every section can be chosen.
    override func isAccessibilityEnabled() -> Bool { true }
    /// The name is the item's label, not a child of its own.
    override func accessibilityChildren() -> [Any]? { [] }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
}
