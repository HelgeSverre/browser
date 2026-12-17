/// Text sent to the editing host before and after a change. Deletion has
/// no text, which is distinct from an insertion of an empty string.
package struct InputEventDetails: Sendable {
    package let data: String?
    package let inputType: String
    package let isComposing: Bool

    package init(data: String?, inputType: String, isComposing: Bool = false) {
        self.data = data
        self.inputType = inputType
        self.isComposing = isComposing
    }
}

package enum CompositionPhase: String, Sendable {
    case start = "compositionstart"
    case update = "compositionupdate"
    case end = "compositionend"
}

extension Node {
    /// Only compositionstart can prevent a session from starting. The editor
    /// supplies the text for each phase and owns any resulting control changes.
    @discardableResult
    package func dispatchComposition(_ phase: CompositionPhase, data: String) throws(DOMEventError) -> Bool {
        let event = DOMEvent(type: phase.rawValue, bubbles: true, cancelable: phase == .start)
        event.composed = true
        event.compositionData = data
        return try dispatchEvent(event)
    }

    /// A committed choice fires two plain events. Only input is composed.
    package func dispatchInputAndChange() throws(DOMEventError) {
        let input = DOMEvent(type: "input", bubbles: true)
        input.composed = true
        try dispatchEvent(input)
        try dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }

    /// Return false when a listener prevented the edit. An IME composition
    /// update cannot be canceled (Input Events Level 2, section 6.1.2).
    package func dispatchBeforeInput(_ details: InputEventDetails) throws(DOMEventError) -> Bool {
        let event = DOMEvent(
            type: "beforeinput",
            bubbles: true,
            cancelable: details.inputType != "insertCompositionText"
        )
        event.composed = true
        event.input = details
        return try dispatchEvent(event)
    }

    package func dispatchInput(_ details: InputEventDetails) throws(DOMEventError) {
        let event = DOMEvent(type: "input", bubbles: true)
        event.composed = true
        event.input = details
        try dispatchEvent(event)
    }
}
