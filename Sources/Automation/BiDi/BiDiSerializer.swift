import Foundation

/// Bidirectional conversion between W3C WebDriver BiDi `RemoteValue` / `LocalValue`
/// JSON representations and `AutomationRemoteObject` / `AutomationCallArgument`.
public enum BiDiSerializer {
    /// Serializes an `AutomationRemoteObject` into a W3C WebDriver BiDi `RemoteValue`.
    ///
    /// - Parameters:
    ///   - object: The backend remote object to serialize.
    ///   - resultOwnership: `"root"` includes object `handle` when available; `"none"` omits it.
    ///   - forceNodeType: When `true`, forces `"type": "node"` (used by `browsingContext.locateNodes`).
    ///   - maxObjectDepth: Optional caller-specified depth limit for nested arrays/objects.
    public static func serializeRemoteObject(
        _ object: AutomationRemoteObject,
        resultOwnership: String = "none",
        forceNodeType: Bool = false,
        maxObjectDepth: Int? = nil
    ) -> JSONValue {
        let includeHandle = resultOwnership == "root"

        if forceNodeType || object.subtype == "node" {
            var dict: [String: JSONValue] = ["type": "node"]
            if let objectId = object.objectId {
                dict["sharedId"] = .string(objectId)
                if includeHandle {
                    dict["handle"] = .string(objectId)
                }
            }
            if let value = object.value, case .object(let nodeProps) = value {
                dict["value"] = .object(nodeProps)
            } else {
                var nodeValue: [String: JSONValue] = ["nodeType": .int(1)]
                if let description = object.description, !description.isEmpty {
                    nodeValue["localName"] = .string(description.lowercased())
                }
                dict["value"] = .object(nodeValue)
            }
            return .object(dict)
        }

        if let unserializable = object.unserializableValue {
            return serializeUnserializable(unserializable, type: object.type)
        }

        switch object.type {
        case "undefined":
            return ["type": "undefined"]
        case "null":
            return ["type": "null"]
        case "string":
            return [
                "type": "string",
                "value": .string(object.value?.stringValue ?? object.description ?? ""),
            ]
        case "boolean":
            return [
                "type": "boolean",
                "value": .bool(object.value?.boolValue ?? false),
            ]
        case "number":
            if let value = object.value {
                return serializeNumber(value)
            }
            return ["type": "number", "value": .int(0)]
        case "bigint":
            var raw = object.value?.stringValue ?? object.description ?? "0"
            if raw.hasSuffix("n") { raw.removeLast() }
            return ["type": "bigint", "value": .string(raw)]
        case "symbol":
            var dict: [String: JSONValue] = ["type": "symbol"]
            if includeHandle, let handle = object.objectId {
                dict["handle"] = .string(handle)
            }
            return .object(dict)
        case "function":
            var dict: [String: JSONValue] = ["type": "function"]
            if includeHandle, let handle = object.objectId {
                dict["handle"] = .string(handle)
            }
            return .object(dict)
        case "window":
            var dict: [String: JSONValue] = ["type": "window"]
            if let value = object.value {
                dict["value"] = value
            }
            if includeHandle, let handle = object.objectId {
                dict["handle"] = .string(handle)
            }
            return .object(dict)
        case "object":
            if object.subtype == "null" || (object.value?.isNull == true && object.objectId == nil) {
                return ["type": "null"]
            }
            if object.className == "Window" || object.subtype == "window" {
                var dict: [String: JSONValue] = ["type": "window"]
                if let value = object.value {
                    dict["value"] = value
                }
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                return .object(dict)
            }
            if object.subtype == "array" {
                var dict: [String: JSONValue] = ["type": "array"]
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                if case .array(let items) = object.value {
                    if maxObjectDepth == nil || maxObjectDepth! > 0 {
                        let nextDepth = maxObjectDepth.map { $0 - 1 }
                        dict["value"] = .array(
                            items.map { serializeJSONValue($0, maxObjectDepth: nextDepth) }
                        )
                    }
                }
                return .object(dict)
            }
            if object.subtype == "date" {
                var dict: [String: JSONValue] = ["type": "date"]
                if let value = object.value {
                    dict["value"] = value
                } else if let description = object.description {
                    dict["value"] = .string(description)
                }
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                return .object(dict)
            }
            if object.subtype == "regexp" {
                var dict: [String: JSONValue] = ["type": "regexp"]
                if let value = object.value {
                    dict["value"] = value
                } else if let description = object.description {
                    dict["value"] = parseRegExpDescription(description)
                }
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                return .object(dict)
            }
            if object.subtype == "error" {
                var dict: [String: JSONValue] = ["type": "error"]
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                return .object(dict)
            }
            if object.subtype == "promise" {
                var dict: [String: JSONValue] = ["type": "promise"]
                if includeHandle, let handle = object.objectId {
                    dict["handle"] = .string(handle)
                }
                return .object(dict)
            }
            var dict: [String: JSONValue] = ["type": "object"]
            if includeHandle, let handle = object.objectId {
                dict["handle"] = .string(handle)
            }
            if case .object(let map) = object.value {
                if maxObjectDepth == nil || maxObjectDepth! > 0 {
                    let nextDepth = maxObjectDepth.map { $0 - 1 }
                    let pairs: [JSONValue] = map.keys.sorted().compactMap { key in
                        guard let val = map[key] else { return nil }
                        return .array([.string(key), serializeJSONValue(val, maxObjectDepth: nextDepth)])
                    }
                    dict["value"] = .array(pairs)
                }
            }
            return .object(dict)
        default:
            if let value = object.value {
                return serializeJSONValue(value, maxObjectDepth: maxObjectDepth)
            }
            var dict: [String: JSONValue] = ["type": .string(object.type)]
            if includeHandle, let handle = object.objectId {
                dict["handle"] = .string(handle)
            }
            return .object(dict)
        }
    }

