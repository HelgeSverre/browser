import DOM
import Foundation

/// The range anchor and the movable keyboard cursor belong to one focused
/// control. Option selectedness itself always comes from the live DOM.
final class ListBoxInteraction {
    private weak var owner: Node?
    private weak var anchor: Node?
    private weak var cursor: Node?
    private var selection = [ObjectIdentifier]()

    func reconcile(_ focused: Node?) {
        guard let owner else { return }
        if owner !== focused || !owner.isListBox || selection != selected(in: owner) {
            move(to: nil)
            anchor = nil
            self.owner = nil
            selection.removeAll()
        }
    }

    private func selected(in select: Node) -> [ObjectIdentifier] {
        select.options.compactMap { $0.optionSelected ? ObjectIdentifier($0) : nil }
    }

    private func move(to option: Node?) {
        guard option !== cursor else { return }
        cursor?.userActionState.remove(.listBoxCursor)
        cursor = option
        cursor?.userActionState.insert(.listBoxCursor)
        owner?.formControlStateChanged()
    }

    private func choices(in select: Node, focus: DocumentFocus) -> [Node] {
        // A listener may have changed the selection since the previous action.
        reconcile(select)
        return select.options.filter {
            !$0.optionDisabled && !$0.excludedFromInteraction && focus.isRendered?($0) != false
        }
    }

    func click(
        from start: Node,
        to target: Node,
        modifiers: DOMEventModifiers,
        in select: Node,
        focus: DocumentFocus
    ) throws {
        guard focus.focused === select, select.isListBox, focus.accepts(select) else { return }
        let rows = choices(in: select, focus: focus)
        guard rows.contains(where: { $0 === start }), let index = rows.firstIndex(where: { $0 === target })
        else { return }
        let drag = start !== target && select["multiple"] != nil
        if drag && !modifiers.shiftKey { anchor = start }
        let toggle = modifiers.metaKey || modifiers.ctrlKey
        try choose(index, in: select, rows: rows, extend: drag || modifiers.shiftKey, toggle: toggle)
    }

    @discardableResult
    func selectAll(in select: Node, focus: DocumentFocus) throws -> Bool {
        guard select.isListBox, select["multiple"] != nil, focus.focused === select, focus.accepts(select)
        else { return false }
        let rows = choices(in: select, focus: focus)
        if let last = rows.indices.last {
            try choose(last, in: select, rows: rows, extend: true, toggle: false, all: true)
        }
        return true
    }

    func key(_ key: KeyboardEventDetails, in select: Node, focus: DocumentFocus) throws -> Bool {
        guard select.isListBox, focus.focused === select, focus.accepts(select), !key.modifiers.altKey else {
            return false
        }
        let multiple = select["multiple"] != nil
        let modified = key.modifiers.metaKey || key.modifiers.ctrlKey
        if modified && (key.code == "KeyA" || key.key.lowercased() == "a") {
            return try selectAll(in: select, focus: focus)
        }
        let rows = choices(in: select, focus: focus)
        guard !rows.isEmpty else { return false }
        let current = rows.firstIndex { $0 === cursor } ?? rows.firstIndex(where: \.optionSelected)
        let last = rows.count - 1
        let step = max(1, select.listBoxSize - 1)
        let index: Int
        switch key.code {
        case "Home": index = 0
        case "End": index = last
        case "ArrowDown": index = min(last, (current ?? -1) + 1)
        case "ArrowUp": index = max(0, (current ?? rows.count) - 1)
        case "PageDown": index = min(last, (current ?? 0) + step)
        case "PageUp": index = max(0, (current ?? last) - step)
        case "Space":
            try choose(
                current ?? 0,
                in: select,
                rows: rows,
                extend: key.modifiers.shiftKey,
                toggle: modified || multiple
            )
            return true
        default:
            guard !modified, key.key.count == 1 else { return false }
            let start = (current ?? -1) + 1
            guard
                let match = (start..<(start + rows.count)).first(where: {
                    rows[$0 % rows.count].optionLabel.lowercased().hasPrefix(key.key.lowercased())
                })
            else { return false }
            index = match % rows.count
        }
        if multiple && modified && !key.modifiers.shiftKey {
            owner = select
            selection = selected(in: select)
            move(to: rows[index])
        } else {
            try choose(
                index,
                in: select,
                rows: rows,
                extend: key.modifiers.shiftKey,
                toggle: modified && multiple
            )
        }
        return true
    }

    private func choose(
        _ index: Int,
        in select: Node,
        rows: [Node],
        extend: Bool,
        toggle: Bool,
        all: Bool = false
    ) throws {
        let target = rows[index]
        let before = selected(in: select)
        let multiple = select["multiple"] != nil
        let range = multiple && extend
        let start =
            all ? 0 : rows.firstIndex { $0 === anchor } ?? rows.firstIndex(where: \.optionSelected) ?? index
        anchor = range ? rows[start] : target
        owner = select
        move(to: target)
        if !multiple {
            target.optionSelected = !toggle || !target.optionSelected
        } else if toggle && !range {
            target.optionSelected.toggle()
        } else {
            let bounds = range ? min(start, index)...max(start, index) : index...index
            for (position, row) in rows.enumerated() {
                let include = bounds.contains(position)
                if include || !toggle, row.optionSelected != include { row.optionSelected = include }
            }
        }
        selection = selected(in: select)
        if before != selection { try select.dispatchInputAndChange() }
    }
}
