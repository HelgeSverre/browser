import AppKit
import Interface
import Web

@MainActor
final class FindBar: NSView {
    let field = TextField(placeholder: "Find in page", label: "Find in page")
    let count = Label(style: .label, tone: .secondary)
    let previous = IconButton(.back, label: "Previous match")
    let next = IconButton(.forward, label: "Next match")
    let close = IconButton(.close, label: "Close find bar")
    private let surface = PanelSurface()
    private weak var viewport: Viewport?

    init(viewport: Viewport, onClose: @escaping () -> Void) {
        self.viewport = viewport
        super.init(frame: .zero)
        setAccessibilityIdentifier("find-bar")
        field.setAccessibilityIdentifier("find-field")
        count.setAccessibilityIdentifier("find-count")
        count.cell?.setAccessibilityIdentifier("find-count")
        count.setAccessibilityLabel("Matches")
        count.cell?.setAccessibilityLabel("Matches")
        previous.setAccessibilityIdentifier("find-previous")
        next.setAccessibilityIdentifier("find-next")
        close.setAccessibilityIdentifier("find-close")
        for view in [surface, field, count, previous, next, close] { addSubview(view) }
        close.onPress = onClose
        previous.onPress = { [weak self] in self?.move(by: -1) }
        next.onPress = { [weak self] in self?.move(by: 1) }
        field.onChange = { [weak self] text in self?.search(text) }
        field.onCommand = { [weak self] command in
            switch command {
            case .cancel: onClose()
            case .moveUp: self?.move(by: -1)
            case .moveDown: self?.move(by: 1)
            case .commit:
                self?.move(
                    by: (self?.window as? ChromeWindow)?.keyModifiers.contains(.shift) == true ? -1 : 1
                )
            }
            return true
        }
        field.editor.target = self
        field.editor.action = #selector(confirm(_:))
        viewport.onSearchResults = { [weak self] results in
            self?.update(results)
            self?.place()
        }
        update(nil)
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Find in page" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: [field.editor, count, previous, next, close])
    }

    func dismiss() {
        viewport?.onSearchResults = nil
        viewport?.search = PageSearch(query: "")
        viewport = nil
    }

    private func update(_ results: PageSearch.Results?) {
        needsLayout = true
        previous.isEnabled = results?.currentIndex != nil
        next.isEnabled = previous.isEnabled
        let previousCount = count.text
        if let results, let index = results.currentIndex {
            count.text = "\(index + 1) of \(results.matches.count)"
        } else {
            count.text = field.text.isEmpty || results == nil ? "" : "No matches"
        }
        if count.text != previousCount, !count.text.isEmpty {
            NSAccessibility.post(element: count, notification: .valueChanged)
            count.announceForAccessibility(count.text)
        }
    }

    private func search(_ text: String) {
        viewport?.search = PageSearch(query: text)
        update(nil)
    }

    @objc private func confirm(_ sender: Any?) { move(by: 1) }

    func move(by step: Int) {
        guard let viewport else { return }
        // Assistive technology can set the value directly and confirm it without an edit event.
        guard viewport.search.query == field.text else { return search(field.text) }
        guard !field.text.isEmpty else { return }
        viewport.search = viewport.search.moving(by: step)
    }

    // Keep clicks on the surface out of the chrome's window-drag handler.
    override func mouseDown(with event: NSEvent) {}

    private static let rowHeight = TextFieldStyle.height + 2 * Space.x8
    private static let countWidth = Height.band * 2
    private static let controlsWidth = countWidth + 3 * IconButton.Size.toolbar.side + 2 * Space.x8

    /// The viewport and the chrome both measure from the top. Leave the scroll bar reachable.
    func place() {
        guard let viewport, let host = superview else { return }
        let page = host.convert(viewport.bounds, from: viewport)
        // A side-docked developer panel can leave even less room than the three controls.
        let minimum = Self.controlsWidth - Self.countWidth + Height.band
        let width = min(Self.controlsWidth + TextFieldStyle.width, max(minimum, page.width - 2 * Space.x16))
        let stacked = width < Self.controlsWidth + TextFieldStyle.width / 2
        let height = Self.rowHeight + (stacked ? TextFieldStyle.height + Space.x4 : 0)
        let right = CGRect(
            x: max(page.minX, page.maxX - Space.x16 - width),
            y: page.minY + Space.x8,
            width: width,
            height: height
        )
        var target = right
        if coversMatch(right) {
            target.origin.x = min(page.minX + Space.x16, right.minX)
            if coversMatch(target) {
                // On narrow pages the corners overlap. Move below the match instead.
                target = right
                target.origin.y = page.maxY - Space.x8 - height
            }
        }
        if frame != target { frame = target }
    }

    private func coversMatch(_ rect: CGRect) -> Bool {
        guard let viewport, let data = viewport.frameData, data.request.search == viewport.search,
            let match = data.searchResults.current
        else {
            return false
        }
        let local = viewport.convert(rect, from: superview)
        let offset = match.isFixed ? 0 : -data.request.scroll
        return match.rects.contains {
            local.intersects(data.request.zoom.viewRect(for: $0.offsetBy(dx: 0, dy: offset)))
        }
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        let stacked = bounds.height > Self.rowHeight
        let side = IconButton.Size.toolbar.side
        var end = bounds.maxX - Space.x8
        for button in [close, next, previous] {
            end -= side
            button.frame = NSRect(x: end, y: (Self.rowHeight - side) / 2, width: side, height: side)
        }
        let countWidth = stacked ? end - Space.x8 : Self.countWidth
        count.place(textX: end - countWidth, width: countWidth, parentHeight: Self.rowHeight, centered: true)
        field.frame = NSRect(
            x: Space.x8,
            y: bounds.maxY - Space.x8 - TextFieldStyle.height,
            width: stacked ? bounds.width - 2 * Space.x8 : bounds.width - Self.controlsWidth,
            height: TextFieldStyle.height
        )
    }
}
