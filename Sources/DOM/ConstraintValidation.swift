import Foundation

extension Node {
    /// HTML §4.10.21. Barred controls match neither :valid nor :invalid.
    package var willValidate: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "input":
            switch inputType {
            case "hidden", "reset", "button": return false
            case "checkbox", "radio", "file", "submit", "image", "color", "range": break
            default: if self["readonly"] != nil { return false }
            }
        case "textarea": if self["readonly"] != nil { return false }
        case "button": if !isFormSubmitter { return false }
        case "select": break
        default: return false
        }
        return !isDisabledFormControl
            && !elementAncestors.contains { $0.namespace == .html && $0.tag == "datalist" }
    }

    package var constraintValidity: Bool? {
        guard namespace == .html else { return nil }
        switch tag {
        case "form": return !allFormControls.contains { $0.isInvalidControl }
        case "fieldset": return !descendants.contains { $0.isInvalidControl }
        default: return willValidate ? satisfiesConstraints : nil
        }
    }

    private var isInvalidControl: Bool { willValidate && !satisfiesConstraints }

    private var satisfiesConstraints: Bool {
        guard customValidity.isEmpty else { return false }
        let required = self["required"] != nil
        switch tag {
        case "textarea": return !required || !controlValue.isEmpty
        case "select":
            guard required else { return true }
            guard let choice = options.first(where: \.optionSelected) else { return false }
            // Only a drop-down's first direct option can be a placeholder.
            return !isDropDownSelect || choice !== options.first || choice.parent !== self
                || !choice.optionValue.isEmpty
        case "input":
            let type = inputType
            switch type {
            case "checkbox": return !required || inputChecked
            case "radio":
                if inputChecked { return true }
                let peers = radioPeers
                return peers.contains(where: \.inputChecked)
                    || (!required && !peers.contains { $0["required"] != nil })
            case "submit", "image", "color", "range": return true
            default: break
            }
            let value = controlValue
            if value.isEmpty { return !required }
            switch type {
            case "email":
                // HTML's e-mail address grammar limits each DNS label to 63 characters.
                let addresses =
                    self["multiple"] == nil
                    ? [value[...]] : value.split(separator: ",", omittingEmptySubsequences: false)
                return addresses.allSatisfy { address in
                    address.wholeMatch(
                        of:
                            /[a-zA-Z0-9.!#$%&'*+\/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*/
                    ) != nil
                }
            case "url": return URL(string: value)?.scheme != nil
            case "number":
                guard let number = HTMLNumber.parse(value) else { return false }
                if let min = HTMLNumber.parse(self["min"]), number < min { return false }
                if let max = HTMLNumber.parse(self["max"]), number > max { return false }
                guard self["step"]?.asciiLowercased != "any" else { return true }
                let base = HTMLNumber.parse(self["min"]) ?? HTMLNumber.parse(self["value"]) ?? 0
                let step = HTMLNumber.parse(self["step"]) ?? 1
                let steps = (number - base) / (step > 0 ? step : 1)
                return abs(steps.rounded() - steps) <= steps.ulp
            default: return true
            }
        default: return true
        }
    }

    /// Collect every failure before firing invalid. A handler can change a
    /// later control's value or owner without changing this validation pass.
    package func checkValidity(report: ((Node) -> Void)? = nil) throws(DOMEventError) -> Bool {
        let controls = tag == "form" ? allFormControls : [self]
        let invalid = controls.filter(\.isInvalidControl)
        var firstUnhandled: Node?
        for control in invalid {
            if try control.dispatchEvent(DOMEvent(type: "invalid", cancelable: true)),
                firstUnhandled == nil
            {
                firstUnhandled = control
            }
        }
        if let firstUnhandled { report?(firstUnhandled) }
        return invalid.isEmpty
    }
}
