import DOM
import JavaScript

/// The submission value of a form-associated custom element.
enum SubmittedValue: CustomFormValue {
    case text(String)
    case file(ScriptBlob)
    case entries([FormEntry])

    func entries(named name: String) -> [FormEntry] {
        if case .entries(let entries) = self { return entries }
        guard !name.isEmpty else { return [] }
        switch self {
        case .text(let text): return [FormEntry(name, text)]
        case .file(let file): return [FormEntry(name, file: file)]
        case .entries(let entries): return entries
        }
    }
}

/// HTML §4.13.7. State lives on the element's node, so the engine sees it
/// without the script object. The wrapper slot keeps the element's identity
/// while script holds only the internals.
private final class ElementInternals {
    let element: Node

    init(_ element: Node) { self.element = element }

    static func element(of receiver: JSValue) throws -> Node {
        guard case .object(let object) = receiver, let internals = object.hostState as? ElementInternals
        else {
            throw JSError.type("Expected an ElementInternals")
        }
        return internals.element
    }

    static func control(of receiver: JSValue) throws -> Node {
        let element = try element(of: receiver)
        guard element.isFormAssociatedCustomElement else {
            throw JSHostException("NotSupportedError", "The element is not form-associated")
        }
        return element
    }
}

private final class CustomStateSet {
    let element: Node

    init(_ element: Node) { self.element = element }

    static func element(of receiver: JSValue) throws -> Node {
        guard case .object(let object) = receiver, let set = object.hostState as? CustomStateSet else {
            throw JSError.type("Expected a CustomStateSet")
        }
        return set.element
    }
}

private final class CustomStateCursor {
    var element: Node?
    let pairs: Bool
    var last: UInt64 = 0

    init(_ element: Node, pairs: Bool) {
        self.element = element
        self.pairs = pairs
    }
}

extension ScriptBridge {
    private static let elementSlot = JSHostSlot("element")
    private static let validityFlags: [(String, ConstraintFailures)] = [
        ("badInput", .badInput), ("customError", .customError), ("patternMismatch", .patternMismatch),
        ("rangeOverflow", .rangeOverflow), ("rangeUnderflow", .rangeUnderflow),
        ("stepMismatch", .stepMismatch), ("tooLong", .tooLong), ("tooShort", .tooShort),
        ("typeMismatch", .typeMismatch), ("valueMissing", .valueMissing),
    ]

    func installElementInternals(validityPrototype: JSObject) -> JSObject {
        let states = installCustomStateSet()
        return context.installHostInterface("ElementInternals") { interface in
            interface.getter("shadowRoot") { [weak self] receiver in
                let element = try ElementInternals.element(of: receiver)
                guard element.customElementState?.hidesShadowRoot != true else { return .null }
                return self?.wrap(element.shadowRoot) ?? .null
            }
            interface.getter("form") { [weak self] in
                try self?.wrap(ElementInternals.control(of: $0).formOwner) ?? .null
            }
            interface.getter("willValidate") {
                .boolean(try ElementInternals.control(of: $0).willValidate)
            }
            interface.getter("validationMessage") {
                .domString(try ElementInternals.control(of: $0).customElementState?.validationMessage ?? "")
            }
            installFormValue(on: interface)
            installCustomValidity(on: interface)
            installCachedMember("validity", on: interface) { [weak self] receiver, _ in
                let control = try ElementInternals.control(of: receiver)
                return self?.makeValidityState(for: control, prototype: validityPrototype) ?? .undefined
            }
            installCachedMember("labels", on: interface) { [weak self] receiver, object in
                let control = try ElementInternals.control(of: receiver)
                return self?.makeCollection(.nodeList, owner: object) { control.labels } ?? .undefined
            }
            installCachedMember("states", on: interface) { [weak self] receiver, _ in
                let element = try ElementInternals.element(of: receiver)
                guard let self else { return .undefined }
                let set = context.makeHostObject(prototype: states)
                set.hostState = CustomStateSet(element)
                Self.elementSlot[set] = wrap(element)
                return .object(set)
            }
            installAriaDefaults(on: interface, node: ElementInternals.element)
        }
    }

    func installAttachInternals(on interface: JSHostInterface, prototype: JSObject) {
        interface.method("attachInternals", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let element = try wrappedElement(receiver, as: .webHTMLElement)
            try customElements.attachInternals(to: element)
            let internals = context.makeHostObject(prototype: prototype)
            internals.hostState = ElementInternals(element)
            Self.elementSlot[internals] = receiver
            return .object(internals)
        }
    }

    /// A same-object attribute whose check still runs on every read.
    private func installCachedMember(
        _ name: String,
        on interface: JSHostInterface,
        make: @escaping (JSValue, JSObject) throws -> JSValue
    ) {
        let cache = JSHostSlot(name)
        interface.getter(name) { receiver in
            _ = try ElementInternals.element(of: receiver)
            guard case .object(let object) = receiver else { return .undefined }
            if let value = cache[object] { return value }
            let value = try make(receiver, object)
            cache[object] = value
            return value
        }
    }

    private func installFormValue(on interface: JSHostInterface) {
        interface.method("setFormValue", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try ElementInternals.element(of: receiver)
            guard let first = arguments.first else { throw JSError.type("Missing form value") }
            let value = try submittedValue(first)
            // Session history does not restore custom element state, so the
            // optional state argument only takes part in conversion.
            if arguments.count > 1 { _ = try submittedValue(arguments[1]) }
            let control = try ElementInternals.control(of: receiver)
            control.requireCustomElementState().formValue = value
            return .undefined
        }
    }

