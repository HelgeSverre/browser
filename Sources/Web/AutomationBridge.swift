import CSS
import CoreGraphics
import DOM
import Dispatch
import Foundation
import HTML
import JavaScript
import Layout
import Networking
import UniformTypeIdentifiers

// MARK: - Dialog & Configuration Types

package enum PageDialogKind: String, Sendable, Equatable {
    case alert
    case confirm
    case prompt
    case beforeunload
}

package struct PageDialogRequest: Sendable, Equatable {
    package let kind: PageDialogKind
    package let message: String
    package let defaultPrompt: String
    package let url: String

    package init(kind: PageDialogKind, message: String, defaultPrompt: String = "", url: String = "") {
        self.kind = kind
        self.message = message
        self.defaultPrompt = defaultPrompt
        self.url = url
    }
}

package struct PageDialogResponse: Sendable, Equatable {
    package let accept: Bool
    package let promptText: String?

    package init(accept: Bool, promptText: String? = nil) {
        self.accept = accept
        self.promptText = promptText
    }
}

package typealias PageDialogHandler = @Sendable (PageDialogRequest) -> PageDialogResponse

package struct PageGeolocationOverride: Sendable, Equatable {
    package var latitude: Double
    package var longitude: Double
    package var accuracy: Double

    package init(latitude: Double, longitude: Double, accuracy: Double = 1) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }
}

/// Mutable navigator override state shared between `Page` and its `ScriptBridge` realm
/// so emulation changes take effect immediately without recreating the JS realm.
final class NavigatorOverrides {
    var userAgent: String?
    var platform: String?
    var languages: [String]?
    var offline = false
    var geolocation: PageGeolocationOverride?
}

/// Per-navigation automation configuration attached to a `Page` before scripts execute.
package struct PageAutomationOptions: Sendable {
    package var preloadScripts: [String]
    package var dialogHandler: PageDialogHandler?
    package var userAgentOverride: String?
    package var acceptLanguageOverride: String?
    package var platformOverride: String?
    package var emulatedMediaType: String?
    package var offline: Bool
    package var geolocation: PageGeolocationOverride?

    package init(
        preloadScripts: [String] = [],
        dialogHandler: PageDialogHandler? = nil,
        userAgentOverride: String? = nil,
        acceptLanguageOverride: String? = nil,
        platformOverride: String? = nil,
        emulatedMediaType: String? = nil,
        offline: Bool = false,
        geolocation: PageGeolocationOverride? = nil
    ) {
        self.preloadScripts = preloadScripts
        self.dialogHandler = dialogHandler
        self.userAgentOverride = userAgentOverride
        self.acceptLanguageOverride = acceptLanguageOverride
        self.platformOverride = platformOverride
        self.emulatedMediaType = emulatedMediaType
        self.offline = offline
        self.geolocation = geolocation
    }
}

/// Real file bytes and metadata bound to an `<input type="file">` element.
package struct SelectedFile: Sendable, Equatable {
    package let path: String
    package let name: String
    package let mimeType: String
    package let data: Data
    package let lastModified: Double

    package init(path: String, name: String, mimeType: String, data: Data, lastModified: Double) {
        self.path = path
        self.name = name
        self.mimeType = mimeType
        self.data = data
        self.lastModified = lastModified
    }
}

// MARK: - Remote Evaluation & Bridge Types

package enum WebJSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([WebJSONValue])
    case object([String: WebJSONValue])
}

package struct WebRemoteObject: Sendable, Equatable {
    package let type: String
    package let subtype: String?
    package let className: String?
    package let value: WebJSONValue?
    package let unserializableValue: String?
    package let description: String?
    package let objectId: String?

    package init(
        type: String,
        subtype: String? = nil,
        className: String? = nil,
        value: WebJSONValue? = nil,
        unserializableValue: String? = nil,
        description: String? = nil,
        objectId: String? = nil
    ) {
        self.type = type
        self.subtype = subtype
        self.className = className
        self.value = value
        self.unserializableValue = unserializableValue
        self.description = description
        self.objectId = objectId
    }

    package static let undefined = WebRemoteObject(type: "undefined")
    package static let null = WebRemoteObject(type: "object", subtype: "null", value: .null)
}

package struct WebCallArgument: Sendable, Equatable {
    package let value: WebJSONValue?
    package let unserializableValue: String?
    package let objectId: String?

    package init(
        value: WebJSONValue? = nil,
        unserializableValue: String? = nil,
        objectId: String? = nil
    ) {
        self.value = value
        self.unserializableValue = unserializableValue
        self.objectId = objectId
    }
}

package struct WebPropertyDescriptor: Sendable, Equatable {
    package let name: String
    package let value: WebRemoteObject?
    package let writable: Bool
    package let configurable: Bool
    package let enumerable: Bool
    package let isOwn: Bool

    package init(
        name: String,
        value: WebRemoteObject?,
        writable: Bool = true,
        configurable: Bool = true,
        enumerable: Bool = true,
        isOwn: Bool = true
    ) {
        self.name = name
        self.value = value
        self.writable = writable
        self.configurable = configurable
        self.enumerable = enumerable
        self.isOwn = isOwn
    }
}

package struct WebExceptionDetails: Sendable, Equatable {
    package let text: String
    package let lineNumber: Int
    package let columnNumber: Int
    package let url: String?
    package let exception: WebRemoteObject?

    package init(
        text: String,
        lineNumber: Int = 0,
        columnNumber: Int = 0,
        url: String? = nil,
        exception: WebRemoteObject? = nil
    ) {
        self.text = text
        self.lineNumber = lineNumber
        self.columnNumber = columnNumber
        self.url = url
        self.exception = exception
    }
}

package struct WebEvalResult: Sendable, Equatable {
    package let result: WebRemoteObject
    package let exceptionDetails: WebExceptionDetails?

    package init(result: WebRemoteObject, exceptionDetails: WebExceptionDetails? = nil) {
        self.result = result
        self.exceptionDetails = exceptionDetails
    }
}

package enum WebAutomationError: Error, Sendable, Equatable {
    case objectNotFound(String)
    case invalidArgument(String)
    case evaluationFailed(String)
    case fileReadFailed(String)
    case scriptingDisabled
}

package struct AutomationNodeGeometry: Sendable, Equatable {
    package let contentRect: CGRect
    package let paddingRect: CGRect
    package let borderRect: CGRect
    package let marginRect: CGRect
    package let quads: [[Double]]
    package let scrollOffset: CGPoint

    package init(
        contentRect: CGRect,
        paddingRect: CGRect,
        borderRect: CGRect,
        marginRect: CGRect,
        quads: [[Double]],
        scrollOffset: CGPoint
    ) {
        self.contentRect = contentRect
        self.paddingRect = paddingRect
        self.borderRect = borderRect
        self.marginRect = marginRect
        self.quads = quads
        self.scrollOffset = scrollOffset
    }
}

package struct AutomationInlineFrameEntry {
    package let element: Node
    package let page: Page
    package let name: String
}

package enum AutomationPointerPhase: Sendable, Equatable {
    case move
    case down
    case up
}

package enum AutomationKeyKind: Sendable, Equatable {
    case rawKeyDown
    case keyDown
    case keyUp
    case char
}

// MARK: - Per-Realm Handle Table

/// Retains live `JSObject` handles for a document's `ScriptBridge` until explicitly released
/// or until the document realm closes.
final class AutomationScriptSession {
    private var nextHandleID: Int = 1
    private var objectsByID: [String: JSObject] = [:]
    private var groupsByID: [String: String] = [:]
    private var idsByGroup: [String: Set<String>] = [:]

