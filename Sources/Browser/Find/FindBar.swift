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
        for view in [field, count, previous, next, close] { addSubview(view) }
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
        viewport.onSearchResults = { [weak self] results in self?.update(results) }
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
        if let results, let index = results.currentIndex {
            count.text = "\(index + 1) of \(results.matches.count)"
        } else {
            count.text = field.text.isEmpty || results == nil ? "" : "No matches"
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

    override func layout() {
        super.layout()
        let side = IconButton.Size.toolbar.side
        var end = bounds.maxX - Space.x10
        for button in [close, next, previous] {
            button.frame = NSRect(x: end - side, y: bounds.midY - side / 2, width: side, height: side)
            end -= side + Space.x4
        }
        let countWidth = Height.band * 2
        count.place(textX: end - countWidth, width: countWidth, parentHeight: bounds.height, centered: true)
        end -= countWidth + Space.x8
        let width = min(max(0, end - Space.x10), TextFieldStyle.width)
        field.frame = NSRect(
            x: end - width,
            y: bounds.midY - TextFieldStyle.height / 2,
            width: width,
            height: TextFieldStyle.height
        )
    }
}
