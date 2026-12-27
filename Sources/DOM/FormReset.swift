extension Node {
    /// HTML §4.10.3 and §4.10.23. A listener may change defaults and form
    /// owners, or cancel the entire operation before any control is reset.
    package func resetForm() throws(DOMEventError) {
        guard !resetInProgress else { return }
        resetInProgress = true
        defer { resetInProgress = false }
        guard try dispatchEvent(DOMEvent(type: "reset", bubbles: true, cancelable: true)) else { return }

        for control in root(composed: false).descendants where control.namespace == .html {
            switch control.tag {
            case "input", "textarea":
                guard control.formOwner === self else { continue }
                control.userActionState.remove([.interacted, .edited])
                control.resetControlValue()
                if control.tag == "input" { control.resetCheckedness() }
            case "select" where control.formOwner === self:
                control.userActionState.remove(.interacted)
                control.resetOptions()
            default:
                if control.isFormAssociatedCustomElement, control.formOwner === self {
                    nodeDocument?.resetCustomControl?(control)
                }
            }
        }
    }

    private func resetControlValue() {
        guard valueState != nil else { return }
        let prior = domControlValue
        // A clean value follows the latest default through the usual sanitizer.
        valueState = nil
        clampTextSelection()
        if prior != domControlValue { textControlChanged() }
    }
}