    func retain(_ object: JSObject, group: String?) -> String {
        let id = "obj-\(nextHandleID)"
        nextHandleID += 1
        objectsByID[id] = object
        if let group {
            groupsByID[id] = group
            idsByGroup[group, default: []].insert(id)
        }
        return id
    }

    func object(for objectId: String) -> JSObject? {
        objectsByID[objectId]
    }

    func group(for objectId: String) -> String? {
        groupsByID[objectId]
    }

    func releaseObject(_ objectId: String) {
        objectsByID.removeValue(forKey: objectId)
        if let group = groupsByID.removeValue(forKey: objectId) {
            idsByGroup[group]?.remove(objectId)
            if idsByGroup[group]?.isEmpty == true {
                idsByGroup.removeValue(forKey: group)
            }
        }
    }

    func releaseObjectGroup(_ group: String) {
        guard let ids = idsByGroup.removeValue(forKey: group) else { return }
        for id in ids {
            objectsByID.removeValue(forKey: id)
            groupsByID.removeValue(forKey: id)
        }
    }

    func releaseAll() {
        objectsByID.removeAll()
        groupsByID.removeAll()
        idsByGroup.removeAll()
    }
}

// MARK: - ScriptBridge Automation Hooks

extension ScriptBridge {
    func installWindowDialogs() {
        window.defineHostFunction("alert") { [weak self] arguments in
            guard let self else { return .undefined }
            let message: String
            if let first = arguments.first, case .undefined = first {
                message = ""
            } else if let first = arguments.first {
                message = try context.string(first)
            } else {
                message = ""
            }
            let request = PageDialogRequest(
                kind: .alert,
                message: message,
                defaultPrompt: "",
                url: location.documentURL.absoluteString
            )
            _ = dialogHandler?(request)
            return .undefined
        }

        window.defineHostFunction("confirm") { [weak self] arguments in
            guard let self else { return .boolean(false) }
            let message: String
            if let first = arguments.first, case .undefined = first {
                message = ""
            } else if let first = arguments.first {
                message = try context.string(first)
            } else {
                message = ""
            }
            let request = PageDialogRequest(
                kind: .confirm,
                message: message,
                defaultPrompt: "",
                url: location.documentURL.absoluteString
            )
            let response = dialogHandler?(request)
            return .boolean(response?.accept ?? false)
        }

        window.defineHostFunction("prompt") { [weak self] arguments in
            guard let self else { return .null }
            let message: String
            if let first = arguments.first, case .undefined = first {
                message = ""
            } else if let first = arguments.first {
                message = try context.string(first)
            } else {
                message = ""
            }
            let defaultPrompt: String
            if let second = arguments.dropFirst().first {
                if case .undefined = second {
                    defaultPrompt = ""
                } else {
                    defaultPrompt = try context.string(second)
                }
            } else {
                defaultPrompt = ""
            }
            let request = PageDialogRequest(
                kind: .prompt,
                message: message,
                defaultPrompt: defaultPrompt,
                url: location.documentURL.absoluteString
            )
            guard let response = dialogHandler?(request), response.accept else {
                return .null
            }
            return .string(response.promptText ?? defaultPrompt)
        }
    }

    static func normalizeMediaQuery(_ source: String, emulatedType: String?) -> String {
        guard let emulated = emulatedType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            emulated == "print"
        else { return source }
        let alternatives = source.split(separator: ",", omittingEmptySubsequences: false)
        let rewritten = alternatives.map { alt -> String in
            let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("(") else { return trimmed }
            let lower = trimmed.lowercased()
            var prefix = ""
            var rest = trimmed[...]
            if lower.hasPrefix("only ") {
                prefix = String(trimmed.prefix(5))
                rest = trimmed.dropFirst(5).drop(while: \.isWhitespace)
            } else if lower.hasPrefix("not ") {
                prefix = String(trimmed.prefix(4))
                rest = trimmed.dropFirst(4).drop(while: \.isWhitespace)
            }
            let identEnd =
                rest.firstIndex(where: { !$0.isLetter && !$0.isNumber && $0 != "-" }) ?? rest.endIndex
            let ident = String(rest[..<identEnd]).lowercased()
            let tail = rest[identEnd...]
            switch ident {
            case "print": return prefix + "screen" + tail
            case "screen": return prefix + "print" + tail
            default: return trimmed
            }
        }
        return rewritten.joined(separator: ", ")
    }

    func makeFileList(for files: [SelectedFile]) -> JSObject {
        let filePrototype = fetches.bodyPrototypes?.file
        var wrappers: [JSObject] = []
        wrappers.reserveCapacity(files.count)
        for file in files {
            let obj: JSObject
            if let filePrototype {
                obj = context.makeHostObject(prototype: filePrototype)
            } else if let plain = try? context.makeObject() {
                obj = plain
            } else {
                continue
            }
            obj.hostState = ScriptBlob(
                bytes: file.data,
                type: file.mimeType,
                name: file.name,
                lastModified: file.lastModified
            )
            wrappers.append(obj)
        }
        return ScriptFileList.make(wrappers, in: context)
    }

    // MARK: - Remote Object Serialization

    func automationDescribe(
        _ value: JSValue,
        returnByValue: Bool,
        objectGroup: String?
    ) throws -> WebRemoteObject {
        switch value {
        case .undefined:
            return .undefined
        case .null:
            return .null
        case .boolean(let flag):
            return WebRemoteObject(
                type: "boolean",
                value: .bool(flag),
                description: flag ? "true" : "false"
            )
        case .number(let n):
            if n.isNaN {
                return WebRemoteObject(type: "number", unserializableValue: "NaN", description: "NaN")
            }
            if n.isInfinite {
                let text = n > 0 ? "Infinity" : "-Infinity"
                return WebRemoteObject(type: "number", unserializableValue: text, description: text)
            }
            if n == 0 && n.sign == .minus {
                return WebRemoteObject(type: "number", unserializableValue: "-0", description: "-0")
            }
            let jsonNum: WebJSONValue
            if n.rounded() == n && n >= Double(Int.min) && n <= Double(Int.max) {
                jsonNum = .int(Int(n))
            } else {
                jsonNum = .double(n)
            }
            return WebRemoteObject(type: "number", value: jsonNum, description: value.description)
        case .bigInt(let bi):
            let text = "\(bi.description)n"
            return WebRemoteObject(type: "bigint", unserializableValue: text, description: text)
        case .string(let text):
            return WebRemoteObject(type: "string", value: .string(text.text))
        case .symbol(let sym):
            return WebRemoteObject(type: "symbol", description: sym.description)
        case .object(let object):
            if returnByValue {
                switch value.inspection {
                case .function:
                    // Functions cannot be serialized by value; return handle instead.
                    break
                default:
                    if object.hostState is Node {
                        // DOM nodes do not serialize meaningfully as plain JSON unless JSON-stringifiable;
                        // follow CDP: try JSON.stringify if returnByValue is true, falling back to object handle.
                    }
                    if let jsonText = try? context.stringifyJSON(value),
                        let decoded = Self.decodeWebJSON(jsonText)
                    {
                        let subtype: String? =
                            if case .array = value.inspection { "array" } else { nil }
                        let className: String? =
                            if case .array = value.inspection { "Array" } else { "Object" }
                        return WebRemoteObject(
                            type: "object",
                            subtype: subtype,
                            className: className,
                            value: decoded
                        )
                    }
                }
            }
            let (type, subtype, className, description) = Self.describeObjectMetadata(value, object: object)
            let objectId = automation.retain(object, group: objectGroup)
            return WebRemoteObject(
                type: type,
                subtype: subtype,
                className: className,
                description: description,
                objectId: objectId
            )
        }
    }

