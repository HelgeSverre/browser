import Foundation

/// A missing entry tracks the markup default. A clean entry can differ from
/// that default after a type or range change without setting the dirty flag.
final class ControlValue {
    let raw: String
    let dirty: Bool

    init(raw: String, dirty: Bool) {
        self.raw = raw
        self.dirty = dirty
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

    /// A textarea exposes LF in its API value. Single-line editors remove
    /// both CR and LF before computing the inserted length and caret offset.
    package func normalizedLineBreaks(in text: String) -> String {
        guard tag == "textarea" else { return text.withoutNewlines }
        guard text.utf8.contains(13) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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

    package var defaultControlValue: String {
        get {
            guard tag == "textarea" else { return self["value"] ?? "" }
            // HTML uses child text content here, not the text of all descendants.
            return children.lazy.filter { $0.tag == "#text" }.map(\.data).joined()
        }
        set {
            if tag == "textarea" {
                textContent = newValue
            } else {
                setAttribute("value", value: newValue)
            }
        }
    }

    /// HTML §4.10.5.4. A value write leaves the default untouched in value mode.
    package var controlValue: String {
        if tag == "textarea" {
            return normalizedLineBreaks(in: valueState?.raw ?? defaultControlValue)
        }
        let type = inputType
        switch ValueMode(type) {
        case .attribute: return defaultControlValue
        case .defaultOn: return self["value"] ?? "on"
        case .filename: return ""
        case .value: return valueState?.raw ?? sanitized(defaultControlValue, for: type)
        }
    }

    /// False means a script tried to set a nonempty file name. Assignments do
    /// not dispatch editing events, even when sanitization changes the value.
    @discardableResult
    package func setControlValue(_ value: String) -> Bool {
        if tag == "textarea" {
            writeControlText(value, moveCursor: true)
            return true
        }
        let type = inputType
        switch ValueMode(type) {
        case .filename: return value.isEmpty
        case .attribute, .defaultOn:
            let changed = self["value"]?.utf8.elementsEqual(value.utf8) != true
            defaultControlValue = value
            if changed { formControlStateChanged() }
        case .value:
            writeControlText(value, moveCursor: true)
        }
        return true
    }

    /// A range replacement computes its own final selection, avoiding any
    /// observable move to the end between the old and new ranges.
    @discardableResult
    func writeControlText(_ value: String, moveCursor: Bool) -> Bool {
        let old = controlValue
        let raw = tag == "textarea" ? value : sanitized(value, for: inputType)
        valueState = ControlValue(raw: raw, dirty: true)
        guard !controlValue.utf8.elementsEqual(old.utf8) else { return false }
        if moveCursor { moveTextCursorToEnd() }
        formControlStateChanged()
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
            if oldMode == .value, newMode == .attribute || newMode == .defaultOn, !prior.isEmpty {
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
        valueState = ControlValue(raw: next, dirty: true)
        formControlStateChanged()
        return true
    }

    package var rangeValue: RangeInputValue {
        rangeValue(current: valueState?.raw)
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

    private func sanitized(_ value: String, for type: String) -> String {
        switch type {
        case "text", "search", "password", "tel": return value.withoutNewlines
        case "url": return value.withoutNewlines.trimmingASCIIWhitespace
        case "email":
            let address = value.withoutNewlines
            guard self["multiple"] != nil else { return address.trimmingASCIIWhitespace }
            return address.utf8.split(separator: 44, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self).trimmingASCIIWhitespace }
                .joined(separator: ",")
        case "number": return HTMLNumber.parse(value, strict: true) == nil ? "" : value
        case "range": return rangeValue(current: value).serialized
        case "color":
            guard value.utf8.count == 7, value.first == "#",
                value.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit })
            else { return "#000000" }
            return value.asciiLowercased
        default: return value
        }
    }
}

extension String {
    fileprivate var withoutNewlines: String {
        guard utf8.contains(10) || utf8.contains(13) else { return self }
        return String(decoding: utf8.filter { $0 != 10 && $0 != 13 }, as: UTF8.self)
    }

    fileprivate var trimmingASCIIWhitespace: String {
        var bytes = utf8[...]
        while let first = bytes.first, isHTMLSpace(first) { bytes.removeFirst() }
        while let last = bytes.last, isHTMLSpace(last) { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }
}
