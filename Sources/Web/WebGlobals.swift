import Foundation
import JavaScript

/// HTML's WindowOrWorkerGlobalScope operations shared by both kinds of realm.
enum WebGlobals {
    static func install(in context: JSContext, isSecureContext: Bool) {
        context.globalObject.defineThrowingAccessor("isSecureContext") { .boolean(isSecureContext) }
        installBase64(in: context)
        _ = context.installHostInterface("Crypto") { interface in
            let crypto = context.makeHostObject(prototype: interface.prototype)
            context.globalObject.defineThrowingAccessor("crypto") { .object(crypto) }
            guard isSecureContext else { return }
            interface.method("randomUUID", length: 0) { [weak crypto] receiver, _ in
                guard case .object(let object) = receiver, object === crypto else {
                    throw JSError.type("randomUUID requires a Crypto receiver")
                }
                return .string(UUID().uuidString.lowercased())
            }
        }
    }

    private static func installBase64(in context: JSContext) {
        for name in ["atob", "btoa"] {
            let function = context.makeHostFunction(name, length: 1) { [weak context] arguments in
                guard let context, let value = arguments.first else {
                    throw JSError.type("\(name) requires an argument")
                }
                let input = try context.string(value)
                // A binary string maps each code point to a byte, including NUL and C1 controls.
                var bytes = Data()
                for scalar in input.unicodeScalars {
                    try context.hostIterationStep()
                    guard let byte = UInt8(exactly: scalar.value) else {
                        throw JSHostException("InvalidCharacterError", "Expected a byte string")
                    }
                    bytes.append(byte)
                }
                if name == "btoa" { return .string(bytes.base64EncodedString()) }
                guard let decoded = forgivingBase64(bytes) else {
                    throw JSHostException("InvalidCharacterError", "Invalid base64 data")
                }
                return .string(String(decoding: decoded.lazy.map(UInt16.init), as: UTF16.self))
            }
            context.globalObject[name] = .object(function)
        }
    }
}