    private static func describeObjectMetadata(_ value: JSValue, object: JSObject) -> (
        type: String, subtype: String?, className: String?, description: String
    ) {
        switch value.inspection {
        case .function(let name):
            let desc = name.isEmpty ? "function () {}" : "function \(name)() {}"
            return ("function", nil, "Function", desc)
        case .array(let count):
            return ("object", "array", "Array", "Array(\(count))")
        case .error(let name, let message):
            let desc = message.flatMap { $0.isEmpty ? nil : "\(name): \($0)" } ?? name
            return ("object", "error", name, desc)
        case .proxy:
            return ("object", "proxy", "Proxy", "Proxy")
        case .object(let name):
            if let node = object.hostState as? Node {
                let desc: String
                if node.isElement {
                    var label = node.tag
                    if let id = node["id"], !id.isEmpty { label += "#\(id)" }
                    if let cls = node["class"], !cls.isEmpty {
                        let classes = cls.split(whereSeparator: \.isWhitespace).joined(separator: ".")
                        if !classes.isEmpty { label += ".\(classes)" }
                    }
                    desc = label
                } else {
                    desc = node.tag
                }
                return ("object", "node", name, desc)
            }
            let subtype: String? =
                switch name {
                case "Date": "date"
                case "RegExp": "regexp"
                case "Map": "map"
                case "Set": "set"
                case "WeakMap": "weakmap"
                case "WeakSet": "weakset"
                case "Promise": "promise"
                case "ArrayBuffer": "arraybuffer"
                case "DataView": "dataview"
                case "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
                    "Int32Array", "Uint32Array", "Float16Array", "Float32Array", "Float64Array",
                    "BigInt64Array", "BigUint64Array":
                    "typedarray"
                default: nil
                }
            return ("object", subtype, name, name)
        default:
            return ("object", nil, "Object", "Object")
        }
    }

    func automationResolveArgument(_ arg: WebCallArgument) throws -> JSValue {
        if let objectId = arg.objectId {
            guard let object = automation.object(for: objectId) else {
                throw WebAutomationError.objectNotFound(objectId)
            }
            return .object(object)
        }
        if let unserializable = arg.unserializableValue {
            switch unserializable {
            case "NaN": return .number(.nan)
            case "Infinity": return .number(.infinity)
            case "-Infinity": return .number(-.infinity)
            case "-0": return .number(-0.0)
            case "undefined": return .undefined
            default:
                if unserializable.hasSuffix("n") {
                    return try context.evaluate(unserializable)
                }
                throw WebAutomationError.invalidArgument(
                    "Unsupported unserializable value: \(unserializable)"
                )
            }
        }
        if let value = arg.value {
            return try automationJSONToValue(value)
        }
        return .undefined
    }

    func automationJSONToValue(_ json: WebJSONValue) throws -> JSValue {
        switch json {
        case .null: return .null
        case .bool(let flag): return .boolean(flag)
        case .int(let n): return .number(Double(n))
        case .double(let d): return .number(d)
        case .string(let s): return .string(s)
        case .array(let items):
            return try context.makeArray(items.map { try automationJSONToValue($0) })
        case .object(let dict):
            let object = try context.makeObject()
            for (key, value) in dict {
                object[key] = try automationJSONToValue(value)
            }
            return .object(object)
        }
    }

    func automationGetProperties(
        objectId: String,
        ownProperties: Bool
    ) throws -> [WebPropertyDescriptor] {
        guard let object = automation.object(for: objectId) else {
            throw WebAutomationError.objectNotFound(objectId)
        }
        let group = automation.group(for: objectId)
        var descriptors: [WebPropertyDescriptor] = []
        var seen = Set<String>()

        func collect(from target: JSObject, isOwn: Bool) {
            for (name, stored) in target.inspectProperties(limit: .max) {
                guard seen.insert(name).inserted else { continue }
                let resolvedValue: JSValue?
                if let stored {
                    resolvedValue = stored
                } else {
                    resolvedValue = try? context.property(name, of: .object(object))
                }
                let remote = resolvedValue.flatMap {
                    try? automationDescribe($0, returnByValue: false, objectGroup: group)
                }
                descriptors.append(
                    WebPropertyDescriptor(
                        name: name,
                        value: remote,
                        writable: stored != nil,
                        configurable: true,
                        enumerable: true,
                        isOwn: isOwn
                    )
                )
            }
        }

        collect(from: object, isOwn: true)
        if !ownProperties {
            if let objectCtor = context.globalObject["Object"] {
                var current: JSValue = .object(object)
                var visited = Set<ObjectIdentifier>([ObjectIdentifier(object)])
                while let proto = try? context.invokeMethod(
                    "getPrototypeOf",
                    on: objectCtor,
                    arguments: [current]
                ), case .object(let protoObj) = proto,
                    visited.insert(ObjectIdentifier(protoObj)).inserted
                {
                    collect(from: protoObj, isOwn: false)
                    current = proto
                }
            }
        }
        return descriptors
    }

    func automationExceptionDetails(
        for value: JSValue?,
        error: Error?,
        details: JSExceptionDetails?,
        objectGroup: String?
    ) -> WebExceptionDetails {
        let firstPos = details?.frames.lazy.compactMap(\.position).first
        let line = max(0, (firstPos?.line ?? 1) - 1)
        let column = max(0, (firstPos?.column ?? 1) - 1)
        let url = firstPos?.address
        let text: String
        if let details, let message = details.message, !message.isEmpty {
            if let cls = details.errorClass, !cls.isEmpty {
                text = "\(cls): \(message)"
            } else {
                text = message
            }
        } else if let value {
            let (_, label) = ConsolePrompt.label(value)
            text = label
        } else if let error {
            text = String(describing: error)
        } else {
            text = "Uncaught exception"
        }
        let remote = value.flatMap {
            try? automationDescribe($0, returnByValue: false, objectGroup: objectGroup)
        }
        return WebExceptionDetails(
            text: text,
            lineNumber: line,
            columnNumber: column,
            url: url,
            exception: remote
        )
    }

    func isPromiseOrThenable(_ value: JSValue) -> Bool {
        guard case .object = value else { return false }
        if case .object("Promise") = value.inspection { return true }
        if let thenProp = try? context.property("then", of: value), thenProp.isCallable {
            return true
        }
        return false
    }

    private static func decodeWebJSON(_ text: String) -> WebJSONValue? {
        guard let data = text.data(using: .utf8),
            let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return nil }
        return convertFoundationJSON(raw)
    }

    private static func convertFoundationJSON(_ raw: Any) -> WebJSONValue {
        switch raw {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let d = number.doubleValue
            if d.isFinite && d.rounded() == d && d >= Double(Int.min) && d <= Double(Int.max) {
                return .int(Int(d))
            }
            return .double(d)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            return .array(array.map(convertFoundationJSON))
        case let dict as [String: Any]:
            return .object(dict.mapValues(convertFoundationJSON))
        default:
            return .null
        }
    }
}

// MARK: - Page Automation API

extension Page {
    package func applyAutomationOptions(_ options: PageAutomationOptions) {
        automationOptions = options
        navigatorOverrides.userAgent = options.userAgentOverride
        navigatorOverrides.platform = options.platformOverride
        navigatorOverrides.languages = options.acceptLanguageOverride.map(Self.parseAcceptLanguage)
        navigatorOverrides.offline = options.offline
        navigatorOverrides.geolocation = options.geolocation
    }

