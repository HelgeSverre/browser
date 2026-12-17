import AppKit
import Interface
import Profile

/// Sizes and colours of the settings page, from the kit's settings artboard.
enum SettingsPageStyle {
    /// Space around the navigation and the content.
    static let padding: CGFloat = 40
    /// The navigation keeps this width at every window size.
    static let navigationWidth: CGFloat = 200
    /// Space between the navigation and the content beside it.
    static let columnGap: CGFloat = 40
    /// Space between the navigation and the content under it.
    static let stackedGap = Space.x16
    /// The content stands beside the navigation while it has at least this much room, and under it
    /// otherwise.
    static let contentMinWidth: CGFloat = 560
    static let contentMaxWidth: CGFloat = 720
    /// Space between the page title and the first section, and between sections.
    static let sectionGap: CGFloat = 28
    /// Space between a section's header and its card.
    static let headerGap = Space.x10
    /// Space under the navigation's heading.
    static let headingGap = Space.x12
    static let title = TextStyle.title
    static let heading = TextStyle.heading

    /// The narrowest page that shows the navigation and the content side by side.
    static var sideBySideWidth: CGFloat { 2 * padding + navigationWidth + columnGap + contentMinWidth }

    /// The page sits on the page colour in the dark scheme and on the tile colour in the light one.
    static func background(_ theme: Theme) -> RGBA {
        theme.scheme == .dark ? theme.palette.page : theme.palette.tile
    }
}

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
    static let iconGap = Space.x10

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

extension InternalPage.SettingsSection {
    /// The mark beside the section in the navigation.
    var icon: Icon {
        switch self {
        case .appearance: .appearance
        case .tabs: .tabs
        case .bookmarks: .bookmark
        case .search: .search
        case .history: .history
        case .downloads: .download
        }
    }
}

/// Reads the search address typed in settings: a template whose `%s` the address field replaces with
/// the text it searches for. No address is shipped, so search stays off until the user gives one.
enum SearchAddressInput {
    enum Reading: Equatable {
        /// The template to save; nil turns search off.
        case valid(String?)
        /// Why the text is refused, as the field shows it.
        case invalid(String)
    }

    static let missingQuery = "Include %s where the search text goes."
    static let notWebAddress = "Enter a web address."

    /// Empty text turns search off. Any other text must hold `%s` and be a template the address field
    /// searches with. Text without a scheme is read over https, as the field reads a bare host.
    static func read(_ text: String) -> Reading {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return .valid(nil) }
        guard typed.contains("%s") else { return .invalid(missingQuery) }
        let template = typed.contains("://") ? typed : "https://" + typed
        guard case .search = AddressInput.resolve(probe, searchTemplate: template) else {
            return .invalid(notWebAddress)
        }
        return .valid(template)
    }

    /// Words that are never an address, so the field searches for them whenever it can.
    private static let probe = "search words"
}

/// The settings page of a tab: the sections on the left, and the shown section's settings in cards.
/// A control changes the profile's settings at once, the search address once it is committed, and a
/// change made anywhere else moves the control.
@MainActor
final class SettingsPage: NSView {
    let section: InternalPage.SettingsSection
    let navigation: SettingsNavigation
    private let store: Store<Settings>
    private let scroll = NSScrollView()
    private let column = ContentColumn()
    private let title: Label
    private var groups: [(header: SectionHeader, card: Card)] = []
    /// The controls in the order Tab visits them, after the navigation.
    private(set) var controls: [NSView] = []
    /// Shows a stored value in each control.
    private var updates: [(Settings) -> Void] = []
    private var observation: Profile.Observation?
    private var historyObservation: Profile.Observation?

