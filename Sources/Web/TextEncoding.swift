import Foundation
import JavaScript

/// Decoding for captured response text and the JavaScript `TextDecoder` API.
package enum WebTextEncoding: Sendable, Hashable {
    case multibyte(MultibyteEncoding)
    case utf8
    case utf16LE
    case utf16BE
    case singleByte(SingleByteEncoding)

    /// Canonical ASCII-lowercased encoding name per WHATWG Encoding §4.2.
    package var name: String {
        switch self {
        case .multibyte(let encoding): encoding.rawValue
        case .utf8: "utf-8"
        case .utf16LE: "utf-16le"
        case .utf16BE: "utf-16be"
        case .singleByte(let encoding): encoding.name
        }
    }

    init?(label: String) {
        let normalized = Self.normalizeLabel(label)
        switch normalized {
        case "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8":
            self = .utf8
        case "utf-16be", "unicodefffe":
            self = .utf16BE
        case "utf-16le", "utf-16", "csunicode", "iso-10646-ucs-2", "ucs-2", "unicode", "unicodefeff":
            self = .utf16LE
        default:
            if let encoding = EncodingIndex.labels[normalized] {
                self = .multibyte(encoding)
                return
            }
            guard let singleByte = SingleByteEncoding(normalizedLabel: normalized) else { return nil }
            self = .singleByte(singleByte)
        }
    }

    /// These legacy labels select the replacement decoder for response text.
    /// The TextDecoder and TextDecoderStream constructors must still reject them.
    static func isReplacementLabel(_ label: String) -> Bool {
        switch normalizeLabel(label) {
        case "csiso2022kr", "hz-gb-2312", "iso-2022-cn", "iso-2022-cn-ext", "iso-2022-kr", "replacement":
            true
        default: false
        }
    }

    /// Trims leading and trailing ASCII whitespace and ASCII-lowercases `label`
    /// per WHATWG Encoding §4.2.
    private static func normalizeLabel(_ label: String) -> String {
        func isASCIIWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D || byte == 0x20
        }
        var bytes = label.utf8[...]
        while let first = bytes.first, isASCIIWhitespace(first) { bytes.removeFirst() }
        while let last = bytes.last, isASCIIWhitespace(last) { bytes.removeLast() }
        return String(
            decoding: bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 },
            as: UTF8.self
        )
    }

    /// A leading byte order mark overrides the supplied label. Incomplete
    /// sequences at the end of a captured prefix use replacement characters.
    static func bom(_ data: Data) -> Self? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if data.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if data.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        return nil
    }

    package static func decode(_ bytes: Data, charset: String?) -> String {
        if let encoding = bom(bytes) { return encoding.decode(bytes.dropFirst(encoding == .utf8 ? 3 : 2)) }
        return (charset.flatMap(Self.init(label:)) ?? .utf8).decode(bytes)
    }

    func decode(_ bytes: Data) -> String {
        switch self {
        case .multibyte(let encoding):
            var decoder = MultibyteEncoding.Decoder()
            return decoder.decode(Array(bytes), as: encoding, stream: false) { "\u{FFFD}" }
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
        case .singleByte(let encoding):
            return encoding.decode(bytes) { "\u{FFFD}" }
        }
    }
}

/// Installs the Encoding Standard's `TextEncoder` and `TextDecoder` in one JavaScript realm.
/// A document or worker owns one installer for the lifetime of its realm.
final class TextEncodingInstaller {
    private final class EncoderState {}

    final class DecoderState {
        let encoding: WebTextEncoding
        let fatal: Bool
        let ignoreBOM: Bool
        var pending: [UInt8] = []
        var utf16LeadSurrogate: UInt16?
        var multibyte = MultibyteEncoding.Decoder()
        var sawBOM = false

        init(encoding: WebTextEncoding = .utf8, fatal: Bool, ignoreBOM: Bool) {
            self.encoding = encoding
            self.fatal = fatal
            self.ignoreBOM = ignoreBOM
        }

