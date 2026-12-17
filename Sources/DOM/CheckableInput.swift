/// HTML §4.10.5. The checked attribute supplies a default, independent of the
/// checkedness exposed to listeners, selectors and layout.
struct CheckedState {
    var checked = false
    var dirty = false
    var indeterminate = false
}

extension Node {
    package var inputType: String {
        let type = self["type"]?.asciiLowercased ?? ""
        switch type {
        case "hidden", "search", "tel", "url", "email", "password", "date", "month", "week", "time",
            "datetime-local", "number", "range", "color", "checkbox", "radio", "file", "submit", "image",
            "reset", "button":
            return type
        default: return "text"
        }
    }

    package enum CheckableType: String {
        case checkbox, radio
    }

    package var checkableType: CheckableType? {
        guard tag == "input", namespace == .html, let type = self["type"] else { return nil }
        return CheckableType(rawValue: type.asciiLowercased)
    }

    package var inputChecked: Bool {
        get { checkedState.checked }
        set {
            checkedState.dirty = true
            let changed = checkedState.checked != newValue
            checkedState.checked = newValue
            if uncheckRadioPeers() != nil || changed { formControlStateChanged() }
        }
    }

    package var inputIndeterminate: Bool {
        get { checkedState.indeterminate }
        set {
            guard newValue != inputIndeterminate else { return }
            checkedState.indeterminate = newValue
            formControlStateChanged()
        }
    }

    package var matchesIndeterminate: Bool {
        switch checkableType {
        case .checkbox: inputIndeterminate
        case .radio: !inputChecked && !radioPeers.contains(where: \.inputChecked)
        case nil: namespace == .html && tag == "progress" && self["value"] == nil
        }
    }

    package var formOwner: Node? {
        if let id = self["form"], root(composed: true).tag == "#document" {
            guard !id.isEmpty,
                let first = root(composed: false).descendants.first(where: {
                    $0["id"]?.utf8.elementsEqual(id.utf8) == true
                }), first.namespace == .html, first.tag == "form"
            else { return nil }
            return first
        }
        var ancestor = parent
        while let node = ancestor {
            if node.namespace == .html && node.tag == "form" { return node }
            ancestor = node.parent
        }
        return nil
    }

    // HTML compares names by code point, including canonically distinct Unicode sequences.
    private var radioPeers: [Node] {
        guard checkableType == .radio, let name = self["name"], !name.isEmpty else { return [] }
        let tree = root(composed: false)
        let owner = formOwner
        return ([tree] + tree.descendants).filter {
            $0 !== self && $0.checkableType == .radio
                && $0["name"]?.utf8.elementsEqual(name.utf8) == true && $0.formOwner === owner
        }
    }

    @discardableResult
    private func uncheckRadioPeers() -> Node? {
        guard inputChecked else { return nil }
        var previous: Node?
        for peer in radioPeers where peer.inputChecked {
            previous = peer
            peer.checkedState.checked = false
        }
        return previous
    }

    func inputAttributeChanged(_ key: String, presenceChanged: Bool) {
        if key == "id" {
            reconcileExplicitRadioOwners()
            return
        }
        guard tag == "input", namespace == .html else { return }
        switch key {
        case "checked" where presenceChanged && !checkedState.dirty:
            checkedState.checked = self["checked"] != nil
        case "type", "name", "form": break
        default: return
        }
        if checkableType == .radio, self["form"] != nil { nodeDocument?.hasExplicitRadioOwners = true }
        uncheckRadioPeers()
    }

    // An ID change can associate a radio outside the form with a new owner.
    private func reconcileExplicitRadioOwners() {
        guard nodeDocument?.hasExplicitRadioOwners == true, root(composed: true).tag == "#document" else {
            return
        }
        for radio in root(composed: false).descendants where radio.inputChecked && radio["form"] != nil {
            radio.uncheckRadioPeers()
        }
    }

    func updateRadioGroups(adding added: [Node], removing removed: [Node]) {
        var changedIDs = false
        func visit(_ node: Node, inserted: Bool) {
            if nodeDocument?.hasExplicitRadioOwners == true, node["id"] != nil { changedIDs = true }
            for child in node.children.reversed() { visit(child, inserted: inserted) }
            guard node.checkableType == .radio else { return }
            if node["form"] != nil { nodeDocument?.hasExplicitRadioOwners = true }
            if inserted {
                if node.inputChecked, node.root(composed: true).tag == "#document" || node.formOwner != nil {
                    node.uncheckRadioPeers()
                }
            } else if node["form"] != nil {
                node.uncheckRadioPeers()
            }
        }
        for node in removed { visit(node, inserted: false) }
        // Last checked radio in tree order wins when a whole subtree connects.
        for node in added.reversed() { visit(node, inserted: true) }
        if changedIDs { reconcileExplicitRadioOwners() }
    }

    /// HTML §6.5. A nested call to click() on this same element is ignored.
    package func click() throws(DOMEventError) {
        guard !clickInProgress, !isDisabledFormControl else { return }
        clickInProgress = true
        defer { clickInProgress = false }
        let event = DOMEvent(type: "click", bubbles: true, cancelable: true)
        event.composed = true
        event.isTrusted = false
        event.mouse = MouseEventDetails()
        try dispatchEvent(event)
    }

    struct InputActivation {
        let input: Node
        let before: CheckedState
        let previousRadio: Node?

        init?(_ node: Node) {
            guard let type = node.checkableType, !node.isDisabledFormControl else { return nil }
            input = node
            before = input.checkedState
            switch type {
            case .checkbox:
                input.checkedState.checked.toggle()
                input.checkedState.indeterminate = false
                previousRadio = nil
            case .radio:
                input.checkedState.checked = true
                previousRadio = before.checked ? input : input.uncheckRadioPeers()
            }
            if input.inputChecked != before.checked {
                input.checkedState.dirty = true
                input.formControlStateChanged(committed: false)
            }
        }

        func finish(canceled: Bool) throws(DOMEventError) {
            guard let type = input.checkableType else { return }
            if canceled {
                defer { input.formControlStateChanged(committed: false) }
                switch type {
                case .checkbox:
                    input.checkedState.checked = before.checked
                    input.checkedState.indeterminate = before.indeterminate
                case .radio:
                    if let previousRadio,
                        previousRadio === input || input.radioPeers.contains(where: { $0 === previousRadio })
                    {
                        previousRadio.checkedState.checked = true
                        previousRadio.uncheckRadioPeers()
                    } else {
                        input.checkedState.checked = false
                    }
                }
                return
            }
            guard before.checked != input.inputChecked, !input.isDisabledFormControl,
                input.root(composed: true).tag == "#document"
            else { return }
            input.formControlStateChanged()
            try input.dispatchInputAndChange()
        }
    }

    private func dispatchInputAndChange() throws(DOMEventError) {
        let input = DOMEvent(type: "input", bubbles: true)
        input.composed = true
        try dispatchEvent(input)
        try dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }
}