    /// - Parameter show: Shows another internal page in the tab, as choosing a section does.
    init(
        section: InternalPage.SettingsSection,
        settings: Store<Settings>,
        history: HistoryController,
        show: @escaping @MainActor (InternalPage) -> Void
    ) {
        self.section = section
        store = settings
        navigation = SettingsNavigation(selected: section)
        title = Label(section.title, style: SettingsPageStyle.title)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityIdentifier("settings-page")

        navigation.onSelect = { show(.settings($0)) }
        addSubview(navigation)

        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = column
        scroll.setAccessibilityIdentifier("settings-content")
        scroll.setAccessibilityLabel(section.title)
        addSubview(scroll)

        title.automationIdentifier = "settings-title"
        groups = groups(of: section, history: history).map { name, rows in
            let card = Card(rows: rows)
            card.label = name
            let header = SectionHeader(name)
            // A group is named after its title, as a menu item is, and its heading after the group.
            let identifier = "settings-group-" + KitMenu.slug(name)
            card.automationIdentifier = identifier
            header.automationIdentifier = identifier + "-heading"
            return (header, card)
        }
        column.order = [title] + groups.flatMap { [$0.header, $0.card] as [NSView] }
        for view in column.order { column.addSubview(view) }
        linkKeyLoop()
        observation = settings.observe { [weak self] _, new in self?.update(from: new) }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = SettingsPageStyle.background(interfaceTheme).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Settings

    private func update(from settings: Settings) {
        for update in updates { update(settings) }
    }

    /// The groups of a section, each a header over a card, in the order the page shows them.
    private func groups(of section: InternalPage.SettingsSection, history: HistoryController) -> [(
        String, [SettingsRow]
    )] {
        switch section {
        case .appearance:
            [
                (
                    "Theme",
                    [
                        choice(
                            "Colour mode",
                            help: "Applies to the window, menus and built-in pages.",
                            identifier: "setting-color-mode",
                            options: [("Light", .light), ("Dark", .dark), ("Match system", .system)],
                            at: \.colorMode,
                            as: .segments
                        ),
                        accent(),
                    ]
                )
            ]
        case .tabs:
            [
                (
                    "Tab strip",
                    [
                        toggle(
                            "Compact tabs",
                            help: "Shrink tabs to their icon when the tab strip is full.",
                            identifier: "setting-compact-tabs",
                            at: \.compactTabs
                        )
                    ]
                ),
                (
                    "Tab groups",
                    [
                        toggle(
                            "Show group labels",
                            help: "Off shows a coloured line only.",
                            identifier: "setting-group-labels",
                            at: \.showsGroupLabels
                        ),
                        choice(
                            "New tab opens",
                            help: "Where a tab opened from a grouped tab goes.",
                            identifier: "setting-new-tab-group",
                            options: [("In the same group", true), ("At the end of the strip", false)],
                            at: \.newTabOpensInSameGroup,
                            as: .menu
                        ),
                    ]
                ),
            ]
        case .downloads:
            [("Location", [downloadFolder()])]
        case .bookmarks:
            [
                (
                    "Toolbar",
                    [
                        choice(
                            "Bookmarks position",
                            help:
                                "Show bookmarks under the toolbar, in the side panel or along the bottom, or hide them.",
                            identifier: "setting-bookmarks-position",
                            options: [
                                ("Top", .top), ("Side panel", .side), ("Bottom", .bottom),
                                ("Hidden", .hidden),
                            ],
                            at: \.bookmarksPosition,
                            as: .menu
                        ),
                        toggle(
                            "Show the full address",
                            help: "Off shows only the site name until the field has focus.",
                            identifier: "setting-full-address",
                            at: \.showsFullAddress
                        ),
                    ]
                )
            ]
        case .search:
            [("Search engine", [searchAddress()])]
        case .history:
            [("Saved visits", [historyRow(history)])]
        }
    }

    private func historyRow(_ history: HistoryController) -> SettingsRow {
        let button = Button("Clear History…", kind: .destructive)
        button.keyboardFocus = .always
        button.onPress = { [weak button] in
            if let window = button?.window { history.askToClear(in: window) }
        }
        let row = row("Browsing history", help: "", identifier: "setting-clear-history", control: button)
        let update = { [weak row, weak button, weak history] in
            guard let row, let button, let history else { return }
            button.isEnabled = history.canClear
            let count = history.store.value.visits.count
            let visits = count == 1 ? "1 visit" : "\(count) visits"
            row.help =
                history.store.isReadOnly
                ? "\(visits) in this read-only profile."
                : "\(visits) saved. Only the latest \(BrowsingHistory.limit.formatted()) visits are kept."
        }
        update()
        historyObservation = history.store.observe { [weak self] _, _ in
            update()
            self?.needsLayout = true
        }
        return row
    }

    /// A row whose control Tab reaches, and that shows the stored value through `update`.
    /// - Parameter keyView: Where Tab stops in the control, when that is a view inside it.
    private func row(
        _ title: String,
        help: String,
        identifier: String,
        control: NSView,
        keyView: NSView? = nil,
        update: ((Settings) -> Void)? = nil
    ) -> SettingsRow {
        control.automationIdentifier = identifier
        controls.append(keyView ?? control)
        if let update { updates.append(update) }
        let row = SettingsRow(title, help: help, accessory: control)
        row.automationIdentifier = identifier + "-row"
        return row
    }

    private func downloadFolder() -> SettingsRow {
        let title = "Download folder"
        let field = TextField(store.value.downloadDirectory.path, label: title)
        let commit: () -> Void = { [weak self, weak field] in
            guard let self, let field else { return }
            if field.text == store.value.downloadDirectory.path {
                field.invalidMessage = nil
                needsLayout = true
                return
            }
            let path = (field.text as NSString).expandingTildeInPath
            var directory: ObjCBool = false
            let valid =
                path.hasPrefix("/") && !path.contains("\0")
                && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                && directory.boolValue && FileManager.default.isWritableFile(atPath: path)
            if !path.isEmpty && !valid {
                field.invalidMessage = "Choose an existing, writable folder."
            } else {
                field.invalidMessage = nil
                store.update { $0.downloadFolder = path.isEmpty ? nil : path }
                field.text = store.value.downloadDirectory.path
            }
            needsLayout = true
        }
        field.onCommand = { [weak self, weak field] command in
            switch command {
            case .commit: commit()
            case .cancel:
                field?.invalidMessage = nil
                field?.text = self?.store.value.downloadDirectory.path ?? ""
                self?.needsLayout = true
            default: return false
            }
            return true
        }
        field.onFocusChange = { focused in if !focused { commit() } }
        return row(
            title,
            help: "Enter a folder path, or clear it to use Downloads.",
            identifier: "setting-download-folder",
            control: FieldColumn(field),
            keyView: field.editor
        ) { settings in
            if !field.isFocused {
                field.text = settings.downloadDirectory.path
                field.invalidMessage = nil
            }
        }
    }

    private func toggle(
        _ title: String,
        help: String,
        identifier: String,
        at key: WritableKeyPath<Settings, Bool>
    ) -> SettingsRow {
        let control = Switch(label: title, isOn: store.value[keyPath: key])
        control.keyboardFocus = .always
        control.onChange = { [store] isOn in store.update { $0[keyPath: key] = isOn } }
        return row(title, help: help, identifier: identifier, control: control) {
            control.isOn = $0[keyPath: key]
        }
    }

    private enum ChoiceStyle {
        case segments, menu
    }

    private func choice<Value: Equatable>(
        _ title: String,
        help: String,
        identifier: String,
        options: [(title: String, value: Value)],
        at key: WritableKeyPath<Settings, Value>,
        as style: ChoiceStyle
    ) -> SettingsRow {
        // A stored value the control does not offer shows as the first option. Only the user's choice
        // rewrites it.
        func index(_ settings: Settings) -> Int {
            options.firstIndex { $0.value == settings[keyPath: key] } ?? 0
        }
        let write: (Int) -> Void = { [store] index in store.update { $0[keyPath: key] = options[index].value }
        }
        let titles = options.map(\.title)
        let selected = index(store.value)
        let control: KitControl
        let update: (Settings) -> Void
        switch style {
        case .segments:
            let segments = SegmentedControl(titles, label: title, selectedIndex: selected)
            segments.onChange = write
            (control, update) = (segments, { segments.selectedIndex = index($0) })
        case .menu:
            let menu = Dropdown(titles, label: title, selectedIndex: selected)
            menu.onChange = write
            (control, update) = (menu, { menu.selectedIndex = index($0) })
        }
        control.keyboardFocus = .always
        return row(title, help: help, identifier: identifier, control: control, update: update)
    }

    private func accent() -> SettingsRow {
        let title = "Accent colour"
        let control = SwatchPicker(label: title, selected: ThemeBridge.hue(store.value.accent))
        control.keyboardFocus = .always
        control.onChange = { [store] hue in
            // The bridge maps the accents one to one onto the hues.
            guard let accent = Settings.Accent.allCases.first(where: { ThemeBridge.hue($0) == hue }) else {
                return
            }
            store.update { $0.accent = accent }
        }
        return row(
            title,
            help: "Used for focus rings, selection and primary buttons.",
            identifier: "setting-accent",
            control: control
        ) { control.selected = ThemeBridge.hue($0.accent) }
    }

    /// The search address. What the user types is judged when it is committed with Return or by
    /// leaving the field: a valid address is saved, empty text turns search off, and anything else
    /// marks the field and leaves the setting alone. Escape puts the saved address back.
    private func searchAddress() -> SettingsRow {
        let title = "Search address"
        let field = TextField(
            store.value.searchTemplate ?? "",
            placeholder: "search.example/?q=%s",
            label: title
        )
        field.onCommand = { [weak self, weak field] command in
            guard let self, let field else { return false }
            switch command {
            case .commit: commitSearchAddress(in: field)
            case .cancel: display(store.value.searchTemplate, in: field)
            case .moveUp, .moveDown: return false
            }
            return true
        }
        field.onFocusChange = { [weak self, weak field] isFocused in
            guard let self, let field, !isFocused else { return }
            commitSearchAddress(in: field)
        }
        // Typing takes the complaint away; the next commit judges the new text.
        field.onChange = { [weak self, weak field] _ in
            guard let self, let field else { return }
            mark(field, nil)
        }
        return row(
            title,
            help: "%s is replaced by what you type in the address field. Leave it empty to turn search "
                + "suggestions off.",
            identifier: "setting-search-address",
            control: FieldColumn(field),
            keyView: field.editor
        ) { [weak self, weak field] settings in
            // A change made elsewhere shows, unless the user is typing here.
            guard let self, let field, !field.isFocused else { return }
            display(settings.searchTemplate, in: field)
        }
    }

    private func commitSearchAddress(in field: TextField) {
        switch SearchAddressInput.read(field.text) {
        case .valid(let template):
            store.update { $0.searchTemplate = template }
            display(template, in: field)
        case .invalid(let message):
            mark(field, message)
        }
    }

    /// Show a saved address, which leaves the field nothing to complain about.
    private func display(_ template: String?, in field: TextField) {
        let text = template ?? ""
        if field.text != text { field.text = text }
        mark(field, nil)
    }

    /// Set or clear the field's complaint. Its row grows and shrinks with the message under it.
    private func mark(_ field: TextField, _ message: String?) {
        guard field.invalidMessage != message else { return }
        field.invalidMessage = message
        needsLayout = true
    }

    // MARK: Keyboard

    /// Tab goes from the navigation through the controls and back. The page names the navigation as the
    /// view after it, so a window gives the page the keyboard by selecting the view that follows it.
    private func linkKeyLoop() {
        nextKeyView = navigation
        let loop = [navigation] + controls
        for (view, next) in zip(loop, loop.dropFirst() + [navigation]) {
            view.nextKeyView = next
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let style = SettingsPageStyle.self
        let stacked = bounds.width < style.sideBySideWidth
        navigation.isStacked = stacked
        let available = max(0, bounds.width - 2 * style.padding)
        let navigationSize = navigation.fittingSize
        navigation.frame = NSRect(
            x: style.padding,
            y: style.padding,
            width: stacked ? available : style.navigationWidth,
            height: stacked
                ? navigation.stackedFrames(width: available).last?.maxY ?? 0 : navigationSize.height
        )
        let left: CGFloat
        let top: CGFloat
        if stacked {
            scroll.frame = NSRect(
                x: 0,
                y: navigation.frame.maxY + style.stackedGap,
                width: bounds.width,
                height: max(0, bounds.height - navigation.frame.maxY - style.stackedGap)
            )
            (left, top) = (style.padding, 0)
        } else {
            let start = style.padding + style.navigationWidth
            scroll.frame = NSRect(x: start, y: 0, width: max(0, bounds.width - start), height: bounds.height)
            (left, top) = (style.columnGap, style.padding)
        }
        layoutColumn(left: left, top: top)
    }

    private func layoutColumn(left: CGFloat, top: CGFloat) {
        let style = SettingsPageStyle.self
        let available = scroll.contentSize.width
        let width = max(0, min(style.contentMaxWidth, available - left - style.padding))
        let titleSize = title.fittingSize
        title.frame = NSRect(
            x: left - Label.inset,
            y: top,
            width: min(titleSize.width, width + 2 * Label.inset),
            height: titleSize.height
        )
        var y = title.frame.maxY
        for (header, card) in groups {
            y += style.sectionGap
            let height = header.fittingSize.height
            header.frame = NSRect(x: left, y: y, width: width, height: height)
            y += height + style.headerGap
            let cardHeight = card.height(forWidth: width)
            card.frame = NSRect(x: left, y: y, width: width, height: cardHeight)
            y += cardHeight
        }
        column.frame = NSRect(
            x: 0,
            y: 0,
            width: available,
            height: max(y + style.padding, scroll.contentSize.height)
        )
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { InternalPage.settings(section).title }
    override func accessibilityChildren() -> [Any]? { [navigation, scroll] }
}

/// A text field at the width a settings row gives a long value, so a whole search address shows,
/// its `%s` at the end included. It is not an element of its own: assistive technology meets the
/// field, which also carries the identifier.
@MainActor
private final class FieldColumn: NSView {
    static let width: CGFloat = 300

    let field: TextField

    init(_ field: TextField) {
        self.field = field
        super.init(frame: .zero)
        addSubview(field)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width, height: field.intrinsicContentSize.height)
    }
    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        field.frame = bounds
    }

    override func setAccessibilityIdentifier(_ identifier: String?) {
        field.setAccessibilityIdentifier(identifier)
    }
    override func accessibilityIdentifier() -> String { field.accessibilityIdentifier() }
}

/// The scrolling content: the section's title, then a header and a card for each group of settings.
@MainActor
private final class ContentColumn: NSView {
    /// The views in reading order, as assistive technology meets them.
    var order: [NSView] = []

    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { order }
}

/// The sections of the settings page. Assistive technology meets it as a radio group, and the keyboard
/// as one stop whose arrow keys show the section before or after the shown one.
@MainActor
final class SettingsNavigation: NSView {
    let selected: InternalPage.SettingsSection
    let items: [NavigationItem]
    /// Called with a section other than the shown one that the user chose.
    var onSelect: (InternalPage.SettingsSection) -> Void = { _ in }

