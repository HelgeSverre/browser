/// The base64 and hexadecimal conversions of `Uint8Array`.
private struct JSDecodedBytes {
    /// The code units consumed by complete groups.
    var read = 0
    var bytes: [UInt8] = []
    var error: JSError?

    func failing(_ message: String) -> Self {
        var result = self
        result.error = .syntax(message)
        return result
    }
}

private enum JSBase64 {
    enum LastChunk: String {
        case loose
        case strict
        case stopBeforePartial = "stop-before-partial"
    }

    private static let standard = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8
    )
    private static let url = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    static func encode(_ bytes: [UInt8], usesURLAlphabet: Bool, omitsPadding: Bool) -> String {
        let alphabet = usesURLAlphabet ? url : standard
        var result: [UInt8] = []
        result.reserveCapacity((bytes.count + 2) / 3 * 4)
        for start in stride(from: 0, to: bytes.count, by: 3) {
            let count = min(3, bytes.count - start)
            var group = 0
            for offset in 0..<3 { group = group << 8 | (offset < count ? Int(bytes[start + offset]) : 0) }
            for position in 0..<4 {
                if position <= count {
                    result.append(alphabet[group >> (18 - position * 6) & 63])
                } else if !omitsPadding {
                    result.append(0x3D)
                }
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func digit(_ unit: UInt16, usesURLAlphabet: Bool) -> Int? {
        switch unit {
        case 0x41...0x5A: Int(unit) - 0x41
        case 0x61...0x7A: Int(unit) - 0x61 + 26
        case 0x30...0x39: Int(unit) - 0x30 + 52
        case usesURLAlphabet ? 0x2D : 0x2B: 62
        case usesURLAlphabet ? 0x5F : 0x2F: 63
        default: nil
        }
    }

    /// `FromBase64`.
    static func decode(
        _ units: [UInt16],
        usesURLAlphabet: Bool,
        lastChunk: LastChunk,
        maximumLength: Int = .max
    ) -> JSDecodedBytes {
        var result = JSDecodedBytes()
        guard maximumLength > 0 else { return result }
        var chunk = 0
        var chunkLength = 0
        var index = 0
        func skipWhitespace() {
            while index < units.count, [0x09, 0x0A, 0x0C, 0x0D, 0x20].contains(units[index]) { index += 1 }
        }
        /// Appends the bytes of a chunk with two or three digits.
        func finish() {
            result.bytes.append(UInt8(truncatingIfNeeded: chunk >> (chunkLength == 2 ? 4 : 10)))
            if chunkLength == 3 { result.bytes.append(UInt8(truncatingIfNeeded: chunk >> 2)) }
            result.read = units.count
        }
        while true {
            skipWhitespace()
            guard index < units.count else {
                if chunkLength > 0 {
                    switch lastChunk {
                    case .stopBeforePartial: return result
                    case .strict: return result.failing("base64 text lacks its padding")
                    case .loose:
                        guard chunkLength > 1 else { return result.failing("base64 text is incomplete") }
                        finish()
                    }
                }
                result.read = units.count
                return result
            }
            let unit = units[index]
            index += 1
            if unit == 0x3D {
                guard chunkLength >= 2 else { return result.failing("base64 text has misplaced padding") }
                skipWhitespace()
                if chunkLength == 2 {
                    guard index < units.count else {
                        return lastChunk == .stopBeforePartial
                            ? result : result.failing("base64 text has incomplete padding")
                    }
                    if units[index] == 0x3D {
                        index += 1
                        skipWhitespace()
                    }
                }
                guard index == units.count else {
                    return result.failing("base64 text continues after its padding")
                }
                if lastChunk == .strict, chunk & (chunkLength == 2 ? 0xF : 0x3) != 0 {
                    return result.failing("base64 text has unused bits that are not zero")
                }
                finish()
                return result
            }
            guard let digit = digit(unit, usesURLAlphabet: usesURLAlphabet) else {
                return result.failing("base64 text has an invalid character")
            }
            let remaining = maximumLength - result.bytes.count
            if remaining == 1 && chunkLength == 2 || remaining == 2 && chunkLength == 3 { return result }
            chunk = chunk << 6 | digit
            chunkLength += 1
            guard chunkLength == 4 else { continue }
            for shift in [16, 8, 0] { result.bytes.append(UInt8(truncatingIfNeeded: chunk >> shift)) }
            chunk = 0
            chunkLength = 0
            result.read = index
            if result.bytes.count == maximumLength { return result }
        }
    }
}

private enum JSHexadecimal {
    static func encode(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(
            decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] },
            as: UTF8.self
        )
    }

    /// `FromHex`.
    static func decode(_ units: [UInt16], maximumLength: Int = .max) -> JSDecodedBytes {
        var result = JSDecodedBytes()
        guard units.count.isMultiple(of: 2) else {
            return result.failing("hexadecimal text needs an even number of digits")
        }
        func digit(_ unit: UInt16) -> UInt8? {
            switch unit {
            case 0x30...0x39: UInt8(unit - 0x30)
            case 0x41...0x46: UInt8(unit - 0x41 + 10)
            case 0x61...0x66: UInt8(unit - 0x61 + 10)
            default: nil
            }
        }
        while result.read < units.count, result.bytes.count < maximumLength {
            guard let high = digit(units[result.read]), let low = digit(units[result.read + 1]) else {
                return result.failing("hexadecimal text has an invalid character")
            }
            result.bytes.append(high << 4 | low)
            result.read += 2
        }
        return result
    }
}

