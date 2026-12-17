import AppKit

public struct TabItemState: Hashable, Sendable {
    public var isSelected: Bool
    public var interaction: InteractionOverride
    /// Whether the pointer is over the close mark.
    public var closeHovered: Bool
    /// Whether the item's window is the one the user is working in. The selected item of any other
    /// window has the quieter ink of an item at rest.
    public var isWindowActive: Bool

    public init(
        isSelected: Bool = false,
        interaction: InteractionOverride = [],
        closeHovered: Bool = false,
        isWindowActive: Bool = true
    ) {
        self.isSelected = isSelected
        self.interaction = interaction
        self.closeHovered = closeHovered
        self.isWindowActive = isWindowActive
    }
}

public struct TabItemAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA?
    /// The close mark shows on the selected item and under the pointer.
    public let showsClose: Bool
    public let closeFill: RGBA
}

public enum TabItemStyle {
    public static let height = Height.row
    public static let maxWidth: CGFloat = 184
    public static let pinnedWidth: CGFloat = 34
    public static let radius = Radius.tab
    public static let leadingPadding = Space.x8
    public static let trailingPadding = Space.x6
    /// Between the leading mark, the title and the audio mark.
    public static let gap = Space.x8
    /// Between the title area and the close mark.
    public static let closeGap = Space.x4
    public static let leading: CGFloat = 16
    public static let audio: CGFloat = 14
    public static let close = Height.mini
    public static let closeIcon: CGFloat = 12
    public static let text = TextStyle.compact

    public static func resolve(_ state: TabItemState, _ theme: Theme) -> TabItemAppearance {
        let palette = theme.palette
        let hovered = !state.interaction.isDisjoint(with: [.hovered, .pressed])
        if state.isSelected {
            return TabItemAppearance(
                fill: palette.surface,
                ink: state.isWindowActive ? palette.text : palette.text2,
                outline: palette.border,
                showsClose: true,
                closeFill: state.closeHovered ? palette.hover : .clear
            )
        }
        if hovered {
            return TabItemAppearance(
                fill: palette.hover,
                ink: palette.text,
                outline: nil,
                showsClose: true,
                closeFill: state.closeHovered ? palette.border : .clear
            )
        }
        return TabItemAppearance(
            fill: .clear,
            ink: palette.text2,
            outline: nil,
            showsClose: false,
            closeFill: .clear
        )
    }
}

/// One item of a strip: a leading mark, a title, and a close mark while selected or under the pointer.
/// The kit tooltip shows the title while the item cuts it off or shows only its mark.
public final class TabItem: InteractiveView, TooltipOwner {
    public var title: String {
        didSet { update() }
    }

    public var leading: Leading {
        didSet { update() }
    }

    public var isSelected = false {
        didSet { needsDisplay = true }
    }

    /// False while the item's window is not the main window. Only the selected item looks different.
    public var isWindowActive = true {
        didSet { if isWindowActive != oldValue { needsDisplay = true } }
    }

    /// A pinned item shows only its leading mark and cannot be closed from the item.
    public var isPinned = false {
        didSet { update() }
    }

    /// Shows a spinner in place of the leading mark.
    public var isLoading = false {
        didSet { update() }
    }
    public var progress: Double? {
        didSet { slot.spinner?.progress = progress }
    }

    /// Shows the audio mark after the title.
    public var isAudible = false {
        didSet { if oldValue != isAudible { update() } }
    }

    public var isMuted = false {
        didSet {
            guard oldValue != isMuted else { return }
            audio.isOn = isMuted
            audio.icon = isMuted ? .muted : .audio
            audio.label = isMuted ? "Unmute Tab" : "Mute Tab"
            update()
        }
    }

    private var showsAudio: Bool { isAudible || isMuted }
    public var onToggleMute: (() -> Void)? {
        didSet { audio.onPress = onToggleMute }
    }

    public var onSelect: (() -> Void)?
    public var onClose: (() -> Void)?
    /// Opens the item's menu for assistive technology, which has no pointer to right-click with.
    public var onShowMenu: (() -> Void)?

