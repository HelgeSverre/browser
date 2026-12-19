import CoreGraphics
import Foundation

/// Internal JSON-RPC / CDP protocol error with explicit numeric error code.
struct CDPError: Error, Sendable, Equatable {
    let code: Int
    let message: String

    static func parseError(_ message: String = "Parse error") -> CDPError {
        CDPError(code: -32700, message: message)
    }

    static func invalidRequest(_ message: String = "Invalid Request") -> CDPError {
        CDPError(code: -32600, message: message)
    }

    static func methodNotFound(_ method: String) -> CDPError {
        CDPError(code: -32601, message: "'\(method)' wasn't found")
    }

    static func invalidParams(_ message: String) -> CDPError {
        CDPError(code: -32602, message: message)
    }

    static func sessionNotFound(_ sessionId: String) -> CDPError {
        CDPError(code: -32001, message: "Session with given id not found: \(sessionId)")
    }
}

/// Typed parameter accessor for CDP command parameter objects.
struct CDPParams: Sendable {
    let raw: [String: JSONValue]

    init(_ raw: [String: JSONValue] = [:]) {
        self.raw = raw
    }

    func value(_ key: String) -> JSONValue? {
        raw[key]
    }

    func requireString(_ key: String) throws -> String {
        guard let value = raw[key]?.stringValue else {
            throw CDPError.invalidParams("Missing or invalid string parameter '\(key)'")
        }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let string = value.stringValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be a string")
        }
        return string
    }

    func requireInt(_ key: String) throws -> Int {
        guard let value = raw[key]?.intValue else {
            throw CDPError.invalidParams("Missing or invalid integer parameter '\(key)'")
        }
        return value
    }

    func optionalInt(_ key: String) throws -> Int? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let integer = value.intValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be an integer")
        }
        return integer
    }

    func requireDouble(_ key: String) throws -> Double {
        guard let value = raw[key]?.doubleValue else {
            throw CDPError.invalidParams("Missing or invalid number parameter '\(key)'")
        }
        return value
    }

    func optionalDouble(_ key: String) throws -> Double? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let number = value.doubleValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be a number")
        }
        return number
    }

    func requireBool(_ key: String) throws -> Bool {
        guard let value = raw[key]?.boolValue else {
            throw CDPError.invalidParams("Missing or invalid boolean parameter '\(key)'")
        }
        return value
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let flag = value.boolValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be a boolean")
        }
        return flag
    }

    func requireObject(_ key: String) throws -> [String: JSONValue] {
        guard let value = raw[key]?.objectValue else {
            throw CDPError.invalidParams("Missing or invalid object parameter '\(key)'")
        }
        return value
    }

    func optionalObject(_ key: String) throws -> [String: JSONValue]? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let object = value.objectValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be an object")
        }
        return object
    }

    func requireArray(_ key: String) throws -> [JSONValue] {
        guard let value = raw[key]?.arrayValue else {
            throw CDPError.invalidParams("Missing or invalid array parameter '\(key)'")
        }
        return value
    }

    func optionalArray(_ key: String) throws -> [JSONValue]? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let array = value.arrayValue else {
            throw CDPError.invalidParams("Parameter '\(key)' must be an array")
        }
        return array
    }

    func requireStringArray(_ key: String) throws -> [String] {
        let items = try requireArray(key)
        return try items.map { item in
            guard let string = item.stringValue else {
                throw CDPError.invalidParams("Parameter '\(key)' must be an array of strings")
            }
            return string
        }
    }

    func optionalStringArray(_ key: String) throws -> [String]? {
        guard let items = try optionalArray(key) else { return nil }
        return try items.map { item in
            guard let string = item.stringValue else {
                throw CDPError.invalidParams("Parameter '\(key)' must be an array of strings")
            }
            return string
        }
    }
}

/// Wire serialization helpers converting between `Automation*` types and CDP JSON payloads.
enum CDPSerializer {
    // MARK: - Targets & Frames

    static func targetInfo(_ info: AutomationTargetInfo, attached: Bool? = nil) -> JSONValue {
        var dict: [String: JSONValue] = [
            "targetId": .string(info.id),
            "type": .string(info.type),
            "title": .string(info.title),
            "url": .string(info.url),
            "attached": .bool(attached ?? info.attached),
            "canAccessOpener": .bool(false),
            "browserContextId": .string(info.browserContextId),
        ]
        if let openerId = info.openerId {
            dict["openerId"] = .string(openerId)
        }
        return .object(dict)
    }

