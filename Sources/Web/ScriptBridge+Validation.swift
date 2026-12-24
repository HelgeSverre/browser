import DOM
import JavaScript

extension Node {
    /// Use the web platform parsers for both scripted and scriptless documents.
    func installControlValidators() {
        isAbsoluteURL = { URLRecord.parse($0) != nil }
        func string(_ value: DOMString) -> JSString {
            switch value {
            case .unicode(let text): return JSString(text)
            case .unpaired(let units): return JSString(utf16: units)
            }
        }
        compilePattern = { source in
            guard let pattern = try? JSWholePattern(string(source)) else { return nil }
            return { (try? pattern.matches(string($0))) ?? true }
        }
    }
}

private final class ValidityState {
    let control: Node

    init(_ control: Node) { self.control = control }
}

extension ScriptBridge {
    func installValidityState() -> JSObject {
        context.installHostInterface("ValidityState") { prototype in
            func failures(_ receiver: JSValue) throws -> ConstraintFailures {
                guard case .object(let object) = receiver, let state = object.hostState as? ValidityState
                else {
                    throw JSError.type("Expected a ValidityState")
                }
                return state.control.constraintFailures
            }
            let flags: [(String, ConstraintFailures)] = [
                ("valueMissing", .valueMissing), ("typeMismatch", .typeMismatch),
                ("patternMismatch", .patternMismatch), ("tooLong", .tooLong), ("tooShort", .tooShort),
                ("rangeUnderflow", .rangeUnderflow), ("rangeOverflow", .rangeOverflow),
                ("stepMismatch", .stepMismatch), ("badInput", .badInput), ("customError", .customError),
            ]
            for (name, flag) in flags {
                prototype.getter(name) { .boolean(try failures($0).contains(flag)) }
            }
            prototype.getter("valid") { .boolean(try failures($0).isEmpty) }
        }
    }

    func makeValidityState(for control: Node, prototype: JSObject) -> JSValue {
        let state = context.makeHostObject(prototype: prototype)
        state.hostState = ValidityState(control)
        return .object(state)
    }

    func installValidation(_ prototype: JSHostInterface, kind: WebInterface, validityPrototype: JSObject) {
        prototype.method("checkValidity", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return .boolean(try wrappedElement(receiver, as: kind).checkValidity())
        }
        prototype.method("reportValidity", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let element = try wrappedElement(receiver, as: kind)
            return .boolean(try element.checkValidity { self.focus.focus($0, visible: true) })
        }
        guard kind != .webHTMLFormElement else { return }
        if kind == .webHTMLInputElement {
            reflectString("pattern", on: prototype, kind: kind)
        }
        if kind == .webHTMLFieldSetElement {
            reflectBoolean("disabled", on: prototype, kind: kind)
        }
        if kind == .webHTMLInputElement || kind == .webHTMLTextAreaElement {
            installLengthLimits(prototype, kind: kind)
        }
        if kind == .webHTMLInputElement || kind == .webHTMLTextAreaElement || kind == .webHTMLSelectElement {
            reflectBoolean("required", on: prototype, kind: kind)
        }
        let cache = JSHostSlot("validity")
        prototype.getter("validity") { [weak self] receiver in
            guard let self, case .object(let object) = receiver else {
                throw JSError.type("Expected a control")
            }
            let control = try wrappedElement(receiver, as: kind)
            if let state = cache[object] { return state }
            let state = makeValidityState(for: control, prototype: validityPrototype)
            cache[object] = state
            return state
        }
        prototype.getter("validationMessage") { [weak self] receiver in
            guard let self else { return .undefined }
            return .domString(try wrappedElement(receiver, as: kind).validationMessage)
        }
        prototype.getter("willValidate") { [weak self] receiver in
            guard let self else { return .undefined }
            return .boolean(try wrappedElement(receiver, as: kind).willValidate)
        }
        prototype.method("setCustomValidity", length: 1) { [weak self] receiver, args in
            guard let self else { return .undefined }
            let element = try wrappedElement(receiver, as: kind)
            guard let message = args.first else { throw JSError.type("Missing message") }
            element.customValidity = try context.domString(message)
            return .undefined
        }
    }

    private func installLengthLimits(_ prototype: JSHostInterface, kind: WebInterface) {
        for name in ["minLength", "maxLength"] {
            let attribute = name.asciiLowercased
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let control = try wrappedElement(receiver, as: kind)
                    return .number(Double(control.nonNegativeInteger(attribute) ?? -1))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let control = try wrappedElement(receiver, as: kind)
                    let limit = try context.int32(value)
                    guard limit >= 0 else {
                        throw JSHostException("IndexSizeError", "Expected a non-negative length")
                    }
                    control.setAttribute(attribute, value: String(limit))
                    attributeDidChange(attribute, on: control)
                }
            )
        }
    }
}
