import DOM
import Foundation
import JavaScript
import Networking

/// W3C Cookie Store API: `CookieStore` (`window.cookieStore`) and `CookieChangeEvent`.
/// Window-only `[SecureContext]` interfaces.
enum ScriptCookieStore {
    private static let allowedSameSite: Set<String> = ["strict", "lax", "none"]

    static func install(in bridge: ScriptBridge, objectFreeze: Result<JSCallback, Error>? = nil) {
        let context = bridge.context
        let freeze = objectFreeze ?? context.objectFreeze()
        let changedSlot = JSHostSlot("changed")
        let deletedSlot = JSHostSlot("deleted")

        // MARK: - CookieChangeEvent

        let changeEventInterface = context.installHostInterface(
            "CookieChangeEvent",
            length: 1,
            inheriting: bridge.events.eventPrototype
        ) { [weak bridge] object, arguments in
            guard let bridge else { throw JSError.host("Realm closed") }
            let context = bridge.context
            let options = try bridge.events.initializeConstructedEvent(object, arguments: arguments)
            let changedItems: [JSValue]
            let deletedItems: [JSValue]
            if case .object = options {
                changedItems = try parseCookieList(
                    context.property("changed", of: options),
                    in: context
                )
                deletedItems = try parseCookieList(
                    context.property("deleted", of: options),
                    in: context
                )
            } else {
                changedItems = []
                deletedItems = []
            }
            let freezeFunction = try freeze.get()
            let changedArray = try context.makeArray(changedItems)
            let deletedArray = try context.makeArray(deletedItems)
            changedSlot[object] = try context.invoke(freezeFunction, arguments: [changedArray])
            deletedSlot[object] = try context.invoke(freezeFunction, arguments: [deletedArray])
        }
        let changeEventPrototype = changeEventInterface.prototype

        changeEventInterface.getter("changed") { [changedSlot] receiver in
            guard case .object(let object) = receiver, let value = changedSlot[object] else {
                throw JSError.type("Expected a CookieChangeEvent")
            }
            return value
        }

        changeEventInterface.getter("deleted") { [deletedSlot] receiver in
            guard case .object(let object) = receiver, let value = deletedSlot[object] else {
                throw JSError.type("Expected a CookieChangeEvent")
            }
            return value
        }

        // MARK: - CookieStore

        var storeObject: JSObject!
        let storeTarget = DOMEventTarget()

        _ = context.installHostInterface(
            "CookieStore",
            inheriting: bridge.events.targetPrototype
        ) { interface in
            let instance = context.makeHostObject(prototype: interface.prototype)
            instance.hostState = storeTarget
            bridge.register(instance, for: storeTarget)
            storeObject = instance

            func requireStore(_ receiver: JSValue) throws {
                guard case .object(let object) = receiver, object === instance else {
                    throw JSError.type("Expected a CookieStore receiver")
                }
            }

            func requireOrigin(in bridge: ScriptBridge) throws -> URL {
                guard !bridge.policy.opaqueOrigin,
                    bridge.windowDocument.origin.httpOrigin != nil
                else {
                    throw JSHostException(
                        "SecurityError",
                        "Cannot access cookies from an opaque origin"
                    )
                }
                return bridge.location.documentURL
            }

            func queueChange(_ mutation: ScriptCookieMutation, in bridge: ScriptBridge) {
                guard !mutation.isEmpty else { return }
                do {
                    try bridge.context.enqueueMicrotask { [weak bridge, weak instance] in
                        guard let bridge, !bridge.isClosed, let instance else { return }
                        do {
                            let freezeFunction = try freeze.get()
                            let changedValues = try mutation.changed.map {
                                JSValue.object(try makeCookieListItem($0, in: bridge.context))
                            }
                            let deletedValues = try mutation.deleted.map {
                                JSValue.object(try makeCookieListItem($0, in: bridge.context))
                            }
                            let changedArray = try bridge.context.makeArray(changedValues)
                            let deletedArray = try bridge.context.makeArray(deletedValues)
                            let frozenChanged = try bridge.context.invoke(
                                freezeFunction,
                                arguments: [changedArray]
                            )
                            let frozenDeleted = try bridge.context.invoke(
                                freezeFunction,
                                arguments: [deletedArray]
                            )
                            try bridge.events.dispatch(
                                DOMEvent(type: "change"),
                                on: instance,
                                prototype: changeEventPrototype
                            ) { eventObject in
                                changedSlot[eventObject] = frozenChanged
                                deletedSlot[eventObject] = frozenDeleted
                            }
                        } catch {
                            bridge.reportException(error)
                        }
                    }
                } catch {
                    bridge.reportException(error)
                }
            }

            interface.accessor(
                "onchange",
                get: { [weak bridge, weak storeTarget] receiver in
                    try requireStore(receiver)
                    guard let bridge, let storeTarget else { return .null }
                    return bridge.eventListeners.handler("change", on: storeTarget)
                },
                set: { [weak bridge, weak storeTarget] receiver, value in
                    try requireStore(receiver)
                    guard let bridge, let storeTarget else { return }
                    bridge.eventListeners.setHandler("change", on: storeTarget, to: value)
                }
            )

            interface.method("get", length: 0) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireStore(receiver)
                    let documentURL = try requireOrigin(in: bridge)
                    let query = try parseGetOptions(arguments, documentURL: documentURL, in: bridge)
                    guard bridge.cookies != nil else {
                        throw JSError.host("Cookie store unavailable")
                    }
                    let cookies = bridge.cookies!.scriptCookies(for: query.url)
                    let match = cookies.first { cookie in
                        query.name.map { cookie.name == $0 } ?? true
                    }
                    if let match {
                        let item = try makeCookieListItem(match, in: context)
                        try context.resolve(promise, with: .object(item))
                    } else {
                        try context.resolve(promise, with: .null)
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("getAll", length: 0) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireStore(receiver)
                    let documentURL = try requireOrigin(in: bridge)
                    let query = try parseGetOptions(arguments, documentURL: documentURL, in: bridge)
                    guard bridge.cookies != nil else {
                        throw JSError.host("Cookie store unavailable")
                    }
                    let cookies = bridge.cookies!.scriptCookies(for: query.url).filter { cookie in
                        query.name.map { cookie.name == $0 } ?? true
                    }
                    let items = try cookies.map { JSValue.object(try makeCookieListItem($0, in: context)) }
                    try context.resolve(promise, with: context.makeArray(items))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("set", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireStore(receiver)
                    _ = try requireOrigin(in: bridge)
                    let initData = try parseSetOptions(arguments, in: context)
                    guard bridge.cookies != nil else {
                        throw JSError.host("Cookie store unavailable")
                    }
                    let mutation: ScriptCookieMutation
                    do {
                        mutation = try bridge.cookies!.setScriptCookie(
                            name: initData.name,
                            value: initData.value,
                            domain: initData.domain,
                            path: initData.path,
                            expires: initData.expires,
                            sameSite: initData.sameSite,
                            partitioned: initData.partitioned
                        )
                    } catch let error as ScriptCookieError {
                        switch error {
                        case .validation(let message): throw JSError.type(message)
                        }
                    }
                    bridge.writes.append(
                        .set(
                            name: initData.name,
                            value: initData.value,
                            domain: initData.domain,
                            path: initData.path,
                            expires: initData.expires,
                            sameSite: initData.sameSite,
                            partitioned: initData.partitioned
                        )
                    )
                    queueChange(mutation, in: bridge)
                    try context.resolve(promise, with: .undefined)
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("delete", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireStore(receiver)
                    _ = try requireOrigin(in: bridge)
                    let deleteData = try parseDeleteOptions(arguments, in: context)
                    guard bridge.cookies != nil else {
                        throw JSError.host("Cookie store unavailable")
                    }
                    let removed: StoredCookieInfo?
                    do {
                        removed = try bridge.cookies!.deleteScriptCookie(
                            name: deleteData.name,
                            domain: deleteData.domain,
                            path: deleteData.path
                        )
                    } catch let error as ScriptCookieError {
                        switch error {
                        case .validation(let message): throw JSError.type(message)
                        }
                    }
                    bridge.writes.append(
                        .delete(
                            name: deleteData.name,
                            domain: deleteData.domain,
                            path: deleteData.path
                        )
                    )
                    if let removed {
                        queueChange(ScriptCookieMutation(deleted: [removed]), in: bridge)
                    }
                    try context.resolve(promise, with: .undefined)
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }

        // MARK: - window.cookieStore

        let window = bridge.window
        let installCookieStore = context.unforgeableGetter("cookieStore", configurable: true) {
            [weak window, weak storeObject] receiver in
            guard case .object(let object) = receiver, object === window else {
                throw JSError.type("Window.cookieStore requires a Window receiver")
            }
            return storeObject.map(JSValue.object) ?? .undefined
        }
        installCookieStore(window)
    }

    // MARK: - Conversions & Option Parsing

    private struct GetQuery {
        let name: String?
        let url: URL
    }

    private struct SetOptions {
        let name: String
        let value: String
        let domain: String?
        let path: String
        let expires: Date?
        let sameSite: String
        let partitioned: Bool
    }

    private struct DeleteOptions {
        let name: String
        let domain: String?
        let path: String
    }

    private static func makeCookieListItem(_ cookie: StoredCookieInfo, in context: JSContext) throws
        -> JSObject
    {
        let object = try context.makeObject()
        object["name"] = .string(cookie.name)
        object["value"] = .string(cookie.value)
        object["domain"] = cookie.domain.map(JSValue.string) ?? .null
        object["path"] = .string(cookie.path)
        object["expires"] =
            cookie.expires.map { .number(($0.timeIntervalSince1970 * 1000.0).rounded()) } ?? .null
        object["secure"] = .boolean(cookie.secure)
        object["sameSite"] = .string(cookie.sameSite)
        object["partitioned"] = .boolean(cookie.partitioned)
        return object
    }

    private static func parseCookieList(_ value: JSValue, in context: JSContext) throws -> [JSValue] {
        switch value {
        case .undefined, .null:
            return []
        default:
            var items: [JSValue] = []
            let iterable = try context.forEachIterable(value) { element in
                guard case .object = element else {
                    throw JSError.type("CookieListItem must be an object")
                }
                let rawName = try context.property("name", of: element)
                let name = if case .undefined = rawName { "" } else { try context.string(rawName) }

                let rawValue = try context.property("value", of: element)
                let itemValue = if case .undefined = rawValue { "" } else { try context.string(rawValue) }

                let rawDomain = try context.property("domain", of: element)
                let domain: String? =
                    switch rawDomain {
                    case .undefined, .null: nil
                    default: try context.string(rawDomain)
                    }

                let rawPath = try context.property("path", of: element)
                let path = if case .undefined = rawPath { "/" } else { try context.string(rawPath) }

                let rawExpires = try context.property("expires", of: element)
                let expires: Date? =
                    switch rawExpires {
                    case .undefined, .null:
                        nil
                    default:
                        try parseExpiresTimestamp(rawExpires, in: context)
                    }

                let rawSecure = try context.property("secure", of: element)
                let secure = rawSecure.isTruthy

                let rawSameSite = try context.property("sameSite", of: element)
                let sameSite =
                    if case .undefined = rawSameSite { "strict" } else { try context.string(rawSameSite) }
                guard allowedSameSite.contains(sameSite) else {
                    throw JSError.type("Invalid CookieSameSite value '\(sameSite)'")
                }

                let rawPartitioned = try context.property("partitioned", of: element)
                let partitioned = rawPartitioned.isTruthy

                let info = StoredCookieInfo(
                    name: name,
                    value: itemValue,
                    domain: domain,
                    path: path,
                    expires: expires,
                    secure: secure,
                    sameSite: sameSite,
                    partitioned: partitioned
                )
                items.append(.object(try makeCookieListItem(info, in: context)))
            }
            guard iterable else {
                throw JSError.type("Expected an iterable CookieList")
            }
            return items
        }
    }

    private static func parseGetOptions(
        _ arguments: [JSValue],
        documentURL: URL,
        in bridge: ScriptBridge
    ) throws -> GetQuery {
        let context = bridge.context
        guard let first = arguments.first else {
            return GetQuery(name: nil, url: documentURL)
        }
        switch first {
        case .undefined, .null:
            return GetQuery(name: nil, url: documentURL)
        case .object:
            let rawName = try context.property("name", of: first)
            let name: String? =
                if case .undefined = rawName { nil } else { try context.string(rawName) }
            let rawURL = try context.property("url", of: first)
            let targetURL: URL
            if case .undefined = rawURL {
                targetURL = documentURL
            } else {
                targetURL = try resolveFilterURL(context.string(rawURL), documentURL: documentURL, in: bridge)
            }
            return GetQuery(name: name, url: targetURL)
        default:
            return GetQuery(name: try context.string(first), url: documentURL)
        }
    }

    private static func resolveFilterURL(
        _ raw: String,
        documentURL: URL,
        in bridge: ScriptBridge
    ) throws -> URL {
        guard let base = URLRecord.parse(documentURL.absoluteString),
            let record = URLRecord.parse(raw, base: base),
            let resolved = URL(string: record.href)
        else {
            throw JSError.type("Invalid URL '\(raw)'")
        }
        guard let docOrigin = bridge.windowDocument.origin.httpOrigin,
            let targetOrigin = HTTPOrigin(resolved),
            targetOrigin == docOrigin
        else {
            throw JSError.type("URL must match the document origin")
        }
        return resolved
    }

    private static func parseSetOptions(_ arguments: [JSValue], in context: JSContext) throws -> SetOptions {
        guard let first = arguments.first else {
            throw JSError.type("CookieStore.set requires at least 1 argument")
        }
        if arguments.count >= 2 {
            let name = try context.string(first)
            let value = try context.string(arguments[1])
            return SetOptions(
                name: name,
                value: value,
                domain: nil,
                path: "/",
                expires: nil,
                sameSite: "strict",
                partitioned: false
            )
        }
        guard case .object = first else {
            throw JSError.type("CookieStore.set requires a name and value or an options object")
        }
        let rawName = try context.property("name", of: first)
        if case .undefined = rawName {
            throw JSError.type("CookieInit.name is required")
        }
        let name = try context.string(rawName)

        let rawValue = try context.property("value", of: first)
        if case .undefined = rawValue {
            throw JSError.type("CookieInit.value is required")
        }
        let value = try context.string(rawValue)

        let rawDomain = try context.property("domain", of: first)
        let domain: String? =
            switch rawDomain {
            case .undefined, .null: nil
            default: try context.string(rawDomain)
            }

        let rawPath = try context.property("path", of: first)
        let path = if case .undefined = rawPath { "/" } else { try context.string(rawPath) }

        let rawExpires = try context.property("expires", of: first)
        let expires: Date? =
            switch rawExpires {
            case .undefined, .null:
                nil
            default:
                try parseExpiresTimestamp(rawExpires, in: context)
            }

        let rawSameSite = try context.property("sameSite", of: first)
        let sameSite =
            if case .undefined = rawSameSite { "strict" } else { try context.string(rawSameSite) }
        guard allowedSameSite.contains(sameSite) else {
            throw JSError.type("Invalid CookieSameSite value '\(sameSite)'")
        }

        let rawPartitioned = try context.property("partitioned", of: first)
        let partitioned = rawPartitioned.isTruthy

        return SetOptions(
            name: name,
            value: value,
            domain: domain,
            path: path,
            expires: expires,
            sameSite: sameSite,
            partitioned: partitioned
        )
    }

    private static func parseDeleteOptions(
        _ arguments: [JSValue],
        in context: JSContext
    ) throws -> DeleteOptions {
        guard let first = arguments.first else {
            throw JSError.type("CookieStore.delete requires a name or options object")
        }
        switch first {
        case .undefined, .null:
            throw JSError.type("CookieStoreDeleteOptions.name is required")
        case .object:
            let rawName = try context.property("name", of: first)
            if case .undefined = rawName {
                throw JSError.type("CookieStoreDeleteOptions.name is required")
            }
            let name = try context.string(rawName)
            let rawDomain = try context.property("domain", of: first)
            let domain: String? =
                switch rawDomain {
                case .undefined, .null: nil
                default: try context.string(rawDomain)
                }
            let rawPath = try context.property("path", of: first)
            let path = if case .undefined = rawPath { "/" } else { try context.string(rawPath) }
            // Read optional partitioned member per WebIDL dictionary conversion rules.
            _ = try context.property("partitioned", of: first)
            return DeleteOptions(name: name, domain: domain, path: path)
        default:
            return DeleteOptions(name: try context.string(first), domain: nil, path: "/")
        }
    }

    private static func parseExpiresTimestamp(_ value: JSValue, in context: JSContext) throws -> Date {
        let ms = try context.number(value)
        guard ms.isFinite else {
            throw JSError.type("Cookie expires timestamp must be a finite number")
        }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }
}
