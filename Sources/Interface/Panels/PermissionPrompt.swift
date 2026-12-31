import AppKit

public struct PermissionPromptAppearance: Hashable, Sendable {
    /// The title, the paragraphs under it and the names of rows.
    public let title, detail, label: RGBA
    /// The heading above the site's answers, and the rule above that.
    public let heading, rule: RGBA
    /// The preview slot and a source row: their fill and ring, and the figure drawn in an empty slot.
    public let slotFill, slotRing, silhouette: RGBA
    /// The tile that stands for a shared window.
    public let thumbnailFill, thumbnailInk: RGBA
    /// The icon before a permission's name.
    public let permissionIcon: RGBA
}

public enum PermissionPromptStyle {
    /// The width of a prompt, and of one with device selectors.
    public static let width: CGFloat = 344
    public static let wideWidth: CGFloat = 368
    public static let padding = Space.x16
    /// Between the parts of the prompt.
    public static let gap = Space.x14
    /// Between the icon tile and the text beside it.
    public static let tileGap = Space.x12
    /// The title starts this far below the top of the tile.
    public static let titleInset: CGFloat = 1
    /// Between the title and each paragraph.
    public static let titleGap = Space.x4
    public static let title = TextStyle.subheading
    public static let detail = TextStyle.label

    /// The column of device names before the selectors.
    public static let deviceLabelWidth: CGFloat = 84
    /// Between a device's name and selector, and above its preview and level.
    public static let deviceGap = Space.x8
    public static let deviceLabel = TextStyle.label
    public static let previewRadius = Radius.control
    /// The preview's height as a part of its width.
    public static let previewAspect: CGFloat = 9.0 / 16
    public static let silhouette = NSSize(width: 120, height: 84)

    public static let sourcePadding = Space.x8
    public static let sourceRadius = Radius.menu
    public static let thumbnail = NSSize(width: 96, height: 60)
    public static let thumbnailRadius = Radius.item
    public static let thumbnailIcon: CGFloat = 22
    public static let thumbnailLineWidth: CGFloat = 1.5
    public static let sourceGap = Space.x12
    public static let sourceLineGap = Space.x2

    /// A row that states one thing: an icon, a name and, at the trailing edge, its value.
    public static let factRow: CGFloat = 22
    public static let factRowGap = Space.x4
    /// The least room between a fact's name and its value.
    public static let factGap = Space.x12

    public static let permissionHeading = TextStyle.labelStrong
    /// Under the heading above the site's answers.
    public static let permissionHeadingGap = Space.x8
    public static let permissionRow = Height.toolButton
    public static let permissionRowGap = Space.x6
    public static let permissionIcon: CGFloat = 15
    public static let permissionIconGap = Space.x10
    public static let permissionSelectorWidth: CGFloat = 150

    /// Between the buttons at the trailing edge.
    public static let buttonGap = Space.x8

    public static func resolve(_ theme: Theme) -> PermissionPromptAppearance {
        let palette = theme.palette
        return PermissionPromptAppearance(
            title: palette.text,
            detail: palette.text2,
            label: palette.text2,
            heading: palette.textMenu,
            rule: palette.outline,
            slotFill: palette.field,
            slotRing: palette.outline,
            silhouette: palette.track,
            thumbnailFill: palette.raised,
            thumbnailInk: palette.textMenu,
            permissionIcon: palette.text2
        )
    }
}

/// The content of the popover that asks for, shows or changes what a site may use: its camera,
/// microphone, screen, location, notifications or sound output. It draws whatever its model holds, so
/// one view serves every such prompt.
///
/// Return presses a button only while that button has keyboard focus, so a prompt is never answered
/// by a key meant for the page.
public final class PermissionPrompt: KitView {
    public var model: PermissionPromptModel {
        get { stored }
        set {
            stored = newValue
            rebuild()
        }
    }

