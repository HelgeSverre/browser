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
    /// The icon of a device in use, and the dot of a request that waits.
    public let capture, waiting: RGBA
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
    /// The icon of a device in use, drawn heavier than a toolbar's to stay clear at this size.
    public static let capture: CGFloat = 14
    public static let captureLineWidth: CGFloat = 2
    /// The dot of a request that waits, and the room after it.
    public static let waiting: CGFloat = 8
    public static let waitingTrailing: CGFloat = 3
    public static let text = TextStyle.compact
    /// The title of the selected half of an item that holds two pages.
    public static let segmentText = TextStyle.compactStrong
    public static let segmentRadius = Radius.mini
    public static let segmentPadding = Space.x6

    public static func resolve(_ state: TabItemState, _ theme: Theme) -> TabItemAppearance {
        let palette = theme.palette
        let hovered = !state.interaction.isDisjoint(with: [.hovered, .pressed])
        if state.isSelected {
            return TabItemAppearance(
                fill: palette.surface,
                ink: state.isWindowActive ? palette.text : palette.text2,
                outline: palette.border,
                showsClose: true,
                closeFill: state.closeHovered ? palette.hover : .clear,
                capture: palette.danger,
                waiting: palette.accent
            )
        }
        if hovered {
            return TabItemAppearance(
                fill: palette.hover,
                ink: palette.text,
                outline: nil,
                showsClose: true,
                closeFill: state.closeHovered ? palette.border : .clear,
                capture: palette.danger,
                waiting: palette.accent
            )
        }
        return TabItemAppearance(
            fill: .clear,
            ink: palette.text2,
            outline: nil,
            showsClose: false,
            closeFill: .clear,
            capture: palette.danger,
            waiting: palette.accent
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
        didSet {
            needsDisplay = true
            if isSegment { update() }
        }
    }

    /// False while the item's window is not the main window. Only the selected item looks different.
    public var isWindowActive = true {
        didSet { if isWindowActive != oldValue { needsDisplay = true } }
    }

    /// A pinned item shows only its leading mark and cannot be closed from the item.
    public var isPinned = false {
        didSet { update() }
    }

    /// A segment is one half of an item that holds two pages. It has no close mark of its own and
    /// a smaller corner, and its selected state has no ring: the item around it draws that.
    public var isSegment = false {
        didSet { if isSegment != oldValue { update() } }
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

    /// Shows a mark after the title while the page uses a device or waits for an answer. An item
    /// that shows only its leading mark shows a device in its place, and the dot on its corner.
    public var indicator = TabIndicator.none {
        didSet {
            guard indicator != oldValue else { return }
            mark.indicator = indicator
            update()
        }
    }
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
    private let mark = IndicatorMark()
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
        for view in [slot, label, audio, mark, closeBacking] { addSubview(view) }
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
        label.style = isSegment && isSelected ? TabItemStyle.segmentText : TabItemStyle.text
        slot.leading = leading
        slot.isLoading = isLoading
        slot.spinner?.progress = progress
        audio.isHidden = !showsAudio
        mark.isHidden = indicator == .none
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
        if indicator != .none { width += TabItemStyle.gap + markWidth }
        width += TabItemStyle.closeGap + TabItemStyle.close + TabItemStyle.trailingPadding
        return NSSize(width: min(width, TabItemStyle.maxWidth), height: TabItemStyle.height)
    }

    /// The room the indicator takes after the title: the dot keeps a little space after it.
    private var markWidth: CGFloat {
        switch indicator {
        case .none: 0
        case .waiting: TabItemStyle.waiting + TabItemStyle.waitingTrailing
        case .capture: TabItemStyle.capture
        }
    }

    /// Whether the indicator stands in place of the leading mark, in an item that shows only that.
    private var captureReplacesMark: Bool {
        guard isPinned, case .capture = indicator else { return false }
        return true
    }

    public override func layout() {
        super.layout()
        var titleRoom: CGFloat = 0
        defer {
            titleTooltip = !title.isEmpty && (isPinned || label.textWidth > titleRoom) ? title : nil
            refreshTooltip()
        }
        let slotY = ((bounds.height - slot.side) / 2).rounded()
        slot.isHidden = !slot.isOccupied || (isPinned && (showsAudio || captureReplacesMark))
        label.isHidden = isPinned
        audio.isHidden = !showsAudio || captureReplacesMark
        if isPinned {
            slot.frame = NSRect(
                x: ((bounds.width - slot.side) / 2).rounded(),
                y: slotY,
                width: slot.side,
                height: slot.side
            )
            closeBacking.frame = .zero
            audio.frame = slot.frame
            switch indicator {
            case .none: mark.frame = .zero
            case .capture:
                // A device in use matters more than the page's mark or its sound.
                mark.frame = NSRect(
                    x: ((bounds.width - TabItemStyle.capture) / 2).rounded(),
                    y: ((bounds.height - TabItemStyle.capture) / 2).rounded(),
                    width: TabItemStyle.capture,
                    height: TabItemStyle.capture
                )
            case .waiting:
                // The dot sits on the upper trailing corner of the mark.
                mark.frame = NSRect(
                    x: slot.frame.maxX - TabItemStyle.waiting / 2,
                    y: slot.frame.maxY - TabItemStyle.waiting / 2,
                    width: TabItemStyle.waiting,
                    height: TabItemStyle.waiting
                )
            }
            return
        }
        let leadingPadding = isSegment ? TabItemStyle.segmentPadding : TabItemStyle.leadingPadding
        slot.frame = NSRect(x: leadingPadding, y: slotY, width: slot.side, height: slot.side)
        closeBacking.frame = isSegment ? .zero : closeRect
        closeGlyph.frame = closeBacking.bounds
        var textX = leadingPadding
        if slot.isOccupied {
            textX += TabItemStyle.leading + (isSegment ? TabItemStyle.segmentPadding : TabItemStyle.gap)
        }
        var textEnd =
            isSegment ? bounds.width - TabItemStyle.segmentPadding : closeRect.minX - TabItemStyle.closeGap
        if indicator != .none {
            // The indicator keeps its place before the close mark, whatever the title's length.
            let side = mark.side
            let markX = max(textX, textEnd - markWidth)
            mark.frame = NSRect(
                x: markX,
                y: ((bounds.height - side) / 2).rounded(),
                width: side,
                height: side
            )
            textEnd = markX - TabItemStyle.gap
        }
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
        layer?.cornerRadius = isSegment ? TabItemStyle.segmentRadius : TabItemStyle.radius
        layer?.borderWidth = appearance.outline == nil || isSegment ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        label.ink = appearance.ink
        slot.ink = appearance.ink
        closeGlyph.ink = appearance.ink
        closeBacking.isHidden = isPinned || isSegment || !appearance.showsClose
        closeBacking.layer?.backgroundColor = appearance.closeFill.cgColor
        mark.ink = indicator == .waiting ? appearance.waiting : appearance.capture
    }

    // MARK: Pointer

    public override var trackingOptions: NSTrackingArea.Options { [.mouseMoved] }

    private func isOverClose(_ event: NSEvent) -> Bool {
        !closeBacking.isHidden && closeRect.contains(convert(event.locationInWindow, from: nil))
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        pointerInWindow = event.locationInWindow
        refreshTooltip()
    }

    public override func mouseMoved(with event: NSEvent) {
        closeHovered = isOverClose(event)
        pointerInWindow = event.locationInWindow
        refreshTooltip()
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        closeHovered = false
        pointerInWindow = nil
        refreshTooltip()
    }

    // MARK: Tooltip

    /// The tooltip the title shows in. Items share the kit's one with every control.
    var tooltip = Tooltip.shared

    /// The title while the item cuts it off or shows only its mark.
    private var titleTooltip: String?

    /// Over the indicator the tooltip says what it means; elsewhere it shows a title that is cut off.
    var tooltipText: String? { isPointerOnIndicator ? indicator.label : titleTooltip }
    var tooltipShortcut: String? { nil }

    private var pointerInWindow: NSPoint?
    private var offeredTooltip: String?

    /// A resize or a new audio mark can put a control under a resting pointer.
    private var isPointerOnTitle: Bool {
        guard let pointerInWindow else { return false }
        let point = convert(pointerInWindow, from: nil)
        return visibleRect.contains(point)
            && (isPinned || isSegment || !closeRect.contains(point))
            && !(!audio.isHidden && audio.frame.contains(point))
    }

    private var isPointerOnIndicator: Bool {
        guard let pointerInWindow, indicator != .none else { return false }
        // The mark is small, so a few points around it count.
        return mark.frame.insetBy(dx: -3, dy: -3).contains(convert(pointerInWindow, from: nil))
    }

    /// Only a new offer starts the delay. A title change updates an existing tooltip without
    /// bringing back one dismissed by a press, scrolling or a window losing focus.
    private func refreshTooltip() {
        let onTitle = isPointerOnTitle
        let text = onTitle ? tooltipText : nil
        guard text != offeredTooltip else { return }
        let wasOffering = offeredTooltip != nil
        offeredTooltip = text
        if !wasOffering {
            tooltip.pointerEntered(self)
        } else if !onTitle {
            tooltip.pointerExited(self)
        } else {
            tooltip.contentChanged(of: self)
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
        pointerInWindow = nil
        offeredTooltip = nil
        tooltip.controlLeft(self)
    }

    public override func pressed(at point: NSPoint) {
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
    public override func isAccessibilitySelected() -> Bool { isSelected }

    public override func accessibilityChildren() -> [Any]? {
        var children: [NSView] = []
        if let spinner = slot.spinner, !(isPinned && (showsAudio || captureReplacesMark)) {
            spinner.automationIdentifier = automationIdentifier(suffix: "progress")
            children.append(spinner)
        }
        if showsAudio, !captureReplacesMark {
            audio.automationIdentifier = automationIdentifier(suffix: "audio")
            children.append(audio)
        }
        if let suffix = indicator.identifierSuffix {
            mark.automationIdentifier = automationIdentifier(suffix: suffix)
            children.append(mark)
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

    /// The mark after the title: the icon of a device in use, or the dot of a request that waits.
    /// It is an image with a name of its own, so assistive technology reads it with the item.
    private final class IndicatorMark: NSView {
        var indicator = TabIndicator.none {
            didSet {
                if case .capture(let icon, _) = indicator { glyph.icon = icon }
                glyph.isHidden = indicator == .waiting
                needsLayout = true
            }
        }

        var ink: RGBA? {
            didSet {
                glyph.ink = ink
                layer?.backgroundColor = indicator == .waiting ? ink?.cgColor : nil
            }
        }

        private let glyph = IconView(.camera, side: TabItemStyle.capture)

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            glyph.lineWidth = TabItemStyle.captureLineWidth
            addSubview(glyph)
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        var side: CGFloat { indicator == .waiting ? TabItemStyle.waiting : TabItemStyle.capture }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            glyph.frame = bounds
            layer?.cornerRadius = indicator == .waiting ? bounds.height / 2 : 0
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .image }
        override func accessibilityLabel() -> String? { indicator.label }
        override func accessibilityChildren() -> [Any]? { [] }
    }
}
