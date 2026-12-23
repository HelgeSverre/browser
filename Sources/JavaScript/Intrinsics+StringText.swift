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
            var result: [UInt16] = []
            for argument in arguments {
                let number = try interpreter.toNumber(argument)
                guard number >= 0, number <= 0x10FFFF, number == number.rounded(.towardZero) else {
                    throw JSError.range("invalid code point")
                }
                if let scalar = Unicode.Scalar(UInt32(number)) {
                    result.append(contentsOf: scalar.utf16)
                } else {
                    result.append(UInt16(number))
                }
            }
            return .string(JSString(utf16: result))
        }
        method(string, "raw", 1) { interpreter, _, arguments, _ in
            let cooked = try interpreter.toObject(arguments.at(0))
            let raw = try interpreter.toObject(try interpreter.get(cooked, "raw"))
            let count = try interpreter.lengthOfArrayLike(raw)
            var result: JSString = ""
            var index = 0.0
            while index < count {
                try interpreter.step()
                result = result + (try interpreter.toJSString(try interpreter.get(raw, String(Int(index)))))
                guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
                index += 1
                if index < count, Int(index) < arguments.count {
                    result = result + (try interpreter.toJSString(arguments[Int(index)]))
                }
            }
            return .string(result)
        }

        method(stringPrototype, "isWellFormed", 0) { interpreter, this, _, _ in
            .boolean(try interpreter.thisString(this, "String.prototype.isWellFormed").isWellFormed)
        }
        method(stringPrototype, "toWellFormed", 0) { interpreter, this, _, _ in
            .string(try interpreter.thisString(this, "String.prototype.toWellFormed").text)
        }
        method(stringPrototype, "codePointAt", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.codePointAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position),
                let first = text.codeUnit(at: index, cache: &interpreter.codeUnits)
            else { return .undefined }
            guard UTF16.isLeadSurrogate(first),
                let second = text.codeUnit(at: index + 1, cache: &interpreter.codeUnits),
                UTF16.isTrailSurrogate(second)
            else { return .number(Double(first)) }
            return .number(Double(UTF16.decode(UTF16.EncodedScalar([first, second])).value))
        }
        method(stringPrototype, "at", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.at")
            let count = Double(text.length)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let position = relative >= 0 ? relative : count + relative
            guard position >= 0, position < count else { return .undefined }
            return .string(text.character(at: Int(position), cache: &interpreter.codeUnits) ?? "")
        }
        for (name, atStart) in [("padStart", true), ("padEnd", false)] {
            method(stringPrototype, name, 1) { interpreter, this, arguments, _ in
                let text = try interpreter.thisString(this, "String.prototype.\(name)")
                let target = try interpreter.toLength(arguments.at(0))
                let units = text.utf16
                guard target > Double(units.count) else { return .string(text) }
                var filler: [UInt16] = [0x20]
                if case .undefined = arguments.at(1) {
                } else {
                    filler = try interpreter.toJSString(arguments[1]).utf16
                }
                guard !filler.isEmpty else { return .string(text) }
                guard Int(target) <= JSInterpreter.maximumMaterializedBytes / MemoryLayout<UInt16>.stride
                else {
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
            case "NFC": return .string(text.mapUnicode { $0.precomposedStringWithCanonicalMapping })
            case "NFD": return .string(text.mapUnicode { $0.decomposedStringWithCanonicalMapping })
            case "NFKC": return .string(text.mapUnicode { $0.precomposedStringWithCompatibilityMapping })
            case "NFKD": return .string(text.mapUnicode { $0.decomposedStringWithCompatibilityMapping })
            default: throw JSError.range("invalid normalization form '\(form)'")
            }
        }
        method(stringPrototype, "localeCompare", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.localeCompare")
            let other = try interpreter.toString(arguments.at(0))
            // Without locale data the order is that of the root collation, in which canonically
            // equivalent strings are equal.
            let order = text.text.compare(other, options: [], range: nil, locale: Locale(identifier: ""))
            return .number(Double(order.rawValue))
        }
        // Locale-specific case mappings need locale data, so these use the root mappings.
        for (name, isLower) in [
            ("toLowerCase", true), ("toLocaleLowerCase", true),
            ("toUpperCase", false), ("toLocaleUpperCase", false),
        ] {
            method(stringPrototype, name, 0) { interpreter, this, _, _ in
                let text = try interpreter.thisString(this, "String.prototype.\(name)")
                return .string(text.mapUnicode { isLower ? JSInterpreter.lowercased($0) : $0.uppercased() })
            }
        }
    }
}