    private func submittedValue(_ value: JSValue) throws -> SubmittedValue? {
        switch value {
        case .null, .undefined: return nil
        case .object(let object):
            if let data = object.hostState as? ScriptFormData { return .entries(data.entries) }
            if let blob = object.resolvingView.hostState as? ScriptBlob, blob.name != nil {
                return .file(blob)
            }
        default: break
        }
        return .text(try context.string(value))
    }

    private func installCustomValidity(on interface: JSHostInterface) {
        interface.method("setValidity", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try ElementInternals.element(of: receiver)
            let failures = try validityFlags(arguments.first ?? .undefined)
            var message: DOMString = ""
            if arguments.count > 1, !arguments[1].isUndefined {
                message = try context.domString(arguments[1])
            }
            var anchor: Node?
            if arguments.count > 2, !arguments[2].isUndefined {
                anchor = try wrappedElement(arguments[2], as: .webHTMLElement)
            }
            let control = try ElementInternals.control(of: receiver)
            guard failures.isEmpty || message != "" else {
                throw JSError.type("An invalid state requires a message")
            }
            let accepted = anchor.map(control.isHostIncludingInclusiveAncestor(of:)) ?? true
            control.setCustomValidity(
                failures,
                message: failures.isEmpty ? "" : message,
                anchor: accepted ? anchor : nil
            )
            guard accepted else {
                throw JSHostException("NotFoundError", "The anchor is not a descendant of the element")
            }
            return .undefined
        }
        interface.method("checkValidity", length: 0) { receiver, _ in
            .boolean(try ElementInternals.control(of: receiver).checkValidity())
        }
        interface.method("reportValidity", length: 0) { [weak self] receiver, _ in
            let control = try ElementInternals.control(of: receiver)
            return .boolean(try control.checkValidity { self?.focus.focus($0, visible: true) })
        }
    }

    private func validityFlags(_ value: JSValue) throws -> ConstraintFailures {
        switch value {
        case .undefined, .null: return []
        case .object:
            var failures: ConstraintFailures = []
            for (name, failure) in Self.validityFlags
            where try context.property(name, of: value).isTruthy {
                failures.insert(failure)
            }
            return failures
        default: throw JSError.type("Expected a ValidityStateFlags dictionary")
        }
    }

    /// CustomStateSet is a setlike<DOMString>.
    private func installCustomStateSet() -> JSObject {
        let iterator = context.makeHostIteratorPrototype("CustomStateSet Iterator")
        iterator.method("next", length: 0) { [weak context] receiver, _ in
            guard case .object(let object) = receiver, let cursor = object.hostState as? CustomStateCursor
            else { throw JSError.type("Expected a CustomStateSet iterator") }
            guard let context else { return .undefined }
            let result = try context.makeObject()
            guard let entry = cursor.element?.customStates.next(after: cursor.last) else {
                cursor.element = nil
                result["value"] = .undefined
                result["done"] = .boolean(true)
                return .object(result)
            }
            cursor.last = entry.number
            let name = JSValue.domString(entry.name)
            result["value"] = cursor.pairs ? try context.makeArray([name, name]) : name
            result["done"] = .boolean(false)
            return .object(result)
        }
        let iteratorPrototype = iterator.prototype
        return context.installHostInterface("CustomStateSet") { [context] interface in
            func argument(_ arguments: [JSValue], in context: JSContext) throws -> DOMString {
                guard let first = arguments.first else { throw JSError.type("Missing custom state") }
                return try context.domString(first)
            }
            func method(
                _ name: String,
                _ body: @escaping (Node, DOMString) -> JSValue?
            ) {
                interface.method(name, length: 1) { [weak context] receiver, arguments in
                    let element = try CustomStateSet.element(of: receiver)
                    guard let context else { return .undefined }
                    return body(element, try argument(arguments, in: context)) ?? receiver
                }
            }
            interface.getter("size") {
                .number(Double(try CustomStateSet.element(of: $0).customStates.count))
            }
            method("add") { element, name in
                element.addCustomState(name)
                return nil
            }
            method("has") { element, name in .boolean(element.customStates.contains(name)) }
            method("delete") { element, name in .boolean(element.removeCustomState(name)) }
            interface.method("clear", length: 0) { receiver, _ in
                try CustomStateSet.element(of: receiver).removeAllCustomStates()
                return .undefined
            }
            for name in ["entries", "values"] {
                interface.method(name, length: 0) { [weak context] receiver, _ in
                    let element = try CustomStateSet.element(of: receiver)
                    guard let context else { return .undefined }
                    let object = context.makeHostObject(prototype: iteratorPrototype)
                    object.hostState = CustomStateCursor(element, pairs: name == "entries")
                    return .object(object)
                }
            }
            // ECMAScript sets share one function for keys, values and iteration.
            interface.prototype["keys"] = interface.prototype["values"]
            context.installIterator(on: interface.prototype, method: "values")
            interface.method("forEach", length: 1) { [weak context] receiver, arguments in
                let element = try CustomStateSet.element(of: receiver)
                guard let context else { return .undefined }
                let callback = try context.callback(from: arguments.first ?? .undefined)
                var last: UInt64 = 0
                while let entry = element.customStates.next(after: last) {
                    try context.hostIterationStep()
                    last = entry.number
                    let name = JSValue.domString(entry.name)
                    _ = try context.invokeCallback(
                        callback,
                        this: arguments.dropFirst().first ?? .undefined,
                        arguments: [name, name, receiver]
                    )
                }
                return .undefined
            }
        }
    }
}