    /// Called with the identifier of an action or of the middle action when its button is pressed.
    public var onAction: ((_ identifier: String) -> Void)?
    /// Called after the user chooses another device.
    public var onDeviceChange: ((_ identifier: String, _ index: Int) -> Void)?
    /// Called after the user chooses another answer for a permission.
    public var onPermissionChange: ((_ identifier: String, _ index: Int) -> Void)?
    /// Called after the user checks or unchecks the checkbox.
    public var onRememberChange: ((_ isChecked: Bool) -> Void)?
    /// Called after the user selects another row of the radio list.
    public var onChoiceChange: ((_ index: Int) -> Void)?

    /// Whether the remember checkbox is checked. A prompt without one remembers nothing.
    public var isRemembering: Bool { rememberBox?.isChecked ?? false }

    /// The owner's live camera view, shown in the preview slot. Without one the slot shows a figure.
    public var previewView: NSView? {
        didSet {
            guard previewView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            attachPreview()
        }
    }

    /// The first control that takes keyboard focus, in visual order. It is never a primary button, so
    /// a prompt does not open with its allowing answer one key away.
    public var firstKeyView: NSView? {
        controls.first { ($0 as? Button)?.kind != .primary }
    }

    /// The start of every part's automation identifier: a part is `<prefix>.<identifier>`.
    public var automationPrefix = "permission-prompt" {
        didSet { if automationPrefix != oldValue { rebuild() } }
    }

    private var stored: PermissionPromptModel
    private var tile: IconTile
    private let titleLabel = WrappedLabel(style: PermissionPromptStyle.title)
    private var detailLabels: [WrappedLabel] = []
    private var deviceRows: [DeviceRow] = []
    private var sourceRows: [SourceRow] = []
    private var factHeading: Label?
    private var factRows: [FactRow] = []
    private var radio: RadioList?
    private var middles: [Button] = []
    private var rule: NSView?
    private var permissionHeading: Label?
    private var permissionRows: [PermissionRow] = []
    private var rememberBox: DetailCheckbox?
    private var actionButtons: [Button] = []
    /// Every control that takes keyboard focus, in visual order.
    private var controls: [KitControl] = []

    private struct DeviceRow {
        let identifier: String
        let label: Label
        let selector: Dropdown
        let preview: PreviewSlot?
        let meter: LevelMeter?
    }

    private struct PermissionRow {
        let icon: IconView
        let label: Label
        let selector: Dropdown
    }

