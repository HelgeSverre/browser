import Foundation
import Platform

/// A missing entry tracks the markup default. A clean entry can differ from
/// that default after a type or range change without setting the dirty flag.
final class ControlValue {
    let raw: DOMString
    let dirty: Bool
    let userEdited: Bool
    let numberDraft: DOMString?

    init(raw: DOMString, dirty: Bool, userEdited: Bool = false, numberDraft: DOMString? = nil) {
        self.numberDraft = numberDraft
        self.raw = raw
        self.dirty = dirty
        self.userEdited = userEdited
    }
}

extension Node {
    private enum ValueMode {
        case value, attribute, defaultOn, filename

        init(_ type: String) {
            switch type {
            case "hidden", "button", "submit", "reset", "image": self = .attribute
            case "checkbox", "radio": self = .defaultOn
            case "file": self = .filename
            default: self = .value
            }
        }
    }

    package var inputType: String {
        Self.inputType(for: self["type"])
    }

    package var isPasswordField: Bool {
        tag == "input" && namespace == .html && inputType == "password"
    }

    package var isButtonInput: Bool {
        namespace == .html && tag == "input" && ["submit", "reset", "button"].contains(inputType)
    }

    /// HTML rendering rules for submit, reset, and button input labels: an
    /// explicit `value` attribute wins (including empty), otherwise submit and
    /// reset fall back to their default labels.
    package var buttonInputLabel: String {
        guard isButtonInput else { return "" }
        if let explicit = attributeList[dom: QualifiedName("value")]?.text { return explicit }
        switch inputType {
        case "submit": return "Submit"
        case "reset": return "Reset"
        default: return ""
        }
    }

    /// A textarea exposes LF in its API value. Single-line editors remove
    /// both CR and LF before computing the inserted length and caret offset.
    package func normalizedLineBreaks(in text: String) -> String {
        DOMString.unicode(text).normalizingLineBreaks(multiline: tag == "textarea").text
    }

    private static func inputType(for attribute: String?) -> String {
        let type = attribute?.asciiLowercased ?? ""
        switch type {
        case "hidden", "search", "tel", "url", "email", "password", "date", "month", "week", "time",
            "datetime-local", "number", "range", "color", "checkbox", "radio", "file", "submit", "image",
            "reset", "button":
            return type
        default: return "text"
        }
    }

    package var defaultControlValue: DOMString {
        get {
            guard tag == "textarea" else { return attributeList[dom: QualifiedName("value")] ?? "" }
            return domChildTextContent
        }
        set {
            if tag == "textarea" {
                domTextContent = newValue
            } else {
                updateAttribute(QualifiedName("value"), value: newValue)
            }
        }
    }

    /// HTML §4.10.5.4. A value write leaves the default untouched in value mode.
    package var controlValue: String { domControlValue.text }

    /// Keep incomplete numeric input visible to the editor while its form value is empty.
    package var editingValue: DOMString { valueState?.numberDraft ?? domControlValue }

    package var domControlValue: DOMString {
        if tag == "textarea" {
            return (valueState?.raw ?? defaultControlValue).normalizingLineBreaks(multiline: true)
        }
        let type = inputType
        switch ValueMode(type) {
        case .attribute: return defaultControlValue
        case .defaultOn: return attributeList[dom: QualifiedName("value")] ?? "on"
        case .filename: return ""
        case .value: return valueState?.raw ?? sanitized(defaultControlValue, for: type)
        }
    }

    /// False means a script tried to set a nonempty file name. Assignments do
    /// not dispatch editing events, even when sanitization changes the value.
    @discardableResult
    package func setControlValue(_ value: String) -> Bool {
        setDOMControlValue(.unicode(value))
    }

    @discardableResult
    package func setDOMControlValue(_ value: DOMString) -> Bool {
        if tag == "textarea" {
            writeControlText(value, moveCursor: true)
            return true
        }
        let type = inputType
        switch ValueMode(type) {
        case .filename: return value == ""
        case .attribute, .defaultOn:
            let changed = attributeList[dom: QualifiedName("value")] != value
            defaultControlValue = value
            if changed { formControlStateChanged() }
        case .value:
            writeControlText(value, moveCursor: true)
        }
        return true
    }

    /// A range replacement computes its own final selection, avoiding any
    /// observable move to the end between the old and new ranges.
    /// Returns nil for rejected edits so callers preserve the current selection.
    @discardableResult
    func writeControlText(_ value: DOMString, moveCursor: Bool, userEdited: Bool = false) -> Bool? {
        let old = editingValue
        let raw = tag == "textarea" ? value : sanitized(value, for: inputType)
        var draft: DOMString?
        if userEdited, tag == "input", inputType == "number", raw == "", value != "" {
            // Accept an unfinished sign, fraction or exponent. Inserting unrelated
            // text must not erase a previously valid number.
            guard
                value.text.wholeMatch(of: /-?(?:[0-9]*\.?|(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)[eE][+-]?[0-9]*)/)
                    != nil
            else { return nil }
            draft = value
        }
        let wasUserEdited = valueState?.userEdited == true
        valueState = ControlValue(raw: raw, dirty: true, userEdited: userEdited, numberDraft: draft)
        guard editingValue != old else {
            if wasUserEdited != userEdited { textControlChanged() }
            return false
        }
        if moveCursor { moveTextCursorToEnd() }
        textControlChanged()
        return true
    }

