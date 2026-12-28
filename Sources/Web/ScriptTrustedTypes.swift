import DOM
import Foundation
import JavaScript

/// Per-realm W3C Trusted Types API host bindings (`trustedTypes`,
/// `TrustedTypePolicyFactory`, `TrustedTypePolicy`, `TrustedHTML`,
/// `TrustedScript`, `TrustedScriptURL`) and sink enforcement.
/// Exposed in both Window and DedicatedWorker realms.
final class ScriptTrustedTypes {
    enum Kind: String, Sendable {
        case html = "TrustedHTML"
        case script = "TrustedScript"
        case scriptURL = "TrustedScriptURL"

        var creatorName: String {
            switch self {
            case .html: "createHTML"
            case .script: "createScript"
            case .scriptURL: "createScriptURL"
            }
        }
    }

    private final class TrustedValueState {
        let kind: Kind
        let value: String

        init(kind: Kind, value: String) {
            self.kind = kind
            self.value = value
        }
    }

    private final class PolicyState {
        let name: String

        init(name: String) {
            self.name = name
        }
    }

    static let htmlNamespace = "http://www.w3.org/1999/xhtml"
    static let svgNamespace = "http://www.w3.org/2000/svg"
    static let xlinkNamespace = "http://www.w3.org/1999/xlink"

    // W3C Trusted Types §4.1.3 trims CSP violation sample values to 40 characters.
    private static let violationSampleLength = 40

    private static let standardEventHandlerAttributes: Set<String> = {
        var names = ScriptBridge.contentHandlerNames
        let additional = [
            "onabort", "onafterprint", "onbeforeprint", "onbeforeunload", "oncanplay",
            "oncanplaythrough", "oncontextlost", "oncontextmenu", "oncontextrestored",
            "oncuechange", "ondrag", "ondragend", "ondragenter", "ondragleave", "ondragover",
            "ondragstart", "ondrop", "ondurationchange", "onemptied", "onfullscreenchange",
            "onfullscreenerror", "onhashchange", "onlanguagechange", "onloadeddata",
            "onloadedmetadata", "onloadstart", "onmessage", "onmessageerror", "onoffline",
            "ononline", "onpagehide", "onpagereveal", "onpageshow", "onpageswap", "onpopstate",
            "onprogress", "onratechange", "onrejectionhandled", "onscrollend",
            "onsecuritypolicyviolation", "onseeked", "onseeking", "onstalled", "onstorage",
            "onsuspend", "ontimeupdate", "ontoggle", "onunhandledrejection", "onunload",
            "onvolumechange", "onwaiting",
        ]
        names.formUnion(additional)
        return names
    }()

    private weak var context: JSContext?
    private weak var factoryObject: JSObject?
    private let trustedPrototypes: [Kind: JSObject]
    private var policyPrototype: JSObject!

    private let emptyHTMLSlot = JSHostSlot("emptyHTML")
    private let emptyScriptSlot = JSHostSlot("emptyScript")
    private let defaultPolicySlot = JSHostSlot("defaultPolicy")
    private let createHTMLSlot = JSHostSlot("createHTML")
    private let createScriptSlot = JSHostSlot("createScript")
    private let createScriptURLSlot = JSHostSlot("createScriptURL")

    private weak var defaultPolicyObject: JSObject?
    private var createdPolicyNames: Set<String> = []

    var policy: () -> ScriptPolicy = {
        ScriptPolicy(documentURL: URL(string: "about:blank")!, headerValues: [])
    }
    var reporting: () -> ReportingQueue? = { nil }
    var documentURL: () -> String = { "about:blank" }
    var referrer: () -> String? = { nil }

    static func install(
        in context: JSContext,
        reporting: ReportingQueue? = nil
    ) -> ScriptTrustedTypes {
        let instance = ScriptTrustedTypes(context: context)
        if let reporting {
            instance.reporting = { [weak reporting] in reporting }
        }
        instance.installInterfaces(in: context)
        context.setEvalHooks(
            codeForObject: { [weak instance] in instance?.unwrap(.object($0), as: .script) },
            allowsCompilation: { [weak instance] source, trusted in
                try instance?.allowsEval(source, trusted: trusted) ?? false
            }
        )
        return instance
    }