    static func frame(_ info: AutomationFrameInfo) -> JSONValue {
        var dict: [String: JSONValue] = [
            "id": .string(info.id),
            "loaderId": .string(info.loaderId ?? "loader-\(info.id)"),
            "name": .string(info.name),
            "url": .string(info.url),
            "domainAndRegistry": .string(""),
            "securityOrigin": .string(info.securityOrigin),
            "mimeType": .string("text/html"),
            "secureContextType": .string(secureContextType(for: info.url)),
            "crossOriginIsolatedContextType": .string("NotIsolated"),
            "gatedAPIFeatures": .array([]),
        ]
        if let parentId = info.parentId {
            dict["parentId"] = .string(parentId)
        }
        return .object(dict)
    }

    static func frameTree(_ info: AutomationFrameInfo) -> JSONValue {
        var dict: [String: JSONValue] = [
            "frame": frame(info)
        ]
        if !info.children.isEmpty {
            dict["childFrames"] = .array(info.children.map(frameTree))
        }
        return .object(dict)
    }

    static func frameResourceTree(_ info: AutomationFrameInfo) -> JSONValue {
        var dict: [String: JSONValue] = [
            "frame": frame(info),
            "resources": .array([]),
        ]
        if !info.children.isEmpty {
            dict["childFrames"] = .array(info.children.map(frameResourceTree))
        }
        return .object(dict)
    }

    static func navigationHistory(_ history: AutomationNavigationHistory) -> JSONValue {
        let entries: [JSONValue] = history.entries.map { entry in
            .object([
                "id": .int(entry.id),
                "url": .string(entry.url),
                "userTypedURL": .string(entry.url),
                "title": .string(entry.title),
                "transitionType": .string("typed"),
            ])
        }
        return .object([
            "currentIndex": .int(history.currentIndex),
            "entries": .array(entries),
        ])
    }

    // MARK: - Layout & Window Bounds

    static func layoutMetrics(_ metrics: AutomationLayoutMetrics) -> JSONValue {
        let layoutViewport: JSONValue = .object([
            "pageX": .int(Int(metrics.scrollX.rounded())),
            "pageY": .int(Int(metrics.scrollY.rounded())),
            "clientWidth": .int(Int(metrics.viewportWidth.rounded())),
            "clientHeight": .int(Int(metrics.viewportHeight.rounded())),
        ])
        let visualViewport: JSONValue = .object([
            "offsetX": .double(0),
            "offsetY": .double(0),
            "pageX": .double(metrics.scrollX),
            "pageY": .double(metrics.scrollY),
            "clientWidth": .double(metrics.viewportWidth),
            "clientHeight": .double(metrics.viewportHeight),
            "scale": .double(metrics.scale),
            "zoom": .double(1),
        ])
        let contentSize: JSONValue = .object([
            "x": .double(0),
            "y": .double(0),
            "width": .double(metrics.contentWidth),
            "height": .double(metrics.contentHeight),
        ])
        return .object([
            "layoutViewport": layoutViewport,
            "visualViewport": visualViewport,
            "contentSize": contentSize,
            "cssLayoutViewport": layoutViewport,
            "cssVisualViewport": visualViewport,
            "cssContentSize": contentSize,
        ])
    }

    static func windowBounds(_ bounds: AutomationWindowBounds) -> JSONValue {
        .object([
            "left": .int(bounds.left),
            "top": .int(bounds.top),
            "width": .int(bounds.width),
            "height": .int(bounds.height),
            "windowState": .string(bounds.windowState),
        ])
    }

    // MARK: - Runtime

    static func remoteObject(_ object: AutomationRemoteObject) -> JSONValue {
        var dict: [String: JSONValue] = [
            "type": .string(object.type)
        ]
        if let subtype = object.subtype {
            dict["subtype"] = .string(subtype)
        }
        if let className = object.className {
            dict["className"] = .string(className)
        }
        if let value = object.value {
            dict["value"] = value
        }
        if let unserializableValue = object.unserializableValue {
            dict["unserializableValue"] = .string(unserializableValue)
        }
        if let description = object.description {
            dict["description"] = .string(description)
        }
        if let objectId = object.objectId {
            dict["objectId"] = .string(objectId)
        }
        return .object(dict)
    }

    static func exceptionDetails(
        _ details: AutomationExceptionDetails,
        exceptionId: Int,
        executionContextId: Int
    ) -> JSONValue {
        var dict: [String: JSONValue] = [
            "exceptionId": .int(exceptionId),
            "text": .string(details.text),
            "lineNumber": .int(details.lineNumber),
            "columnNumber": .int(details.columnNumber),
            "executionContextId": .int(executionContextId),
        ]
        if let url = details.url {
            dict["url"] = .string(url)
        }
        if let exception = details.exception {
            dict["exception"] = remoteObject(exception)
        }
        return .object(dict)
    }