    /// Serializes a plain `JSONValue` recursively into a BiDi `RemoteValue`.
    public static func serializeJSONValue(_ value: JSONValue, maxObjectDepth: Int? = nil) -> JSONValue {
        switch value {
        case .null:
            return ["type": "null"]
        case .bool(let flag):
            return ["type": "boolean", "value": .bool(flag)]
        case .int(let intValue):
            return ["type": "number", "value": .int(intValue)]
        case .double:
            return serializeNumber(value)
        case .string(let text):
            return ["type": "string", "value": .string(text)]
        case .array(let items):
            var dict: [String: JSONValue] = ["type": "array"]
            if maxObjectDepth == nil || maxObjectDepth! > 0 {
                let nextDepth = maxObjectDepth.map { $0 - 1 }
                dict["value"] = .array(items.map { serializeJSONValue($0, maxObjectDepth: nextDepth) })
            }
            return .object(dict)
        case .object(let map):
            var dict: [String: JSONValue] = ["type": "object"]
            if maxObjectDepth == nil || maxObjectDepth! > 0 {
                let nextDepth = maxObjectDepth.map { $0 - 1 }
                let pairs: [JSONValue] = map.keys.sorted().compactMap { key in
                    guard let val = map[key] else { return nil }
                    return .array([.string(key), serializeJSONValue(val, maxObjectDepth: nextDepth)])
                }
                dict["value"] = .array(pairs)
            }
            return .object(dict)
        }
    }

    /// Serializes `AutomationExceptionDetails` into BiDi `script.ExceptionDetails`.
    public static func serializeExceptionDetails(
        _ details: AutomationExceptionDetails,
        resultOwnership: String = "none"
    ) -> JSONValue {
        let exceptionValue: JSONValue
        if let exception = details.exception {
            exceptionValue = serializeRemoteObject(exception, resultOwnership: resultOwnership)
        } else {
            exceptionValue = ["type": "error"]
        }
        return [
            "columnNumber": .int(details.columnNumber),
            "exception": exceptionValue,
            "lineNumber": .int(details.lineNumber),
            "stackTrace": ["callFrames": []],
            "text": .string(details.text),
        ]
    }

