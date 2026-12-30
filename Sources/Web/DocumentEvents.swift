import DOM
import Foundation
import JavaScript

/// The members of the events that HTML and CSP fire about a whole document.
/// Each event keeps its values in slots, which also identify its interface.
struct DocumentEventFields {
    let persisted = EventAttribute("persisted")
    let activation = EventAttribute("activation")
    let swapTransition = EventAttribute("viewTransition")
    let revealTransition = EventAttribute("viewTransition")
    let returnValue = JSHostSlot("returnValue")
    let violation = CSPViolation.fields.map { (field: $0, value: EventAttribute($0.name)) }
}

/// CSP §2.4. One violation of one policy, with its URLs as reports show them.
struct CSPViolation: Sendable {
    var documentURL: String
    var referrer = ""
    var blockedURL = ""
    var effectiveDirective: String
    var originalPolicy: String
    var sourceFile = ""
    var sample = ""
    var disposition = "enforce"
    var statusCode = 0
    var lineNumber = 0
    var columnNumber = 0

    enum Kind { case string, disposition, unsignedShort, unsignedLong }

    /// The dictionary members in the order that Web IDL reads them.
    fileprivate static let fields: [(name: String, kind: Kind)] = [
        ("blockedURI", .string), ("columnNumber", .unsignedLong), ("disposition", .disposition),
        ("documentURI", .string), ("effectiveDirective", .string), ("lineNumber", .unsignedLong),
        ("originalPolicy", .string), ("referrer", .string), ("sample", .string), ("sourceFile", .string),
        ("statusCode", .unsignedShort), ("violatedDirective", .string),
    ]

    fileprivate func value(of name: String) -> JSValue {
        switch name {
        case "blockedURI": .string(blockedURL)
        case "columnNumber": .number(Double(columnNumber))
        case "disposition": .string(disposition)
        case "documentURI": .string(documentURL)
        case "lineNumber": .number(Double(lineNumber))
        case "originalPolicy": .string(originalPolicy)
        case "referrer": .string(referrer)
        case "sample": .string(sample)
        case "sourceFile": .string(sourceFile)
        case "statusCode": .number(Double(statusCode))
        default: .string(effectiveDirective)
        }
    }

    /// CSP §5.4, strip URL for use in reports. Keywords such as `inline` are not URLs.
    static func stripped(_ value: String) -> String {
        guard let url = URLRecord.parse(value) else { return value }
        let scheme = url.get(.protocol)
        guard scheme == "http:" || scheme == "https:" else { return String(scheme.dropLast()) }
        var result = url
        _ = result.set(.hash, "")
        _ = result.set(.username, "")
        _ = result.set(.password, "")
        return result.href
    }
}

extension EventInterfaces {
    func installPageTransitionEvent(staged: Bool = false) -> JSObject {
        let initEvent: (JSObject, [JSValue]) throws -> Void = { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = try initializeConstructedEvent(object, arguments: arguments)
            let persisted = try optionalMember("persisted", of: options).isTruthy
            documentFields.persisted.slot[object] = .boolean(persisted)
        }
        let interface =
            staged
            ? context.makeLazyHostInterface(
                "PageTransitionEvent",
                length: 1,
                inheriting: eventPrototype,
                initialize: initEvent
            )
            : context.installHostInterface(
                "PageTransitionEvent",
                length: 1,
                inheriting: eventPrototype,
                initialize: initEvent
            )
        documentFields.persisted.install(on: interface)
        return interface.prototype
    }

    func installPageEvent(swap: Bool) -> JSObject {
        let transition = swap ? documentFields.swapTransition : documentFields.revealTransition
        let interface = context.makeLazyHostInterface(
            swap ? "PageSwapEvent" : "PageRevealEvent",
            length: 1,
            inheriting: eventPrototype
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = try initializeConstructedEvent(object, arguments: arguments)
            func nullable(_ name: String, matches: (JSObject) -> Bool) throws -> JSValue {
                switch try optionalMember(name, of: options) {
                case .undefined, .null: return .null
                case .object(let value) where matches(value): return .object(value)
                default: throw JSError.type("Invalid \(name) in event options")
                }
            }
            if swap {
                documentFields.activation.slot[object] = try nullable(
                    "activation",
                    matches: ScriptNavigation.isActivation
                )
            }
            transition.slot[object] = try nullable(
                "viewTransition",
                matches: ScriptViewTransitions.isViewTransition
            )
        }
        if swap { documentFields.activation.install(on: interface) }
        transition.install(on: interface)
        return interface.prototype
    }

    func dispatchPageSwap(on window: DOMEventTarget, activation: JSValue) throws {
        let event = DOMEvent(type: "pageswap")
        let object = wrap(event, prototype: pageSwapPrototype)
        documentFields.activation.slot[object] = activation
        documentFields.swapTransition.slot[object] = .null
        try withExtendedLifetime(object) { _ = try window.dispatchEvent(event) }
    }

    func dispatchPageReveal(on window: DOMEventTarget) throws {
        let event = DOMEvent(type: "pagereveal")
        let object = wrap(event, prototype: pageRevealPrototype)
        documentFields.revealTransition.slot[object] = .null
        try withExtendedLifetime(object) { _ = try window.dispatchEvent(event) }
    }

