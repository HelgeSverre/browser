import AppKit
import Interface
import Profile
import Workspace

/// The panel for a group's name and colour: a field over a row of the six colours.
@MainActor
final class TabGroupEditor: NSObject {
    let field: TextField
    let swatches: SwatchPicker
    let panel: PopoverPanel
    /// Called with the trimmed name when the user confirms it.
    var onCommit: (String) -> Void = { _ in }
    /// Called when the user chooses another colour.
    var onColor: (GroupColor) -> Void = { _ in }

    init(name: String, color: GroupColor) {
        field = TextField(name, placeholder: "Group name", label: "Group name")
        swatches = SwatchPicker(label: "Group colour", selected: ThemeBridge.hue(color), colors: .hue)
        panel = PopoverPanel(content: Content(field: field, swatches: swatches), mode: .interactive)
        super.init()
        panel.label = "Tab Group"
        panel.automationIdentifier = "group-editor"
        panel.initialFirstResponder = field.editor
        field.setAccessibilityIdentifier("group-name-field")
        swatches.setAccessibilityIdentifier("group-color")
        field.onCommand = { [weak self] command in
            guard command == .commit else { return false }
            self?.commit()
            return true
        }
        // Automation confirms a field through its action, with no Return key.
        field.editor.target = self
        field.editor.action = #selector(confirm(_:))
        swatches.onChange = { [weak self] hue in
            if let color = GroupColor.allCases.first(where: { ThemeBridge.hue($0) == hue }) {
                self?.onColor(color)
            }
        }
    }

    /// Takes the name in the field and closes the panel.
    func commit() {
        guard panel.isShown else { return }
        onCommit(field.text.trimmingCharacters(in: .whitespacesAndNewlines))
        panel.dismiss()
    }

    @objc private func confirm(_ sender: Any?) { commit() }

    private final class Content: NSView {
        private static let padding = Space.x12
        private let field: TextField
        private let swatches: SwatchPicker

        init(field: TextField, swatches: SwatchPicker) {
            self.field = field
            self.swatches = swatches
            super.init(frame: .zero)
            addSubview(field)
            addSubview(swatches)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        override var fittingSize: NSSize {
            NSSize(
                width: TextFieldStyle.width + 2 * Self.padding,
                height: TextFieldStyle.height + SwatchPickerStyle.side + 3 * Self.padding
            )
        }

        override func layout() {
            super.layout()
            let padding = Self.padding
            field.frame = NSRect(
                x: padding,
                y: padding,
                width: bounds.width - 2 * padding,
                height: TextFieldStyle.height
            )
            let size = swatches.intrinsicContentSize
            swatches.frame = NSRect(
                x: padding,
                y: field.frame.maxY + padding,
                width: size.width,
                height: size.height
            )
        }
    }
}
