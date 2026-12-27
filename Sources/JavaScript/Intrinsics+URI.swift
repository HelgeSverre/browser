import Foundation

/// A set of ASCII characters.
private struct JSCharacterSet {
    private var low: UInt64 = 0
    private var high: UInt64 = 0

    init(_ characters: StaticString) {
        characters.withUTF8Buffer {
            for byte in $0 {
                if byte < 64 { low |= 1 << UInt64(byte) } else { high |= 1 << UInt64(byte - 64) }
            }
        }
    }

    @inline(__always)
    func contains(_ value: UInt32) -> Bool {
        value < 128 && (value < 64 ? low : high) &>> UInt64(value) & 1 != 0
    }

    static let none = JSCharacterSet("")
    static let uriReserved = JSCharacterSet(";/?:@&=+$,#")
    static let uriComponent = JSCharacterSet(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
    )
    static let uri = JSCharacterSet(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'();/?:@&=+$,#"
    )
    static let unescaped = JSCharacterSet(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_@*+-./"
    )
}

extension UnsafeMutablePointer<UInt8> {
    /// Writes a percent sign and two digits for a byte, and moves behind them.
    @inline(__always)
    fileprivate mutating func write(escaping byte: UInt32) {
        self[0] = 0x25
        self += 1
        write(hexadecimal: byte >> 4)
        write(hexadecimal: byte & 15)
    }

    @inline(__always)
    fileprivate mutating func write(hexadecimal digit: UInt32) {
        self[0] = UInt8(truncatingIfNeeded: digit < 10 ? 0x30 + digit : 0x37 + digit)
        self += 1
    }

    @inline(__always)
    fileprivate mutating func write(_ character: UInt32) {
        self[0] = UInt8(truncatingIfNeeded: character)
        self += 1
    }
}

extension JSTextView {
    /// The character whose percent-encoded UTF-8 starts at a percent sign, and where it ends.
    @inline(__always)
    fileprivate func percentEncoded(at start: Int) -> (value: UInt32, end: Int)? {
        guard let first = hexadecimal(at: start + 1, 2) else { return nil }
        var index = start + 3
        if first < 0x80 { return (first, index) }
        // The shortest encoding is the only valid one.
        let (following, lowest): (Int, UInt32) =
            first & 0xE0 == 0xC0 ? (1, 0x80) : first & 0xF0 == 0xE0 ? (2, 0x800) : (3, 0x10000)
        guard first >= 0xC0, first < 0xF8 else { return nil }
        var value = first & (0x3F >> UInt32(following))
        for _ in 0..<following {
            guard index < count, self[index] == 0x25, let next = hexadecimal(at: index + 1, 2),
                next & 0xC0 == 0x80
            else { return nil }
            value = value << 6 | next & 0x3F
            index += 3
        }
        guard value >= lowest, value <= 0x10_FFFF, value & 0x1F_F800 != 0xD800 else { return nil }
        return (value, index)
    }
}

extension JSString {
    /// `Encode`: the text with the percent-encoded bytes of the UTF-8 form in place of every character
    /// that is not in `kept`. Nil if a surrogate has no partner.
    fileprivate func percentEncoded(keeping kept: JSCharacterSet) -> JSString? {
        withView { view in
            var index = 0
            while index < view.count, kept.contains(view[index]) { index += 1 }
            if index == view.count { return self }
            return JSTextBuffer.build { result in
                result.append(view, from: 0, to: index)
                while index < view.count {
                    // Parts of the text, whose characters take at most nine bytes for each code unit.
                    let end = min(index + 50, view.count)
                    var isWellFormed = true
                    result.appendASCII(atMost: (end - index + 1) * 9) { start in
                        var target = start
                        while index < end {
                            let (value, length) = view.codePoint(at: index)
                            index += length
                            if kept.contains(value) {
                                target.write(value)
                            } else if value < 0x80 {
                                target.write(escaping: value)
                            } else if value < 0x800 {
                                target.write(escaping: 0xC0 | value >> 6)
                                target.write(escaping: 0x80 | value & 0x3F)
                            } else if value < 0x10000 {
                                if value & 0xF800 == 0xD800 { isWellFormed = false }
                                target.write(escaping: 0xE0 | value >> 12)
                                target.write(escaping: 0x80 | value >> 6 & 0x3F)
                                target.write(escaping: 0x80 | value & 0x3F)
                            } else {
                                target.write(escaping: 0xF0 | value >> 18)
                                target.write(escaping: 0x80 | value >> 12 & 0x3F)
                                target.write(escaping: 0x80 | value >> 6 & 0x3F)
                                target.write(escaping: 0x80 | value & 0x3F)
                            }
                        }
                        return target - start
                    }
                    guard isWellFormed else { return nil }
                }
                return result.string
            }
        }
    }

