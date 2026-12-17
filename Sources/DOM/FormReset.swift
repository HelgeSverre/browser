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
                control.resetControlValue()
                if control.tag == "input" { control.resetCheckedness() }
            case "select" where control.formOwner === self:
                control.resetOptions()
            default: continue
            }
        }
    }

    private func resetControlValue() {
        guard valueState != nil else { return }
        let prior = controlValue
        // A clean value follows the latest default through the usual sanitizer.
        valueState = nil
        if !prior.utf8.elementsEqual(controlValue.utf8) { formControlStateChanged() }
    }

    /// Capture the button on the original path, even when a nested element
    /// receives the click. Its type, disabled state and owner remain live.
    static func activationButton(on path: [DOMEventTarget], bubbles: Bool) -> Node? {
        for case let node as Node in path {
            if node.namespace == .html {
                switch node.tag {
                case "button", "input": return node
                case "a" where node["href"] != nil: return nil
                default: break
                }
            }
            if !bubbles { break }
        }
        return nil
    }

    func activateResetButton() throws(DOMEventError) {
        guard self["type"]?.asciiLowercased == "reset", !isDisabledFormControl else { return }
        try formOwner?.resetForm()
    }
}