    private let label = Label(style: TabItemStyle.text)
    private let slot = LeadingSlot(side: TabItemStyle.leading, tile: .regular)
    private let audio = IconButton(.audio, label: "Mute Tab", size: .small)
    private let closeBacking = NSView()
    private let closeGlyph = IconView(.close, side: TabItemStyle.closeIcon)
    private var closeHovered = false {
        didSet { if closeHovered != oldValue { needsDisplay = true } }
    }

    public init(_ title: String, leading: Leading = .none) {
        self.title = title
        self.leading = leading
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        closeBacking.wantsLayer = true
        closeBacking.layer?.cornerRadius = Radius.mini
        closeBacking.addSubview(closeGlyph)
        for view in [slot, label, audio, closeBacking] { addSubview(view) }
        update()
    }

    public var state: TabItemState {
        TabItemState(
            isSelected: isSelected,
            interaction: interaction,
            closeHovered: closeHovered,
            isWindowActive: isWindowActive
        )
    }

    private func update() {
        label.text = title
        slot.leading = leading
        slot.isLoading = isLoading
        slot.spinner?.progress = progress
        audio.isHidden = !showsAudio
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private var closeRect: NSRect {
        NSRect(
            x: bounds.width - TabItemStyle.trailingPadding - TabItemStyle.close,
            y: ((bounds.height - TabItemStyle.close) / 2).rounded(),
            width: TabItemStyle.close,
            height: TabItemStyle.close
        )
    }

    /// The natural width: the whole title up to the widest an item may be. Room for the close mark is
    /// always kept, so the title does not move when the mark appears.
    public override var intrinsicContentSize: NSSize {
        if isPinned { return NSSize(width: TabItemStyle.pinnedWidth, height: TabItemStyle.height) }
        var width = TabItemStyle.leadingPadding + label.textWidth
        if slot.isOccupied { width += TabItemStyle.leading + TabItemStyle.gap }
        if showsAudio { width += TabItemStyle.gap + TabItemStyle.audio }
        width += TabItemStyle.closeGap + TabItemStyle.close + TabItemStyle.trailingPadding
        return NSSize(width: min(width, TabItemStyle.maxWidth), height: TabItemStyle.height)
    }

    public override func layout() {
        super.layout()
        defer { refreshTooltip() }
        titleRoom = 0
        let slotY = ((bounds.height - slot.side) / 2).rounded()
        slot.isHidden = !slot.isOccupied || (isPinned && showsAudio)
        label.isHidden = isPinned
        if isPinned {
            slot.frame = NSRect(
                x: ((bounds.width - slot.side) / 2).rounded(),
                y: slotY,
                width: slot.side,
                height: slot.side
            )
            closeBacking.frame = .zero
            audio.frame = slot.frame
            return
        }
        slot.frame = NSRect(x: TabItemStyle.leadingPadding, y: slotY, width: slot.side, height: slot.side)
        closeBacking.frame = closeRect
        closeGlyph.frame = closeBacking.bounds
        var textX = TabItemStyle.leadingPadding
        if slot.isOccupied { textX += TabItemStyle.leading + TabItemStyle.gap }
        var textEnd = closeRect.minX - TabItemStyle.closeGap
        if showsAudio {
            let audioX = max(
                textX,
                min(textX + label.textWidth + TabItemStyle.gap, textEnd - TabItemStyle.audio)
            )
            audio.frame = NSRect(
                x: audioX,
                y: ((bounds.height - TabItemStyle.audio) / 2).rounded(),
                width: TabItemStyle.audio,
                height: TabItemStyle.audio
            )
            textEnd = audioX - TabItemStyle.gap
        }
        titleRoom = max(0, textEnd - textX)
        label.place(textX: textX, width: titleRoom, parentHeight: bounds.height)
    }

    public override func refresh() { apply(TabItemStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: TabItemAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = TabItemStyle.radius
        layer?.borderWidth = appearance.outline == nil ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        label.ink = appearance.ink
        slot.ink = appearance.ink
        closeGlyph.ink = appearance.ink
        closeBacking.isHidden = isPinned || !appearance.showsClose
        closeBacking.layer?.backgroundColor = appearance.closeFill.cgColor
    }

    // MARK: Pointer

    override var trackingOptions: NSTrackingArea.Options { [.mouseMoved] }

    private func isOverClose(_ event: NSEvent) -> Bool {
        !closeBacking.isHidden && closeRect.contains(convert(event.locationInWindow, from: nil))
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        followTitle(event)
    }

    public override func mouseMoved(with event: NSEvent) {
        closeHovered = isOverClose(event)
        followTitle(event)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        closeHovered = false
        followTitle(nil)
    }

    // MARK: Tooltip

    /// The tooltip the title shows in. Items share the kit's one with every control.
    var tooltip = Tooltip.shared

    /// The width the title was given at the last layout.
    private var titleRoom: CGFloat = 0
    /// The tooltip text at the last layout, to notice when it changes.
    private var offeredTooltip: String?
    /// Whether the pointer rests on the item away from its close and audio marks.
    private var isPointerOnTitle = false

    var tooltipText: String? {
        guard !title.isEmpty, isPinned || label.textWidth > titleRoom else { return nil }
        return title
    }
    var tooltipShortcut: String? { nil }

    /// The close and audio marks are actions with looks of their own, so the title never covers them.
    private func followTitle(_ event: NSEvent?) {
        let onTitle =
            event.map { event in
                let point = convert(event.locationInWindow, from: nil)
                let onClose = !isPinned && closeRect.contains(point)
                return !onClose && !(showsAudio && audio.frame.contains(point))
            } ?? false
        guard onTitle != isPointerOnTitle else { return }
        isPointerOnTitle = onTitle
        if isPointerOnTitle {
            tooltip.pointerEntered(self)
        } else {
            tooltip.pointerExited(self)
        }
    }

    /// The title came to fit, stopped fitting or changed: the tooltip under the pointer follows.
    private func refreshTooltip() {
        let text = tooltipText
        guard text != offeredTooltip else { return }
        offeredTooltip = text
        if tooltip.owner === self {
            tooltip.contentChanged(of: self)
        } else if isPointerOnTitle {
            tooltip.pointerEntered(self)
        }
    }

    // An item that leaves its window or is hidden hears no exit, so its tooltip goes here.
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window { leaveTooltip() }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        leaveTooltip()
    }

    private func leaveTooltip() {
        isPointerOnTitle = false
        tooltip.controlLeft(self)
    }

    override func pressed(at point: NSPoint) {
        if !closeBacking.isHidden, closeRect.contains(point) {
            onClose?()
        } else {
            onSelect?()
        }
    }

    // MARK: Accessibility

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    public override func accessibilitySubrole() -> NSAccessibility.Subrole? { .tabButtonSubrole }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }

    public override func accessibilityChildren() -> [Any]? {
        var children: [NSView] = []
        if let spinner = slot.spinner, !(isPinned && showsAudio) {
            spinner.automationIdentifier = automationIdentifier(suffix: "progress")
            children.append(spinner)
        }
        if showsAudio {
            audio.automationIdentifier = automationIdentifier(suffix: "audio")
            children.append(audio)
        }
        return children
    }

    public override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }

    public override func accessibilityPerformShowMenu() -> Bool {
        guard let onShowMenu else { return false }
        onShowMenu()
        return true
    }

    /// Further actions for assistive technology, offered after Close: what the owner lets a user
    /// do to the item without a pointer, such as moving it.
    public var moreActions: [NSAccessibilityCustomAction] = []

    public override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = moreActions
        if !isPinned, onClose != nil {
            let close = NSAccessibilityCustomAction(name: "Close") { [weak self] in
                self?.onClose?()
                return true
            }
            actions.insert(close, at: 0)
        }
        return actions.isEmpty ? nil : actions
    }
}
