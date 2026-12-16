import Foundation
import JavaScript

/// Decoding for captured response text. The JavaScript TextDecoder shares the
/// encoding labels, but its streaming implementation supports only UTF-8.
package enum WebTextEncoding {
    case utf8, utf16LE, utf16BE, windows1252

    init?(label: String) {
        let whitespace = CharacterSet(charactersIn: "\t\n\u{C}\r ")
        switch label.trimmingCharacters(in: whitespace).lowercased() {
        case "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8":
            self = .utf8
        case "utf-16be", "unicodefffe":
            self = .utf16BE
        case "utf-16le", "utf-16", "csunicode", "iso-10646-ucs-2", "ucs-2", "unicode", "unicodefeff":
            self = .utf16LE
        case "windows-1252", "ansi_x3.4-1968", "ascii", "cp1252", "cp819", "csisolatin1", "ibm819",
            "iso-8859-1", "iso-ir-100", "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987",
            "l1", "latin1", "us-ascii", "x-cp1252":
            self = .windows1252
        default: return nil
        }
    }

    /// A leading byte order mark overrides the supplied label. Incomplete
    /// sequences at the end of a captured prefix use replacement characters.
    package static func decode(_ bytes: Data, charset: String?) -> String {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: bytes.dropFirst(3), as: UTF8.self)
        }
        if bytes.starts(with: [0xFF, 0xFE]) { return utf16LE.decode(bytes.dropFirst(2)) }
        if bytes.starts(with: [0xFE, 0xFF]) { return utf16BE.decode(bytes.dropFirst(2)) }
        return (charset.flatMap(Self.init(label:)) ?? .utf8).decode(bytes)
    }

    private func decode(_ bytes: Data) -> String {
        switch self {
        case .utf8:
            return String(decoding: bytes, as: UTF8.self)
        case .utf16LE, .utf16BE:
            var units: [UInt16] = []
            units.reserveCapacity((bytes.count + 1) / 2)
            var iterator = bytes.makeIterator()
            while let first = iterator.next() {
                guard let second = iterator.next() else {
                    // A partial surrogate pair is one incomplete sequence.
                    if !UTF16.isLeadSurrogate(units.last ?? 0) { units.append(0xFFFD) }
                    break
                }
                let unit = UInt16(first) | UInt16(second) << 8
                units.append(self == .utf16LE ? unit : unit.byteSwapped)
            }
            return String(decoding: units, as: UTF16.self)
        case .windows1252:
            // Only 0x80...0x9F differ from Latin-1. Preserve the control
            // bytes for which Foundation's Windows-1252 decoder fails.
            let replacements: [Unicode.Scalar] = [
                "€", "\u{81}", "‚", "ƒ", "„", "…", "†", "‡", "ˆ", "‰", "Š", "‹", "Œ", "\u{8D}", "Ž", "\u{8F}",
                "\u{90}", "‘", "’", "“", "”", "•", "–", "—", "˜", "™", "š", "›", "œ", "\u{9D}", "ž", "Ÿ",
            ]
            var text = String.UnicodeScalarView()
            for byte in bytes {
                text.append(
                    (0x80...0x9F).contains(byte) ? replacements[Int(byte) - 0x80] : Unicode.Scalar(byte)
                )
            }
            return String(text)
        }
    }
}

/// Installs the Encoding Standard's UTF-8 codecs in one JavaScript realm.
/// A document or worker owns one installer for the lifetime of its realm.
final class TextEncodingInstaller {
    private final class EncoderState {}

    private final class DecoderState {
        let fatal: Bool
        let ignoreBOM: Bool
        var pending: [UInt8] = []
        var sawBOM = false

        init(fatal: Bool, ignoreBOM: Bool) {
            self.fatal = fatal
            self.ignoreBOM = ignoreBOM
        }
    }

