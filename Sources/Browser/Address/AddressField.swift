import AppKit
import Interface
import Web

/// The window's address field: a borderless text field in `FieldChrome`.
@MainActor
final class AddressField: KitView, NSTextFieldDelegate {
    static let height = Height.control

    var onFocus: () -> Void = {}
    var onChange: (String) -> Void = { _ in }
    var onCommit: () -> Void = {}
    /// Tab or Shift-Tab pressed in the field. Return true when the page took the keyboard.
    var onLeave: (KeyboardNavigation.FocusDirection) -> Bool = { _ in false }
    /// Escape pressed with no suggestions open: the owner puts back the address of the page shown.
    var onRevert: () -> Void = {}

    /// The suggestions shown under the field while the user types.
    let suggestions = AddressSuggestions()

    let star = IconButton(
        .star,
        label: "Bookmark This Page",
        size: .field,
        help: "Bookmark This Page",
        shortcut: "⌘D"
    )
    /// Opens the site panel. It takes the search icon's place while the tab shows a web page.
    let site = IconButton(.sliders, label: "Site Settings", size: .field, help: "Site Settings")
    /// A chip was pressed, by its place among `chips`.
    var onChip: (Int) -> Void = { _ in }
    /// Permission requests and running capture of the page, between the site button and the address.
    private(set) var chips: [StatusChip] = []
    /// Off shows only the site of a web address while the field is without the keyboard.
    var showsFullAddress = true {
        didSet { if showsFullAddress != oldValue { render() } }
    }

