import Foundation

/// HTML §4.10.21. A control can have several failures simultaneously, even
/// when it is barred from interactive validation.
package struct ConstraintFailures: OptionSet, Sendable {
    package let rawValue: UInt16
    package init(rawValue: UInt16) { self.rawValue = rawValue }

    package static let valueMissing = Self(rawValue: 1 << 0)
    package static let typeMismatch = Self(rawValue: 1 << 1)
    package static let patternMismatch = Self(rawValue: 1 << 2)
    package static let tooLong = Self(rawValue: 1 << 3)
    package static let tooShort = Self(rawValue: 1 << 4)
    package static let rangeUnderflow = Self(rawValue: 1 << 5)
    package static let rangeOverflow = Self(rawValue: 1 << 6)
    package static let stepMismatch = Self(rawValue: 1 << 7)
    package static let badInput = Self(rawValue: 1 << 8)
    package static let customError = Self(rawValue: 1 << 9)
}

extension Node {
    package var willValidate: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "input":
            if self["readonly"] != nil || ["hidden", "reset", "button"].contains(inputType) { return false }
        case "textarea": if self["readonly"] != nil { return false }
        case "button": if !isFormSubmitter { return false }
        case "select": break
        default: return false
        }
        return !isDisabledFormControl
            && !elementAncestors.contains { $0.namespace == .html && $0.tag == "datalist" }
    }

    /// Barred controls match neither :valid nor :invalid.
    package var constraintValidity: Bool? {
        guard namespace == .html else { return nil }
        switch tag {
        case "form": return !allFormControls.contains { $0.isInvalidControl }
        case "fieldset": return !descendants.contains { $0.isInvalidControl }
        default: return willValidate ? constraintFailures.isEmpty : nil
        }
    }

    private var isInvalidControl: Bool { willValidate && !constraintFailures.isEmpty }

    package var validationMessage: DOMString {
        guard willValidate else { return "" }
        if customValidity != "" { return customValidity.normalizingLineBreaks(multiline: true) }
        let failures = constraintFailures
        if failures.contains(.valueMissing) {
            if tag == "select" || checkableType != nil { return "Please select an option." }
            if inputType == "file" { return "Please select a file." }
            return "Please fill out this field."
        }
        if failures.contains(.typeMismatch) {
            return inputType == "url" ? "Please enter a URL." : "Please enter an email address."
        }
        if failures.contains(.patternMismatch) { return "Please match the requested format." }
        if failures.contains(.tooLong) { return "Please shorten this text." }
        if failures.contains(.tooShort) { return "Please lengthen this text." }
        if failures.contains(.rangeUnderflow) { return "The value is below the minimum." }
        if failures.contains(.rangeOverflow) { return "The value is above the maximum." }
        if !failures.isEmpty { return "Please enter a valid value." }
        return ""
    }

    package var constraintFailures: ConstraintFailures {
        var failures: ConstraintFailures = customValidity == "" ? [] : [.customError]
        let required = self["required"] != nil
        if tag == "select" {
            if required && selectionMissing { failures.insert(.valueMissing) }
            return failures
        }
        guard tag == "input" || tag == "textarea" else { return failures }
        let type = tag == "textarea" ? "textarea" : inputType
        switch type {
        case "checkbox":
            if required && !inputChecked { failures.insert(.valueMissing) }
        case "radio":
            if !inputChecked, self["name"]?.isEmpty == false {
                let peers = radioPeers
                if !peers.contains(where: \.inputChecked),
                    required || peers.contains(where: { $0["required"] != nil })
                {
                    failures.insert(.valueMissing)
                }
            }
        case "file":
            // File controls currently expose an empty file selection.
            if required { failures.insert(.valueMissing) }
        case "hidden", "reset", "button", "submit", "image", "color", "range": break
        default:
            let value = domControlValue
            if value == "" {
                if required && !isDisabledFormControl && self["readonly"] == nil {
                    failures.insert(.valueMissing)
                }
            } else if isTextEntryControl {
                failures.formUnion(textFailures(value, type: type))
            } else {
                failures.formUnion(numericFailures(value.text, type: type))
            }
        }
        return failures
    }

    private var selectionMissing: Bool {
        guard let choice = options.first(where: \.optionSelected) else { return true }
        // The first option can be a placeholder through wrappers unless an optgroup owns it.
        return isDropDownSelect && choice === options.first && choice.optionGroup == nil
            && choice.optionValue.isEmpty
    }

    package func lengthLimit(_ attribute: String) -> Int? {
        guard let raw = self[attribute] else { return nil }
        var bytes = raw.utf8.drop(while: isHTMLSpace)
        if bytes.first == 43 { bytes = bytes.dropFirst() }
        let digits = bytes.prefix { (48...57).contains($0) }
        return Int32(String(decoding: digits, as: UTF8.self)).map(Int.init)
    }

    private func textFailures(_ value: DOMString, type: String) -> ConstraintFailures {
        var failures: ConstraintFailures = []
        // The length constraints apply only after a change by the user.
        if valueState?.userEdited == true {
            let length = value.utf16Count
            if let min = lengthLimit("minlength"), length < min { failures.insert(.tooShort) }
            if let max = lengthLimit("maxlength"), length > max { failures.insert(.tooLong) }
        }
        if type == "url" {
            let valid = nodeDocument?.isAbsoluteURL?(value.text) ?? (URL(string: value.text)?.scheme != nil)
            if !valid { failures.insert(.typeMismatch) }
        }
        let multiple = type == "email" && self["multiple"] != nil
        if type != "textarea", let pattern = attributeList[dom: QualifiedName("pattern")],
            let matches = nodeDocument?.compilePattern?(pattern)
        {
            if multiple {
                let addresses = value.utf16.split(separator: 44, omittingEmptySubsequences: false)
                if !addresses.allSatisfy({ matches(DOMString(utf16: Array($0))) }) {
                    failures.insert(.patternMismatch)
                }
            } else if !matches(value) {
                failures.insert(.patternMismatch)
            }
        }
        if type == "email" {
            let text = value.text
            let addresses =
                multiple ? text.split(separator: ",", omittingEmptySubsequences: false) : [text[...]]
            // HTML's e-mail address grammar limits each DNS label to 63 characters.
            if !addresses.allSatisfy({ address in
                address.wholeMatch(
                    of:
                        /[a-zA-Z0-9.!#$%&'*+\/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*/
                ) != nil
            }) {
                failures.insert(.typeMismatch)
            }
        }
        return failures
    }

    private func numericFailures(_ text: String, type: String) -> ConstraintFailures {
        func units(_ value: String?) -> Double? {
            guard let value else { return nil }
            if type == "number" { return HTMLNumber.parse(value) }
            return TemporalInput(value, type: type)?.units
        }
        guard let value = units(text) else { return [] }
        let minimum = units(self["min"])
        let maximum = units(self["max"])
        var failures: ConstraintFailures = []
        if type == "time", let minimum, let maximum, minimum > maximum {
            // A reversed time interval crosses midnight. Values in the
            // excluded gap are both below the minimum and above the maximum.
            if value > maximum && value < minimum { failures.formUnion([.rangeUnderflow, .rangeOverflow]) }
        } else {
            if let minimum, value < minimum { failures.insert(.rangeUnderflow) }
            if let maximum, value > maximum { failures.insert(.rangeOverflow) }
        }
        guard self["step"]?.asciiLowercased != "any" else { return failures }
        let base = minimum ?? units(self["value"]) ?? 0
        let fallback: Double = type == "time" || type == "datetime-local" ? 60 : 1
        let requested = HTMLNumber.parse(self["step"]) ?? fallback
        let step = requested > 0 ? requested : fallback
        if !Self.isStepAligned(value, base: base, step: step) { failures.insert(.stepMismatch) }
        return failures
    }

    /// Compare decimal multiples before falling back to the binary value
    /// when the input lies outside the representable Decimal range.
    private static func isStepAligned(_ value: Double, base: Double, step: Double) -> Bool {
        if let decimal = Decimal(string: String(value)), let origin = Decimal(string: String(base)),
            let increment = Decimal(string: String(step)), increment > 0
        {
            var steps = (decimal - origin) / increment
            if !steps.isNaN {
                var rounded = Decimal()
                NSDecimalRound(&rounded, &steps, 0, .plain)
                return rounded == steps
            }
        }
        let steps = (value - base) / step
        return steps.rounded() == steps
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
