import Foundation

extension JSContext {
    /// Parse host-supplied JSON without consulting a replaceable global or reviver.
    package func parseJSON(_ source: String) throws -> JSValue {
        try perform {
            try interpreter.withActivation { try interpreter.parseJSON(JSString(source)) }
        }
    }

    /// Serialize a value using intrinsic JSON.stringify semantics without a replacer or space.
    /// Returns `nil` when JSON.stringify would return `undefined`.
    package func stringifyJSON(_ value: JSValue) throws -> String? {
        try perform {
            try interpreter.withActivation {
                var state = JSONSerialization()
                let wrapper = interpreter.makeObject()
                wrapper.defineOwn("", JSProperty(slot: .data(value)))
                return try interpreter.serialize("", in: wrapper, &state)?.description
            }
        }
    }
}

extension JSValue {
    /// Own data entries of a parsed JSON object in property order. Arrays and
    /// primitives are distinct JSON types, and inherited keys are never read.
    package var jsonObjectEntries: [(JSString, JSValue)]? {
        guard case .object(let object) = self, object.kind == .ordinary else { return nil }
        return object.ownStringKeys().compactMap { name in
            guard case .data(let value) = object.ownProperty(.string(name))?.slot else { return nil }
            return (name, value)
        }
    }
}

/// A parser for the JSON grammar of ECMA-404, which is stricter than ECMAScript literals.
private struct JSONParser {
    let input: [UInt16]
    var index = 0
    let interpreter: JSInterpreter

    init(_ text: JSString, interpreter: JSInterpreter) {
        input = text.utf16
        self.interpreter = interpreter
    }

    // Punctuation and escapes are ASCII. Unpaired units only occur in string content.
    private var current: Unicode.Scalar? {
        index < input.count ? Unicode.Scalar(input[index]) : nil
    }

    private func failure(_ message: String) -> JSThrow {
        JSThrow(value: .object(interpreter.makeError("SyntaxError", "JSON: \(message) at offset \(index)")))
    }

    private mutating func skipWhitespace() {
        while let current, [" ", "\t", "\n", "\r"].contains(current) { index += 1 }
    }

    mutating func parseDocument() throws -> JSValue {
        let value = try parseValue()
        skipWhitespace()
        guard index == input.count else { throw failure("unexpected token") }
        return value
    }

    private mutating func consume(_ word: String) -> Bool {
        let fragment = word.utf16
        guard index + fragment.count <= input.count,
            input[index..<index + fragment.count].elementsEqual(fragment)
        else { return false }
        index += fragment.count
        return true
    }

    private mutating func parseValue() throws -> JSValue {
        try interpreter.step()
        skipWhitespace()
        guard index < input.count else { throw failure("unexpected end of input") }
        switch current {
        case "{":
            index += 1
            let object = interpreter.makeObject()
            skipWhitespace()
            if current == "}" {
                index += 1
                return .object(object)
            }
            while true {
                skipWhitespace()
                guard current == "\"" else {
                    throw failure("expected a string key")
                }
                let key = try parseString()
                skipWhitespace()
                guard current == ":" else { throw failure("expected ':'") }
                index += 1
                object.defineOwn(.string(key), JSProperty(slot: .data(try parseValue())), origin: .data)
                skipWhitespace()
                guard index < input.count else { throw failure("unexpected end of input") }
                if current == "," {
                    index += 1
                } else if current == "}" {
                    index += 1
                    return .object(object)
                } else {
                    throw failure("expected ',' or '}'")
                }
            }
        case "[":
            index += 1
            var values: [JSValue] = []
            skipWhitespace()
            if current == "]" {
                index += 1
                return .object(interpreter.makeArray())
            }
            while true {
                values.append(try parseValue())
                skipWhitespace()
                guard index < input.count else { throw failure("unexpected end of input") }
                if current == "," {
                    index += 1
                } else if current == "]" {
                    index += 1
                    return .object(interpreter.makeArray(values))
                } else {
                    throw failure("expected ',' or ']'")
                }
            }
        case "\"": return .string(try parseString())
        case "t" where consume("true"): return .boolean(true)
        case "f" where consume("false"): return .boolean(false)
        case "n" where consume("null"): return .null
        default: return .number(try parseNumber())
        }
    }

