import AppKit
import Interface
import Networking
import Profile

extension InternalPage.SettingsSection {
    /// The mark beside the section in the navigation.
    var icon: Icon {
        switch self {
        case .appearance: .appearance
        case .tabs: .tabs
        case .bookmarks: .bookmark
        case .search: .search
        case .privacy: .shield
        case .adBlocker: .filter
        case .history: .history
        case .downloads: .download
        case .advanced: .sliders
        }
    }
}

/// The settings page of a tab: the sections on the left, and the shown section's settings in cards.
/// A control changes the profile's settings at once, the search address once it is committed, and a
/// change made anywhere else moves the control.
@MainActor
final class SettingsPage: NSView {
    let section: InternalPage.SettingsSection
    let navigation: SettingsNavigation
    let store: Store<Settings>
    let permissions: Store<SitePermissions>
    let credentials: any CredentialStoreBackend
    /// How the user confirms that an identity is deleted.
    var confirmDeletion = SettingsPage.askToDelete
    /// Confirms a change to the default application before asking macOS to apply it.
    var confirmDefaultLinks = SettingsPage.askToOpenLinks
    /// Which application opens links from others, and how to become it.
    var linkHandler = LinkHandler.system {
        didSet { build() }
    }
    private let history: HistoryController
    let adBlocker: AdBlocker
    /// How the user edits rules of their own. Tests answer in its place.
    var editFilters = FilterEditor.present
    private var adBlockerObservation: AdBlocker.Observation?
    private let scroll = NSScrollView()
    private let column: SettingsColumn
    /// The controls in the order Tab visits them, after the navigation.
    private(set) var controls: [NSView] = []
    /// Shows a stored value in each control.
    private var updates: [(Settings) -> Void] = []
    private var observation: Profile.Observation?
    private var historyObservation: Profile.Observation?
    private var permissionsObservation: Profile.Observation?
    private var credentialsObservation: Profile.Observation?
    private var responderWatch: NSKeyValueObservation?

    /// - Parameter show: Shows another internal page in the tab, as choosing a section does.
    init(
        section: InternalPage.SettingsSection,
        settings: Store<Settings>,
        permissions: Store<SitePermissions>,
        credentials: any CredentialStoreBackend,
        history: HistoryController,
        adBlocker: AdBlocker,
        show: @escaping @MainActor (InternalPage) -> Void
    ) {
        self.section = section
        store = settings
        self.permissions = permissions
        self.credentials = credentials
        self.history = history
        self.adBlocker = adBlocker
        navigation = SettingsNavigation(selected: section)
        column = SettingsColumn(title: section.title)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityIdentifier("settings-page")

        navigation.onSelect = { show(.settings($0)) }
        addSubview(navigation)

        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.verticalScroller = SettingsScroller()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = column
        scroll.setAccessibilityIdentifier("settings-content")
        scroll.setAccessibilityLabel(section.title)
        addSubview(scroll)

        column.title.automationIdentifier = "settings-title"
        build()
        observation = settings.observe { [weak self] _, new in self?.update(from: new) }
        if section == .adBlocker {
            adBlockerObservation = adBlocker.observe { [weak self] rowsChanged in
                guard let self else { return }
                if rowsChanged { build() } else { update(from: store.value) }
                needsLayout = true
            }
        }
        if section == .privacy {
            credentialsObservation = credentials.observe { [weak self] _, _ in
                self?.build()
                self?.needsLayout = true
            }
            // The list of remembered sites grows and shrinks; an answer that only changes moves its control.
            permissionsObservation = permissions.observe { [weak self] old, new in
                guard let self else { return }
                if old.entries.map(\.site) != new.entries.map(\.site)
                    || old.entries.map(\.embeddedOrigin) != new.entries.map(\.embeddedOrigin)
                    || old.entries.map(\.capability) != new.entries.map(\.capability)
                {
                    build()
                    needsLayout = true
                } else {
                    update(from: store.value)
                }
            }
        }
    }

    /// Builds the section's groups and the Tab order through their controls.
    private func build() {
        controls = []
        updates = []
        column.setGroups(groups(of: section, history: history).map { (name: $0, rows: $1 as [NSView]) })
        for (header, card) in column.groups {
            // A group is named after its title, as a menu item is, and its heading after the group.
            let identifier = "settings-group-" + KitMenu.slug(header.title)
            card.automationIdentifier = identifier
            header.automationIdentifier = identifier + "-heading"
        }
        linkKeyLoop()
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

    /// Tab can reach a control below the edge of the window, so the page follows the keyboard.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        nonisolated(unsafe) weak let target = self
        responderWatch = window?.observe(\.firstResponder, options: [.new]) { window, _ in
            MainActor.assumeIsolated { target?.reveal(window.firstResponder as? NSView) }
        }
    }

