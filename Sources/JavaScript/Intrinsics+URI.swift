import Foundation

extension JSInterpreter {
    private static let uriUnreserved = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".unicodeScalars
    )
    private static let uriReserved = Set(";/?:@&=+$,#".unicodeScalars)
    private static let legacyUnescaped = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_@*+-./".utf16
    )

    private func uriError(_ message: String) -> JSThrow {
        JSThrow(value: .object(makeError("URIError", message)))
    }

    /// `Encode`: writes every scalar outside `unescaped` as the percent-encoded bytes of its UTF-8 form.
    private func encodeURI(_ text: JSString, unescaped: Set<Unicode.Scalar>) throws -> String {
        guard text.isWellFormed else { throw uriError("malformed URI sequence") }
        var result = ""
        for scalar in text.text.unicodeScalars {
            try step()
            if unescaped.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                for byte in String(scalar).utf8 { result += String(format: "%%%02X", byte) }
            }
        }
        return result
    }

    /// `Decode`: replaces each percent-encoded UTF-8 sequence, except one that encodes a scalar in
    /// `preserved`.
    private func decodeURI(_ text: String, preserved: Set<Unicode.Scalar>) throws -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        func byte(at position: Int) throws -> UInt8 {
            guard position + 2 < scalars.count, scalars[position] == "%",
                let high = JSNumber.digitValue(scalars[position + 1]), high < 16,
                let low = JSNumber.digitValue(scalars[position + 2]), low < 16
            else { throw uriError("malformed URI sequence") }
            return UInt8(high * 16 + low)
        }
        while index < scalars.count {
            try step()
            guard scalars[index] == "%" else {
                result.append(scalars[index])
                index += 1
                continue
            }
            let start = index
            let first = try byte(at: index)
            index += 3
            var value = UInt32(first)
            if first >= 0x80 {
                let count = first & 0xE0 == 0xC0 ? 2 : first & 0xF0 == 0xE0 ? 3 : first & 0xF8 == 0xF0 ? 4 : 0
                guard count > 0 else { throw uriError("malformed URI sequence") }
                value = UInt32(first) & (0xFF >> UInt32(count + 1))
                for _ in 1..<count {
                    let next = try byte(at: index)
                    guard next & 0xC0 == 0x80 else { throw uriError("malformed URI sequence") }
                    value = value << 6 | UInt32(next & 0x3F)
                    index += 3
                }
                // The shortest encoding is the only valid one.
                guard value >= [0, 0, 0x80, 0x800, 0x10000][count] else {
                    throw uriError("malformed URI sequence")
                }
            }
            // This also rejects surrogates and values above U+10FFFF.
            guard let scalar = Unicode.Scalar(value) else { throw uriError("malformed URI sequence") }
            if preserved.contains(scalar) {
                result.append(contentsOf: scalars[start..<index])
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Annex B.2.1.1 encodes each UTF-16 code unit separately, including both halves of a pair.
    private func escape(_ text: JSString) throws -> String {
        var result = ""
        for unit in text.utf16 {
            try step()
            if Self.legacyUnescaped.contains(unit) {
                result.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            } else {
                result += String(format: unit < 256 ? "%%%02X" : "%%u%04X", unit)
            }
            guard result.utf8.count <= Self.maximumMaterializedBytes else {
                throw JSError.range("invalid string length")
            }
        }
        return result
    }

    /// Annex B.2.1.2 leaves an invalid escape's percent sign in place and resumes at the next unit.
    private func unescape(_ text: JSString) throws -> JSValue {
        var input = text.utf16[...]
        func readEscape() -> UInt16? {
            var remaining = input
            let wide = remaining.first == 0x75  // u
            if wide { remaining.removeFirst() }
            var value: UInt16 = 0
            for _ in 0..<(wide ? 4 : 2) {
                guard let unit = remaining.popFirst(), let scalar = Unicode.Scalar(unit),
                    let digit = JSNumber.digitValue(scalar), digit < 16
                else { return nil }
                value = value << 4 | UInt16(digit)
            }
            input = remaining
            return value
        }
        var result: [UInt16] = []
        while let unit = input.popFirst() {
            try step()
            result.append(unit == 0x25 ? readEscape() ?? unit : unit)
        }
        return Self.text(result)
    }

    func installURIFunctions() {
        method(globalObject, "escape", 1) { interpreter, _, arguments, _ in
            .string(try interpreter.escape(interpreter.toJSString(arguments.at(0))))
        }
        method(globalObject, "unescape", 1) { interpreter, _, arguments, _ in
            try interpreter.unescape(interpreter.toJSString(arguments.at(0)))
        }
        let component = JSInterpreter.uriUnreserved
        let whole = component.union(JSInterpreter.uriReserved)
        method(globalObject, "encodeURI", 1) { interpreter, _, arguments, _ in
            .string(try interpreter.encodeURI(try interpreter.toJSString(arguments.at(0)), unescaped: whole))
        }
        method(globalObject, "encodeURIComponent", 1) { interpreter, _, arguments, _ in
            .string(
                try interpreter.encodeURI(try interpreter.toJSString(arguments.at(0)), unescaped: component)
            )
        }
        method(globalObject, "decodeURI", 1) { interpreter, _, arguments, _ in
            let text = try interpreter.toJSString(arguments.at(0))
            return .string(
                try text.mapUnicode { try interpreter.decodeURI($0, preserved: JSInterpreter.uriReserved) }
            )
        }
        method(globalObject, "decodeURIComponent", 1) { interpreter, _, arguments, _ in
            let text = try interpreter.toJSString(arguments.at(0))
            return .string(try text.mapUnicode { try interpreter.decodeURI($0, preserved: []) })
        }
    }
}