    private mutating func parseString() throws -> JSString {
        index += 1
        var units: [UInt16] = []
        while true {
            guard index < input.count else { throw failure("unterminated string") }
            let unit = input[index]
            index += 1
            if unit == 0x22 { break }
            guard unit >= 0x20 else { throw failure("control character in a string") }
            guard unit == 0x5C else {
                units.append(unit)
                continue
            }
            guard index < input.count else { throw failure("unterminated string") }
            let escape = current
            index += 1
            switch escape {
            case "\"": units.append(0x22)
            case "\\": units.append(0x5C)
            case "/": units.append(0x2F)
            case "b": units.append(0x08)
            case "f": units.append(0x0C)
            case "n": units.append(0x0A)
            case "r": units.append(0x0D)
            case "t": units.append(0x09)
            case "u":
                guard index + 4 <= input.count,
                    let unit = UInt16(
                        String(decoding: input[index..<index + 4], as: UTF16.self),
                        radix: 16
                    ),
                    input[index..<index + 4].allSatisfy({
                        Unicode.Scalar($0)?.properties.isASCIIHexDigit == true
                    })
                else { throw failure("invalid unicode escape") }
                index += 4
                units.append(unit)
            default: throw failure("invalid escape")
            }
        }
        return JSString(utf16: units)
    }

    private mutating func parseNumber() throws -> Double {
        let start = index
        func isDigit(_ position: Int) -> Bool {
            position < input.count && (0x30...0x39).contains(input[position])
        }
        if current == "-" { index += 1 }
        guard isDigit(index) else { throw failure("unexpected token") }
        if current == "0" {
            index += 1
        } else {
            while isDigit(index) { index += 1 }
        }
        if current == "." {
            index += 1
            guard isDigit(index) else { throw failure("expected a digit") }
            while isDigit(index) { index += 1 }
        }
        if current == "e" || current == "E" {
            index += 1
            if current == "+" || current == "-" { index += 1 }
            guard isDigit(index) else { throw failure("expected a digit") }
            while isDigit(index) { index += 1 }
        }
        return Double(String(decoding: input[start..<index], as: UTF16.self)) ?? .nan
    }
}

extension JSInterpreter {
    /// Runs the same parser used by the JSON intrinsic without evaluating source text.
    func parseJSON(_ text: JSString) throws -> JSValue {
        var parser = JSONParser(text, interpreter: self)
        return try parser.parseDocument()
    }

    func installJSON() {
        let json = makeObject()
        globalObject.defineOwn("JSON", .hidden(.object(json)))
        defineTag(json, "JSON")

        method(json, "parse", 2) { interpreter, _, arguments, _ in
            let value = try interpreter.parseJSON(try interpreter.toJSString(arguments.at(0)))
            guard JSInterpreter.isCallable(arguments.at(1)) else { return value }
            let root = interpreter.makeObject()
            root.defineOwn("", JSProperty(slot: .data(value)))
            return try interpreter.internalize(root, "", reviver: arguments.at(1))
        }
        method(json, "stringify", 3) { interpreter, _, arguments, _ in
            var state = JSONSerialization()
            switch arguments.at(1) {
            case .object(let replacer) where replacer.callable != nil: state.replacer = .object(replacer)
            case .object(let list) where try interpreter.isArray(arguments.at(1)):
                var keys: [JSString] = []
                for index in 0..<Int(try interpreter.lengthOfArrayLike(list)) {
                    try interpreter.step()
                    let item = try interpreter.get(list, String(index))
                    var key: JSString?
                    switch item {
                    case .string(let text): key = text
                    case .number: key = try interpreter.toJSString(item)
                    case .object(let wrapper) where wrapper.kind == .string || wrapper.kind == .number:
                        key = try interpreter.toJSString(item)
                    default: break
                    }
                    if let key, !keys.contains(key) { keys.append(key) }
                }
                state.allowed = keys
            default: break
            }
            var space = arguments.at(2)
            if case .object(let wrapper) = space {
                if wrapper.kind == .number { space = .number(try interpreter.toNumber(space)) }
                if wrapper.kind == .string { space = .string(try interpreter.toJSString(space)) }
            }
            switch space {
            case .number(let count):
                let length = Int(min(10, max(0, JSNumber.toIntegerOrInfinity(count))))
                state.gap = JSString(String(repeating: " ", count: length))
            case .string(let text): state.gap = JSString(utf16: text.utf16.prefix(10))
            default: break
            }
            let wrapper = interpreter.makeObject()
            wrapper.defineOwn("", JSProperty(slot: .data(arguments.at(0))))
            return try interpreter.serialize("", in: wrapper, &state).map(JSValue.string) ?? .undefined
        }
    }