    /// `Decode`: the text with the characters that percent-encoded UTF-8 stands for, except those in
    /// `preserved`. Nil if a percent sign starts no such character.
    fileprivate func percentDecoded(preserving preserved: JSCharacterSet) -> JSString? {
        withView { view in
            return JSTextBuffer.build { result in
                var start = 0
                var index = 0
                while true {
                    index = view.firstIndex(of: 0x25, from: index)
                    if index == view.count {
                        if start == 0 { return self }
                        result.append(view, from: start, to: index)
                        return result.string
                    }
                    guard let (value, end) = view.percentEncoded(at: index) else { return nil }
                    if !preserved.contains(value) {
                        if start == 0 { result.reserve(view.count) }
                        result.append(view, from: start, to: index)
                        result.appendCodePoint(value)
                        start = end
                    }
                    index = end
                }
            }
        }
    }

    /// Annex B.2.1.1 encodes each UTF-16 code unit separately, including both halves of a pair.
    fileprivate var escaped: JSString {
        withView { view in
            JSTextBuffer.build { result in
                var index = 0
                while index < view.count {
                    let end = min(index + 80, view.count)
                    result.appendASCII(atMost: (end - index) * 6) { start in
                        var target = start
                        while index < end {
                            let unit = view[index]
                            index += 1
                            if JSCharacterSet.unescaped.contains(unit) {
                                target.write(unit)
                            } else if unit < 256 {
                                target.write(escaping: unit)
                            } else {
                                target.write(0x25)
                                target.write(0x75)
                                target.write(hexadecimal: unit >> 12)
                                target.write(hexadecimal: unit >> 8 & 15)
                                target.write(hexadecimal: unit >> 4 & 15)
                                target.write(hexadecimal: unit & 15)
                            }
                        }
                        return target - start
                    }
                }
                return result.string
            }
        }
    }

    /// Annex B.2.1.2 leaves an invalid escape's percent sign in place and resumes at the next unit.
    fileprivate var unescaped: JSString {
        withView { view in
            return JSTextBuffer.build { result in
                var start = 0
                var index = 0
                while true {
                    index = view.firstIndex(of: 0x25, from: index)
                    if index == view.count {
                        if start == 0 { return self }
                        result.append(view, from: start, to: index)
                        return result.string
                    }
                    let isWide = index + 1 < view.count && view[index + 1] == 0x75  // u
                    let value =
                        isWide ? view.hexadecimal(at: index + 2, 4) : view.hexadecimal(at: index + 1, 2)
                    guard let value else {
                        index += 1
                        continue
                    }
                    if start == 0 { result.reserve(view.count) }
                    result.append(view, from: start, to: index)
                    result.appendCodePoint(value)
                    index += isWide ? 6 : 3
                    start = index
                }
            }
        }
    }
}

extension JSDirect {
    /// The result of a function of one string that is not too long to be done without counting steps. The
    /// function can fail, and then the general body fails again.
    @inline(__always)
    fileprivate static func text(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ operation: (JSString) -> JSString?
    ) -> Bool {
        guard let text = string(arguments, 0, of: count), text.length <= longestText,
            let value = operation(text)
        else { return false }
        return store(.string(value), in: result)
    }
}

extension JSInterpreter {
    func installURIFunctions() {
        func function(
            _ name: String,
            _ direct: @escaping JSDirectBody,
            _ operation: @escaping (JSString) -> JSString?
        ) {
            method(globalObject, name, 1, direct: direct) { interpreter, _, arguments, _ in
                let text = try interpreter.toJSString(arguments.at(0))
                try interpreter.step(count: text.length)
                guard let result = operation(text) else {
                    throw JSThrow(value: .object(interpreter.makeError("URIError", "malformed URI sequence")))
                }
                guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
                return .string(result)
            }
        }
        function("escape") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.escaped }
        } _: {
            $0.escaped
        }
        function("unescape") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.unescaped }
        } _: {
            $0.unescaped
        }
        function("encodeURI") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.percentEncoded(keeping: .uri) }
        } _: {
            $0.percentEncoded(keeping: .uri)
        }
        function("encodeURIComponent") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.percentEncoded(keeping: .uriComponent) }
        } _: {
            $0.percentEncoded(keeping: .uriComponent)
        }
        function("decodeURI") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.percentDecoded(preserving: .uriReserved) }
        } _: {
            $0.percentDecoded(preserving: .uriReserved)
        }
        function("decodeURIComponent") { arguments, count, result, _ in
            JSDirect.text(arguments, count, result) { $0.percentDecoded(preserving: .none) }
        } _: {
            $0.percentDecoded(preserving: .none)
        }
    }
}