    func valueAttributeChanged(_ key: String, oldValue: String?) {
        guard tag == "input", namespace == .html else { return }
        let type = inputType
        if key == "type" {
            let oldType = Self.inputType(for: oldValue)
            guard type != oldType else { return }
            let oldMode = ValueMode(oldType)
            let newMode = ValueMode(type)
            let wasDirty = valueState?.dirty == true
            let prior = valueState?.raw ?? sanitized(defaultControlValue, for: oldType)
            valueState = nil
            if oldMode == .value, newMode == .attribute || newMode == .defaultOn, prior != "" {
                defaultControlValue = prior
            } else if oldMode == .value, newMode == .value, wasDirty {
                valueState = ControlValue(raw: sanitized(prior, for: type), dirty: true)
            }
            // Switching to a type that supports setRangeText starts with the
            // caret at zero, even when the previous type had a native editor.
            if !Self.supportsTextSelection(oldType), Self.supportsTextSelection(type) {
                textSelection = nil
            } else {
                clampTextSelection()
            }
        } else if key == "value", valueState?.dirty != true {
            valueState = nil
            clampTextSelection()
        } else if type == "range", ["min", "max", "step", "value"].contains(key) {
            let initial = valueState?.raw ?? defaultControlValue
            valueState = ControlValue(raw: sanitized(initial, for: type), dirty: valueState?.dirty == true)
        } else if type == "email", key == "multiple" {
            if let state = valueState {
                valueState = ControlValue(raw: sanitized(state.raw, for: type), dirty: state.dirty)
            }
            clampTextSelection()
        }
    }

    package var isRangeInput: Bool {
        tag == "input" && namespace == .html && inputType == "range"
    }

    /// A pointer move that snaps back to the same step is not an edit.
    package func editRange(_ proposed: Double) -> Bool {
        let next = rangeValue(current: String(proposed)).serialized
        guard next != controlValue else { return false }
        valueState = ControlValue(raw: .unicode(next), dirty: true)
        formControlStateChanged()
        return true
    }

    package var rangeValue: RangeInputValue {
        rangeValue(current: valueState?.raw.text)
    }

    private func rangeValue(current: String?) -> RangeInputValue {
        RangeInputValue(
            minimum: self["min"],
            maximum: self["max"],
            value: self["value"],
            step: self["step"],
            current: current
        )
    }

    private func sanitized(_ value: DOMString, for type: String) -> DOMString {
        switch type {
        case "text", "search", "password", "tel": return value.normalizingLineBreaks(multiline: false)
        case "url", "email":
            let address = value.normalizingLineBreaks(multiline: false)
            return address.trimmingAddresses(multiple: type == "email" && self["multiple"] != nil)
        case "number": return HTMLNumber.parse(value.text, strict: true) == nil ? "" : value
        case "date", "time", "datetime-local", "week", "month":
            return .unicode(TemporalInput(value.text, type: type)?.serialized ?? "")
        case "range": return .unicode(rangeValue(current: value.text).serialized)
        case "color": return .unicode(Self.sanitizedColorInput(value.text))
        default: return value
        }
    }

    private static func sanitizedColorInput(_ source: String) -> String {
        let value = source.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\u{c}"))
            .asciiLowercased
        if value.utf8.count == 7, value.first == "#",
            value.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit })
        {
            return value
        }
        guard let rgb = CSSNamedColors.rgb[value] else { return "#000000" }
        return String(format: "#%06x", rgb)
    }
}

extension DOMString {
    func normalizingLineBreaks(multiline: Bool) -> DOMString {
        switch self {
        case .unicode(let text):
            guard text.utf8.contains(13) || (!multiline && text.utf8.contains(10)) else { return self }
        case .unpaired(let units):
            guard units.contains(13) || (!multiline && units.contains(10)) else { return self }
        }
        // Stripping a newline can join a high and a low surrogate into a pair.
        let units = utf16
        if !multiline { return DOMString(utf16: units.filter { $0 != 10 && $0 != 13 }) }
        var result: [UInt16] = []
        for (index, unit) in units.enumerated() {
            if unit == 10, index > 0, units[index - 1] == 13 { continue }
            result.append(unit == 13 ? 10 : unit)
        }
        return DOMString(utf16: result)
    }

    fileprivate func trimmingAddresses(multiple: Bool) -> DOMString {
        func trimmed(_ slice: ArraySlice<UInt16>) -> ArraySlice<UInt16> {
            var units = slice
            while let first = units.first, isHTMLSpace(UInt8(clamping: first)) { units.removeFirst() }
            while let last = units.last, isHTMLSpace(UInt8(clamping: last)) { units.removeLast() }
            return units
        }
        if case .unicode(let text) = self, !text.utf8.contains(where: isHTMLSpace) { return self }
        if !multiple { return DOMString(utf16: Array(trimmed(utf16[...]))) }
        let parts = utf16.split(separator: 44, omittingEmptySubsequences: false)
        return DOMString(utf16: Array(parts.map(trimmed).joined(separator: [44])))
    }
}
