/// The states that the form-state pseudo-classes of Selectors §13 and HTML §4.16.3 select. Nil
/// means that neither side of a pair, such as `:required` and `:optional`, applies to the element.
extension Node {
    package var isRequiredControl: Bool? {
        guard namespace == .html else { return nil }
        switch tag {
        case "select", "textarea": return self["required"] != nil
        case "input":
            switch inputType {
            case "hidden", "range", "color", "submit", "image", "reset", "button": return false
            default: return self["required"] != nil
            }
        default: return nil
        }
    }

    package var isReadWrite: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "input":
            switch inputType {
            case "hidden", "range", "color", "checkbox", "radio", "file", "submit", "image", "reset",
                "button":
                return false
            default: return self["readonly"] == nil && !isDisabledFormControl
            }
        case "textarea": return self["readonly"] == nil && !isDisabledFormControl
        default: return isEditable
        }
    }

    package var showsPlaceholder: Bool {
        guard namespace == .html, self["placeholder"] != nil else { return false }
        return (tag == "textarea" || blocksImplicitSubmission) && domControlValue == ""
    }

    /// The default button of a form, and the choices that a reset restores.
    package var isDefaultControl: Bool {
        guard namespace == .html else { return false }
        if tag == "option" { return self["selected"] != nil }
        if checkableType != nil { return self["checked"] != nil }
        guard isFormSubmitter, let form = formOwner else { return false }
        // Only a form with an ID can own a button outside its subtree.
        var pending = [form["id"] == nil ? form : form.root(composed: false)]
        while let node = pending.popLast() {
            if node.isFormSubmitter, node.formOwner === form { return node === self }
            pending.append(contentsOf: node.children.reversed())
        }
        return false
    }

    /// Whether the value of a control with range limits lies between them.
    package var isInRange: Bool? {
        guard tag == "input", willValidate else { return nil }
        let type = inputType
        // A slider has default limits and never leaves them.
        if type == "range" { return true }
        guard type == "number" || TemporalInput.types.contains(type),
            inputUnits(self["min"], type: type) != nil || inputUnits(self["max"], type: type) != nil
        else { return nil }
        return constraintFailures.isDisjoint(with: [.rangeUnderflow, .rangeOverflow])
    }

    /// HTML §4.10.18.4: whether the user changed the control or tried to submit it since the last reset.
    package var userValidity: Bool? {
        userActionState.contains(.interacted) ? constraintValidity : nil
    }

    /// Selectors §12.6. Lists and other controls without a picker are never open.
    package var isOpen: Bool {
        if isHTMLDetails || isHTMLDialog { return self["open"] != nil }
        return userActionState.contains(.pickerOpen)
    }

    /// A user's committed choice counts for `:user-valid` before its events run.
    package func dispatchUserInputAndChange() throws(DOMEventError) {
        userActionState.insert(.interacted)
        try dispatchInputAndChange()
    }

    /// A submission attempt lets every control of the form report its validity.
    package func markControlsInteracted() {
        for control in allFormControls where ["input", "select", "textarea"].contains(control.tag) {
            control.userActionState.insert(.interacted)
        }
    }
}

/// HTML §6.8.1: the keywords of `contenteditable`.
package enum EditingState: String {
    case enabled = "true"
    case plainText = "plaintext-only"
    case disabled = "false"
}

extension Node {
    package var editingState: EditingState? {
        guard let value = self["contenteditable"]?.asciiLowercased else { return nil }
        return value.isEmpty ? .enabled : EditingState(rawValue: value)
    }

    /// An element without its own state follows the nearest ancestor that has one.
    package var isEditable: Bool {
        if namespace == .html, isElement, nodeDocument?.designMode == true { return true }
        var current: Node? = self
        while let node = current {
            if node.namespace == .html, node.isElement, let state = node.editingState {
                return state != .disabled
            }
            current = node.parent
        }
        return false
    }
}
