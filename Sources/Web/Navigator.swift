import Foundation
import JavaScript
import Networking

/// Each global owns one navigator and its own frozen language list.
enum Navigator: String {
    case window = "Navigator"
    case worker = "WorkerNavigator"

    struct Installed {
        let name: String
        let object: JSObject
        let interface: JSHostInterface

        func defineGetter(_ property: String, value: @escaping () throws -> JSValue) {
            interface.getter(property) { [weak object, name] receiver in
                guard case .object(let target) = receiver, target === object else {
                    throw JSError.type("\(name).\(property) requires a \(name) receiver")
                }
                return try value()
            }
        }
    }

    @discardableResult
    func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        activation: WindowActivation?,
        isSecureContext: Bool,
        allowsHighEntropyValues: Bool,
        overrides: NavigatorOverrides? = nil,
        policyAllows: @escaping (String) -> Bool = { _ in true },
        permissionStateOverride: @escaping (String) -> String? = { _ in nil },
        permissions gate: ScriptPermissionGate? = nil,
        objectFreeze: Result<JSCallback, Error>? = nil,
        identity: UserAgentIdentity = .current
    ) -> Installed {
        let languages = PreferredLanguages.current
        let freeze = objectFreeze ?? context.objectFreeze()
        // Use the realm's intrinsic before any script can replace Object.freeze.
        let frozen = Result {
            let freezeFunction = try freeze.get()
            let array = try context.makeArray(languages.map(JSValue.string))
            return try context.invoke(freezeFunction, arguments: [array])
        }

        var installed: Installed!
        _ = context.installHostInterface(rawValue) { interface in
            let navigator = context.makeHostObject(prototype: interface.prototype)
            installed = Installed(name: rawValue, object: navigator, interface: interface)
            context.globalObject.defineThrowingAccessor("navigator") { .object(navigator) }

            func attribute(_ name: String, _ value: @escaping () throws -> JSValue) {
                interface.getter(name) { [weak navigator] receiver in
                    guard case .object(let object) = receiver, object === navigator else {
                        throw JSError.type("\(rawValue).\(name) requires a \(rawValue) receiver")
                    }
                    return try value()
                }
            }

            func method(
                _ name: String,
                length: Int = 0,
                _ body: @escaping ([JSValue]) throws -> JSValue
            ) {
                interface.method(name, length: length) { [weak navigator] receiver, arguments in
                    guard case .object(let object) = receiver, object === navigator else {
                        throw JSError.type("\(rawValue).\(name) requires a \(rawValue) receiver")
                    }
                    return try body(arguments)
                }
            }

            attribute("appCodeName") { .string("Mozilla") }
            attribute("appName") { .string("Netscape") }
            func userAgent() -> String { overrides?.userAgent ?? identity.userAgent }
            attribute("appVersion") { .string(NavigatorMode(userAgent()).appVersion(for: userAgent())) }
            attribute("platform") { .string(overrides?.platform ?? identity.navigatorPlatform) }
            attribute("product") { .string("Gecko") }
            attribute("userAgent") { .string(userAgent()) }
            attribute("language") { .string(overrides?.languages?.first ?? languages[0]) }
            attribute("languages") { [weak context] in
                if let custom = overrides?.languages, let context {
                    let freezeFunction = try freeze.get()
                    let array = try context.makeArray(custom.map(JSValue.string))
                    return try context.invoke(freezeFunction, arguments: [array])
                }
                return try frozen.get()
            }
            // HTML reports online unless the environment is known to be offline.
            attribute("onLine") { .boolean(overrides?.offline != true && NetworkStatus.shared.isOnline) }
            attribute("hardwareConcurrency") {
                .number(Double(max(1, ProcessInfo.processInfo.processorCount)))
            }
            if identity.hasClientHints {
                var uaData: Result<JSValue, Error>?
                let ensureUAData: () -> Result<JSValue, Error> = { [weak context, weak timers] in
                    if let uaData { return uaData }
                    guard let context, let timers else {
                        return .failure(JSError.host("Context closed"))
                    }
                    let installed = NavigatorUAData.install(
                        identity,
                        in: context,
                        timers: timers,
                        allowsHighEntropyValues: allowsHighEntropyValues
                    )
                    uaData = installed
                    return installed
                }
                context.defineLazyGlobals(schema: LazyWebAPIs.navigatorUAData) { _ in
                    _ = ensureUAData()
                }
                if isSecureContext { attribute("userAgentData") { try ensureUAData().get() } }
            }
            var permissionsObject: JSObject?
            let ensurePermissions: () -> JSObject = { [weak context, weak events] in
                if let permissionsObject { return permissionsObject }
                guard let context, let events else {
                    preconditionFailure("Context closed during Permissions installation")
                }
                let installed = ScriptPermissions.install(
                    in: context,
                    events: events,
                    policyAllows: policyAllows,
                    stateOverride: permissionStateOverride,
                    host: self == .window ? gate : nil
                )
                permissionsObject = installed
                return installed
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.permissions) { _ in _ = ensurePermissions() }
            attribute("permissions") { .object(ensurePermissions()) }
            if isSecureContext {
                attribute("deviceMemory") { .number(ClientHintPreferences.deviceMemory) }
                var locksObject: JSObject?
                let ensureLocks: () -> JSObject = { [weak context, weak events, weak timers] in
                    if let locksObject { return locksObject }
                    guard let context, let events, let timers else {
                        preconditionFailure("Context closed during LockManager installation")
                    }
                    let installed = ScriptLocks.install(in: context, events: events, timers: timers)
                    locksObject = installed
                    return installed
                }
                context.defineLazyGlobals(schema: LazyWebAPIs.locks) { _ in _ = ensureLocks() }
                attribute("locks") { .object(ensureLocks()) }
                var storageObject: JSObject?
                let ensureStorage: () -> JSObject = { [weak context, weak events] in
                    if let storageObject { return storageObject }
                    guard let context, let events else {
                        preconditionFailure("Context closed during StorageManager installation")
                    }
                    let installed = ScriptStorageManager.install(
                        in: context,
                        events: events,
                        isWindow: self == .window
                    )
                    storageObject = installed
                    return installed
                }
                context.defineLazyGlobals(schema: LazyWebAPIs.storageManager) { _ in _ = ensureStorage() }
                attribute("storage") { .object(ensureStorage()) }
            }
            var mediaCapabilitiesObject: JSObject?
            let ensureMediaCapabilities: () -> JSObject = { [weak context] in
                if let mediaCapabilitiesObject { return mediaCapabilitiesObject }
                guard let context else {
                    preconditionFailure("Context closed during MediaCapabilities installation")
                }
                let installed = ScriptMediaCapabilities.install(in: context)
                mediaCapabilitiesObject = installed
                return installed
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.mediaCapabilities) { _ in
                _ = ensureMediaCapabilities()
            }
            attribute("mediaCapabilities") { .object(ensureMediaCapabilities()) }
            guard self == .window else { return }
            attribute("productSub") { .string(NavigatorMode(userAgent()).productSub) }
            attribute("vendor") { .string(NavigatorMode(userAgent()).vendor) }
            attribute("vendorSub") { .string("") }
            if NavigatorMode(userAgent()) == .gecko {
                attribute("oscpu") { .string(overrides?.platform ?? identity.platform) }
                method("taintEnabled") { _ in .boolean(false) }
            }
            attribute("cookieEnabled") { .boolean(true) }
            attribute("webdriver") { .boolean(false) }
            attribute("maxTouchPoints") { .number(0) }
            attribute("pdfViewerEnabled") { .boolean(false) }
            method("javaEnabled") { _ in .boolean(false) }
            var pluginCollections: (JSObject, JSObject)?
            let ensurePlugins: () -> (JSObject, JSObject) = { [weak context] in
                if let pluginCollections { return pluginCollections }
                guard let context else {
                    preconditionFailure("Context closed during Plugin installation")
                }
                let installed = Self.installPluginInterfaces(in: context)
                pluginCollections = installed
                return installed
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.plugins) { _ in _ = ensurePlugins() }
            attribute("plugins") { .object(ensurePlugins().0) }
            attribute("mimeTypes") { .object(ensurePlugins().1) }
            var geolocationObject: JSObject?
            let ensureGeolocation: () -> JSObject = { [weak context, weak timers] in
                if let geolocationObject { return geolocationObject }
                guard let context, let timers else {
                    preconditionFailure("Context closed during Geolocation installation")
                }
                let installed = Self.installGeolocationInterfaces(
                    in: context,
                    isSecureContext: isSecureContext,
                    timers: timers,
                    overrides: overrides,
                    permissions: gate
                )
                geolocationObject = installed
                return installed
            }
            let geolocation = isSecureContext ? LazyWebAPIs.geolocation : LazyWebAPIs.insecureGeolocation
            context.defineLazyGlobals(schema: geolocation) { _ in _ = ensureGeolocation() }
            attribute("geolocation") { .object(ensureGeolocation()) }
            // [Replaceable] shadows only the global property; window.navigator keeps the interface object.
            context.globalObject.defineThrowingAccessor(
                "clientInformation",
                getter: { .object(navigator) },
                setter: { [weak context] value in context?.setGlobal("clientInformation", value: value) }
            )
            guard let activation else { return }
            var userActivationObject: JSObject?
            let ensureUserActivation: () -> JSObject = { [weak context, weak timers] in
                if let userActivationObject { return userActivationObject }
                guard let context, let timers else {
                    preconditionFailure("Context closed during UserActivation installation")
                }
                var created: JSObject!
                _ = context.installHostInterface("UserActivation") { interface in
                    let state = context.makeHostObject(prototype: interface.prototype)
                    created = state
                    func flag(_ name: String, _ value: @escaping () -> Bool) {
                        interface.getter(name) { [weak state] receiver in
                            guard case .object(let target) = receiver, target === state else {
                                throw JSError.type(
                                    "UserActivation.\(name) requires a UserActivation receiver"
                                )
                            }
                            return .boolean(value())
                        }
                    }
                    flag("hasBeenActive") { activation.hasBeenActive }
                    flag("isActive") { [now = timers.now] in activation.isActive(at: now()) }
                }
                userActivationObject = created
                return created
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.userActivation) { _ in
                _ = ensureUserActivation()
            }
            attribute("userActivation") { .object(ensureUserActivation()) }
        }
        return installed
    }

    private static func installPluginInterfaces(in context: JSContext) -> (JSObject, JSObject) {
        let pluginPrototype = context.installHostInterface("Plugin") { interface in
            for name in ["name", "description", "filename", "length"] {
                interface.getter(name) { _ in
                    throw JSError.type("Plugin.\(name) requires a Plugin receiver")
                }
            }
            for name in ["item", "namedItem"] {
                interface.method(name, length: 1) { _, _ in
                    throw JSError.type("Plugin.\(name) requires a Plugin receiver")
                }
            }
        }
        context.installArrayLikeIterator(on: pluginPrototype)

        _ = context.installHostInterface("MimeType") { interface in
            for name in ["type", "description", "suffixes", "enabledPlugin"] {
                interface.getter(name) { _ in
                    throw JSError.type("MimeType.\(name) requires a MimeType receiver")
                }
            }
        }

        func installEmptyCollection(_ name: String, hasRefresh: Bool) -> JSObject {
            var instance: JSObject!
            let prototype = context.installHostInterface(name) { interface in
                let collection = context.makeHostObject(prototype: interface.prototype)
                instance = collection
                if hasRefresh {
                    interface.method("refresh", length: 0) { [weak collection] receiver, _ in
                        guard case .object(let target) = receiver, target === collection else {
                            throw JSError.type("\(name).refresh requires a \(name) receiver")
                        }
                        return .undefined
                    }
                }
                interface.getter("length") { [weak collection] receiver in
                    guard case .object(let target) = receiver, target === collection else {
                        throw JSError.type("\(name).length requires a \(name) receiver")
                    }
                    return .number(0)
                }
                interface.method("item", length: 1) { [weak collection, weak context] receiver, arguments in
                    guard case .object(let target) = receiver, target === collection else {
                        throw JSError.type("\(name).item requires a \(name) receiver")
                    }
                    guard let context, let index = arguments.first else {
                        throw JSError.type("\(name).item requires an index")
                    }
                    _ = try context.number(index)
                    return .null
                }
                interface.method("namedItem", length: 1) {
                    [weak collection, weak context] receiver, arguments in
                    guard case .object(let target) = receiver, target === collection else {
                        throw JSError.type("\(name).namedItem requires a \(name) receiver")
                    }
                    guard let context, let key = arguments.first else {
                        throw JSError.type("\(name).namedItem requires a name")
                    }
                    _ = try context.string(key)
                    return .null
                }
            }
            context.installArrayLikeIterator(on: prototype)
            return instance
        }

        return (
            installEmptyCollection("PluginArray", hasRefresh: true),
            installEmptyCollection("MimeTypeArray", hasRefresh: false)
        )
    }

    private final class GeolocationPositionErrorState {
        let code: UInt16
        let message: String

        init(code: UInt16, message: String) {
            self.code = code
            self.message = message
        }

        static func from(_ receiver: JSValue) throws -> GeolocationPositionErrorState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? GeolocationPositionErrorState
            else {
                throw JSError.type("Expected a GeolocationPositionError receiver")
            }
            return state
        }
    }

    private final class GeolocationState {
        var nextWatchID: Int32 = 1
        var activeWatches: Set<Int32> = []
    }

    private static func installGeolocationInterfaces(
        in context: JSContext,
        isSecureContext: Bool,
        timers: ScriptTimers,
        overrides: NavigatorOverrides? = nil,
        permissions gate: ScriptPermissionGate? = nil
    ) -> JSObject {
        let errorPrototype = context.installHostInterface("GeolocationPositionError") { interface in
            interface.defineConstants([
                ("PERMISSION_DENIED", .number(1)),
                ("POSITION_UNAVAILABLE", .number(2)),
                ("TIMEOUT", .number(3)),
            ])
            interface.getter("code") {
                .number(Double(try GeolocationPositionErrorState.from($0).code))
            }
            interface.getter("message") {
                .string(try GeolocationPositionErrorState.from($0).message)
            }
        }

        let positions = isSecureContext ? GeolocationInterfaces(in: context) : nil
        var geolocationInstance: JSObject!
        _ = context.installHostInterface("Geolocation") { interface in
            let state = GeolocationState()
            let geolocation = context.makeHostObject(prototype: interface.prototype)
            geolocationInstance = geolocation

            func parseArguments(_ arguments: [JSValue], in context: JSContext) throws -> (
                success: JSCallback, error: JSCallback?
            ) {
                let successCallback = try context.callback(from: arguments.first ?? .undefined)
                let errorCallback: JSCallback?
                if let second = arguments.dropFirst().first,
                    case .undefined = second
                {
                    errorCallback = nil
                } else if let second = arguments.dropFirst().first,
                    case .null = second
                {
                    errorCallback = nil
                } else if let second = arguments.dropFirst().first {
                    errorCallback = try context.callback(from: second)
                } else {
                    errorCallback = nil
                }
                if let options = arguments.dropFirst(2).first {
                    switch options {
                    case .undefined, .null, .object: break
                    default: throw JSError.type("Expected PositionOptions dictionary")
                    }
                }
                return (successCallback, errorCallback)
            }

            func makeError(code: UInt16, _ message: String, in context: JSContext) -> JSObject {
                let error = context.makeHostObject(prototype: errorPrototype)
                error.hostState = GeolocationPositionErrorState(code: code, message: message)
                return error
            }

            /// Acquires a position once the host allows it. Every callback runs
            /// in its own task, and only while `isCurrent` still holds.
            func acquire(
                success: JSCallback,
                failure: JSCallback?,
                owner: JSObject,
                timers: ScriptTimers,
                isCurrent: @escaping () -> Bool = { true }
            ) {
                func fail(code: UInt16, _ message: String) {
                    guard let failure else { return }
                    timers.queueTask(for: owner) { context in
                        guard isCurrent() else { return }
                        let error = makeError(code: code, message, in: context)
                        _ = try context.invoke(failure, arguments: [.object(error)])
                    }
                }
                guard let positions else { return fail(code: 1, "Geolocation permission was denied") }
                func locate() {
                    guard let geo = overrides?.geolocation else {
                        return fail(code: 2, "Geolocation is unavailable")
                    }
                    timers.queueTask(for: owner) { context in
                        guard isCurrent() else { return }
                        let position = positions.makePosition(geo, in: context)
                        _ = try context.invoke(success, arguments: [.object(position)])
                    }
                }
                func settle(_ state: ScriptPermissionState) {
                    // A dismissed prompt leaves the request without permission.
                    if state == .granted {
                        locate()
                    } else {
                        fail(code: 1, "Geolocation permission was denied")
                    }
                }
                switch gate?.resolve("geolocation", whenAsked: settle) {
                case nil: locate()
                case .prompt: break
                case let state?: settle(state)
                }
            }

            interface.method("getCurrentPosition", length: 1) {
                [weak geolocation, weak context, weak timers] receiver, arguments in
                guard case .object(let target) = receiver, target === geolocation else {
                    throw JSError.type("Geolocation.getCurrentPosition requires a Geolocation receiver")
                }
                guard let context else { return .undefined }
                let (successCallback, errorCallback) = try parseArguments(arguments, in: context)
                if let timers, let owner = geolocation {
                    acquire(success: successCallback, failure: errorCallback, owner: owner, timers: timers)
                }
                return .undefined
            }

            interface.method("watchPosition", length: 1) {
                [weak geolocation, weak context, weak timers] receiver, arguments in
                guard case .object(let target) = receiver, target === geolocation else {
                    throw JSError.type("Geolocation.watchPosition requires a Geolocation receiver")
                }
                guard let context else { return .number(0) }
                let (successCallback, errorCallback) = try parseArguments(arguments, in: context)
                let id = state.nextWatchID
                state.nextWatchID = id == .max ? 1 : id + 1
                state.activeWatches.insert(id)
                if let timers, let owner = geolocation {
                    acquire(
                        success: successCallback,
                        failure: errorCallback,
                        owner: owner,
                        timers: timers,
                        isCurrent: { state.activeWatches.contains(id) }
                    )
                }
                return .number(Double(id))
            }

            interface.method("clearWatch", length: 1) {
                [weak geolocation, weak context] receiver, arguments in
                guard case .object(let target) = receiver, target === geolocation else {
                    throw JSError.type("Geolocation.clearWatch requires a Geolocation receiver")
                }
                guard let context, let first = arguments.first else {
                    throw JSError.type("Geolocation.clearWatch requires a watchId")
                }
                let id = try context.int32(first)
                state.activeWatches.remove(id)
                return .undefined
            }
        }
        return geolocationInstance
    }
}

/// HTML §8.10.1.1: the navigator compatibility mode, which a page can tell from the user agent.
private enum NavigatorMode {
    case chrome, gecko, webkit

    init(_ userAgent: String) {
        self =
            userAgent.contains("Chrome/") ? .chrome : userAgent.contains("AppleWebKit/") ? .webkit : .gecko
    }

    var productSub: String { self == .gecko ? "20100101" : "20030107" }

    var vendor: String {
        switch self {
        case .chrome: "Google Inc."
        case .gecko: ""
        case .webkit: "Apple Computer, Inc."
        }
    }

    func appVersion(for userAgent: String) -> String {
        guard userAgent.hasPrefix("Mozilla/5.0 (") else { return "" }
        let trail = String(userAgent.dropFirst("Mozilla/".count))
        guard self == .gecko else { return trail }
        if trail.hasPrefix("5.0 (Windows") { return "5.0 (Windows)" }
        guard let separator = trail.firstIndex(of: ";") else { return trail }
        return String(trail[..<separator]) + ")"
    }
}
