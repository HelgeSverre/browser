import Foundation
import JavaScript
import Networking

/// One metric of a `Server-Timing` response header.
struct ServerTiming: Sendable, Equatable {
    let name: String
    var duration = 0.0
    var description = ""

    static func parse(_ response: Response) -> [ServerTiming] {
        // Only a fetched response has the values that CORS hides from its headers.
        let fields = response.serverTiming
        return (fields.isEmpty ? response.headerValues(for: "Server-Timing") : fields).flatMap(parse)
    }

    /// Server Timing §2, parse a server-timing header field.
    static func parse(_ field: String) -> [ServerTiming] {
        var input = Substring(field)
        var metrics: [ServerTiming] = []
        func skipSpaces() { input = input.drop { $0 == " " || $0 == "\t" } }
        func token() -> String {
            skipSpaces()
            let value = input.prefix { !$0.unicodeScalars.contains(where: isDelimiter) }
            input = input[value.endIndex...]
            skipSpaces()
            return String(value)
        }
        func quotedString() -> String {
            input.removeFirst()
            var value = ""
            while let character = input.popFirst(), character != "\"" {
                if character == "\\" {
                    guard let escaped = input.popFirst() else { break }
                    value.append(escaped)
                } else {
                    value.append(character)
                }
            }
            return value
        }
        while !input.isEmpty {
            let name = token()
            var metric = ServerTiming(name: name)
            var seen = Set<String>()
            while let next = input.first, next != "," {
                guard next == ";" else {
                    // Characters after a complete value do not belong to anything.
                    input.removeFirst()
                    continue
                }
                input.removeFirst()
                let parameter = token().lowercased()
                var value = ""
                if input.first == "=" {
                    input.removeFirst()
                    skipSpaces()
                    value = input.first == "\"" ? quotedString() : token()
                }
                // Only the first parameter of a name counts, even when its value is invalid.
                guard !parameter.isEmpty, seen.insert(parameter).inserted else { continue }
                switch parameter {
                case "dur":
                    let duration = Double(value.trimmingCharacters(in: .whitespaces)) ?? 0
                    metric.duration = duration.isFinite ? duration : 0
                case "desc": metric.description = value
                default: break
                }
            }
            if !name.isEmpty { metrics.append(metric) }
            if !input.isEmpty { input.removeFirst() }
        }
        return metrics
    }

    /// HTTP's delimiters end a token, as do characters that a token cannot contain.
    private static func isDelimiter(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.isASCII, scalar.value > 32, scalar.value != 127 else { return true }
        return "\"(),/:;<=>?@[\\]{}".unicodeScalars.contains(scalar)
    }
}

/// `PerformanceServerTiming` objects of one realm.
struct ServerTimingInterface {
    private let prototype: JSObject
    private let fields = [EventAttribute("name"), EventAttribute("duration"), EventAttribute("description")]
    private let entries = JSHostSlot("serverTiming")
    private let freeze: Result<JSCallback, Error>

    init(in context: JSContext) {
        freeze = context.objectFreeze()
        prototype = context.installHostInterface("PerformanceServerTiming") { [fields] interface in
            for field in fields { field.install(on: interface) }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                guard case .object(let object) = receiver, fields[0].slot[object] != nil else {
                    throw JSError.type("Expected a PerformanceServerTiming")
                }
                guard let context else { return .undefined }
                let result = try context.makeObject()
                for field in fields { result[field.name] = field.slot[object] }
                return .object(result)
            }
        }
    }

    /// The frozen array of an entry, which stays the same object.
    func value(_ metrics: [ServerTiming], of entry: JSObject, in context: JSContext) throws -> JSValue {
        if let existing = entries[entry] { return existing }
        let objects = metrics.map { metric -> JSValue in
            let object = context.makeHostObject(prototype: prototype)
            let values: [JSValue] = [
                .string(metric.name), .number(metric.duration), .string(metric.description),
            ]
            for (field, value) in zip(fields, values) { field.slot[object] = value }
            return .object(object)
        }
        let array = try context.invoke(freeze.get(), arguments: [context.makeArray(objects)])
        entries[entry] = array
        return array
    }
}