    private init(context: JSContext) {
        self.context = context
        var prototypes: [Kind: JSObject] = [:]
        for kind in [Kind.html, .script, .scriptURL] {
            let prototype = context.installHostInterface(kind.rawValue) { interface in
                func readValue(_ receiver: JSValue) throws -> String {
                    guard let data = ScriptTrustedTypes.data(receiver, as: kind) else {
                        throw JSError.type("Illegal invocation: expected \(kind.rawValue)")
                    }
                    return data
                }
                interface.method("toString", length: 0) { receiver, _ in
                    .string(try readValue(receiver))
                }
                interface.method("toJSON", length: 0) { receiver, _ in
                    .string(try readValue(receiver))
                }
            }
            prototypes[kind] = prototype
        }
        trustedPrototypes = prototypes
    }

    private func installInterfaces(in context: JSContext) {
        policyPrototype = context.installHostInterface("TrustedTypePolicy") { [weak self] interface in
            func requirePolicy(_ receiver: JSValue) throws -> (JSObject, PolicyState) {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? PolicyState
                else {
                    throw JSError.type("Illegal invocation: expected TrustedTypePolicy")
                }
                return (object, state)
            }
            interface.getter("name") { receiver in
                let (_, state) = try requirePolicy(receiver)
                return .string(state.name)
            }
            for kind in [Kind.html, .script, .scriptURL] {
                interface.method(kind.creatorName, length: 1) { [weak self] receiver, arguments in
                    let (policyObject, state) = try requirePolicy(receiver)
                    guard let self else { throw JSError.host("Context closed") }
                    guard !arguments.isEmpty else {
                        throw JSError.type(
                            "TrustedTypePolicy.\(kind.creatorName) requires at least 1 argument"
                        )
                    }
                    let input = try self.context?.string(arguments[0]) ?? ""
                    let result = try self.invokePolicyCallback(
                        kind: kind,
                        on: policyObject,
                        state: state,
                        stringInput: input,
                        extraArguments: Array(arguments.dropFirst()),
                        rejectNullOrUndefined: false
                    )
                    return .object(self.makeTrustedObject(kind: kind, value: result ?? ""))
                }
            }
        }

        let factoryPrototype = context.installHostInterface("TrustedTypePolicyFactory") {
            [weak self] interface in
            func requireFactory(_ receiver: JSValue) throws -> JSObject {
                guard case .object(let object) = receiver,
                    let factory = self?.factoryObject,
                    object === factory
                else {
                    throw JSError.type("Illegal invocation: expected TrustedTypePolicyFactory")
                }
                return object
            }

            interface.getter("emptyHTML") { [weak self] receiver in
                let factory = try requireFactory(receiver)
                guard let self, let value = self.emptyHTMLSlot[factory] else { return .undefined }
                return value
            }
            interface.getter("emptyScript") { [weak self] receiver in
                let factory = try requireFactory(receiver)
                guard let self, let value = self.emptyScriptSlot[factory] else { return .undefined }
                return value
            }
            interface.getter("defaultPolicy") { [weak self] receiver in
                let factory = try requireFactory(receiver)
                guard let self else { return .null }
                return self.defaultPolicySlot[factory] ?? .null
            }

            interface.method("createPolicy", length: 1) { [weak self] receiver, arguments in
                let factory = try requireFactory(receiver)
                guard let self else { throw JSError.host("Context closed") }
                return try self.createPolicy(on: factory, arguments: arguments)
            }

            for (name, kind) in [("isHTML", Kind.html), ("isScript", .script), ("isScriptURL", .scriptURL)] {
                interface.method(name, length: 1) { [weak self] receiver, arguments in
                    _ = try requireFactory(receiver)
                    guard let self else { return .boolean(false) }
                    guard let value = arguments.first else {
                        throw JSError.type("TrustedTypePolicyFactory.\(name) requires 1 argument")
                    }
                    return .boolean(self.unwrap(value, as: kind) != nil)
                }
            }

            interface.method("getAttributeType", length: 2) { [weak self] receiver, arguments in
                _ = try requireFactory(receiver)
                guard let self, let context = self.context else { throw JSError.host("Context closed") }
                guard arguments.count >= 2 else {
                    throw JSError.type(
                        "TrustedTypePolicyFactory.getAttributeType requires at least 2 arguments"
                    )
                }
                let tagName = try context.string(arguments[0])
                let attribute = try context.string(arguments[1])
                let elementNS = try Self.optionalString(arguments, at: 2, in: context)
                let attrNS = try Self.optionalString(arguments, at: 3, in: context)
                let kind = Self.attributeType(
                    tagName: tagName,
                    attribute: attribute,
                    elementNamespace: elementNS,
                    attributeNamespace: attrNS
                )
                return kind.map { .string($0.rawValue) } ?? .null
            }

            interface.method("getPropertyType", length: 2) { [weak self] receiver, arguments in
                _ = try requireFactory(receiver)
                guard let self, let context = self.context else { throw JSError.host("Context closed") }
                guard arguments.count >= 2 else {
                    throw JSError.type(
                        "TrustedTypePolicyFactory.getPropertyType requires at least 2 arguments"
                    )
                }
                let tagName = try context.string(arguments[0])
                let property = try context.string(arguments[1])
                let elementNS = try Self.optionalString(arguments, at: 2, in: context)
                let kind = Self.propertyType(
                    tagName: tagName,
                    property: property,
                    elementNamespace: elementNS
                )
                return kind.map { .string($0.rawValue) } ?? .null
            }
        }

        let factory = context.makeHostObject(prototype: factoryPrototype)
        factory.hostState = self
        factoryObject = factory
        emptyHTMLSlot[factory] = .object(makeTrustedObject(kind: .html, value: ""))
        emptyScriptSlot[factory] = .object(makeTrustedObject(kind: .script, value: ""))
        defaultPolicySlot[factory] = .null

        context.globalObject.defineThrowingAccessor("trustedTypes") { .object(factory) }
    }