    private let encoders = NSMapTable<JSObject, EncoderState>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private let decoders = NSMapTable<JSObject, DecoderState>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    init(context: JSContext) {
        let encoders = encoders
        let encoder = context.installHostInterface("TextEncoder", length: 0) { instance, arguments in
            encoders.setObject(EncoderState(), forKey: instance)
        }
        encoder.getter("encoding") { receiver in
            guard case .object(let object) = receiver, encoders.object(forKey: object) != nil else {
                throw JSError.type("TextEncoder.prototype.encoding requires a TextEncoder receiver")
            }
            return .string("utf-8")
        }
        encoder.method("encode", length: 0) { [weak context] receiver, arguments in
            guard case .object(let object) = receiver, encoders.object(forKey: object) != nil else {
                throw JSError.type("TextEncoder.prototype.encode requires a TextEncoder receiver")
            }
            guard let context else { throw JSError.host("context is invalidated") }
            let input = try Self.stringArgument(
                Self.argument(at: 0, in: arguments),
                in: context,
                defaultingTo: ""
            )
            guard input.utf8.count <= context.maximumBufferSourceByteLength else {
                throw JSError.range("TextEncoder output exceeds the supported buffer limit")
            }
            return try context.makeUint8Array(copying: Array(input.utf8))
        }
        encoder.method("encodeInto", length: 2) { [weak context] receiver, arguments in
            guard case .object(let object) = receiver, encoders.object(forKey: object) != nil else {
                throw JSError.type("TextEncoder.prototype.encodeInto requires a TextEncoder receiver")
            }
            guard let context else { throw JSError.host("context is invalidated") }
            let input = try context.string(Self.argument(at: 0, in: arguments))
            let destination = Self.argument(at: 1, in: arguments)
            let capacity = try context.uint8ArrayByteLength(
                destination,
                operation: "TextEncoder.prototype.encodeInto",
                detachedAsEmpty: true
            )
            let outcome = Self.encodeInto(input, capacity: capacity)
            if !outcome.bytes.isEmpty {
                try context.replaceUint8ArrayBytes(
                    outcome.bytes,
                    in: destination,
                    at: 0,
                    operation: "TextEncoder.prototype.encodeInto"
                )
            }
            let result = try context.makeObject()
            result["read"] = .number(Double(outcome.read))
            result["written"] = .number(Double(outcome.bytes.count))
            return .object(result)
        }

        let decoders = decoders
        let decoder = context.installHostInterface("TextDecoder", length: 0) {
            [weak context] (instance: JSObject, arguments: [JSValue]) in
            guard let context else { throw JSError.host("context is invalidated") }
            let label = try Self.stringArgument(
                Self.argument(at: 0, in: arguments),
                in: context,
                defaultingTo: "utf-8"
            )
            guard WebTextEncoding(label: label) == .utf8 else {
                throw JSError.range("The encoding label is not supported")
            }
            let options = Self.argument(at: 1, in: arguments)
            let fatal = try Self.option("fatal", in: options, context: context)
            let ignoreBOM = try Self.option("ignoreBOM", in: options, context: context)
            decoders.setObject(DecoderState(fatal: fatal, ignoreBOM: ignoreBOM), forKey: instance)
        }
        decoder.getter("encoding") { receiver in
            guard case .object(let object) = receiver, decoders.object(forKey: object) != nil else {
                throw JSError.type("TextDecoder.prototype.encoding requires a TextDecoder receiver")
            }
            return .string("utf-8")
        }
        decoder.getter("fatal") { receiver in
            guard case .object(let object) = receiver, let state = decoders.object(forKey: object) else {
                throw JSError.type("TextDecoder.prototype.fatal requires a TextDecoder receiver")
            }
            return .boolean(state.fatal)
        }
        decoder.getter("ignoreBOM") { receiver in
            guard case .object(let object) = receiver, let state = decoders.object(forKey: object) else {
                throw JSError.type("TextDecoder.prototype.ignoreBOM requires a TextDecoder receiver")
            }
            return .boolean(state.ignoreBOM)
        }
        decoder.method("decode", length: 0) { [weak context] (receiver: JSValue, arguments: [JSValue]) in
            guard case .object(let object) = receiver, let state = decoders.object(forKey: object) else {
                throw JSError.type("TextDecoder.prototype.decode requires a TextDecoder receiver")
            }
            guard let context else { throw JSError.host("context is invalidated") }
            let source = Self.argument(at: 0, in: arguments)
            let hasInput: Bool
            let operation = "TextDecoder.prototype.decode"
            // Web IDL converts arguments in order. The stream getter can change or detach the input.
            if case .undefined = source {
                hasInput = false
            } else {
                try context.validateBufferSource(source, operation: operation)
                hasInput = true
            }
            let stream = try Self.option(
                "stream",
                in: Self.argument(at: 1, in: arguments),
                context: context
            )
            let input =
                hasInput
                ? try context.bufferSourceBytes(source, operation: operation, detachedAsEmpty: true) : []
            defer {
                if !stream {
                    state.pending = []
                    state.sawBOM = false
                }
            }
            return .string(try Self.decode(input, state: state, stream: stream))
        }
    }