    /// Scripts can only create this event with `document.createEvent()`.
    func installBeforeUnloadEvent(staged: Bool = false) -> JSObject {
        let configure: (JSHostInterface) -> Void = { [weak self] interface in
            guard let self else { return }
            let slot = self.documentFields.returnValue
            let context = self.context
            func require(_ receiver: JSValue) throws -> JSObject {
                guard case .object(let object) = receiver, slot[object] != nil else {
                    throw JSError.type("Expected a BeforeUnloadEvent")
                }
                return object
            }
            interface.accessor(
                "returnValue",
                get: { slot[try require($0)] ?? .undefined },
                set: { [weak context] receiver, value in
                    let object = try require(receiver)
                    guard let context else { return }
                    slot[object] = .string(try context.string(value))
                }
            )
        }
        if staged {
            return context.makeLazyHostInterface(
                "BeforeUnloadEvent",
                inheriting: eventPrototype,
                configure: configure
            )
        }
        return context.installHostInterface(
            "BeforeUnloadEvent",
            inheriting: eventPrototype,
            configure: configure
        )
    }

    func installSecurityPolicyViolationEvent() -> JSObject {
        let interface = context.installHostInterface(
            "SecurityPolicyViolationEvent",
            length: 1,
            inheriting: eventPrototype
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = try initializeConstructedEvent(object, arguments: arguments)
            for (field, attribute) in documentFields.violation {
                let value = try optionalMember(field.name, of: options)
                attribute.slot[object] =
                    switch field.kind {
                    case .string: .string(try context.eventString(value))
                    case .unsignedShort:
                        .number(Double(UInt16(truncatingIfNeeded: try integer(value))))
                    case .unsignedLong: .number(Double(UInt32(bitPattern: try integer(value))))
                    case .disposition: .string(try disposition(value))
                    }
            }
        }
        for (_, attribute) in documentFields.violation { attribute.install(on: interface) }
        return interface.prototype
    }

    private func integer(_ value: JSValue) throws -> Int32 {
        if case .undefined = value { return 0 }
        return try context.int32(value)
    }

    private func disposition(_ value: JSValue) throws -> String {
        if case .undefined = value { return "enforce" }
        let text = try context.string(value)
        guard text == "enforce" || text == "report" else {
            throw JSError.type("Invalid SecurityPolicyViolationEventDisposition")
        }
        return text
    }

    /// `initializeConstructedEvent` has already rejected anything but a dictionary.
    private func optionalMember(_ name: String, of options: JSValue) throws -> JSValue {
        guard case .object = options else { return .undefined }
        return try context.property(name, of: options)
    }

    func createBeforeUnloadEvent(for event: DOMEvent) -> JSObject {
        let object = wrap(event, prototype: beforeUnloadPrototype)
        documentFields.returnValue[object] = .string("")
        return object
    }

    /// HTML §7.4.6.1, fire a page transition event.
    func dispatchPageTransition(
        _ type: String,
        persisted: Bool,
        on window: DOMEventTarget,
        overriding document: DOMEventTarget
    ) throws {
        let event = DOMEvent(type: type, bubbles: true, cancelable: true)
        let object = wrap(event, prototype: pageTransitionPrototype)
        documentFields.persisted.slot[object] = .boolean(persisted)
        try withExtendedLifetime(object) {
            _ = try window.dispatchEvent(event, targetOverride: document)
        }
    }

    /// Returns whether a listener asked the user agent to confirm that the document can go.
    func dispatchBeforeUnload(on window: DOMEventTarget) throws -> Bool {
        let event = DOMEvent(type: "beforeunload", cancelable: true)
        let object = createBeforeUnloadEvent(for: event)
        return try withExtendedLifetime(object) {
            _ = try window.dispatchEvent(event)
            if event.defaultPrevented { return true }
            guard case .string(let text) = documentFields.returnValue[object] else { return false }
            return !text.text.isEmpty
        }
    }

    /// The event handler processing algorithm (HTML §8.1.8.1) for the value of a
    /// `beforeunload` handler, whose return type is a nullable string.
    /// Returns false when the event has another interface.
    func processBeforeUnloadResult(_ result: JSValue, of event: DOMEvent, object: JSObject) throws -> Bool {
        let slot = documentFields.returnValue
        guard event.type == "beforeunload", case .string(let current) = slot[object] else { return false }
        switch result {
        case .undefined, .null: break
        default:
            let text = try context.string(result)
            event.preventDefault()
            if current.text.isEmpty { slot[object] = .string(text) }
        }
        return true
    }

    /// The event goes to a node, or to the global object of a worker.
    func dispatchViolation(_ violation: CSPViolation, on node: Node?) throws {
        let event = DOMEvent(type: "securitypolicyviolation", bubbles: true)
        event.composed = true
        func initialize(_ object: JSObject) {
            for (field, attribute) in documentFields.violation {
                attribute.slot[object] = violation.value(of: field.name)
            }
        }
        guard let node else {
            return try dispatch(
                event,
                on: context.globalObject,
                prototype: violationPrototype,
                configure: initialize
            )
        }
        let object = wrap(event, prototype: violationPrototype)
        initialize(object)
        try withExtendedLifetime(object) { _ = try node.dispatchEvent(event) }
    }
}