    /// `InternalizeJSONProperty`.
    fileprivate func internalize(_ holder: JSObject, _ name: JSString, reviver: JSValue) throws
        -> JSValue
    {
        try step()
        let value = try get(holder, .string(name))
        if case .object(let object) = value {
            let keys =
                try isArray(value)
                ? (0..<Int(try lengthOfArrayLike(object))).map { JSString(String($0)) }
                : try enumerableKeys(of: object)
            for key in keys {
                let revived = try internalize(object, key, reviver: reviver)
                if case .undefined = revived {
                    _ = try deleteProperty(object, .string(key))
                } else {
                    _ = try defineOwnProperty(object, .string(key), .data(revived))
                }
            }
        }
        return try call(reviver, this: .object(holder), [.string(name), value])
    }

    /// `SerializeJSONProperty`. Returns nil for values that JSON omits.
    fileprivate func serialize(_ key: JSString, in holder: JSObject, _ state: inout JSONSerialization) throws
        -> JSString?
    {
        try step()
        var value = try get(holder, .string(key))
        switch value {
        case .object, .bigInt:
            let toJSON = try getValue(value, "toJSON")
            if JSInterpreter.isCallable(toJSON) { value = try call(toJSON, this: value, [.string(key)]) }
        default: break
        }
        if let replacer = state.replacer {
            value = try call(replacer, this: .object(holder), [.string(key), value])
        }
        if case .object(let wrapper) = value {
            switch wrapper.kind {
            case .number: value = .number(try toNumber(value))
            case .string: value = .string(try toJSString(value))
            case .boolean, .bigInt: value = wrapper.primitive ?? value
            default: break
            }
        }
        switch value {
        case .null: return "null"
        case .boolean(let flag): return flag ? "true" : "false"
        case .string(let text): return JSInterpreter.quoteJSON(text)
        case .number(let number): return number.isFinite ? JSString(JSNumber.string(from: number)) : "null"
        case .bigInt: throw JSError.type("cannot serialize a BigInt as JSON")
        case .undefined, .symbol: return nil
        case .object(let object):
            if object.callable != nil { return nil }
            guard !state.stack.contains(where: { $0 === object }) else {
                throw JSError.type("cannot convert a cyclic structure to JSON")
            }
            state.stack.append(object)
            let outer = state.indent
            state.indent = outer + state.gap
            defer {
                state.stack.removeLast()
                state.indent = outer
            }
            let isArray = try isArray(.object(object))
            let newline: JSString = state.gap.isEmpty ? "" : "\n" + state.indent
            var result = JSString.Builder()
            var empty = true
            result.append(isArray ? "[" : "{")

            func append(_ text: JSString, name: JSString? = nil) throws {
                if !empty { result.append(",") }
                empty = false
                result.append(contentsOf: newline)
                if let name {
                    result.append(contentsOf: JSInterpreter.quoteJSON(name))
                    result.append(contentsOf: newline.isEmpty ? ":" : ": ")
                }
                result.append(contentsOf: text)
                guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
            }

            if isArray {
                for index in 0..<Int(try lengthOfArrayLike(object)) {
                    try step()
                    try append(serialize(JSString(String(index)), in: object, &state) ?? "null")
                }
            } else {
                for name in try state.allowed ?? enumerableKeys(of: object) {
                    guard let text = try serialize(name, in: object, &state) else { continue }
                    try append(text, name: name)
                }
            }
            if !empty && !newline.isEmpty {
                result.append("\n")
                result.append(contentsOf: outer)
            }
            result.append(isArray ? "]" : "}")
            return result.string
        }
    }

    /// `QuoteJSONString`.
    static func quoteJSON(_ text: JSString) -> JSString {
        var result = "\""
        text.forEachRun { run in
            appendJSON(run, to: &result)
        } unpaired: { unit in
            result += "\\u" + String(unit, radix: 16)
        }
        return JSString(result + "\"")
    }

    private static func appendJSON(_ text: String, to result: inout String) {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\u{8}": result += "\\b"
            case "\u{C}": result += "\\f"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += "\\u" + String(scalar.value + 0x10000, radix: 16).dropFirst()
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
    }
}

private struct JSONSerialization {
    var replacer: JSValue?
    var allowed: [JSString]?
    var gap: JSString = ""
    var indent: JSString = ""
    var stack: [JSObject] = []
}
