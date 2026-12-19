import DOM
import JavaScript

/// Pointer Events §10. The host reports the mouse only. Its pointer stays
/// active for the lifetime of the document, so its id is always known.
final class PointerCapture {
    static let mousePointerID = 1

    /// The mouse is in the active buttons state between press and release.
    var pressed = false
    /// The pending pointer capture target override.
    var pending: Node?
    /// The pointer capture target override that retargets pointer events.
    var target: Node?

    func isActive(_ pointerID: Int) -> Bool { pointerID == Self.mousePointerID }

    func details(buttons: Int) -> PointerEventDetails {
        var details = PointerEventDetails()
        details.pointerId = Self.mousePointerID
        details.pointerType = "mouse"
        details.isPrimary = true
        // §4.1.2. Hardware without pressure reports 0.5 while a button is down.
        details.pressure = buttons == 0 ? 0 : 0.5
        return details
    }
}

extension ScriptBridge {
    func installPointerCapture(on prototype: JSHostInterface) {
        func arguments(_ receiver: JSValue, _ values: [JSValue]) throws -> (Node, Int) {
            let element = try wrappedElement(from: receiver)
            guard let first = values.first else { throw JSError.type("Missing pointerId") }
            let pointerID = Int(try context.int32(first))
            guard pointerCapture.isActive(pointerID) else {
                throw JSHostException("NotFoundError", "No active pointer with that id")
            }
            return (element, pointerID)
        }
        // §10.1.1. A pointer without pressed buttons or from another document
        // leaves the pending capture unchanged.
        prototype.method("setPointerCapture", length: 1) { [weak self] receiver, values in
            guard let self else { return .undefined }
            let (element, _) = try arguments(receiver, values)
            guard element.root(composed: true).tag == "#document" else {
                throw JSHostException("InvalidStateError", "The element is not connected")
            }
            if pointerCapture.pressed, element.nodeDocument === document { pointerCapture.pending = element }
            return .undefined
        }
        prototype.method("releasePointerCapture", length: 1) { [weak self] receiver, values in
            guard let self else { return .undefined }
            let (element, _) = try arguments(receiver, values)
            if pointerCapture.pending === element { pointerCapture.pending = nil }
            return .undefined
        }
        prototype.method("hasPointerCapture", length: 1) { [weak self] receiver, values in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            guard let first = values.first else { throw JSError.type("Missing pointerId") }
            let pointerID = Int(try context.int32(first))
            return .boolean(pointerCapture.isActive(pointerID) && pointerCapture.pending === element)
        }
    }
}