    private static func optionalString(
        _ arguments: [JSValue],
        at index: Int,
        in context: JSContext
    ) throws -> String? {
        guard index < arguments.count else { return nil }
        switch arguments[index] {
        case .null, .undefined: return nil
        default: return try context.string(arguments[index])
        }
    }

    private func slot(for kind: Kind) -> JSHostSlot {
        switch kind {
        case .html: createHTMLSlot
        case .script: createScriptSlot
        case .scriptURL: createScriptURLSlot
        }
    }

    private func makeTrustedObject(kind: Kind, value: String) -> JSObject {
        guard let context, let prototype = trustedPrototypes[kind] else {
            preconditionFailure("TrustedType prototype missing for \(kind.rawValue)")
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = TrustedValueState(kind: kind, value: value)
        return object
    }

    func unwrap(_ value: JSValue, as kind: Kind) -> String? {
        Self.data(value, as: kind)
    }

    private static func data(_ value: JSValue, as kind: Kind) -> String? {
        guard case .object(let object) = value else { return nil }
        if let state = object.hostState as? TrustedValueState {
            return state.kind == kind ? state.value : nil
        }
        return unwrapFrameValue(object, as: kind)
    }

    private func createPolicy(on factory: JSObject, arguments: [JSValue]) throws -> JSValue {
        guard let context else { throw JSError.host("Context closed") }
        guard let first = arguments.first else {
            throw JSError.type("TrustedTypePolicyFactory.createPolicy requires a policy name")
        }
        let name = try context.string(first)
        let optionsValue = arguments.dropFirst().first ?? .undefined

        var callbacks: [Kind: JSValue] = [:]
        switch optionsValue {
        case .undefined, .null:
            break
        case .object:
            // WebIDL dictionary members are read in lexicographical order.
            for kind in [Kind.html, .script, .scriptURL] {
                let raw = try context.property(kind.creatorName, of: optionsValue)
                switch raw {
                case .undefined, .null:
                    break
                default:
                    _ = try context.callback(from: raw)
                    callbacks[kind] = raw
                }
            }
        default:
            throw JSError.type("TrustedTypePolicyOptions must be an object")
        }

        let activePolicy = policy()
        if let violation = activePolicy.checkTrustedTypesPolicyCreation(
            name: name,
            createdNames: createdPolicyNames
        ) {
            reportPolicyViolation(policyName: name, originalPolicy: violation.originalPolicy)
            throw JSError.type(
                "Failed to execute 'createPolicy' on 'TrustedTypePolicyFactory': Policy with name \"\(name)\" disallowed."
            )
        }
        if name == "default", defaultPolicyObject != nil {
            throw JSError.type(
                "Failed to execute 'createPolicy' on 'TrustedTypePolicyFactory': Policy with name \"default\" already exists."
            )
        }

        let policyObject = context.makeHostObject(prototype: policyPrototype)
        policyObject.hostState = PolicyState(name: name)
        for (kind, callback) in callbacks {
            slot(for: kind)[policyObject] = callback
        }
        createdPolicyNames.insert(name)
        if name == "default" {
            defaultPolicyObject = policyObject
            defaultPolicySlot[factory] = .object(policyObject)
        }
        return .object(policyObject)
    }

    private func invokePolicyCallback(
        kind: Kind,
        on policyObject: JSObject,
        state: PolicyState,
        stringInput: String,
        extraArguments: [JSValue],
        rejectNullOrUndefined: Bool
    ) throws -> String? {
        guard let context else { throw JSError.host("Context closed") }
        guard let callbackValue = slot(for: kind)[policyObject] else {
            throw JSError.type(
                "Policy '\(state.name)' did not provide a '\(kind.creatorName)' callback"
            )
        }
        let callback = try context.callback(from: callbackValue)
        let result = try context.invokeCallback(
            callback,
            this: .undefined,
            arguments: [.string(stringInput)] + extraArguments
        )
        switch result {
        case .null, .undefined:
            return rejectNullOrUndefined ? nil : ""
        default:
            return try context.string(result)
        }
    }

    /// Enforces a Trusted Types sink requiring `kind`. Returns the unwrapped
    /// string when `value` is already a matching Trusted Type object, or
    /// converts / runs `defaultPolicy` / throws `TypeError` based on active CSP.
    func enforce(
        _ kind: Kind,
        sink: String,
        value: JSValue,
        nullToEmpty: Bool = false,
        undefinedToEmpty: Bool = false
    ) throws -> String {
        if let trusted = unwrap(value, as: kind) {
            return trusted
        }
        guard let context else { throw JSError.host("Context closed") }
        let stringValue = try convertInput(
            value,
            in: context,
            nullToEmpty: nullToEmpty,
            undefinedToEmpty: undefinedToEmpty
        )
        return try enforceConverted(kind, sink: sink, stringValue: stringValue)
    }

    /// Variant of `enforce` that preserves unpaired UTF-16 code units as
    /// `DOMString` when enforcement is inactive.
    func enforceDOMString(
        _ kind: Kind,
        sink: String,
        value: JSValue,
        nullToEmpty: Bool = false,
        undefinedToEmpty: Bool = false
    ) throws -> DOMString {
        if let trusted = unwrap(value, as: kind) {
            return .unicode(trusted)
        }
        guard let context else { throw JSError.host("Context closed") }
        let activePolicy = policy()
        guard activePolicy.requiresTrustedTypesForScript else {
            switch value {
            case .null where nullToEmpty: return ""
            case .undefined where undefinedToEmpty: return ""
            default: return try context.domString(value)
            }
        }
        let stringValue = try convertInput(
            value,
            in: context,
            nullToEmpty: nullToEmpty,
            undefinedToEmpty: undefinedToEmpty
        )
        return .unicode(try enforceConverted(kind, sink: sink, stringValue: stringValue))
    }

    private func convertInput(
        _ value: JSValue,
        in context: JSContext,
        nullToEmpty: Bool,
        undefinedToEmpty: Bool
    ) throws -> String {
        switch value {
        case .null where nullToEmpty: return ""
        case .undefined where undefinedToEmpty: return ""
        default: return try context.string(value)
        }
    }

    private func enforceConverted(
        _ kind: Kind,
        sink: String,
        stringValue: String
    ) throws -> String {
        let activePolicy = policy()
        guard activePolicy.requiresTrustedTypesForScript else {
            return stringValue
        }
        let originalPolicy = activePolicy.requiredTrustedTypesPolicy ?? ""
        if let defaultPolicyObject,
            let state = defaultPolicyObject.hostState as? PolicyState,
            slot(for: kind)[defaultPolicyObject] != nil
        {
            do {
                if let result = try invokePolicyCallback(
                    kind: kind,
                    on: defaultPolicyObject,
                    state: state,
                    stringInput: stringValue,
                    extraArguments: [.string(kind.rawValue), .string(sink)],
                    rejectNullOrUndefined: true
                ) {
                    return result
                }
            } catch {
                reportSinkViolation(sink: sink, sample: stringValue, originalPolicy: originalPolicy)
                throw error
            }
            reportSinkViolation(sink: sink, sample: stringValue, originalPolicy: originalPolicy)
            throw JSError.type(
                "This document requires '\(kind.rawValue)' assignment and the 'default' policy failed to execute."
            )
        }
        reportSinkViolation(sink: sink, sample: stringValue, originalPolicy: originalPolicy)
        throw JSError.type("This document requires '\(kind.rawValue)' assignment.")
    }

    private func allowsEval(_ source: JSString, trusted: Bool) throws -> Bool {
        if !trusted && policy().requiresTrustedTypesForScript {
            // A default policy can approve eval but cannot rewrite its program.
            do {
                let checked = try enforceConverted(.script, sink: "eval", stringValue: source.text)
                guard JSString(checked) == source else { return false }
            } catch let error as JSError {
                switch error {
                case .budgetExceeded, .host: throw error
                default: return false
                }
            } catch {
                return false
            }
        }
        return policy().allowsEval { originalPolicy, includeSample in
            reporting()?.recordCSPViolation(
                documentURL: documentURL(),
                referrer: referrer(),
                blockedURL: "eval",
                effectiveDirective: "script-src",
                originalPolicy: originalPolicy,
                sample: includeSample ? String(source.text.prefix(Self.violationSampleLength)) : "",
                disposition: "enforce"
            )
        }
    }

    private func reportPolicyViolation(policyName: String, originalPolicy: String) {
        reporting()?.recordCSPViolation(
            documentURL: documentURL(),
            referrer: referrer(),
            blockedURL: "trusted-types-policy",
            effectiveDirective: "trusted-types",
            originalPolicy: originalPolicy,
            sample: String(policyName.prefix(Self.violationSampleLength)),
            disposition: "enforce"
        )
    }

    private func reportSinkViolation(sink: String, sample: String, originalPolicy: String) {
        let truncated = String(sample.prefix(Self.violationSampleLength))
        reporting()?.recordCSPViolation(
            documentURL: documentURL(),
            referrer: referrer(),
            blockedURL: "trusted-types-sink",
            effectiveDirective: "require-trusted-types-for",
            originalPolicy: originalPolicy,
            sample: "\(sink)|\(truncated)",
            disposition: "enforce"
        )
    }

    func isTrustedObject(_ value: JSValue) -> Bool {
        guard case .object(let object) = value else { return false }
        return object.hostState is TrustedValueState
    }

    static func attributeType(
        tagName: String,
        attribute: String,
        elementNamespace: String? = htmlNamespace,
        attributeNamespace: String? = nil
    ) -> Kind? {
        // Fast reject for all non-sink attributes (only `on*`, `srcdoc`, `src`, `href` can be sinks).
        guard let first = attribute.utf8.first else { return nil }
        switch first {
        case 111, 79, 115, 83, 104, 72:  // o/O, s/S, h/H
            break
        default:
            return nil
        }
        let elemNS =
            (elementNamespace == nil || elementNamespace == "") ? htmlNamespace : elementNamespace!
        let attrNS = (attributeNamespace == "") ? nil : attributeNamespace
        let attr = attribute.asciiLowercased

        if attrNS == nil, attr.hasPrefix("on"), standardEventHandlerAttributes.contains(attr) {
            return .script
        }
        if elemNS == htmlNamespace, attrNS == nil {
            if attr == "srcdoc" {
                return tagName.asciiLowercased == "iframe" ? .html : nil
            }
            if attr == "src" {
                return tagName.asciiLowercased == "script" ? .scriptURL : nil
            }
            return nil
        }
        if elemNS == svgNamespace, attrNS == nil || attrNS == xlinkNamespace {
            if attr == "href", tagName.asciiLowercased == "script" {
                return .scriptURL
            }
        }
        return nil
    }

    static func propertyType(
        tagName: String,
        property: String,
        elementNamespace: String? = htmlNamespace
    ) -> Kind? {
        let elemNS =
            (elementNamespace == nil || elementNamespace == "") ? htmlNamespace : elementNamespace!
        let tag = tagName.asciiLowercased
        switch property {
        case "innerHTML", "outerHTML":
            return .html
        default:
            break
        }
        if elemNS == htmlNamespace {
            switch (tag, property) {
            case ("iframe", "srcdoc"): return .html
            case ("script", "src"): return .scriptURL
            case ("script", "text"), ("script", "textContent"), ("script", "innerText"): return .script
            default: return nil
            }
        }
        if elemNS == svgNamespace {
            if tag == "script", property == "href" {
                return .scriptURL
            }
        }
        return nil
    }
}