    private static func parseAcceptLanguage(_ header: String) -> [String] {
        let parsed = header.split(separator: ",").compactMap { entry -> String? in
            let tag = entry.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return tag.isEmpty ? nil : tag
        }
        return parsed.isEmpty ? ["en-US"] : parsed
    }

    /// Ensures a live `ScriptBridge` realm exists for automation queries, even on pages
    /// that contained no author `<script>` elements.
    func ensureAutomationBridge(session: BrowserSession) throws -> ScriptBridge {
        if let scripts { return scripts }
        guard scriptingEnabled else { throw WebAutomationError.scriptingDisabled }
        if let bridge = try scriptRealm(using: session) { return bridge }
        let policy =
            framePolicy
            ?? ScriptPolicy(
                documentURL: url,
                headerValues: [],
                embedderPolicy: nil,
                ancestorURLs: inlineFrameContext.ancestorURLs
            )
        let bridge = try installScripts(policy: policy, session: session)
        bridge.readyState = .complete
        return bridge
    }

    /// The files that began to arrive while a script waited for its promise.
    package func takeUntrackedDownloads() -> [FrameDownload] {
        defer { untrackedDownloads = [] }
        return untrackedDownloads
    }

    // MARK: - Evaluation & Object Handles

    package func automationEvaluate(
        expression: String,
        awaitPromise: Bool = false,
        returnByValue: Bool = false,
        objectGroup: String? = nil,
        session: BrowserSession,
        timeout: Duration? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> WebEvalResult {
        try Task.checkCancellation()
        return try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            let bridge = try ensureAutomationBridge(session: session)
            let cookies = await session.cookieView(for: url)
            try Task.checkCancellation()
            guard scripts === bridge else { throw CancellationError() }

            var outcome: (value: JSValue, thrown: Bool)?
            var syntaxOrHostError: Error?
            var exceptionDetails: JSExceptionDetails?

            let writes = performTask(using: bridge, cookies: cookies) {
                do {
                    let result = try bridge.context.evaluateForInspection(expression)
                    outcome = result
                    if result.thrown {
                        exceptionDetails = bridge.context.takeExceptionDetails()
                    }
                } catch {
                    syntaxOrHostError = error
                    exceptionDetails = bridge.context.takeExceptionDetails()
                }
            }
            try await commitAutomationTask(writes, using: bridge, session: session, isolation: isolation)

            if let error = syntaxOrHostError {
                let details = bridge.automationExceptionDetails(
                    for: nil,
                    error: error,
                    details: exceptionDetails,
                    objectGroup: objectGroup
                )
                return WebEvalResult(result: details.exception ?? .undefined, exceptionDetails: details)
            }
            guard let outcome else {
                return WebEvalResult(result: .undefined)
            }
            if outcome.thrown {
                let details = bridge.automationExceptionDetails(
                    for: outcome.value,
                    error: nil,
                    details: exceptionDetails,
                    objectGroup: objectGroup
                )
                return WebEvalResult(result: details.exception ?? .undefined, exceptionDetails: details)
            }
            return try await finalizeEvalValue(
                outcome.value,
                using: bridge,
                awaitPromise: awaitPromise,
                returnByValue: returnByValue,
                objectGroup: objectGroup,
                session: session,
                timeout: timeout,
                isolation: isolation
            )
        }
    }

    package func automationCallFunctionOn(
        functionDeclaration: String,
        objectId: String? = nil,
        arguments: [WebCallArgument] = [],
        awaitPromise: Bool = false,
        returnByValue: Bool = false,
        objectGroup: String? = nil,
        session: BrowserSession,
        timeout: Duration? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> WebEvalResult {
        try Task.checkCancellation()
        return try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            let bridge = try ensureAutomationBridge(session: session)
            let receiver: JSValue
            if let objectId {
                guard let obj = bridge.automation.object(for: objectId) else {
                    throw WebAutomationError.objectNotFound(objectId)
                }
                receiver = .object(obj)
            } else {
                receiver = .object(bridge.window)
            }
            let resolvedArgs = try arguments.map { try bridge.automationResolveArgument($0) }

            let cookies = await session.cookieView(for: url)
            try Task.checkCancellation()
            guard scripts === bridge else { throw CancellationError() }

            var callResult: JSValue?
            var thrownValue: JSValue?
            var callError: Error?
            var exceptionDetails: JSExceptionDetails?

            let writes = performTask(using: bridge, cookies: cookies) {
                do {
                    let compiled = try bridge.context.evaluateForInspection("(\(functionDeclaration))")
                    if compiled.thrown {
                        thrownValue = compiled.value
                        exceptionDetails = bridge.context.takeExceptionDetails()
                        return
                    }
                    let callback = try bridge.context.callback(from: compiled.value)
                    callResult = bridge.context.withExceptionCapture { take in
                        do {
                            return try bridge.context.invoke(
                                callback,
                                this: receiver,
                                arguments: resolvedArgs
                            )
                        } catch {
                            thrownValue = take()
                            callError = error
                            exceptionDetails = bridge.context.takeExceptionDetails()
                            return nil
                        }
                    }
                } catch {
                    callError = error
                    exceptionDetails = bridge.context.takeExceptionDetails()
                }
            }
            try await commitAutomationTask(writes, using: bridge, session: session, isolation: isolation)

            if thrownValue != nil || callError != nil {
                let details = bridge.automationExceptionDetails(
                    for: thrownValue,
                    error: callError,
                    details: exceptionDetails,
                    objectGroup: objectGroup
                )
                return WebEvalResult(result: details.exception ?? .undefined, exceptionDetails: details)
            }
            return try await finalizeEvalValue(
                callResult ?? .undefined,
                using: bridge,
                awaitPromise: awaitPromise,
                returnByValue: returnByValue,
                objectGroup: objectGroup,
                session: session,
                timeout: timeout,
                isolation: isolation
            )
        }
    }

    /// Automation evaluation can mutate the live tree just like a timer or
    /// input event. Begin any newly created frame navigations before handing
    /// control back to the host event loop.
    private func commitAutomationTask(
        _ writes: [ScriptCookieWrite],
        using bridge: ScriptBridge,
        session: BrowserSession,
        isolation: isolated (any Actor)?
    ) async throws {
        try await commit(writes, using: bridge, session: session, isolation: isolation)
        guard scripts === bridge else { throw CancellationError() }
        if bridge.needsLayout || !plannedSubmissions.isEmpty {
            startFrameNavigations(using: session)
        }
    }

    /// Canvas tracks sample pixels on presentation, just as observers sample geometry.
    /// A headless host has no display refresh to drive either one.
    private var needsAutomationPaint: Bool {
        guard let scripts else { return false }
        return scripts.intersectionObservers.hasTargets || scripts.resizeObservers.hasTargets
            || scripts.loadedCanvases?.hasCaptures == true
    }

    package var automationNeedsPresentation: Bool {
        if needsScrollAnchorUpdate { return true }
        guard needsAutomationPaint else { return false }
        guard let geometry = clientGeometry else { return true }
        return geometry.awaitsPresentation || geometry.needsObserverSample
    }

    /// Whether the `load` event has fired, or no script could see it.
    package var automationHasLoaded: Bool { scripts.map { $0.readyState == .complete } ?? true }