    public init(_ model: PermissionPromptModel) {
        stored = model
        tile = IconTile(model.icon, tone: model.tone)
        super.init(frame: .zero)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    /// Sets the level a device's meter shows, from 0 to 1.
    public func setLevel(_ level: Double, forDevice identifier: String) {
        for row in deviceRows where row.identifier == identifier { row.meter?.level = level }
    }

    // MARK: Building

    private func identifier(_ part: String) -> String { "\(automationPrefix).\(part)" }

    private func rebuild() {
        let model = stored
        // A new model keeps the answer already given to the checkbox and the control being used.
        let remembered = rememberBox?.isChecked ?? model.isRemembering
        let focused = controls.first { $0 === window?.firstResponder }?.automationIdentifier
        for view in subviews where view !== previewView { view.removeFromSuperview() }
        previewView?.removeFromSuperview()
        controls = []

        tile = IconTile(model.icon, tone: model.tone)
        addSubview(tile)
        titleLabel.text = model.title
        titleLabel.automationIdentifier = identifier("title")
        addSubview(titleLabel)
        detailLabels = model.details.enumerated().map { index, text in
            let label = WrappedLabel(style: PermissionPromptStyle.detail)
            label.text = text
            label.automationIdentifier = identifier("detail.\(index)")
            addSubview(label)
            return label
        }

        deviceRows = model.devices.enumerated().map { index, device in
            let label = decoration(Label(device.label, style: PermissionPromptStyle.deviceLabel))
            let selector = Dropdown(device.options, label: device.label, selectedIndex: device.selected)
            selector.isOnPanel = true
            selector.automationIdentifier = identifier(device.identifier)
            selector.onChange = { [weak self] choice in
                guard let self else { return }
                if stored.devices.indices.contains(index) { stored.devices[index].selected = choice }
                onDeviceChange?(device.identifier, choice)
            }
            addSubview(selector)
            controls.append(selector)
            var preview: PreviewSlot?
            if device.showsPreview {
                let slot = PreviewSlot()
                slot.automationIdentifier = identifier("\(device.identifier).preview")
                addSubview(slot)
                preview = slot
            }
            var meter: LevelMeter?
            if device.showsLevel {
                let level = LevelMeter()
                level.automationIdentifier = identifier("\(device.identifier).level")
                addSubview(level)
                meter = level
            }
            return DeviceRow(
                identifier: device.identifier,
                label: label,
                selector: selector,
                preview: preview,
                meter: meter
            )
        }
        attachPreview()

        sourceRows = model.sources.enumerated().map { index, source in
            let row = SourceRow(source)
            row.automationIdentifier = identifier("source.\(index)")
            addSubview(row)
            return row
        }

        factHeading = nil
        if !model.facts.isEmpty, !model.factsTitle.isEmpty {
            let heading = Label(model.factsTitle, style: PermissionPromptStyle.permissionHeading)
            heading.automationIdentifier = identifier("facts")
            addSubview(heading)
            factHeading = heading
        }
        factRows = model.facts.map { fact in
            let row = FactRow(fact)
            row.automationIdentifier = identifier(fact.identifier)
            addSubview(row)
            return row
        }

        radio = nil
        if !model.choices.isEmpty {
            let list = RadioList(
                model.choices.map { RadioList.Item($0.title, detail: $0.detail) },
                label: model.title,
                selectedIndex: model.selectedChoice
            )
            list.automationIdentifier = identifier("choices")
            list.onChange = { [weak self] choice in
                self?.stored.selectedChoice = choice
                self?.onChoiceChange?(choice)
            }
            addSubview(list)
            controls.append(list)
            radio = list
        }

        middles = model.middleActions.map(button)

        rule = nil
        permissionHeading = nil
        permissionRows = []
        if !model.permissions.isEmpty {
            let line = NSView()
            line.wantsLayer = true
            addSubview(line)
            rule = line
            if !model.permissionsTitle.isEmpty {
                let heading = Label(model.permissionsTitle, style: PermissionPromptStyle.permissionHeading)
                heading.automationIdentifier = identifier("permissions")
                addSubview(heading)
                permissionHeading = heading
            }
            permissionRows = model.permissions.enumerated().map { index, permission in
                let icon = IconView(permission.icon, side: PermissionPromptStyle.permissionIcon)
                addSubview(icon)
                let label = decoration(Label(permission.label))
                let selector = Dropdown(
                    permission.options,
                    label: permission.label,
                    selectedIndex: permission.selected
                )
                selector.size = .compact
                selector.isOnPanel = true
                selector.automationIdentifier = identifier(permission.identifier)
                selector.onChange = { [weak self] choice in
                    guard let self else { return }
                    if stored.permissions.indices.contains(index) {
                        stored.permissions[index].selected = choice
                    }
                    onPermissionChange?(permission.identifier, choice)
                }
                addSubview(selector)
                controls.append(selector)
                return PermissionRow(icon: icon, label: label, selector: selector)
            }
        }

        rememberBox = nil
        if let remember = model.remember {
            let box = DetailCheckbox(remember.title, detail: remember.detail, isChecked: remembered)
            box.automationIdentifier = identifier("remember")
            box.onChange = { [weak self] in self?.onRememberChange?($0) }
            addSubview(box)
            controls.append(box)
            rememberBox = box
        }

        actionButtons = model.actions.map(button)

        // Tab reaches every control whatever the system setting, in the order they are drawn.
        for (index, control) in controls.enumerated() {
            control.keyboardFocus = .always
            control.nextKeyView = controls[(index + 1) % controls.count]
        }
        if let focused, let control = controls.first(where: { $0.automationIdentifier == focused }) {
            window?.makeFirstResponder(control)
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    /// A label that repeats what the control beside it tells assistive technology.
    private func decoration(_ label: Label) -> Label {
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(label)
        return label
    }

    private func button(_ action: PermissionPromptModel.Action) -> Button {
        let button = Button(action.title, kind: action.kind)
        button.isOnPanel = true
        button.automationIdentifier = identifier(action.identifier)
        button.onPress = { [weak self] in self?.onAction?(action.identifier) }
        addSubview(button)
        controls.append(button)
        return button
    }

    private func attachPreview() {
        let slot = deviceRows.lazy.compactMap(\.preview).first
        for row in deviceRows { row.preview?.content = nil }
        slot?.content = previewView
    }

    // MARK: Layout

    public override var intrinsicContentSize: NSSize {
        NSSize(width: stored.width, height: arrange(width: stored.width, places: false))
    }

    public override func layout() {
        super.layout()
        _ = arrange(width: bounds.width, places: true)
    }

    /// Lays the parts out from the top down at a width and returns the height they need. With
    /// `places` false it only measures.
    private func arrange(width: CGFloat, places: Bool) -> CGFloat {
        let style = PermissionPromptStyle.self
        let inset = Label.inset
        let left = style.padding
        let content = max(0, width - 2 * style.padding)
        func place(_ view: NSView, _ frame: NSRect) {
            if places { view.frame = frame }
        }
        /// Text that starts at `x`, centred on a row.
        func place(_ label: Label, x: CGFloat, width: CGFloat, row: NSRect) {
            let height = label.fittingSize.height
            place(
                label,
                NSRect(
                    x: x - inset,
                    y: row.minY + ((row.height - height) / 2).rounded(),
                    width: max(0, width) + 2 * inset,
                    height: height
                )
            )
        }
        var y = style.padding

        // The tile with the title and its paragraphs beside it.
        place(tile, NSRect(x: left, y: y, width: IconTileStyle.side, height: IconTileStyle.side))
        let textX = left + IconTileStyle.side + style.tileGap
        let textWidth = max(0, width - style.padding - textX) + 2 * inset
        var textY = y + style.titleInset
        let titleHeight = titleLabel.size(forWidth: textWidth).height
        place(titleLabel, NSRect(x: textX - inset, y: textY, width: textWidth, height: titleHeight))
        textY += titleHeight
        for label in detailLabels {
            textY += style.titleGap
            let height = label.size(forWidth: textWidth).height
            place(label, NSRect(x: textX - inset, y: textY, width: textWidth, height: height))
            textY += height
        }
        y = max(y + IconTileStyle.side, textY)

        let selectorX = left + style.deviceLabelWidth + style.deviceGap
        let selectorWidth = max(0, content - style.deviceLabelWidth - style.deviceGap)
        for row in deviceRows {
            y += style.gap
            let line = NSRect(x: left, y: y, width: content, height: Dropdown.Size.regular.height)
            place(row.label, x: left, width: style.deviceLabelWidth, row: line)
            place(row.selector, NSRect(x: selectorX, y: y, width: selectorWidth, height: line.height))
            y += line.height
            if let preview = row.preview {
                y += style.deviceGap
                let height = (selectorWidth * style.previewAspect).rounded()
                place(preview, NSRect(x: selectorX, y: y, width: selectorWidth, height: height))
                y += height
            }
            if let meter = row.meter {
                y += style.deviceGap
                let height = LevelMeterStyle.height
                place(meter, NSRect(x: selectorX, y: y, width: selectorWidth, height: height))
                y += height
            }
        }

        for row in sourceRows {
            y += style.gap
            place(row, NSRect(x: left, y: y, width: content, height: SourceRow.height))
            y += SourceRow.height
        }

        if !factRows.isEmpty {
            y += style.gap
            if let factHeading {
                let height = factHeading.fittingSize.height
                let line = NSRect(x: left, y: y, width: content, height: height)
                place(factHeading, x: left, width: content, row: line)
                y += height + style.permissionHeadingGap
            }
            for (index, row) in factRows.enumerated() {
                if index > 0 { y += style.factRowGap }
                place(row, NSRect(x: left, y: y, width: content, height: style.factRow))
                y += style.factRow
            }
        }

        if let radio {
            y += style.gap
            let height = radio.intrinsicContentSize.height
            place(radio, NSRect(x: left, y: y, width: content, height: height))
            y += height
        }

        for (index, middle) in middles.enumerated() {
            y += index == 0 ? style.gap : style.buttonGap
            place(middle, NSRect(x: left, y: y, width: content, height: Height.control))
            y += Height.control
        }

        if let rule {
            y += style.gap
            place(rule, NSRect(x: left, y: y, width: content, height: SeparatorStyle.thickness))
            y += SeparatorStyle.thickness + style.gap
            if let permissionHeading {
                let height = permissionHeading.fittingSize.height
                let line = NSRect(x: left, y: y, width: content, height: height)
                place(permissionHeading, x: left, width: content, row: line)
                y += height + style.permissionHeadingGap
            }
            for (index, row) in permissionRows.enumerated() {
                if index > 0 { y += style.permissionRowGap }
                let line = NSRect(x: left, y: y, width: content, height: style.permissionRow)
                let iconY = y + ((line.height - style.permissionIcon) / 2).rounded()
                place(
                    row.icon,
                    NSRect(x: left, y: iconY, width: style.permissionIcon, height: style.permissionIcon)
                )
                let selector = min(style.permissionSelectorWidth, content)
                let height = Dropdown.Size.compact.height
                place(
                    row.selector,
                    NSRect(
                        x: left + content - selector,
                        y: y + ((line.height - height) / 2).rounded(),
                        width: selector,
                        height: height
                    )
                )
                let labelX = left + style.permissionIcon + style.permissionIconGap
                place(
                    row.label,
                    x: labelX,
                    width: left + content - selector - style.permissionIconGap - labelX,
                    row: line
                )
                y += line.height
            }
        }

        if let rememberBox {
            y += style.gap
            let height = rememberBox.height(forWidth: content)
            place(rememberBox, NSRect(x: left, y: y, width: content, height: height))
            y += height
        }

        if !actionButtons.isEmpty {
            y += style.gap
            let widths = actionButtons.map { $0.intrinsicContentSize.width }
            let total = widths.reduce(0, +) + CGFloat(actionButtons.count - 1) * style.buttonGap
            if total <= content {
                var x = left + content - total
                for (button, buttonWidth) in zip(actionButtons, widths) {
                    place(button, NSRect(x: x, y: y, width: buttonWidth, height: Height.control))
                    x += buttonWidth + style.buttonGap
                }
                y += Height.control
            } else {
                // Titles too long to sit side by side are stacked, each as wide as the prompt.
                for (index, button) in actionButtons.enumerated() {
                    if index > 0 { y += style.buttonGap }
                    place(button, NSRect(x: left, y: y, width: content, height: Height.control))
                    y += Height.control
                }
            }
        }
        return y + style.padding
    }

    // MARK: Look

    public override func refresh() { apply(PermissionPromptStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: PermissionPromptAppearance) {
        titleLabel.ink = appearance.title
        for label in detailLabels { label.ink = appearance.detail }
        for row in deviceRows {
            row.label.ink = appearance.label
            row.preview?.apply(appearance)
        }
        for row in sourceRows { row.apply(appearance) }
        factHeading?.ink = appearance.heading
        for row in factRows { row.apply(appearance) }
        rule?.layer?.backgroundColor = appearance.rule.cgColor
        permissionHeading?.ink = appearance.heading
        for row in permissionRows {
            row.icon.ink = appearance.permissionIcon
            row.label.ink = appearance.title
        }
    }

    // MARK: Accessibility

    /// The surface the prompt is shown on takes this as its name.
    public override func accessibilityLabel() -> String? { stored.title }

    /// The parts in the order they are drawn. Names that repeat a control's label are left out.
    public override func accessibilityChildren() -> [Any]? {
        var children: [NSView] = [titleLabel]
        children += detailLabels
        for row in deviceRows {
            children.append(row.selector)
            if let preview = row.preview { children.append(preview) }
            if let meter = row.meter { children.append(meter) }
        }
        children += sourceRows
        if let factHeading { children.append(factHeading) }
        children += factRows
        if let radio { children.append(radio) }
        children += middles
        if let permissionHeading { children.append(permissionHeading) }
        children += permissionRows.map(\.selector)
        if let rememberBox { children.append(rememberBox) }
        children += actionButtons
        return NSAccessibility.unignoredChildren(from: children)
    }

    // MARK: Parts

    /// The 16:9 slot under a camera selector: the owner's live view, or a figure while there is none.
    private final class PreviewSlot: NSView {
        var content: NSView? {
            didSet {
                guard content !== oldValue else { return }
                if oldValue?.superview === self { oldValue?.removeFromSuperview() }
                if let content { addSubview(content) }
                figure.isHidden = content != nil
                needsLayout = true
            }
        }

        private let figure = CAShapeLayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.cornerRadius = PermissionPromptStyle.previewRadius
            layer?.borderWidth = 1
            figure.path = Self.figurePath
            layer?.addSublayer(figure)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        /// A head and shoulders in a box 60 wide and 42 high, scaled to the figure's size, y up.
        private static let figurePath: CGPath = {
            let size = PermissionPromptStyle.silhouette
            let path = CGMutablePath()
            path.addEllipse(in: CGRect(x: 22, y: 8, width: 16, height: 16))
            path.move(to: CGPoint(x: 12, y: 42))
            path.addCurve(
                to: CGPoint(x: 30, y: 27),
                control1: CGPoint(x: 12, y: 32),
                control2: CGPoint(x: 20, y: 27)
            )
            path.addCurve(
                to: CGPoint(x: 48, y: 42),
                control1: CGPoint(x: 40, y: 27),
                control2: CGPoint(x: 48, y: 32)
            )
            path.closeSubpath()
            var flip = CGAffineTransform(translationX: 0, y: size.height)
                .scaledBy(x: size.width / 60, y: -size.height / 42)
            return path.copy(using: &flip) ?? path
        }()

        override func layout() {
            super.layout()
            let size = PermissionPromptStyle.silhouette
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // The figure stands on the bottom edge, in the middle.
            figure.frame = NSRect(
                x: ((bounds.width - size.width) / 2).rounded(),
                y: 0,
                width: size.width,
                height: size.height
            )
            CATransaction.commit()
            content?.frame = bounds
        }

        func apply(_ appearance: PermissionPromptAppearance) {
            layer?.backgroundColor = appearance.slotFill.cgColor
            layer?.borderColor = appearance.slotRing.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            figure.fillColor = appearance.silhouette.cgColor
            CATransaction.commit()
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .image }
        override func accessibilityLabel() -> String? { "Live camera preview" }
        override func accessibilityChildren() -> [Any]? { [] }
    }

    /// Something the site can see: a tile that stands for it, its name and what it is.
    private final class SourceRow: NSView {
        static let height = PermissionPromptStyle.thumbnail.height + 2 * PermissionPromptStyle.sourcePadding

        private let source: PermissionPromptModel.Source
        private let thumbnail = NSView()
        private let glyph = IconView(.screen, side: PermissionPromptStyle.thumbnailIcon)
        private let name = Label()
        private let kind = Label(style: PermissionPromptStyle.detail)

        init(_ source: PermissionPromptModel.Source) {
            self.source = source
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = PermissionPromptStyle.sourceRadius
            layer?.borderWidth = 1
            thumbnail.wantsLayer = true
            thumbnail.layer?.cornerRadius = PermissionPromptStyle.thumbnailRadius
            thumbnail.layer?.borderWidth = 1
            glyph.lineWidth = PermissionPromptStyle.thumbnailLineWidth
            thumbnail.addSubview(glyph)
            name.fontOverride = .systemFont(ofSize: TextStyle.body.size, weight: .semibold)
            name.text = source.title
            kind.text = source.detail
            for label in [name, kind] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            for view in [thumbnail, name, kind] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            let style = PermissionPromptStyle.self
            thumbnail.frame = NSRect(
                origin: NSPoint(x: style.sourcePadding, y: style.sourcePadding),
                size: style.thumbnail
            )
            glyph.frame = thumbnail.bounds
            let textX = thumbnail.frame.maxX + style.sourceGap
            let room = max(0, bounds.width - style.sourcePadding - textX) + 2 * Label.inset
            let nameHeight = name.fittingSize.height
            let kindHeight = kind.fittingSize.height
            let top = ((bounds.height - nameHeight - style.sourceLineGap - kindHeight) / 2).rounded()
            name.frame = NSRect(x: textX - Label.inset, y: top, width: room, height: nameHeight)
            kind.frame = NSRect(
                x: textX - Label.inset,
                y: top + nameHeight + style.sourceLineGap,
                width: room,
                height: kindHeight
            )
        }

        func apply(_ appearance: PermissionPromptAppearance) {
            layer?.backgroundColor = appearance.slotFill.cgColor
            layer?.borderColor = appearance.slotRing.cgColor
            thumbnail.layer?.backgroundColor = appearance.thumbnailFill.cgColor
            thumbnail.layer?.borderColor = appearance.slotRing.cgColor
            glyph.ink = appearance.thumbnailInk
            name.ink = appearance.title
            kind.ink = appearance.detail
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityValue() -> Any? {
            [source.title, source.detail].filter { !$0.isEmpty }.joined(separator: ", ")
        }
        override func accessibilityChildren() -> [Any]? { [] }
    }

    /// One thing the prompt states: an icon and a name, with the value at the trailing edge. A value
    /// too long for the row is cut at its end and read whole by assistive technology.
    private final class FactRow: NSView {
        private let fact: PermissionPromptModel.Fact
        private let icon: IconView
        private let name = Label()
        private let value = Label()

        init(_ fact: PermissionPromptModel.Fact) {
            self.fact = fact
            icon = IconView(fact.icon, side: PermissionPromptStyle.permissionIcon)
            super.init(frame: .zero)
            name.text = fact.label
            value.text = fact.value
            for label in [name, value] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            for view in [icon, name, value] { addSubview(view) }
            toolTip = fact.value
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            let style = PermissionPromptStyle.self
            let inset = Label.inset
            func centred(_ height: CGFloat) -> CGFloat { ((bounds.height - height) / 2).rounded() }
            icon.frame = NSRect(
                x: 0,
                y: centred(style.permissionIcon),
                width: style.permissionIcon,
                height: style.permissionIcon
            )
            // The name is shown whole; the value takes what is left and ends at the trailing edge.
            let nameX = style.permissionIcon + style.permissionIconGap
            let nameWidth = min(name.textWidth, max(0, bounds.width - nameX))
            let nameHeight = name.fittingSize.height
            name.frame = NSRect(
                x: nameX - inset,
                y: centred(nameHeight),
                width: nameWidth + 2 * inset,
                height: nameHeight
            )
            let room = max(0, bounds.width - nameX - nameWidth - style.factGap)
            let valueWidth = min(value.textWidth, room)
            let valueHeight = value.fittingSize.height
            value.frame = NSRect(
                x: bounds.width - valueWidth - inset,
                y: centred(valueHeight),
                width: valueWidth + 2 * inset,
                height: valueHeight
            )
        }

        func apply(_ appearance: PermissionPromptAppearance) {
            icon.ink = appearance.permissionIcon
            name.ink = appearance.title
            value.ink = appearance.detail
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityLabel() -> String? { fact.label }
        override func accessibilityValue() -> Any? { fact.value }
        override func accessibilityChildren() -> [Any]? { [] }
    }
}