    static func evalResult(
        _ eval: AutomationEvalResult,
        exceptionId: Int,
        executionContextId: Int
    ) -> JSONValue {
        var dict: [String: JSONValue] = [
            "result": remoteObject(eval.result)
        ]
        if let details = eval.exceptionDetails {
            dict["exceptionDetails"] = exceptionDetails(
                details,
                exceptionId: exceptionId,
                executionContextId: executionContextId
            )
        }
        return .object(dict)
    }

    static func propertyDescriptor(_ descriptor: AutomationPropertyDescriptor) -> JSONValue {
        var dict: [String: JSONValue] = [
            "name": .string(descriptor.name),
            "writable": .bool(descriptor.writable),
            "configurable": .bool(descriptor.configurable),
            "enumerable": .bool(descriptor.enumerable),
            "isOwn": .bool(descriptor.isOwn),
        ]
        if let value = descriptor.value {
            dict["value"] = remoteObject(value)
        }
        return .object(dict)
    }

    static func executionContextDescription(
        id: Int,
        targetId: String,
        frameId: String,
        origin: String,
        name: String,
        isDefault: Bool
    ) -> JSONValue {
        .object([
            "id": .int(id),
            "origin": .string(origin),
            "name": .string(name),
            "uniqueId": .string("\(targetId)-\(id)"),
            "auxData": .object([
                "isDefault": .bool(isDefault),
                "type": .string(isDefault ? "default" : "isolated"),
                "frameId": .string(frameId),
            ]),
        ])
    }

    static func parseCallArguments(_ items: [JSONValue]?) throws -> [AutomationCallArgument] {
        guard let items else { return [] }
        return try items.map { item in
            guard let object = item.objectValue else {
                throw CDPError.invalidParams("Each entry in 'arguments' must be an object")
            }
            let params = CDPParams(object)
            return AutomationCallArgument(
                value: object["value"],
                unserializableValue: try params.optionalString("unserializableValue"),
                objectId: try params.optionalString("objectId")
            )
        }
    }

    // MARK: - DOM & Box Model

    static func domNode(_ node: AutomationDOMNode) -> JSONValue {
        var dict: [String: JSONValue] = [
            "nodeId": .int(node.nodeId),
            "backendNodeId": .int(node.backendNodeId),
            "nodeType": .int(node.nodeType),
            "nodeName": .string(node.nodeName),
            "localName": .string(node.localName),
            "nodeValue": .string(node.nodeValue),
            "childNodeCount": .int(node.childNodeCount),
        ]
        if let children = node.children {
            dict["children"] = .array(children.map(domNode))
        }
        if !node.attributes.isEmpty || node.nodeType == 1 {
            dict["attributes"] = .array(node.attributes.map { .string($0) })
        }
        if let documentURL = node.documentURL {
            dict["documentURL"] = .string(documentURL)
            dict["baseURL"] = .string(documentURL)
        }
        if let frameId = node.frameId {
            dict["frameId"] = .string(frameId)
        }
        return .object(dict)
    }

    static func boxModel(_ model: AutomationBoxModel) -> JSONValue {
        .object([
            "content": .array(model.content.map { .double($0) }),
            "padding": .array(model.padding.map { .double($0) }),
            "border": .array(model.border.map { .double($0) }),
            "margin": .array(model.margin.map { .double($0) }),
            "width": .int(model.width),
            "height": .int(model.height),
        ])
    }

    // MARK: - Accessibility

    static func axProperty(_ property: AutomationAXProperty) -> JSONValue {
        .object([
            "name": .string(property.name),
            "value": .object([
                "type": .string(property.type),
                "value": property.value,
            ]),
        ])
    }

    static func axNode(_ node: AutomationAXNode) -> JSONValue {
        var dict: [String: JSONValue] = [
            "nodeId": .string(node.nodeId),
            "ignored": .bool(node.ignored),
            "role": .object([
                "type": .string("role"),
                "value": .string(node.role),
            ]),
            "properties": .array(node.properties.map(axProperty)),
            "childIds": .array(node.childIds.map { .string($0) }),
        ]
        if node.ignored || !node.ignoredReasons.isEmpty {
            dict["ignoredReasons"] = .array(node.ignoredReasons.map(axProperty))
        }
        if let name = node.name {
            var sources: [JSONValue] = []
            if let nameSource = node.nameSource {
                sources.append(
                    .object([
                        "type": .string(nameSource),
                        "value": .object([
                            "type": .string("computedString"),
                            "value": .string(name),
                        ]),
                    ])
                )
            }
            dict["name"] = .object([
                "type": .string("computedString"),
                "value": .string(name),
                "sources": .array(sources),
            ])
        }
        if let description = node.description {
            dict["description"] = .object([
                "type": .string("computedString"),
                "value": .string(description),
            ])
        }
        if let value = node.value {
            dict["value"] = .object([
                "type": .string("string"),
                "value": .string(value),
            ])
        }
        if let parentId = node.parentId {
            dict["parentId"] = .string(parentId)
        }
        if let backendDOMNodeId = node.backendDOMNodeId {
            dict["backendDOMNodeId"] = .int(backendDOMNodeId)
        }
        if let frameId = node.frameId {
            dict["frameId"] = .string(frameId)
        }
        return .object(dict)
    }

