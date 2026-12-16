import Foundation

/// String methods that work on code points, Unicode normalization and case mappings.
extension JSInterpreter {
    /// Lowercases text with the full Unicode mappings, including the Final_Sigma condition: a capital
    /// sigma that ends a word becomes `ς`.
    static func lowercased(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value == 0x3A3 }) else { return text.lowercased() }
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            guard scalar.value == 0x3A3 else {
                result.append(contentsOf: scalar.properties.lowercaseMapping.unicodeScalars)
                continue
            }
            let before = scalars[..<index].last { !$0.properties.isCaseIgnorable }
            let after = scalars[(index + 1)...].first { !$0.properties.isCaseIgnorable }
            let isFinal = before?.properties.isCased == true && after?.properties.isCased != true
            result.append(isFinal ? "\u{3C2}" : "\u{3C3}")
        }
        return String(result)
    }

    func installStringText(_ string: JSObject) {
        let stringPrototype = stringPrototype
        method(string, "fromCodePoint", 1) { interpreter, _, arguments, _ in
            var result = String.UnicodeScalarView()
            for argument in arguments {
                let number = try interpreter.toNumber(argument)
                guard number >= 0, number <= 0x10FFFF, number == number.rounded(.towardZero) else {
                    throw JSError.range("invalid code point")
                }
                // A lone surrogate has no scalar value; the replacement character stands in for it.
                result.append(Unicode.Scalar(UInt32(number)) ?? "\u{FFFD}")
            }
            return .string(String(result))
        }
        method(string, "raw", 1) { interpreter, _, arguments, _ in
            let cooked = try interpreter.toObject(arguments.at(0))
            let raw = try interpreter.toObject(try interpreter.get(cooked, "raw"))
            let count = try interpreter.lengthOfArrayLike(raw)
            var result = ""
            var index = 0.0
            while index < count {
                try interpreter.step()
                result += try interpreter.toString(try interpreter.get(raw, String(Int(index))))
                guard result.utf8.count <= JSInterpreter.maximumStringLength else {
                    throw JSError.range("invalid string length")
                }
                index += 1
                if index < count, Int(index) < arguments.count {
                    result += try interpreter.toString(arguments[Int(index)])
                }
            }
            return .string(result)
        }

        method(stringPrototype, "codePointAt", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.codePointAt").utf16)
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard position >= 0, position < Double(units.count) else { return .undefined }
            let index = Int(position)
            let first = units[index]
            guard UTF16.isLeadSurrogate(first), index + 1 < units.count,
                UTF16.isTrailSurrogate(units[index + 1])
            else { return .number(Double(first)) }
            return .number(Double(UTF16.decode(UTF16.EncodedScalar([first, units[index + 1]])).value))
        }
        method(stringPrototype, "at", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.at")
            let count = Double(text.utf16.count)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let position = relative >= 0 ? relative : count + relative
            guard position >= 0, position < count else { return .undefined }
            return .string(JSText.unit(text, at: Int(position)) ?? "")
        }
        for (name, atStart) in [("padStart", true), ("padEnd", false)] {
            method(stringPrototype, name, 1) { interpreter, this, arguments, _ in
                let text = try interpreter.thisString(this, "String.prototype.\(name)")
                let target = try interpreter.toLength(arguments.at(0))
                let units = Array(text.utf16)
                guard target > Double(units.count) else { return .string(text) }
                var filler: [UInt16] = [0x20]
                if case .undefined = arguments.at(1) {
                } else {
                    filler = Array(try interpreter.toString(arguments[1]).utf16)
                }
                guard !filler.isEmpty else { return .string(text) }
                guard target <= Double(JSInterpreter.maximumStringLength) else {
                    throw JSError.range("invalid string length")
                }
                let missing = Int(target) - units.count
                var padding: [UInt16] = []
                padding.reserveCapacity(missing)
                while padding.count < missing {
                    padding.append(contentsOf: filler.prefix(missing - padding.count))
                }
                return JSInterpreter.text(atStart ? padding + units : units + padding)
            }
        }
        method(stringPrototype, "normalize", 0) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.normalize")
            var form = "NFC"
            if case .undefined = arguments.at(0) {} else { form = try interpreter.toString(arguments[0]) }
            switch form {
            case "NFC": return .string(text.precomposedStringWithCanonicalMapping)
            case "NFD": return .string(text.decomposedStringWithCanonicalMapping)
            case "NFKC": return .string(text.precomposedStringWithCompatibilityMapping)
            case "NFKD": return .string(text.decomposedStringWithCompatibilityMapping)
            default: throw JSError.range("invalid normalization form '\(form)'")
            }
        }
        method(stringPrototype, "localeCompare", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.localeCompare")
            let other = try interpreter.toString(arguments.at(0))
            // Without locale data the order is that of the root collation, in which canonically
            // equivalent strings are equal.
            let order = text.compare(other, options: [], range: nil, locale: Locale(identifier: ""))
            return .number(Double(order.rawValue))
        }
        // Locale-specific case mappings need locale data, so these use the root mappings.
        for (name, isLower) in [
            ("toLowerCase", true), ("toLocaleLowerCase", true),
            ("toUpperCase", false), ("toLocaleUpperCase", false),
        ] {
            method(stringPrototype, name, 0) { interpreter, this, _, _ in
                let text = try interpreter.thisString(this, "String.prototype.\(name)")
                return .string(isLower ? JSInterpreter.lowercased(text) : text.uppercased())
            }
        }
    }
}
