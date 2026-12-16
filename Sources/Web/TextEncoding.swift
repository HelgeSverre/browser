import Foundation
import JavaScript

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
                operation: "TextEncoder.prototype.encodeInto"
            )
            let outcome = Self.encodeInto(input, capacity: capacity)
            try context.replaceUint8ArrayBytes(
                outcome.bytes,
                in: destination,
                at: 0,
                operation: "TextEncoder.prototype.encodeInto"
            )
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
            guard Self.isUTF8(label) else { throw JSError.range("The encoding label is not supported") }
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
            let input: [UInt8]
            if case .undefined = Self.argument(at: 0, in: arguments) {
                input = []
            } else {
                input = try context.bufferSourceBytes(
                    Self.argument(at: 0, in: arguments),
                    operation: "TextDecoder.prototype.decode"
                )
            }
            let stream = try Self.option(
                "stream",
                in: Self.argument(at: 1, in: arguments),
                context: context
            )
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

    private static func isUTF8(_ label: String) -> Bool {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "utf-8", "utf8", "unicode-1-1-utf-8": true
        default: false
        }
    }

    private static func encodeInto(_ input: String, capacity: Int) -> (read: Int, bytes: [UInt8]) {
        var read = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(capacity)
        for scalar in input.unicodeScalars {
            let encoded = Array(String(scalar).utf8)
            guard encoded.count <= capacity - bytes.count else { break }
            bytes += encoded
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
            if state.fatal { throw JSError.type("The encoded data was not valid UTF-8") }
            scalars.append("\u{FFFD}")
        }

        while index < bytes.count {
            let first = bytes[index]
            if first < 0x80 {
                try append(UnicodeScalar(first), to: &scalars, state: state)
                index += 1
                continue
            }

            let length: Int
            let minimum: UInt32
            switch first {
            case 0xC2...0xDF:
                length = 2
                minimum = 0x80
            case 0xE0...0xEF:
                length = 3
                minimum = 0x800
            case 0xF0...0xF4:
                length = 4
                minimum = 0x10000
            default:
                try failure()
                index += 1
                continue
            }
            guard index + length <= bytes.count else {
                if stream {
                    state.pending = Array(bytes[index...])
                    break
                }
                try failure()
                index = bytes.count
                continue
            }
            var codePoint = UInt32(first & (0x7F >> length))
            var valid = true
            for offset in 1..<length {
                let byte = bytes[index + offset]
                guard byte & 0xC0 == 0x80 else {
                    valid = false
                    break
                }
                codePoint = (codePoint << 6) | UInt32(byte & 0x3F)
            }
            guard valid, codePoint >= minimum, codePoint <= 0x10FFFF,
                !(0xD800...0xDFFF).contains(codePoint), let scalar = UnicodeScalar(codePoint)
            else {
                try failure()
                index += 1
                continue
            }
            try append(scalar, to: &scalars, state: state)
            index += length
        }
        return String(scalars)
    }

    private static func append(
        _ scalar: UnicodeScalar,
        to output: inout String.UnicodeScalarView,
        state: DecoderState
    ) throws {
        if !state.sawBOM {
            state.sawBOM = true
            if scalar.value == 0xFEFF, !state.ignoreBOM { return }
        }
        output.append(scalar)
    }
}