    private let field = Field()
    private var responderWatch: NSKeyValueObservation?
    private let icon = IconView(.search, side: 15)
    private let chrome = FieldChrome(radius: Radius.field)
    /// What the user typed or the owner set. The field shows a highlighted suggestion's address
    /// in its place without changing it.
    private var typed = ""
    private(set) var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            needsDisplay = true
            if isFocused {
                onFocus()
            } else {
                suggestions.close()
            }
            render()
        }
    }

    init() {
        super.init(frame: .zero)
        addSubview(chrome)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = TextStyle.body.font
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        // Assistive technology reads and sets the whole address, whatever the field shows.
        (field.cell as? Cell)?.value = { [weak self] in self.flatMap { $0.isFocused ? nil : $0.typed } }
        (field.cell as? Cell)?.setValue = { [weak self] in self?.text = $0 }
        field.target = self
        field.action = #selector(commit)
        // The window enables the star for a page that can be bookmarked.
        star.isEnabled = false
        site.isHidden = true
        for view in [icon, site, field, star] { addSubview(view) }
        setAccessibilityIdentifier("address-bar")
        // Assistive technology reads a text field through its cell. Naming the control as well
        // would list the field twice.
        field.cell?.setAccessibilityIdentifier("address-field")
        field.cell?.setAccessibilityLabel("Address")
        star.setAccessibilityIdentifier("bookmark-star")
        site.setAccessibilityIdentifier("site-settings")
        suggestions.onChange = { [weak self] in self?.suggestionsChanged() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Address bar" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: leadingControls + [field, star])
    }

    /// The site button and the chips, as they read from the leading edge.
    var leadingControls: [NSView] { (site.isHidden ? [] : [site]) + chips }

    /// Whether the tab shows a web page, which has a site to open the panel for.
    var showsSite: Bool {
        get { !site.isHidden }
        set {
            guard newValue == site.isHidden else { return }
            site.isHidden = !newValue
            icon.isHidden = newValue
            needsLayout = true
        }
    }

    /// The icon shown on the leading edge when `showsSite` is false (e.g., `.search`, `.folder`, `.server`).
    var leadingIcon: Icon {
        get { icon.icon }
        set {
            guard newValue != icon.icon else { return }
            icon.icon = newValue
        }
    }

    /// Replaces the chips. A chip keeps its view while its place and content stay, so one that has
    /// the keyboard or an open popover is not rebuilt under the user.
    func setChips(_ shown: [(icons: [Icon], title: String, tone: StatusChip.Tone)]) {
        for chip in chips.dropFirst(shown.count) { chip.removeFromSuperview() }
        chips = Array(chips.prefix(shown.count))
        for (index, content) in shown.enumerated() {
            if index == chips.count {
                let chip = StatusChip(icons: content.icons, title: content.title, tone: content.tone)
                chip.onPress = { [weak self] in self?.onChip(index) }
                addSubview(chip)
                chips.append(chip)
            } else {
                chips[index].icons = content.icons
                chips[index].title = content.title
                chips[index].tone = content.tone
            }
            chips[index].setAccessibilityIdentifier("address-chip.\(index)")
        }
        needsLayout = true
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    /// The address or the user's draft of one. Setting it is not typing: it closes the suggestions.
    var text: String {
        get { typed }
        set {
            guard newValue != typed else { return }
            typed = newValue
            suggestions.close()
            render()
        }
    }

    /// The text in the field as drawn.
    var displayedText: String { field.stringValue }

    /// Bring the field's text in line with the draft and the highlighted suggestion.
    private func render() {
        let shown =
            isFocused ? suggestions.preview ?? typed : showsFullAddress ? typed : Self.site(of: typed)
        guard field.stringValue != shown else { return }
        field.stringValue = shown
        // A suggestion's address is not selected, so typing adds to it.
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (shown as NSString).length, length: 0)
        }
    }

    /// The host of a web address. Any other text, such as an internal page's address or a draft,
    /// is shown as it is.
    static func site(of address: String) -> String {
        guard let url = URL(string: address), url.isNavigable, !url.isFileURL,
            let host = url.host(percentEncoded: false), !host.isEmpty
        else { return address }
        return host
    }

    private func suggestionsChanged() {
        render()
        // Assistive technology follows the list while the keyboard stays in the field.
        field.cell?.setAccessibilitySharedFocusElements(suggestions.isOpen ? [suggestions.list] : nil)
    }

    var isEditing: Bool { field.currentEditor() != nil }

    /// Put the keyboard in the field with its text selected.
    func selectAll() { field.selectText(nil) }

    /// The view that takes the keyboard when the window opens.
    var keyView: NSView { field }

    override var toolTip: String? {
        get { field.toolTip }
        set { field.toolTip = newValue }
    }

    override func layout() {
        super.layout()
        chrome.frame = bounds
        icon.frame = NSRect(x: Space.x10, y: ((bounds.height - 15) / 2).rounded(), width: 15, height: 15)
        let side = IconButton.Size.field.side
        star.frame = NSRect(
            x: bounds.width - Space.x6 - side,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        site.frame = NSRect(
            x: Space.x4,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        var leading = site.isHidden ? icon.frame.maxX : site.frame.maxX
        for chip in chips {
            let size = chip.intrinsicContentSize
            chip.frame = NSRect(
                x: leading + Space.x6,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            leading = chip.frame.maxX
        }
        let height = ceil(field.cell?.cellSize.height ?? TextStyle.body.lineHeight)
        // A text field's cell insets its text by two points.
        let start = leading + Space.x8 - 2
        field.frame = NSRect(
            x: start,
            y: ((bounds.height - height) / 2).rounded(),
            width: max(0, star.frame.minX - Space.x8 - start),
            height: height
        )
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        chrome.isFocused = isFocused
        chrome.refresh()
        icon.ink = palette.text3
        field.textColor = palette.text.nsColor
        field.placeholderAttributedString = NSAttributedString(
            string: "Enter a web address",
            attributes: [.foregroundColor: palette.text3.nsColor, .font: TextStyle.body.font]
        )
    }

    /// The field editor sits inside the field while it has the keyboard. Following the window's
    /// first responder sees every way focus arrives and leaves, including a reselection.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        nonisolated(unsafe) weak let target = self
        responderWatch = window?.observe(\.firstResponder, options: [.initial, .new]) {
            window,
            _ in
            MainActor.assumeIsolated {
                guard let self = target else { return }
                self.isFocused = (window.firstResponder as? NSView)?.isDescendant(of: self.field) == true
            }
        }
    }

    /// A press on a shortened address cannot place a caret in the whole one, so it goes to
    /// `mouseDown`, which selects it all.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === field && !isFocused && !showsFullAddress ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ notification: Notification) {
        typed = field.stringValue
        onChange(typed)
        suggestions.update(for: typed, under: self)
    }

    /// The arrows, Return and Escape go to the open suggestions first.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if suggestions.handle(selector) { return true }
        switch selector {
        case #selector(NSResponder.insertTab(_:)): return onLeave(.forward)
        case #selector(NSResponder.insertBacktab(_:)): return onLeave(.backward)
        case #selector(NSResponder.cancelOperation(_:)):
            onRevert()
            field.currentEditor()?.selectAll(nil)
            return true
        default: return false
        }
    }

    @objc private func commit() {
        // A value set without typing, as assistive technology does, reports no change.
        if suggestions.preview == nil, field.currentEditor() != nil { typed = field.stringValue }
        suggestions.close()
        onCommit()
    }
}

/// The text field, with a cell that speaks for the whole address.
private final class Field: NSTextField {
    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }
}

private final class Cell: NSTextFieldCell {
    /// The value in place of the text shown, or nil to give the text shown.
    var value: () -> String? = { nil }
    var setValue: (String) -> Void = { _ in }

    override func accessibilityValue() -> Any? { value() ?? super.accessibilityValue() }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        if let text = accessibilityValue as? String { setValue(text) }
    }
}
