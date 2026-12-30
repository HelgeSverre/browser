import Foundation
import JavaScript

/// Installs the WHATWG Encoding Standard's `TextEncoderStream` (§8.5) and
/// `TextDecoderStream` (§8.4) in one JavaScript realm.
enum TextEncodingStreams {
    private static let replacementUTF8: [UInt8] = [0xEF, 0xBF, 0xBD]

    private final class EncoderState {
        var pendingHighSurrogate: UInt16?

        func encode(_ units: [UInt16]) -> [UInt8] {
            var output: [UInt8] = []
            output.reserveCapacity(units.count + (pendingHighSurrogate == nil ? 0 : 3))
            for unit in units {
                if let high = pendingHighSurrogate {
                    pendingHighSurrogate = nil
                    if (0xDC00...0xDFFF).contains(unit) {
                        let codePoint =
                            0x10000
                            + ((UInt32(high) - 0xD800) << 10)
                            + (UInt32(unit) - 0xDC00)
                        output.append(contentsOf: UnicodeScalar(codePoint)!.utf8)
                        continue
                    }
                    output.append(contentsOf: TextEncodingStreams.replacementUTF8)
                }
                if (0xD800...0xDBFF).contains(unit) {
                    pendingHighSurrogate = unit
                } else if (0xDC00...0xDFFF).contains(unit) {
                    output.append(contentsOf: TextEncodingStreams.replacementUTF8)
                } else {
                    output.append(contentsOf: UnicodeScalar(unit)!.utf8)
                }
            }
            return output
        }

        func flush() -> [UInt8]? {
            guard pendingHighSurrogate != nil else { return nil }
            pendingHighSurrogate = nil
            return TextEncodingStreams.replacementUTF8
        }

        func reset() {
            pendingHighSurrogate = nil
        }
    }

    private static let readableSlot = JSHostSlot("readable")
    private static let writableSlot = JSHostSlot("writable")

    private static func installGetters<State: AnyObject>(
        on interface: JSHostInterface,
        for type: State.Type,
        properties: [(String, (State) -> JSValue)]
    ) {
        func getter(_ name: String, _ read: @escaping (State, JSObject) -> JSValue?) {
            interface.getter(name) { receiver in
                try ScriptBridge.withFrameReceiver(receiver) { value, _ in
                    guard case .object(let object) = value, let state = object.hostState as? State,
                        let result = read(state, object)
                    else { throw JSError.type("Invalid text stream receiver") }
                    return result
                }
            }
        }
        getter("readable") { _, object in readableSlot[object] }
        getter("writable") { _, object in writableSlot[object] }
        for (name, property) in properties {
            getter(name) { state, _ in property(state) }
        }
    }

    private struct TransformIntrinsics {
        let constructor: JSObject
        let readableGetter: JSCallback
        let writableGetter: JSCallback

        init(in context: JSContext) throws {
            guard case .object(let ctor) = context.globalObject["TransformStream"],
                case .object(let proto) = ctor["prototype"],
                case .object(let objectCtor) = context.globalObject["Object"]
            else {
                throw JSError.host("TransformStream must be installed before TextEncodingStreams")
            }
            let readDescriptor = try context.invokeMethod(
                "getOwnPropertyDescriptor",
                on: .object(objectCtor),
                arguments: [.object(proto), .string("readable")]
            )
            let writeDescriptor = try context.invokeMethod(
                "getOwnPropertyDescriptor",
                on: .object(objectCtor),
                arguments: [.object(proto), .string("writable")]
            )
            constructor = ctor
            readableGetter = try context.callback(from: context.property("get", of: readDescriptor))
            writableGetter = try context.callback(from: context.property("get", of: writeDescriptor))
        }

        func attach(
            to instance: JSObject,
            transformer: JSObject,
            in context: JSContext
        ) throws {
            let pair = try context.construct(constructor, arguments: [.object(transformer)])
            readableSlot[instance] = try context.invokeCallback(readableGetter, this: pair, arguments: [])
            writableSlot[instance] = try context.invokeCallback(writableGetter, this: pair, arguments: [])
        }
    }

    static func install(in context: JSContext) {
        let intrinsics: TransformIntrinsics
        do {
            intrinsics = try TransformIntrinsics(in: context)
        } catch {
            preconditionFailure("Install TransformStream before TextEncodingStreams: \(error)")
        }
        installEncoder(in: context, intrinsics: intrinsics)
        installDecoder(in: context, intrinsics: intrinsics)
    }