    // MARK: - Network & Cookies

    static func cookie(_ cookie: AutomationCookie) -> JSONValue {
        var dict: [String: JSONValue] = [
            "name": .string(cookie.name),
            "value": .string(cookie.value),
            "domain": .string(cookie.domain),
            "path": .string(cookie.path),
            "expires": .double(cookie.expires),
            "size": .int(cookie.name.utf8.count + cookie.value.utf8.count),
            "httpOnly": .bool(cookie.httpOnly),
            "secure": .bool(cookie.secure),
            "session": .bool(cookie.session),
            "priority": .string("Medium"),
            "sameParty": .bool(false),
            "sourceScheme": .string(cookie.secure ? "Secure" : "NonSecure"),
        ]
        if let sameSite = cookie.sameSite {
            dict["sameSite"] = .string(sameSite)
        }
        return .object(dict)
    }

    static func parseCookie(_ raw: [String: JSONValue]) throws -> (
        cookie: AutomationCookie, url: String?
    ) {
        let params = CDPParams(raw)
        let name = try params.requireString("name")
        let value = try params.requireString("value")
        let url = try params.optionalString("url")
        let explicitDomain = try params.optionalString("domain")
        let domain: String
        if let explicitDomain, !explicitDomain.isEmpty {
            domain = explicitDomain
        } else if let url, let host = URL(string: url)?.host {
            domain = host
        } else {
            domain = ""
        }
        let path = try params.optionalString("path") ?? "/"
        let expires = try params.optionalDouble("expires") ?? -1
        let httpOnly = try params.optionalBool("httpOnly") ?? false
        let secure = try params.optionalBool("secure") ?? (url?.hasPrefix("https://") ?? false)
        let sameSite = try params.optionalString("sameSite")
        let cookie = AutomationCookie(
            name: name,
            value: value,
            domain: domain,
            path: path,
            expires: expires,
            httpOnly: httpOnly,
            secure: secure,
            session: expires < 0,
            sameSite: sameSite
        )
        return (cookie, url)
    }

    static func headers(_ headers: [String: String]) -> JSONValue {
        .object(headers.mapValues { .string($0) })
    }

    static func networkRequest(_ record: AutomationNetworkRecord) -> JSONValue {
        .object([
            "url": .string(record.url),
            "method": .string(record.method),
            "headers": headers(record.requestHeaders),
            "initialPriority": .string("High"),
            "referrerPolicy": .string("strict-origin-when-cross-origin"),
        ])
    }

    static func networkResponse(_ record: AutomationNetworkRecord) -> JSONValue {
        .object([
            "url": .string(record.url),
            "status": .int(record.status ?? 200),
            "statusText": .string(record.statusText ?? ""),
            "headers": headers(record.responseHeaders),
            "mimeType": .string(record.mimeType ?? "application/octet-stream"),
            "connectionReused": .bool(false),
            "connectionId": .int(0),
            "encodedDataLength": .int(record.encodedDataLength),
            "securityState": .string(record.url.hasPrefix("https://") ? "secure" : "neutral"),
        ])
    }

    // MARK: - Console & Log

    static func consoleAPIType(for level: String) -> String {
        switch level.lowercased() {
        case "warn", "warning": "warning"
        case "error": "error"
        case "info": "info"
        case "debug", "verbose": "debug"
        case "trace": "trace"
        default: "log"
        }
    }

    static func logEntryLevel(for level: String) -> String {
        switch level.lowercased() {
        case "warn", "warning": "warning"
        case "error": "error"
        case "debug", "verbose": "verbose"
        default: "info"
        }
    }

    static func logEntrySource(for source: String) -> String {
        switch source.lowercased() {
        case "xml", "javascript", "network", "storage", "appcache", "rendering", "security",
            "deprecation", "worker", "violation", "intervention", "recommendation", "other":
            source.lowercased()
        default:
            "javascript"
        }
    }

    private static func secureContextType(for url: String) -> String {
        if url.hasPrefix("https://") || url.hasPrefix("http://localhost")
            || url.hasPrefix("http://127.0.0.1") || url.hasPrefix("about:")
        {
            return "Secure"
        }
        return "InsecureScheme"
    }
}