    /// Lays the items out in a row, without the heading, for a page too narrow for a column.
    var isStacked = false {
        didSet {
            heading.isHidden = isStacked
            needsLayout = true
        }
    }

    private let heading = Label("Settings", style: SettingsPageStyle.heading)
    private var hasFocus = false {
        didSet {
            for item in items { item.state.isFocused = hasFocus }
        }
    }

    init(selected: InternalPage.SettingsSection) {
        self.selected = selected
        items = InternalPage.SettingsSection.allCases.map(NavigationItem.init)
        super.init(frame: .zero)
        focusRingType = .none
        setAccessibilityIdentifier("settings-nav")
        // The page is already named for assistive technology; the heading only repeats it.
        heading.setAccessibilityElement(false)
        addSubview(heading)
        for item in items {
            item.state.isSelected = item.section == selected
            item.onPress = { [weak self] in self?.choose(item.section) }
            addSubview(item)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private func choose(_ section: InternalPage.SettingsSection) {
        if section != selected { onSelect(section) }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        hasFocus = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        hasFocus = false
        return true
    }

    override func keyDown(with event: NSEvent) {
        let step: Int? =
            switch event.specialKey {
            case .upArrow?, .leftArrow?: -1
            case .downArrow?, .rightArrow?: 1
            default: nil
            }
        guard let step else {
            super.keyDown(with: event)
            return
        }
        let sections = InternalPage.SettingsSection.allCases
        if let index = sections.firstIndex(of: selected), sections.indices.contains(index + step) {
            choose(sections[index + step])
        }
    }

    // MARK: Layout

    private var headingHeight: CGFloat { heading.fittingSize.height }

    /// On narrow pages keep the sections in reading order across as many lines as needed.
    func stackedFrames(width: CGFloat) -> [NSRect] {
        let style = NavigationItemStyle.self
        var x: CGFloat = 0
        var y: CGFloat = 0
        return items.map { item in
            let itemWidth = min(item.fittingWidth, width)
            if x > 0 && x + itemWidth > width {
                x = 0
                y += style.height + style.gap
            }
            defer { x += itemWidth + style.gap }
            return NSRect(x: x, y: y, width: itemWidth, height: style.height)
        }
    }

    override var intrinsicContentSize: NSSize {
        let style = NavigationItemStyle.self
        let count = CGFloat(items.count)
        if isStacked {
            let widths = items.reduce(0) { $0 + $1.fittingWidth }
            return NSSize(width: widths + (count - 1) * style.gap, height: style.height)
        }
        return NSSize(
            width: SettingsPageStyle.navigationWidth,
            height: headingHeight + SettingsPageStyle.headingGap + count * style.height + (count - 1)
                * style.gap
        )
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        let style = NavigationItemStyle.self
        if isStacked {
            for (item, frame) in zip(items, stackedFrames(width: bounds.width)) {
                item.frame = frame
            }
            return
        }
        let size = heading.fittingSize
        heading.frame = NSRect(
            x: style.padding - Label.inset,
            y: 0,
            width: min(size.width, bounds.width),
            height: size.height
        )
        var y = size.height + SettingsPageStyle.headingGap
        for item in items {
            item.frame = NSRect(x: 0, y: y, width: bounds.width, height: style.height)
            y += style.height + style.gap
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    override func accessibilityLabel() -> String? { "Settings sections" }
    override func accessibilityValue() -> Any? { selected.title }
    override func accessibilityChildren() -> [Any]? { items }
    override func accessibilitySelectedChildren() -> [Any]? { items.filter(\.state.isSelected) }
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
