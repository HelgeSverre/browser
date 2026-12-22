import JavaScript
import Networking

/// UA Client Hints §4. Only the navigator attribute requires a secure context.
enum NavigatorUAData {
    static func install(
        _ identity: UserAgentIdentity,
        in context: JSContext,
        timers: ScriptTimers,
        allowsHighEntropyValues: Bool
    ) -> Result<JSValue, Error> {
        let frozenBrands = JSHostSlot("brands")
        func requireData(_ receiver: JSValue) throws -> JSValue {
            guard case .object(let object) = receiver, let brands = frozenBrands[object] else {
                throw JSError.type("Expected a NavigatorUAData receiver")
            }
            return brands
        }

        let prototype = context.installHostInterface("NavigatorUAData") { interface in
            interface.getter("brands") { try requireData($0) }
            interface.getter("mobile") { receiver in
                _ = try requireData(receiver)
                return .boolean(identity.mobile)
            }
            interface.getter("platform") { receiver in
                _ = try requireData(receiver)
                return .string(identity.platform)
            }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                _ = try requireData(receiver)
                guard let context else { return .undefined }
                return try values([], of: identity, in: context)
            }
            interface.method("getHighEntropyValues", length: 1) {
                [weak context, weak timers] receiver, arguments in
                guard let context, let timers else { return .undefined }
                let promise = try context.makePromise()
                do {
                    _ = try requireData(receiver)
                    var hints = Set<String>()
                    guard let input = arguments.first,
                        try context.forEachIterable(input, { hints.insert(try context.string($0)) })
                    else { throw JSError.type("Expected a sequence of hints") }
                    if allowsHighEntropyValues {
                        timers.queueTask(for: context.globalObject) { context in
                            try context.resolve(promise, with: values(hints, of: identity, in: context))
                        }
                    } else {
                        try context.resolve(promise, with: values([], of: identity, in: context))
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }

        return Result {
            let data = context.makeHostObject(prototype: prototype)
            let freeze = try context.objectFreeze().get()
            frozenBrands[data] = try context.invoke(freeze, arguments: [brands(identity.brands, in: context)])
            return .object(data)
        }
    }

    private static func brands(_ list: [UserAgentIdentity.BrandVersion], in context: JSContext) throws
        -> JSValue
    {
        try context.makeArray(
            list.map { entry in
                let object = try context.makeObject()
                object["brand"] = .string(entry.brand)
                object["version"] = .string(entry.version)
                return .object(object)
            }
        )
    }

    /// Dictionary conversion produces fresh, mutable sequences in Web IDL member order.
    private static func values(
        _ hints: Set<String>,
        of identity: UserAgentIdentity,
        in context: JSContext
    ) throws -> JSValue {
        let result = try context.makeObject()
        if hints.contains("architecture") { result["architecture"] = .string(identity.architecture) }
        if hints.contains("bitness") { result["bitness"] = .string(identity.bitness) }
        result["brands"] = try brands(identity.brands, in: context)
        if hints.contains("formFactors") {
            result["formFactors"] = try context.makeArray(identity.formFactors.map(JSValue.string))
        }
        if hints.contains("fullVersionList") {
            result["fullVersionList"] = try brands(identity.fullVersionList, in: context)
        }
        result["mobile"] = .boolean(identity.mobile)
        if hints.contains("model") { result["model"] = .string(identity.model) }
        result["platform"] = .string(identity.platform)
        if hints.contains("platformVersion") { result["platformVersion"] = .string(identity.platformVersion) }
        if hints.contains("uaFullVersion") { result["uaFullVersion"] = .string(identity.uaFullVersion) }
        if hints.contains("wow64") { result["wow64"] = .boolean(identity.wow64) }
        return .object(result)
    }
}