    private func reveal(_ focused: NSView?) {
        guard let focused, let control = controls.first(where: focused.isDescendant(of:)) else { return }
        let row = sequence(first: control, next: \.superview).first { $0 is SettingsRow } ?? control
        row.scrollToVisible(row.bounds)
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
            [("Search engine", searchRows())]
        case .privacy:
            privacyGroups() + [("Identity", userAgentRows()), ("Gemini", geminiRows())] + savedLogins()
        case .adBlocker:
            adBlockerGroups()
        case .history:
            [("Saved visits", [historyRow(history)])]
        case .advanced:
            advancedGroups()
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
                : "\(visits) saved."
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
    func row(
        _ title: String,
        help: String,
        identifier: String,
        control: NSView,
        keyView: NSView? = nil,
        also keyViews: [NSView] = [],
        update: ((Settings) -> Void)? = nil
    ) -> SettingsRow {
        control.automationIdentifier = identifier
        controls.append(keyView ?? control)
        controls += keyViews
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

    /// Preset search engine dropdown paired with the editable search address template below it.
    private func searchRows() -> [SettingsRow] {
        let presets = SearchPreset.defaults
        let customIndex = presets.count
        let offIndex = presets.count + 1
        func engineIndex(for template: String?) -> Int {
            if let match = SearchPreset.matchIndex(for: template) { return match }
            return template == nil ? offIndex : customIndex
        }

        let addressTitle = "Search address"
        let field = TextField(
            store.value.searchTemplate ?? "",
            placeholder: "search.example/?q=%s",
            label: addressTitle
        )

        let items =
            presets.map { Dropdown.Option($0.name, trailing: $0.host) }
            + [Dropdown.Option("Custom", separatedBefore: true), Dropdown.Option("Off")]
        let engine = Dropdown(
            items: items,
            label: "Search engine",
            selectedIndex: engineIndex(for: store.value.searchTemplate)
        )
        engine.keyboardFocus = .always
        engine.onChange = { [weak self, weak field] index in
            guard let self else { return }
            if presets.indices.contains(index) {
                let template = presets[index].template
                if let field { display(template, in: field) }
                store.update { $0.searchTemplate = template }
            } else if index == offIndex {
                if let field { display(nil, in: field) }
                store.update { $0.searchTemplate = nil }
            } else if index == customIndex {
                _ = field?.focus()
            }
        }

        field.onCommand = { [weak self, weak field, weak engine] command in
            guard let self, let field else { return false }
            switch command {
            case .commit:
                commitSearchAddress(in: field)
                engine?.selectedIndex = engineIndex(for: store.value.searchTemplate)
            case .cancel:
                display(store.value.searchTemplate, in: field)
                engine?.selectedIndex = engineIndex(for: store.value.searchTemplate)
            case .moveUp, .moveDown: return false
            }
            return true
        }
        field.onFocusChange = { [weak self, weak field, weak engine] isFocused in
            guard let self, let field, !isFocused else { return }
            commitSearchAddress(in: field)
            engine?.selectedIndex = engineIndex(for: store.value.searchTemplate)
        }
        // Typing takes the complaint away; the next commit judges the new text.
        field.onChange = { [weak self, weak field] _ in
            guard let self, let field else { return }
            mark(field, nil)
        }

        let engineRow = row(
            "Search engine",
            help: "Choose a preset or enter a custom search address below.",
            identifier: "setting-search-engine",
            control: engine
        ) { settings in
            engine.selectedIndex = engineIndex(for: settings.searchTemplate)
        }

        let addressRow = row(
            addressTitle,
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

        return [engineRow, addressRow]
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

    /// Show a saved text, which leaves the field nothing to complain about.
    func display(_ template: String?, in field: TextField) {
        let text = template ?? ""
        if field.text != text { field.text = text }
        mark(field, nil)
    }

    /// Set or clear the field's complaint. Its row grows and shrinks with the message under it.
    func mark(_ field: TextField, _ message: String?) {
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
        let y = column.arrange(left: left, top: top, width: available - left - style.padding)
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
final class FieldColumn: NSView {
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

/// A named scroll bar, which appears once a section is taller than the window.
private final class SettingsScroller: NSScroller {
    init() {
        let width = Self.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: width * 2))
        setAccessibilityLabel("Vertical scroll bar")
        setAccessibilityIdentifier("settings-scroll-bar")
    }

    required init?(coder: NSCoder) { nil }

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    // One adjustable element. AppKit adds unnamed buttons for arrows that are not drawn.
    override func accessibilityChildren() -> [Any]? { [] }
}
