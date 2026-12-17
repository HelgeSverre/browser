import DOM
import Foundation

/// Menu data for one opening. The window returns an index into this snapshot,
/// never a value (different options can have the same value).
package struct SelectPicker: Sendable {
    package struct Option: Sendable, Equatable {
        package let label: String
        package let disabled: Bool
        package let groupID: ObjectIdentifier?
        package let groupLabel: String?

        init(_ option: Node) {
            label = option.optionLabel
            disabled = option.optionDisabled
            let group = option.optionGroup
            groupID = group.map(ObjectIdentifier.init)
            groupLabel = group?["label"]
        }
    }

    package let id = UUID()
    package let selectID: ObjectIdentifier
    package let selectedIndex: Int
    package let options: [Option]

    init(_ select: Node) {
        selectID = ObjectIdentifier(select)
        selectedIndex = select.selectedIndex
        options = select.options.map(Option.init)
    }
}

/// Keep the original nodes on the document executor so a replacement option
/// cannot inherit a choice intended for the previous occupant of its slot.
struct SelectSession {
    let select: Node
    let picker: SelectPicker
    private let options: [Node]

    init(_ select: Node) {
        self.select = select
        picker = SelectPicker(select)
        options = select.options
    }

    func commit(_ index: Int?) throws -> Bool {
        guard let index, options.indices.contains(index), select.options.indices.contains(index),
            select.options[index] === options[index], select.selectedIndex == picker.selectedIndex,
            !picker.options[index].disabled, SelectPicker.Option(options[index]) == picker.options[index]
        else { return false }
        select.selectedIndex = index
        guard index != picker.selectedIndex else { return false }
        let input = DOMEvent(type: "input", bubbles: true)
        input.composed = true
        try select.dispatchEvent(input)
        try select.dispatchEvent(DOMEvent(type: "change", bubbles: true))
        return true
    }
}