    private static func installEncoder(in context: JSContext, intrinsics: TransformIntrinsics) {
        let encoder = context.installHostInterface("TextEncoderStream", length: 0) {
            [weak context] instance, _ in
            guard let context else { throw JSError.host("Context closed") }
            let state = EncoderState()
            let transform = context.makeHostFunction("transform", length: 2) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                let input = try context.javaScriptString(args.first ?? .undefined)
                let output = state.encode(input.utf16)
                guard !output.isEmpty else { return .undefined }
                guard output.count <= context.maximumBufferSourceByteLength else {
                    throw JSError.range("TextEncoderStream output exceeds the supported buffer limit")
                }
                let stream: ScriptStream = try ScriptStreams.state(args.dropFirst().first ?? .undefined)
                try stream.enqueue(try context.makeUint8Array(copying: output))
                return .undefined
            }
            let flush = context.makeHostFunction("flush", length: 1) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                guard let output = state.flush() else { return .undefined }
                let stream: ScriptStream = try ScriptStreams.state(args.first ?? .undefined)
                try stream.enqueue(try context.makeUint8Array(copying: output))
                return .undefined
            }
            let cancel = context.makeHostFunction("cancel", length: 1) { _ in
                state.reset()
                return .undefined
            }
            let transformer = context.frozenRecord([
                ("transform", .object(transform)),
                ("flush", .object(flush)),
                ("cancel", .object(cancel)),
            ])
            try intrinsics.attach(to: instance, transformer: transformer, in: context)
            instance.hostState = state
        }
        installGetters(
            on: encoder,
            for: EncoderState.self,
            properties: [("encoding", { _ in .string("utf-8") })]
        )
    }

    private static func installDecoder(in context: JSContext, intrinsics: TransformIntrinsics) {
        let decoder = context.installHostInterface("TextDecoderStream", length: 0) {
            [weak context] instance, arguments in
            guard let context else { throw JSError.host("Context closed") }
            let label = try TextEncodingInstaller.stringArgument(
                TextEncodingInstaller.argument(at: 0, in: arguments),
                in: context,
                defaultingTo: "utf-8"
            )
            guard let encoding = WebTextEncoding(label: label) else {
                throw JSError.range("The encoding label is not supported")
            }
            let options = TextEncodingInstaller.argument(at: 1, in: arguments)
            let fatal = try TextEncodingInstaller.option("fatal", in: options, context: context)
            let ignoreBOM = try TextEncodingInstaller.option("ignoreBOM", in: options, context: context)
            let state = TextEncodingInstaller.DecoderState(
                encoding: encoding,
                fatal: fatal,
                ignoreBOM: ignoreBOM
            )
            let transform = context.makeHostFunction("transform", length: 2) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                let bytes = try context.bufferSourceBytes(
                    args.first ?? .undefined,
                    operation: "TextDecoderStream"
                )
                let output = try TextEncodingInstaller.decode(bytes, state: state, stream: true)
                guard !output.isEmpty else { return .undefined }
                let stream: ScriptStream = try ScriptStreams.state(args.dropFirst().first ?? .undefined)
                try stream.enqueue(.string(output))
                return .undefined
            }
            let flush = context.makeHostFunction("flush", length: 1) { args in
                defer { state.reset() }
                let output = try TextEncodingInstaller.decode([], state: state, stream: false)
                guard !output.isEmpty else { return .undefined }
                let stream: ScriptStream = try ScriptStreams.state(args.first ?? .undefined)
                try stream.enqueue(.string(output))
                return .undefined
            }
            let cancel = context.makeHostFunction("cancel", length: 1) { _ in
                state.reset()
                return .undefined
            }
            let transformer = context.frozenRecord([
                ("transform", .object(transform)),
                ("flush", .object(flush)),
                ("cancel", .object(cancel)),
            ])
            try intrinsics.attach(to: instance, transformer: transformer, in: context)
            instance.hostState = state
        }
        installGetters(
            on: decoder,
            for: TextEncodingInstaller.DecoderState.self,
            properties: [
                ("encoding", { .string($0.encoding.name) }),
                ("fatal", { .boolean($0.fatal) }),
                ("ignoreBOM", { .boolean($0.ignoreBOM) }),
            ]
        )
    }
}