        func reset() {
            pending = []
            utf16LeadSurrogate = nil
            multibyte = MultibyteEncoding.Decoder()
            sawBOM = false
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
            guard let encoding = WebTextEncoding(label: label) else {
                throw JSError.range("The encoding label is not supported")
            }
            let options = Self.argument(at: 1, in: arguments)
            let fatal = try Self.option("fatal", in: options, context: context)
            let ignoreBOM = try Self.option("ignoreBOM", in: options, context: context)
            decoders.setObject(
                DecoderState(encoding: encoding, fatal: fatal, ignoreBOM: ignoreBOM),
                forKey: instance
            )
        }
        decoder.getter("encoding") { receiver in
            guard case .object(let object) = receiver, let state = decoders.object(forKey: object) else {
                throw JSError.type("TextDecoder.prototype.encoding requires a TextDecoder receiver")
            }
            return .string(state.encoding.name)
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
            // Only a successful streaming decode carries state into the next call.
            // Argument conversion above can throw without consuming any input.
            var continuing = false
            defer { if !continuing { state.reset() } }
            let output = try Self.decode(input, state: state, stream: stream)
            continuing = stream
            return .string(output)
        }
    }

    static func stringArgument(
        _ value: JSValue,
        in context: JSContext,
        defaultingTo fallback: String
    ) throws -> String {
        if case .undefined = value { return fallback }
        return try context.string(value)
    }

    static func argument(at index: Int, in arguments: [JSValue]) -> JSValue {
        arguments.indices.contains(index) ? arguments[index] : .undefined
    }

    static func option(_ name: String, in value: JSValue, context: JSContext) throws -> Bool {
        switch value {
        case .undefined, .null: return false
        case .object: return try context.property(name, of: value).isTruthy
        default: throw JSError.type("Options argument must be an object")
        }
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

    static func decode(_ input: [UInt8], state: DecoderState, stream: Bool) throws -> String {
        switch state.encoding {
        case .multibyte(let encoding):
            return try state.multibyte.decode(input, as: encoding, stream: stream) {
                if state.fatal { throw JSError.type("The encoded data was not valid \(encoding.rawValue)") }
                return "\u{FFFD}"
            }
        case .singleByte(let encoding):
            if state.fatal {
                return try encoding.decode(input) { () throws(JSError) -> Unicode.Scalar in
                    throw JSError.type("The encoded data was not valid \(encoding.name)")
                }
            }
            return encoding.decode(input) { "\u{FFFD}" }
        case .utf8:
            return try decodeUTF8(input, state: state, stream: stream)
        case .utf16LE:
            return try decodeUTF16(input, state: state, stream: stream, bigEndian: false)
        case .utf16BE:
            return try decodeUTF16(input, state: state, stream: stream, bigEndian: true)
        }
    }

    private static func decodeUTF16(
        _ input: [UInt8],
        state: DecoderState,
        stream: Bool,
        bigEndian: Bool
    ) throws -> String {
        var scalars = String.UnicodeScalarView()
        var leadByte = state.pending.first
        state.pending = []

        func failure() throws {
            if state.fatal {
                throw JSError.type("The encoded data was not valid \(state.encoding.name)")
            }
            append("\u{FFFD}", to: &scalars, state: state)
        }

        func emit(_ codeUnit: UInt16) throws {
            var pendingUnit: UInt16? = codeUnit
            while let unit = pendingUnit {
                pendingUnit = nil
                if let leadSurrogate = state.utf16LeadSurrogate {
                    state.utf16LeadSurrogate = nil
                    if (0xDC00...0xDFFF).contains(unit) {
                        let codePoint =
                            0x10000
                            + ((UInt32(leadSurrogate) - 0xD800) << 10)
                            + (UInt32(unit) - 0xDC00)
                        append(UnicodeScalar(codePoint)!, to: &scalars, state: state)
                    } else {
                        try failure()
                        // Reprocess the non-trail code unit per WHATWG Encoding §14.4.1.
                        pendingUnit = unit
                    }
                } else if (0xD800...0xDBFF).contains(unit) {
                    state.utf16LeadSurrogate = unit
                } else if (0xDC00...0xDFFF).contains(unit) {
                    try failure()
                } else {
                    append(UnicodeScalar(unit)!, to: &scalars, state: state)
                }
            }
        }

        for byte in input {
            if let first = leadByte {
                leadByte = nil
                let unit =
                    bigEndian
                    ? (UInt16(first) << 8) | UInt16(byte)
                    : (UInt16(byte) << 8) | UInt16(first)
                try emit(unit)
            } else {
                leadByte = byte
            }
        }

        if stream {
            if let leadByte { state.pending = [leadByte] }
        } else if leadByte != nil || state.utf16LeadSurrogate != nil {
            state.utf16LeadSurrogate = nil
            try failure()
        }

        return String(scalars)
    }

    private static func decodeUTF8(_ input: [UInt8], state: DecoderState, stream: Bool) throws -> String {
        var bytes = state.pending
        bytes += input
        state.pending = []
        var scalars = String.UnicodeScalarView()
        var index = 0

        func failure() throws {
            if state.fatal {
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