extension JSInterpreter {
    func installUint8ArrayEncoding() {
        guard let (prototype, constructor) = typedArrayIntrinsics[.uint8] else { return }
        method(constructor, "fromBase64", 1) { interpreter, _, arguments, _ in
            let text = try interpreter.encodedText(arguments.at(0), "fromBase64")
            let options = try interpreter.base64Options(arguments.at(1))
            let result = JSBase64.decode(
                text.utf16,
                usesURLAlphabet: options.usesURLAlphabet,
                lastChunk: options.lastChunk
            )
            if let error = result.error { throw error }
            return .object(try interpreter.makeTypedArray(.uint8, copying: result.bytes))
        }
        method(constructor, "fromHex", 1) { interpreter, _, arguments, _ in
            let text = try interpreter.encodedText(arguments.at(0), "fromHex")
            let result = JSHexadecimal.decode(text.utf16)
            if let error = result.error { throw error }
            return .object(try interpreter.makeTypedArray(.uint8, copying: result.bytes))
        }
        method(prototype, "setFromBase64", 1) { interpreter, this, arguments, _ in
            let view = try interpreter.uint8Array(this, "setFromBase64")
            let text = try interpreter.encodedText(arguments.at(0), "setFromBase64")
            let options = try interpreter.base64Options(arguments.at(1))
            try view.requireInBounds()
            return try interpreter.store(
                JSBase64.decode(
                    text.utf16,
                    usesURLAlphabet: options.usesURLAlphabet,
                    lastChunk: options.lastChunk,
                    maximumLength: view.length
                ),
                in: view
            )
        }
        method(prototype, "setFromHex", 1) { interpreter, this, arguments, _ in
            let view = try interpreter.uint8Array(this, "setFromHex")
            let text = try interpreter.encodedText(arguments.at(0), "setFromHex")
            try view.requireInBounds()
            return try interpreter.store(
                JSHexadecimal.decode(text.utf16, maximumLength: view.length),
                in: view
            )
        }
        method(prototype, "toBase64", 0) { interpreter, this, arguments, _ in
            let view = try interpreter.uint8Array(this, "toBase64")
            let options = try interpreter.optionsObject(arguments.at(0))
            let alphabet = try interpreter.stringOption(options, "alphabet", ["base64", "base64url"])
            let omitsPadding = try options.map {
                JSInterpreter.toBoolean(try interpreter.get($0, "omitPadding"))
            }
            return .string(
                JSBase64.encode(
                    try interpreter.bytes(of: view),
                    usesURLAlphabet: alphabet == "base64url",
                    omitsPadding: omitsPadding ?? false
                )
            )
        }
        method(prototype, "toHex", 0) { interpreter, this, _, _ in
            let view = try interpreter.uint8Array(this, "toHex")
            return .string(JSHexadecimal.encode(try interpreter.bytes(of: view)))
        }
    }

    /// `ValidateUint8Array`.
    private func uint8Array(_ value: JSValue, _ name: String) throws -> JSTypedArray {
        let operation = "Uint8Array.prototype.\(name)"
        let view = try typedArray(of: value, operation: operation)
        guard view.elementKind == .uint8 else { throw JSError.type("\(operation) requires a Uint8Array") }
        return view
    }

    private func bytes(of view: JSTypedArray) throws -> [UInt8] {
        try view.requireInBounds()
        return try view.buffer.copiedBytes(in: view.byteOffset..<(view.byteOffset + view.byteLength))
    }

    private func encodedText(_ value: JSValue, _ name: String) throws -> JSString {
        guard case .string(let text) = value else { throw JSError.type("\(name) requires a string") }
        return text
    }

    private func base64Options(_ value: JSValue) throws -> (
        usesURLAlphabet: Bool, lastChunk: JSBase64.LastChunk
    ) {
        let options = try optionsObject(value)
        let alphabet = try stringOption(options, "alphabet", ["base64", "base64url"])
        let lastChunk = try stringOption(
            options,
            "lastChunkHandling",
            ["loose", "strict", "stop-before-partial"]
        )
        return (alphabet == "base64url", JSBase64.LastChunk(rawValue: lastChunk) ?? .loose)
    }

    /// Writes the bytes before an error in the text, then reports the error or the counts.
    private func store(_ result: JSDecodedBytes, in view: JSTypedArray) throws -> JSValue {
        try view.buffer.replaceBytes(result.bytes, at: view.byteOffset)
        if let error = result.error { throw error }
        let object = makeObject()
        try createDataProperty(object, "read", .number(Double(result.read)))
        try createDataProperty(object, "written", .number(Double(result.bytes.count)))
        return .object(object)
    }
}