    /// Converts a BiDi `LocalValue` (or `RemoteReference` with `handle`/`sharedId`)
    /// into an `AutomationCallArgument`.
    public static func decodeLocalValue(_ localValue: JSONValue) throws -> AutomationCallArgument {
        guard case .object(let map) = localValue else {
            throw AutomationError.invalidParams("Expected BiDi LocalValue object")
        }

        if let sharedId = map["sharedId"]?.stringValue {
            return AutomationCallArgument(objectId: sharedId)
        }
        if let handle = map["handle"]?.stringValue {
            return AutomationCallArgument(objectId: handle)
        }
        guard let type = map["type"]?.stringValue else {
            throw AutomationError.invalidParams("BiDi LocalValue missing 'type', 'handle', or 'sharedId'")
        }

        switch type {
        case "undefined":
            return AutomationCallArgument(unserializableValue: "undefined")
        case "null":
            return AutomationCallArgument(value: .null)
        case "boolean":
            guard let flag = map["value"]?.boolValue else {
                throw AutomationError.invalidParams("BiDi boolean LocalValue requires boolean 'value'")
            }
            return AutomationCallArgument(value: .bool(flag))
        case "string":
            guard let text = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi string LocalValue requires string 'value'")
            }
            return AutomationCallArgument(value: .string(text))
        case "number":
            guard let raw = map["value"] else {
                throw AutomationError.invalidParams("BiDi number LocalValue requires 'value'")
            }
            if let special = raw.stringValue {
                return AutomationCallArgument(unserializableValue: special)
            }
            if case .int = raw {
                return AutomationCallArgument(value: raw)
            }
            if case .double = raw {
                return AutomationCallArgument(value: raw)
            }
            throw AutomationError.invalidParams("Invalid BiDi number LocalValue")
        case "bigint":
            guard let text = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi bigint LocalValue requires string 'value'")
            }
            return AutomationCallArgument(unserializableValue: text.hasSuffix("n") ? text : "\(text)n")
        case "array":
            guard let items = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi array LocalValue requires array 'value'")
            }
            return AutomationCallArgument(value: .array(try items.map(localValueToPlainJSON)))
        case "object":
            guard let entries = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi object LocalValue requires array 'value'")
            }
            return AutomationCallArgument(value: try decodeMappingEntries(entries))
        case "date":
            guard let iso = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi date LocalValue requires string 'value'")
            }
            return AutomationCallArgument(value: .string(iso))
        default:
            if let value = map["value"] {
                return AutomationCallArgument(value: value)
            }
            return AutomationCallArgument(unserializableValue: "undefined")
        }
    }

    /// Converts a BiDi `LocalValue` into a JavaScript expression literal (used by `script.addPreloadScript`).
    public static func localValueToJSExpression(_ localValue: JSONValue) throws -> String {
        guard case .object(let map) = localValue else {
            throw AutomationError.invalidParams("Expected BiDi LocalValue object")
        }
        guard let type = map["type"]?.stringValue else {
            throw AutomationError.invalidParams("BiDi LocalValue missing 'type'")
        }

        switch type {
        case "undefined":
            return "undefined"
        case "null":
            return "null"
        case "boolean":
            guard let flag = map["value"]?.boolValue else {
                throw AutomationError.invalidParams("BiDi boolean LocalValue requires boolean 'value'")
            }
            return flag ? "true" : "false"
        case "string":
            guard let text = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi string LocalValue requires string 'value'")
            }
            return jsStringLiteral(text)
        case "number":
            guard let raw = map["value"] else {
                throw AutomationError.invalidParams("BiDi number LocalValue requires 'value'")
            }
            if let special = raw.stringValue {
                return special
            }
            if case .int(let intVal) = raw {
                return String(intVal)
            }
            if case .double(let dblVal) = raw {
                if dblVal.isNaN { return "NaN" }
                if dblVal.isInfinite { return dblVal > 0 ? "Infinity" : "-Infinity" }
                if dblVal == 0 && dblVal.bitPattern == (-0.0).bitPattern { return "-0" }
                return String(dblVal)
            }
            throw AutomationError.invalidParams("Invalid BiDi number LocalValue")
        case "bigint":
            guard let text = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi bigint LocalValue requires string 'value'")
            }
            let cleaned = text.hasSuffix("n") ? String(text.dropLast()) : text
            return "BigInt(\(jsStringLiteral(cleaned)))"
        case "array":
            guard let items = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi array LocalValue requires array 'value'")
            }
            return "[\(try items.map(localValueToJSExpression).joined(separator: ", "))]"
        case "object":
            guard let entries = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi object LocalValue requires array 'value'")
            }
            let parts = try entries.map { entry -> String in
                guard case .array(let pair) = entry, pair.count == 2 else {
                    throw AutomationError.invalidParams("BiDi object entry must be a [key, value] pair")
                }
                let keyExpr: String
                if let strKey = pair[0].stringValue {
                    keyExpr = jsStringLiteral(strKey)
                } else {
                    keyExpr = try localValueToJSExpression(pair[0])
                }
                let valExpr = try localValueToJSExpression(pair[1])
                return "[\(keyExpr)]: \(valExpr)"
            }
            return "{\(parts.joined(separator: ", "))}"
        case "date":
            guard let iso = map["value"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi date LocalValue requires string 'value'")
            }
            return "new Date(\(jsStringLiteral(iso)))"
        case "regexp":
            guard let spec = map["value"]?.objectValue, let pattern = spec["pattern"]?.stringValue else {
                throw AutomationError.invalidParams("BiDi regexp LocalValue requires value.pattern")
            }
            let flags = spec["flags"]?.stringValue ?? ""
            return "new RegExp(\(jsStringLiteral(pattern)), \(jsStringLiteral(flags)))"
        case "map":
            guard let entries = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi map LocalValue requires array 'value'")
            }
            let pairs = try entries.map { entry -> String in
                guard case .array(let pair) = entry, pair.count == 2 else {
                    throw AutomationError.invalidParams("BiDi map entry must be a [key, value] pair")
                }
                let keyExpr: String
                if let strKey = pair[0].stringValue {
                    keyExpr = jsStringLiteral(strKey)
                } else {
                    keyExpr = try localValueToJSExpression(pair[0])
                }
                let valExpr = try localValueToJSExpression(pair[1])
                return "[\(keyExpr), \(valExpr)]"
            }
            return "new Map([\(pairs.joined(separator: ", "))])"
        case "set":
            guard let items = map["value"]?.arrayValue else {
                throw AutomationError.invalidParams("BiDi set LocalValue requires array 'value'")
            }
            return "new Set([\(try items.map(localValueToJSExpression).joined(separator: ", "))])"
        default:
            throw AutomationError.invalidParams(
                "Unsupported BiDi LocalValue type for preload script: \(type)"
            )
        }
    }

    // MARK: - Private helpers

    private static func serializeNumber(_ value: JSONValue) -> JSONValue {
        switch value {
        case .int(let intValue):
            return ["type": "number", "value": .int(intValue)]
        case .double(let doubleValue):
            if doubleValue.isNaN {
                return ["type": "number", "value": "NaN"]
            }
            if doubleValue.isInfinite {
                return ["type": "number", "value": .string(doubleValue > 0 ? "Infinity" : "-Infinity")]
            }
            if doubleValue == 0 && doubleValue.bitPattern == (-0.0).bitPattern {
                return ["type": "number", "value": "-0"]
            }
            return ["type": "number", "value": .double(doubleValue)]
        default:
            return ["type": "number", "value": .int(0)]
        }
    }

    private static func serializeUnserializable(_ raw: String, type: String) -> JSONValue {
        switch raw {
        case "undefined":
            return ["type": "undefined"]
        case "NaN", "-0", "Infinity", "-Infinity":
            return ["type": "number", "value": .string(raw)]
        default:
            if type == "bigint" || raw.hasSuffix("n") {
                let cleaned = raw.hasSuffix("n") ? String(raw.dropLast()) : raw
                return ["type": "bigint", "value": .string(cleaned)]
            }
            return ["type": "number", "value": .string(raw)]
        }
    }

    private static func localValueToPlainJSON(_ value: JSONValue) throws -> JSONValue {
        guard case .object(let map) = value, let type = map["type"]?.stringValue else {
            return value
        }
        switch type {
        case "null", "undefined":
            return .null
        case "boolean":
            return .bool(map["value"]?.boolValue ?? false)
        case "string":
            return .string(map["value"]?.stringValue ?? "")
        case "number":
            return map["value"] ?? .int(0)
        case "array":
            let items = map["value"]?.arrayValue ?? []
            return .array(try items.map(localValueToPlainJSON))
        case "object":
            let entries = map["value"]?.arrayValue ?? []
            return try decodeMappingEntries(entries)
        default:
            return map["value"] ?? .null
        }
    }

    private static func decodeMappingEntries(_ entries: [JSONValue]) throws -> JSONValue {
        var result: [String: JSONValue] = [:]
        for entry in entries {
            guard case .array(let pair) = entry, pair.count == 2 else {
                throw AutomationError.invalidParams("BiDi object entry must be a [key, value] pair")
            }
            let key: String
            if let str = pair[0].stringValue {
                key = str
            } else if case .object(let keyObj) = pair[0], keyObj["type"]?.stringValue == "string",
                let str = keyObj["value"]?.stringValue
            {
                key = str
            } else {
                throw AutomationError.invalidParams("BiDi object key must be a string")
            }
            result[key] = try localValueToPlainJSON(pair[1])
        }
        return .object(result)
    }

    private static func parseRegExpDescription(_ description: String) -> JSONValue {
        guard description.hasPrefix("/"),
            let lastSlash = description.lastIndex(of: "/"),
            lastSlash > description.startIndex
        else {
            return ["pattern": .string(description)]
        }
        let patternStart = description.index(after: description.startIndex)
        let pattern = String(description[patternStart..<lastSlash])
        let flagsStart = description.index(after: lastSlash)
        let flags = String(description[flagsStart...])
        if flags.isEmpty {
            return ["pattern": .string(pattern)]
        }
        return ["pattern": .string(pattern), "flags": .string(flags)]
    }

    private static func jsStringLiteral(_ text: String) -> String {
        var escaped = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: escaped += "\\\""
            case 0x5C: escaped += "\\\\"
            case 0x08: escaped += "\\b"
            case 0x0C: escaped += "\\f"
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            case 0x09: escaped += "\\t"
            case 0x2028: escaped += "\\u2028"
            case 0x2029: escaped += "\\u2029"
            case 0x00..<0x20:
                escaped += String(format: "\\u%04x", scalar.value)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        escaped += "\""
        return escaped
    }
}