    /// Fails the scripts that wait for a promise here or in a frame, because the page is about to go.
    package func automationEndWaits() {
        endsAutomationWaits = true
        scripts?.endAutomationWaits()
        for frame in inlineFrames.values { frame.page.automationEndWaits() }
    }

    /// The automation wait loop has no other work to run until this deadline.
    /// A dispatch timer avoids routing that wake through the cooperative task
    /// scheduler before resuming the document's executor.
    private static func automationWakeTimer(
        at deadline: ContinuousClock.Instant,
        waking continuation: AsyncStream<Void>.Continuation
    ) -> DispatchSourceTimer {
        let duration = ContinuousClock.now.duration(to: deadline)
        let delay: Int
        if duration <= .zero {
            delay = 0
        } else {
            let (seconds, attoseconds) = duration.components
            let scaled = seconds.multipliedReportingOverflow(by: 1_000_000_000)
            let total = scaled.partialValue.addingReportingOverflow(attoseconds / 1_000_000_000)
            delay = !scaled.overflow && !total.overflow ? Int(clamping: total.partialValue) : Int.max
        }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .nanoseconds(delay), leeway: .nanoseconds(0))
        timer.setEventHandler { continuation.yield() }
        timer.resume()
        return timer
    }

    /// The document stays after all.
    package func automationAllowWaits() {
        endsAutomationWaits = false
        for frame in inlineFrames.values { frame.page.automationAllowWaits() }
    }

    private func finalizeEvalValue(
        _ value: JSValue,
        using bridge: ScriptBridge,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?,
        session: BrowserSession,
        timeout: Duration?,
        isolation: isolated (any Actor)?
    ) async throws -> WebEvalResult {
        var finalValue = value
        if awaitPromise && bridge.isPromiseOrThenable(value) {
            final class Settlement {
                var result: Result<JSValue, any Error>?
            }
            let settlement = Settlement()
            try bridge.context.observePromise(value) { outcome in
                settlement.result = outcome
            }
            bridge.checkpoint()

            let deadlineLimit = timeout.map { ContinuousClock.now + $0 }
            let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let waitID = UUID()
            bridge.automationWaits[waitID] = wake
            defer {
                bridge.automationWaits[waitID] = nil
                wake.finish()
            }
            func ended() -> any Error {
                Task.isCancelled
                    ? CancellationError()
                    : WebAutomationError.evaluationFailed("Execution context was destroyed.")
            }
            var ranPaint = false
            try await withTaskCancellationHandler(
                operation: {
                    var iterator = signals.makeAsyncIterator()
                    while settlement.result == nil {
                        try Task.checkCancellation()
                        guard !endsAutomationWaits, !bridge.isClosed, scripts === bridge else {
                            throw ended()
                        }
                        if (!ranPaint || bridge.needsLayout || bridge.needsPaint) && needsAutomationPaint {
                            ranPaint = true
                            let vp =
                                clientGeometry?.viewport
                                ?? LayoutViewport(size: CGSize(width: 1280, height: 800), scale: 1)
                            let layout = makeLayout(
                                viewport: vp.size,
                                scale: vp.scale,
                                scrollbarStyle: vp.scrollbarStyle
                            )
                            presentAutomationFrame(layout, scroll: location.history.scroll ?? 0)
                            bridge.checkpoint()
                            if settlement.result != nil { break }
                        }
                        var (nextDeadline, fetching) = observeTasks(wake)
                        if let deadlineLimit {
                            guard ContinuousClock.now < deadlineLimit else {
                                throw WebAutomationError.evaluationFailed("Timed out awaiting Promise")
                            }
                            nextDeadline = min(nextDeadline ?? deadlineLimit, deadlineLimit)
                        }
                        if let nextDeadline, nextDeadline <= frameClock() {
                            let update = try await runDueTask(session: session, isolation: isolation)
                            if let download = update?.download { untrackedDownloads.append(download) }
                            bridge.checkpoint()
                            continue
                        }
                        if nextDeadline == nil && !fetching {
                            bridge.checkpoint()
                            if settlement.result != nil { break }
                        }
                        let alarm = nextDeadline.map { Self.automationWakeTimer(at: $0, waking: wake) }
                        defer { alarm?.cancel() }
                        guard await iterator.next() != nil else { throw ended() }
                    }
                },
                onCancel: { wake.finish() },
                isolation: isolation
            )

            switch settlement.result {
            case .success(let resolved):
                finalValue = resolved
            case .failure(let error):
                let reasonValue = try? bridge.context.rejectionValue(for: error)
                let details = bridge.automationExceptionDetails(
                    for: reasonValue,
                    error: error,
                    details: nil,
                    objectGroup: objectGroup
                )
                return WebEvalResult(result: details.exception ?? .undefined, exceptionDetails: details)
            case nil:
                throw CancellationError()
            }
        }
        let remote = try bridge.automationDescribe(
            finalValue,
            returnByValue: returnByValue,
            objectGroup: objectGroup
        )
        return WebEvalResult(result: remote)
    }

    package func automationGetProperties(
        objectId: String,
        ownProperties: Bool = true
    ) throws -> [WebPropertyDescriptor] {
        guard let scripts else { throw WebAutomationError.objectNotFound(objectId) }
        return try scripts.automationGetProperties(objectId: objectId, ownProperties: ownProperties)
    }

    package func automationReleaseObject(_ objectId: String) {
        scripts?.automation.releaseObject(objectId)
    }

    package func automationReleaseObjectGroup(_ group: String) {
        scripts?.automation.releaseObjectGroup(group)
    }

    // MARK: - DOM ↔ JS Node Bridge & XPath

    package func automationResolveNode(
        _ node: Node,
        objectGroup: String? = nil,
        session: BrowserSession
    ) throws -> WebRemoteObject {
        let bridge = try ensureAutomationBridge(session: session)
        let wrapped = bridge.wrap(node)
        return try bridge.automationDescribe(wrapped, returnByValue: false, objectGroup: objectGroup)
    }

    package func automationNode(forObjectId objectId: String) -> Node? {
        guard let scripts, let object = scripts.automation.object(for: objectId) else { return nil }
        return object.hostState as? Node
    }

    package func automationEvaluateXPath(
        _ expression: String,
        contextNode: Node,
        session: BrowserSession
    ) throws -> [Node] {
        let bridge = try ensureAutomationBridge(session: session)
        let docVal = bridge.wrap(document)
        let ctxVal = bridge.wrap(contextNode)
        let result = try bridge.context.invokeMethod(
            "evaluate",
            on: docVal,
            arguments: [.string(expression), ctxVal, .null, .number(7), .null]
        )
        let count = Int(try bridge.context.int32(try bridge.context.property("snapshotLength", of: result)))
        var nodes: [Node] = []
        nodes.reserveCapacity(max(0, count))
        for i in 0..<max(0, count) {
            let item = try bridge.context.invokeMethod(
                "snapshotItem",
                on: result,
                arguments: [.number(Double(i))]
            )
            if case .object(let obj) = item,
                let node = obj.hostState as? Node
            {
                nodes.append(node)
            }
        }
        return nodes
    }

    // MARK: - Programmatic File Input

    package func automationSetFileInputFiles(
        _ paths: [String],
        on node: Node,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        guard node.tag == "input", node.inputType == "file" else {
            throw WebAutomationError.invalidArgument("Target node is not an <input type=\"file\"> element")
        }
        var loaded: [SelectedFile] = []
        loaded.reserveCapacity(paths.count)
        for path in paths {
            let fileURL = URL(fileURLWithPath: path)
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch {
                throw WebAutomationError.fileReadFailed("Failed to read file at \(path): \(error)")
            }
            let mimeType =
                UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            let modified =
                (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate?.timeIntervalSince1970)
                ?? Date().timeIntervalSince1970
            loaded.append(
                SelectedFile(
                    path: fileURL.path,
                    name: fileURL.lastPathComponent,
                    mimeType: mimeType,
                    data: data,
                    lastModified: (modified * 1000).rounded(.down)
                )
            )
        }
        selectedFiles[ObjectIdentifier(node)] = loaded
        node.formControlStateChanged()
        node.userActionState.insert(.interacted)
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            try await runTask(using: scripts, session: session) {
                let inputEvent = DOMEvent(type: "input", bubbles: true, cancelable: false)
                inputEvent.composed = true
                _ = try node.dispatchEvent(inputEvent)
                _ = try node.dispatchEvent(DOMEvent(type: "change", bubbles: true, cancelable: false))
            }
        }
    }

    // MARK: - Synthetic Input Dispatch

    private func pointerRegions(in viewport: LayoutViewport) -> [DocumentHitRegion] {
        // Child frames, media and animations can move targets independently of this
        // document's mutations. Present those frames and pending observer work.
        func canReuse(_ geometry: ClientGeometry) -> Bool {
            guard geometry.viewport == viewport, !geometry.awaitsPresentation,
                !geometry.needsObserverSample, inlineFrames.isEmpty, !interaction.hasPendingChanges,
                let scripts, let timeline = scripts.timeline,
                scripts.video.isEmpty, scripts.mediaPresentation.isEmpty,
                !scripts.animatedStylesChanged, scripts.loadedCanvases?.hasCaptures != true,
                timeline.nextDeadline == nil, timeline.activeAnimations().isEmpty
            else { return false }
            return true
        }

        if let geometry = clientGeometry, let saved = geometry.automationRegions,
            saved.selectors == document.selectorRevision, saved.sheets == authorSheets.revision,
            canReuse(geometry)
        {
            return saved.regions
        }
        let layout = makeLayout(viewport: viewport.size, scale: viewport.scale)
        let regions = inputRegions(in: layout.paint(scroll: viewport.scroll))
        if let geometry = clientGeometry, canReuse(geometry) {
            geometry.automationRegions = (document.selectorRevision, authorSheets.revision, regions)
        }
        return regions
    }

    package func automationDispatchPointer(
        phase: AutomationPointerPhase,
        x: Double,
        y: Double,
        button: String = "none",
        buttons: Int = 0,
        clickCount: Int = 1,
        modifiers: DOMEventModifiers = DOMEventModifiers(),
        viewport: CGSize,
        scroll: Double = 0,
        scale: Double = 1,
        downloadFolder: URL? = nil,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            let regions = pointerRegions(in: LayoutViewport(size: viewport, scroll: scroll, scale: scale))
            let point = CGPoint(x: x, y: y)
            let hit = regions.reversed().first { $0.contains(point) }

            var mouse = MouseEventDetails()
            mouse.button = Self.mouseButtonCode(button)
            if buttons != 0 {
                mouse.buttons = buttons
            } else if phase == .down {
                mouse.buttons = Self.mouseButtonMask(button)
            }
            mouse.detail = clickCount
            mouse.clientX = x
            mouse.clientY = y
            mouse.screenX = x
            mouse.screenY = y
            mouse.modifiers = modifiers

            let localMouse = hit?.mouse(mouse) ?? mouse
            let inputPhase: DocumentInput.PointerPhase =
                switch phase {
                case .move: .move
                case .down: .down
                case .up: .up
                }
            var input = DocumentInput(
                documentID: hit?.documentID ?? ObjectIdentifier(document),
                action: .pointer(
                    inputPhase,
                    target: hit?.nodeID,
                    focus: hit?.focusID,
                    mouse: localMouse
                )
            )
            input.presentedScroll = scroll
            input.downloadFolder = downloadFolder
            return try await runDueTask(session: session, input: input, isolation: isolation)
        }
    }

    package func automationDispatchWheel(
        x: Double,
        y: Double,
        deltaX: Double,
        deltaY: Double,
        modifiers: DOMEventModifiers = DOMEventModifiers(),
        viewport: CGSize,
        scroll: Double = 0,
        scale: Double = 1,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> (update: TaskUpdate?, newScrollY: Double) {
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            let layout = makeLayout(viewport: viewport, scale: scale)
            let result = layout.paint(scroll: scroll)
            let regions = inputRegions(in: result)
            let point = CGPoint(x: x, y: y)
            let hit = regions.reversed().first { $0.contains(point) }

            var mouse = MouseEventDetails()
            mouse.clientX = x
            mouse.clientY = y
            mouse.screenX = x
            mouse.screenY = y
            mouse.modifiers = modifiers
            let localMouse = hit?.mouse(mouse) ?? mouse

            let documentID = hit?.documentID ?? ObjectIdentifier(document)
            var input = DocumentInput(
                documentID: documentID,
                action: .wheel(
                    target: hit?.nodeID,
                    mouse: localMouse,
                    wheel: WheelEventDetails(deltaX: deltaX, deltaY: deltaY)
                )
            )
            input.presentedScroll = scroll
            let update = try await runDueTask(session: session, input: input, isolation: isolation)
            var newScroll = scroll
            if update?.canceled != true {
                let remaining = self.scroll(
                    in: documentID,
                    at: hit?.wheelTarget,
                    by: CGVector(dx: deltaX, dy: deltaY),
                    layout: layout
                )
                if remaining.dy != 0 {
                    let maxScroll = max(0, layout.contentHeight - viewport.height)
                    newScroll = min(max(0, scroll + remaining.dy), maxScroll)
                    _ = clientGeometry?.scrollViewport(to: newScroll)
                }
            }
            return (update, newScroll)
        }
    }

    package func automationDispatchKey(
        kind: AutomationKeyKind,
        key: String,
        code: String,
        text: String,
        windowsVirtualKeyCode: Int = 0,
        modifiers: DOMEventModifiers = DOMEventModifiers(),
        isRepeat: Bool = false,
        downloadFolder: URL? = nil,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            if kind == .char {
                let inserted = text.isEmpty ? key : text
                guard !inserted.isEmpty else { return nil }
                return try await automationInsertText(inserted, session: session, isolation: isolation)
            }
            let effectiveKey = key.isEmpty ? text : key
            let effectiveCode = code.isEmpty ? Self.defaultKeyCode(for: effectiveKey) : code
            var details = KeyboardEventDetails(key: effectiveKey, code: effectiveCode)
            if windowsVirtualKeyCode != 0 {
                details.keyCode = UInt32(clamping: windowsVirtualKeyCode)
            }
            details.isRepeat = isRepeat
            details.modifiers = modifiers

            let down = kind == .rawKeyDown || kind == .keyDown
            var input = DocumentInput(
                documentID: ObjectIdentifier(document),
                action: .key(details, down: down)
            )
            if down, effectiveKey == "Tab", !modifiers.ctrlKey, !modifiers.altKey, !modifiers.metaKey {
                input.tabTraversal = modifiers.shiftKey ? .backward : .forward
            }
            input.downloadFolder = downloadFolder
            // When CDP sends rawKeyDown followed by a separate char event, suppress
            // duplicate text insertion on rawKeyDown when text is empty and key is printable.
            if kind == .rawKeyDown && text.isEmpty && effectiveKey.count == 1,
                let focused = interaction.focus.focused, focused.isTextEntryControl
            {
                input.nativeTextTarget = ObjectIdentifier(focused)
            }
            return try await runDueTask(session: session, input: input, isolation: isolation)
        }
    }

    package func automationInsertText(
        _ text: String,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        guard !text.isEmpty else { return nil }
        return try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            guard let focused = interaction.focus.focused else { return nil }
            let input = DocumentInput(
                documentID: ObjectIdentifier(document),
                action: .edit(
                    .insert(text, replacing: nil, composing: false),
                    target: ObjectIdentifier(focused)
                )
            )
            return try await runDueTask(session: session, input: input, isolation: isolation)
        }
    }

    package func automationFocus(
        node: Node,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            let input = DocumentInput(
                documentID: ObjectIdentifier(document),
                action: .focus(ObjectIdentifier(node))
            )
            return try await runDueTask(session: session, input: input, isolation: isolation)
        }
    }

    @discardableResult
    package func automationScrollIntoView(
        node: Node,
        viewport: CGSize,
        scale: Double = 1
    ) -> Double {
        if clientGeometry == nil {
            installClientGeometry(viewport: LayoutViewport(size: viewport, scale: scale))
        } else {
            clientGeometry?.resize(to: viewport, scale: scale, scrollbarStyle: .overlay)
        }
        _ = clientGeometry?.scrollIntoView(
            node,
            block: .center,
            inline: .center
        )
        return clientGeometry?.viewport?.scroll ?? 0
    }

    // MARK: - Computed Style, Geometry & Hit Testing

    package func automationComputedStyle(for node: Node, pseudoElement: String? = nil) -> ComputedStyle {
        computedStyle(for: node, pseudoElement: pseudoElement)
    }

    package var automationFocusedNode: Node? {
        interaction.focus.focused
    }

    package func automationNodeGeometry(
        for node: Node,
        viewport: CGSize,
        scroll: Double = 0,
        scale: Double = 1
    ) -> AutomationNodeGeometry? {
        let targetNode = node.isElement ? node : node.parent
        guard let element = targetNode, element.isElement else { return nil }
        let layoutViewport = LayoutViewport(size: viewport, scroll: scroll, scale: scale)
        if clientGeometry == nil {
            installClientGeometry(viewport: layoutViewport)
        } else {
            clientGeometry?.resize(to: viewport, scale: scale, scrollbarStyle: .overlay)
        }
        guard let box = clientGeometry?.box(for: element), !box.rects.isEmpty else { return nil }
        let quads = box.rects.map(Self.quad(from:))
        let union = box.rects.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
        let borderRect = union.isNull ? box.rects[0] : union
        let style = computedStyle(for: element)

        let borderTop = Self.cssPixels(style["border-top-width"])
        let borderRight = Self.cssPixels(style["border-right-width"])
        let borderBottom = Self.cssPixels(style["border-bottom-width"])
        let borderLeft = Self.cssPixels(style["border-left-width"])

        let paddingTop = Self.cssPixels(style["padding-top"])
        let paddingRight = Self.cssPixels(style["padding-right"])
        let paddingBottom = Self.cssPixels(style["padding-bottom"])
        let paddingLeft = Self.cssPixels(style["padding-left"])

        let marginTop = Self.cssPixels(style["margin-top"])
        let marginRight = Self.cssPixels(style["margin-right"])
        let marginBottom = Self.cssPixels(style["margin-bottom"])
        let marginLeft = Self.cssPixels(style["margin-left"])

        let paddingRect = CGRect(
            x: borderRect.minX + borderLeft,
            y: borderRect.minY + borderTop,
            width: max(0, borderRect.width - borderLeft - borderRight),
            height: max(0, borderRect.height - borderTop - borderBottom)
        )
        let contentRect = CGRect(
            x: paddingRect.minX + paddingLeft,
            y: paddingRect.minY + paddingTop,
            width: max(0, paddingRect.width - paddingLeft - paddingRight),
            height: max(0, paddingRect.height - paddingTop - paddingBottom)
        )
        let marginRect = CGRect(
            x: borderRect.minX - marginLeft,
            y: borderRect.minY - marginTop,
            width: max(0, borderRect.width + marginLeft + marginRight),
            height: max(0, borderRect.height + marginTop + marginBottom)
        )
        return AutomationNodeGeometry(
            contentRect: contentRect,
            paddingRect: paddingRect,
            borderRect: borderRect,
            marginRect: marginRect,
            quads: quads,
            scrollOffset: box.scrollOffset
        )
    }

    package func automationHitTest(
        at point: CGPoint,
        viewport: CGSize,
        scroll: Double = 0,
        scale: Double = 1
    ) -> (node: Node, page: Page)? {
        let layout = makeLayout(viewport: viewport, scale: scale)
        let result = layout.paint(scroll: scroll)
        let regions = inputRegions(in: result)
        guard let hit = regions.reversed().first(where: { $0.contains(point) }),
            let nodeID = hit.nodeID
        else { return nil }
        guard let owner = findPage(documentID: hit.documentID) else { return nil }
        for candidate in owner.document.flatTreeDescendants where candidate.isElement {
            if ObjectIdentifier(candidate) == nodeID {
                return (candidate, owner)
            }
        }
        return nil
    }

    private func findPage(documentID: ObjectIdentifier) -> Page? {
        if ObjectIdentifier(document) == documentID { return self }
        for child in inlineFrames.values {
            if let found = child.page.findPage(documentID: documentID) { return found }
        }
        return nil
    }

    // MARK: - Emulation & Frame Tree

    package func automationSetViewport(size: CGSize, scale: Double = 1) {
        if clientGeometry == nil {
            installClientGeometry(viewport: LayoutViewport(size: size, scale: scale))
        }
        _ = viewportDidResize(to: size, scale: scale)
        updateScreen(ScreenMetrics(size: size))
    }

    package func automationSetEmulatedMedia(media: String?, preferences: ClientHintPreferences?) {
        automationOptions.emulatedMediaType = media
        if let preferences {
            _ = updatePreferences(preferences)
        }
        if let scripts {
            scripts.mediaEnvironmentDidChange(resizedFrom: nil, preferences: scripts.currentMediaPreferences)
        }
        for child in inlineFrames.values {
            child.page.automationSetEmulatedMedia(media: media, preferences: preferences)
        }
    }

    package func automationSetUserAgent(
        _ userAgent: String?,
        acceptLanguage: String? = nil,
        platform: String? = nil
    ) {
        automationOptions.userAgentOverride = userAgent
        automationOptions.acceptLanguageOverride = acceptLanguage
        automationOptions.platformOverride = platform
        navigatorOverrides.userAgent = userAgent
        navigatorOverrides.platform = platform
        let languages = acceptLanguage.map(Self.parseAcceptLanguage)
        if let scripts, navigatorOverrides.languages != languages {
            scripts.navigatorChanges.post(.languages, at: scripts.timers.now())
        }
        navigatorOverrides.languages = languages
        for child in inlineFrames.values {
            child.page.automationSetUserAgent(
                userAgent,
                acceptLanguage: acceptLanguage,
                platform: platform
            )
        }
    }

    package func automationSetOffline(_ offline: Bool) {
        automationOptions.offline = offline
        navigatorOverrides.offline = offline
        if let scripts { scripts.navigatorChanges.post(.connectivity, at: scripts.timers.now()) }
        for child in inlineFrames.values {
            child.page.automationSetOffline(offline)
        }
    }

    package func automationSetGeolocation(_ geolocation: PageGeolocationOverride?) {
        automationOptions.geolocation = geolocation
        navigatorOverrides.geolocation = geolocation
        for child in inlineFrames.values {
            child.page.automationSetGeolocation(geolocation)
        }
    }

    package func automationInlineFrames() -> [AutomationInlineFrameEntry] {
        synchronizeDocument()
        return document.descendants.compactMap { node -> AutomationInlineFrameEntry? in
            guard node.namespace == .html, node.tag == "iframe",
                let frame = inlineFrames[ObjectIdentifier(node)]
            else { return nil }
            return AutomationInlineFrameEntry(
                element: node,
                page: frame.page,
                name: node["name"] ?? ""
            )
        }
    }

    package var automationSecurityOrigin: String {
        windowDocument.origin.httpOrigin?.serialized ?? "null"
    }

    // MARK: - Automation Document Loader (about:blank, data:, file:, http:, https:)

    package enum AutomationHistoryMode: Sendable {
        case push
        case replace
        case reload
        case selectIndex(Int)

        var navigationType: ScriptNavigation.NavigationType {
            switch self {
            case .push: .push
            case .replace: .replace
            case .reload: .reload
            case .selectIndex: .traverse
            }
        }
    }

    package static func loadAutomationPage(
        _ url: URL,
        source: NavigationSource = .direct,
        session: BrowserSession,
        viewport: LayoutViewport,
        previousHistory: NavigationHistory? = nil,
        historyMode: AutomationHistoryMode = .push,
        preferences: ClientHintPreferences? = nil,
        visibility: Visibility = Visibility(),
        downloadFolder: URL? = nil,
        networkLog: NetworkLog? = nil,
        mediaCapture: (any ScriptMediaCaptureProvider)? = nil,
        permissions: (any ScriptPermissionProvider)? = nil,
        midiDevices: (any MIDIDeviceProvider)? = nil,
        waitingFor completion: LoadCompletion = .windowLoad(),
        automation: PageAutomationOptions = PageAutomationOptions(),
        progress: @escaping ProgressHandler = { _ in },
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> sending Page {
        var history = NavigationHistory(sharingStorageWith: previousHistory)
        let scheme = url.scheme?.lowercased()
        if scheme == "about" || scheme == "data" {
            let response: Response
            if scheme == "data" {
                guard let decoded = decodeDataURL(url) else { throw URLError(.badURL) }
                response = Response(data: decoded.data, url: url, status: 200, mimeType: decoded.mimeType)
            } else {
                response = Response(data: Data(), url: url, status: 200, mimeType: "text/html")
            }
            let page = Page(
                html: String(decoding: response.data, as: UTF8.self),
                url: url,
                scripting: true,
                navigationContext: .sameSite,
                inlineFrameContext: .root,
                visibility: visibility
            )
            page.awaitingInstallation = previousHistory != nil
            page.swapType = historyMode.navigationType
            history.commit(response.url)
            page.location.history = history
            page.mediaCapture = mediaCapture
            page.permissions = permissions
            page.midiDevices = midiDevices
            page.applyAutomationOptions(automation)
            var hints = ClientHintContext.navigation
            hints.preferences =
                preferences ?? .init(dark: false, reducedMotion: false, reducedTransparency: false)
            hints.setViewport(viewport.size, scale: viewport.scale)
            let network = DocumentNetwork(navigation: networkLog?.navigate(), hints: hints)
            try await page.prepare(
                response: response,
                session: session,
                viewport: viewport,
                screen: ScreenMetrics(size: viewport.size),
                network: network,
                timeOrigin: .now,
                waitingFor: completion
            )
            return page
        }
        let page = try await Page.load(
            url,
            source: source,
            session: session,
            environment: Page.HostEnvironment(
                viewport: viewport,
                screen: ScreenMetrics(size: viewport.size),
                preferences: preferences,
                visibility: visibility,
                downloadFolder: downloadFolder,
                mediaCapture: mediaCapture,
                permissions: permissions,
                midiDevices: midiDevices
            ),
            options: Page.LoadOptions(
                scripting: true,
                networkLog: networkLog,
                history: history,
                replacingDocument: previousHistory != nil,
                completion: completion,
                automation: automation
            ),
            isolation: isolation,
            progress: progress
        )
        page.swapType = historyMode.navigationType
        return page
    }

    package static func decodeDataURL(_ url: URL) -> (data: Data, mimeType: String)? {
        let raw = url.absoluteString
        guard raw.prefix(5).lowercased() == "data:" else { return nil }
        let body = raw.dropFirst(5).prefix { $0 != "#" }
        guard let comma = body.firstIndex(of: ",") else { return nil }
        var meta = String(body[..<comma]).trimmingCharacters(in: .whitespaces)
        var isBase64 = false
        if let semi = meta.lastIndex(of: ";") {
            let tail = meta[meta.index(after: semi)...].trimmingCharacters(in: .whitespaces)
            if tail.caseInsensitiveCompare("base64") == .orderedSame {
                isBase64 = true
                meta = String(meta[..<semi]).trimmingCharacters(in: .whitespaces)
            }
        } else if meta.caseInsensitiveCompare("base64") == .orderedSame {
            isBase64 = true
            meta = ""
        }
        let mimeType: String
        if meta.isEmpty || meta.hasPrefix(";") {
            mimeType = "text/plain"
        } else {
            mimeType =
                meta.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? "text/plain"
        }
        let payload = String(body[body.index(after: comma)...])
        let percentDecoded = Self.percentDecodeBytes(payload)
        if isBase64 {
            guard let binary = forgivingBase64(percentDecoded) else { return nil }
            return (binary, mimeType)
        }
        return (percentDecoded, mimeType)
    }

    private static func percentDecodeBytes(_ input: String) -> Data {
        let bytes = Array(input.utf8)
        var out = Data()
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
                let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2])
            {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private static func quad(from rect: CGRect) -> [Double] {
        [
            Double(rect.minX), Double(rect.minY),
            Double(rect.maxX), Double(rect.minY),
            Double(rect.maxX), Double(rect.maxY),
            Double(rect.minX), Double(rect.maxY),
        ]
    }

    private static func cssPixels(_ value: String?) -> Double {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return 0 }
        if value.hasSuffix("px"), let number = Double(value.dropLast(2)) {
            return number.isFinite ? number : 0
        }
        if let number = Double(value) { return number.isFinite ? number : 0 }
        return 0
    }

    private static func mouseButtonCode(_ name: String) -> Int {
        switch name.lowercased() {
        case "left": 0
        case "middle": 1
        case "right": 2
        case "back": 3
        case "forward": 4
        default: 0
        }
    }

    private static func mouseButtonMask(_ name: String) -> Int {
        switch name.lowercased() {
        case "left": 1
        case "right": 2
        case "middle": 4
        case "back": 8
        case "forward": 16
        default: 0
        }
    }

    private static func defaultKeyCode(for key: String) -> String {
        switch key {
        case " ": return "Space"
        case "Enter": return "Enter"
        case "Tab": return "Tab"
        case "Backspace": return "Backspace"
        case "Escape": return "Escape"
        case "Delete": return "Delete"
        case "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown":
            return key
        default:
            if key.count == 1, let scalar = key.unicodeScalars.first {
                let v = scalar.value
                if (0x41...0x5A).contains(v) { return "Key\(key)" }
                if (0x61...0x7A).contains(v) { return "Key\(key.uppercased())" }
                if (0x30...0x39).contains(v) { return "Digit\(key)" }
            }
            return key
        }
    }
}