    private static func stringArgument(
        _ value: JSValue,
        in context: JSContext,
        defaultingTo fallback: String
    ) throws -> String {
        if case .undefined = value { return fallback }
        return try context.string(value)
    }

    private static func argument(at index: Int, in arguments: [JSValue]) -> JSValue {
        arguments.indices.contains(index) ? arguments[index] : .undefined
    }

    private static func option(_ name: String, in value: JSValue, context: JSContext) throws -> Bool {
        if case .undefined = value { return false }
        return try context.property(name, of: value).isTruthy
    }

    private static func encodeInto(_ input: String, capacity: Int) -> (read: Int, bytes: [UInt8]) {
        var read = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(capacity, input.utf8.count))
        for scalar in input.unicodeScalars {
            let encoded = scalar.utf8
            guard encoded.count <= capacity - bytes.count else { break }
            bytes.append(contentsOf: encoded)
            read += scalar.value > 0xFFFF ? 2 : 1
        }
        return (read, bytes)
    }

    private static func decode(_ input: [UInt8], state: DecoderState, stream: Bool) throws -> String {
        var bytes = state.pending
        bytes += input
        state.pending = []
        var scalars = String.UnicodeScalarView()
        var index = 0

        func failure() throws {
            if state.fatal {
                state.sawBOM = false
                throw JSError.type("The encoded data was not valid UTF-8")
            }
            append("\u{FFFD}", to: &scalars, state: state)
        }

        decode: while index < bytes.count {
            let start = index
            let first = bytes[index]
            index += 1
            if first < 0x80 {
                append(UnicodeScalar(first), to: &scalars, state: state)
                continue
            }

            let length: Int
            var lower: UInt8 = 0x80
            var upper: UInt8 = 0xBF
            switch first {
            case 0xC2...0xDF:
                length = 2
            case 0xE0...0xEF:
                length = 3
                if first == 0xE0 { lower = 0xA0 }
                if first == 0xED { upper = 0x9F }
            case 0xF0...0xF4:
                length = 4
                if first == 0xF0 { lower = 0x90 }
                if first == 0xF4 { upper = 0x8F }
            default:
                try failure()
                continue
            }
            var codePoint = UInt32(first & (0x7F >> length))
            while index < start + length {
                guard index < bytes.count else {
                    if stream { state.pending = Array(bytes[start...]) } else { try failure() }
                    break decode
                }
                let byte = bytes[index]
                // Consume the valid prefix only. Reprocess a bad continuation as a new lead byte.
                guard (lower...upper).contains(byte) else {
                    try failure()
                    continue decode
                }
                lower = 0x80
                upper = 0xBF
                index += 1
                codePoint = (codePoint << 6) | UInt32(byte & 0x3F)
            }
            // First continuation bounds exclude overlong encodings, surrogates and values above U+10FFFF.
            append(UnicodeScalar(codePoint)!, to: &scalars, state: state)
        }
        return String(scalars)
    }

    private static func append(
        _ scalar: UnicodeScalar,
        to output: inout String.UnicodeScalarView,
        state: DecoderState
    ) {
        if !state.sawBOM {
            state.sawBOM = true
            if scalar.value == 0xFEFF, !state.ignoreBOM { return }
        }
        output.append(scalar)
    }
}
