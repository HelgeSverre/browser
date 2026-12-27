import CryptoKit
import Foundation
import JavaScript
import Security

/// Installs W3C Web Crypto `SubtleCrypto`, `CryptoKey`, and `Crypto.prototype.subtle`
/// in secure contexts (Window and DedicatedWorker realms).
enum ScriptSubtleCrypto {
    private final class SubtleCryptoBrand {}

    private enum KeyAlgorithmInfo {
        case hmac(hash: CryptoHash, bitLength: Int)
        case aes(name: String, bitLength: Int)
        case chacha20Poly1305
        case ec(name: String, curve: CryptoCurve)
        case okp(name: String)
        case rsa(name: String, modulusLength: Int, publicExponent: [UInt8], hash: CryptoHash)
        case kdf(name: String)

        var name: String {
            switch self {
            case .hmac: "HMAC"
            case .aes(let name, _): name
            case .chacha20Poly1305: "ChaCha20-Poly1305"
            case .ec(let name, _): name
            case .okp(let name): name
            case .rsa(let name, _, _, _): name
            case .kdf(let name): name
            }
        }
    }

    private enum KeyMaterial {
        case raw(bytes: [UInt8])
        case ecdsaPrivate(curve: CryptoCurve, x963: [UInt8], pkcs8: [UInt8])
        case ecdsaPublic(curve: CryptoCurve, x963: [UInt8], spki: [UInt8])
        case ecdhPrivate(curve: CryptoCurve, x963: [UInt8], pkcs8: [UInt8])
        case ecdhPublic(curve: CryptoCurve, x963: [UInt8], spki: [UInt8])
        case ed25519Private(raw: [UInt8], publicRaw: [UInt8])
        case ed25519Public(raw: [UInt8])
        case x25519Private(raw: [UInt8], publicRaw: [UInt8])
        case x25519Public(raw: [UInt8])
        case rsaPrivate(key: SecKey, publicKey: SecKey, modulusBits: Int, publicExponent: [UInt8])
        case rsaPublic(key: SecKey, modulusBits: Int, publicExponent: [UInt8])
    }

    private final class CryptoKeyState {
        let type: CryptoKeyType
        let extractable: Bool
        let algorithm: KeyAlgorithmInfo
        let usages: [CryptoKeyUsage]
        let material: KeyMaterial

        init(
            type: CryptoKeyType,
            extractable: Bool,
            algorithm: KeyAlgorithmInfo,
            usages: [CryptoKeyUsage],
            material: KeyMaterial
        ) {
            self.type = type
            self.extractable = extractable
            self.algorithm = algorithm
            self.usages = usages
            self.material = material
        }
    }

    // MARK: - Installation

    @discardableResult
    static func installLazy(
        in context: JSContext,
        on cryptoInterface: JSHostInterface,
        crypto: JSObject
    ) -> () -> JSObject {
        let subtleSlot = JSHostSlot("subtle")
        let ensureInstalled: () -> JSObject = { [weak context, weak crypto] in
            guard let context, let crypto else {
                preconditionFailure("Crypto context closed during SubtleCrypto installation")
            }
            if case .object(let existing)? = subtleSlot[crypto] { return existing }
            let subtle = installInterfaces(in: context)
            subtleSlot[crypto] = .object(subtle)
            return subtle
        }
        cryptoInterface.getter("subtle") { [weak crypto] receiver in
            guard case .object(let object) = receiver, object === crypto else {
                throw JSError.type("subtle requires a Crypto receiver")
            }
            return .object(ensureInstalled())
        }
        return ensureInstalled
    }

    static func install(
        in context: JSContext,
        on cryptoInterface: JSHostInterface,
        crypto: JSObject
    ) {
        let subtle = installInterfaces(in: context)
        let subtleSlot = JSHostSlot("subtle")
        subtleSlot[crypto] = .object(subtle)

        cryptoInterface.getter("subtle") { [weak crypto] receiver in
            guard case .object(let object) = receiver, object === crypto else {
                throw JSError.type("subtle requires a Crypto receiver")
            }
            guard let value = subtleSlot[object] else {
                throw JSError.host("Context closed")
            }
            return value
        }
    }

    private static func installInterfaces(in context: JSContext) -> JSObject {
        let keyPrototype = context.installHostInterface("CryptoKey") { interface in
            interface.getter("type") { receiver in
                let state = try requireKey(receiver)
                return .string(state.type.rawValue)
            }
            interface.getter("extractable") { receiver in
                let state = try requireKey(receiver)
                return .boolean(state.extractable)
            }
            interface.getter("algorithm") { [weak context] receiver in
                guard let context else { throw JSError.host("Context closed") }
                let state = try requireKey(receiver)
                return .object(try makeAlgorithmObject(state.algorithm, in: context))
            }
            interface.getter("usages") { [weak context] receiver in
                guard let context else { throw JSError.host("Context closed") }
                let state = try requireKey(receiver)
                return try context.makeArray(state.usages.map { .string($0.rawValue) })
            }
        }

        let subtlePrototype = context.installHostInterface("SubtleCrypto") { interface in
            promiseMethod("digest", length: 2, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleDigest(args, in: context)
            }
            promiseMethod(
                "generateKey",
                length: 3,
                on: interface,
                context: context,
                keyProto: keyPrototype
            ) { context, args, keyProto in
                try handleGenerateKey(args, in: context, keyPrototype: keyProto)
            }
            promiseMethod("importKey", length: 5, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                keyProto in
                try handleImportKey(args, in: context, keyPrototype: keyProto)
            }
            promiseMethod("exportKey", length: 2, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleExportKey(args, in: context)
            }
            promiseMethod("sign", length: 3, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleSign(args, in: context)
            }
            promiseMethod("verify", length: 4, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleVerify(args, in: context)
            }
            promiseMethod("encrypt", length: 3, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleEncrypt(args, in: context)
            }
            promiseMethod("decrypt", length: 3, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleDecrypt(args, in: context)
            }
            promiseMethod("deriveBits", length: 2, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleDeriveBits(args, in: context)
            }
            promiseMethod("deriveKey", length: 5, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                keyProto in
                try handleDeriveKey(args, in: context, keyPrototype: keyProto)
            }
            promiseMethod("wrapKey", length: 4, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                _ in
                try handleWrapKey(args, in: context)
            }
            promiseMethod("unwrapKey", length: 7, on: interface, context: context, keyProto: keyPrototype) {
                context,
                args,
                keyProto in
                try handleUnwrapKey(args, in: context, keyPrototype: keyProto)
            }
        }

        let subtle = context.makeHostObject(prototype: subtlePrototype)
        subtle.hostState = SubtleCryptoBrand()
        return subtle
    }

    private static func promiseMethod(
        _ name: String,
        length: Int,
        on interface: JSHostInterface,
        context: JSContext,
        keyProto: JSObject,
        _ body: @escaping (JSContext, [JSValue], JSObject) throws -> JSValue
    ) {
        interface.method(name, length: length) { [weak context, weak keyProto] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            let promise = try context.makePromise()
            guard case .object(let object) = receiver, object.hostState is SubtleCryptoBrand else {
                try context.reject(promise, typeError: "\(name) requires a SubtleCrypto receiver")
                return promise.value
            }
            guard let keyProto else {
                try context.reject(promise, because: JSError.host("Context closed"))
                return promise.value
            }
            do {
                let result = try body(context, args, keyProto)
                try context.resolve(promise, with: result)
            } catch let error as SubtleCryptoError {
                switch error {
                case .domException(let errName, let message):
                    try context.reject(promise, because: JSHostException(errName, message))
                case .typeError(let message):
                    try context.reject(promise, typeError: message)
                }
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }

    // MARK: - Key Wrapping

    private static func requireKey(_ value: JSValue, label: String = "CryptoKey") throws -> CryptoKeyState {
        guard case .object(let object) = value, let state = object.hostState as? CryptoKeyState else {
            throw JSError.type("Expected a \(label)")
        }
        return state
    }

    private static func requireKeyArg(_ value: JSValue, label: String = "CryptoKey") throws -> CryptoKeyState
    {
        guard case .object(let object) = value, let state = object.hostState as? CryptoKeyState else {
            throw SubtleCryptoError.typeError("Expected a \(label)")
        }
        return state
    }

    private static func makeKeyObject(_ state: CryptoKeyState, prototype: JSObject, in context: JSContext)
        -> JSValue
    {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = state
        return .object(object)
    }

    private static func makeKeyPairObject(
        publicKey: CryptoKeyState,
        privateKey: CryptoKeyState,
        prototype: JSObject,
        in context: JSContext
    ) throws -> JSValue {
        let pair = try context.makeObject()
        pair["publicKey"] = makeKeyObject(publicKey, prototype: prototype, in: context)
        pair["privateKey"] = makeKeyObject(privateKey, prototype: prototype, in: context)
        return .object(pair)
    }

    private static func makeAlgorithmObject(_ info: KeyAlgorithmInfo, in context: JSContext) throws
        -> JSObject
    {
        let obj = try context.makeObject()
        obj["name"] = .string(info.name)
        switch info {
        case .hmac(let hash, let bitLength):
            let hashObj = try context.makeObject()
            hashObj["name"] = .string(hash.rawValue)
            obj["hash"] = .object(hashObj)
            obj["length"] = .number(Double(bitLength))
        case .aes(_, let bitLength):
            obj["length"] = .number(Double(bitLength))
        case .chacha20Poly1305:
            break
        case .ec(_, let curve):
            obj["namedCurve"] = .string(curve.rawValue)
        case .okp:
            break
        case .rsa(_, let modulusLength, let publicExponent, let hash):
            let hashObj = try context.makeObject()
            hashObj["name"] = .string(hash.rawValue)
            obj["modulusLength"] = .number(Double(modulusLength))
            obj["publicExponent"] = try context.makeUint8Array(copying: publicExponent)
            obj["hash"] = .object(hashObj)
        case .kdf:
            break
        }
        return obj
    }

    // MARK: - Argument Parsing Helpers

    private static func canonicalAlgorithmName(_ raw: String) -> String? {
        switch CryptoHash.asciiLowercased(raw) {
        case "sha-1": "SHA-1"
        case "sha-256": "SHA-256"
        case "sha-384": "SHA-384"
        case "sha-512": "SHA-512"
        case "sha3-256": "SHA3-256"
        case "sha3-384": "SHA3-384"
        case "sha3-512": "SHA3-512"
        case "hmac": "HMAC"
        case "aes-gcm": "AES-GCM"
        case "aes-cbc": "AES-CBC"
        case "aes-ctr": "AES-CTR"
        case "aes-kw": "AES-KW"
        case "chacha20-poly1305": "ChaCha20-Poly1305"
        case "ecdsa": "ECDSA"
        case "ecdh": "ECDH"
        case "ed25519": "Ed25519"
        case "x25519": "X25519"
        case "rsassa-pkcs1-v1_5": "RSASSA-PKCS1-v1_5"
        case "rsa-pss": "RSA-PSS"
        case "rsa-oaep": "RSA-OAEP"
        case "pbkdf2": "PBKDF2"
        case "hkdf": "HKDF"
        default: nil
        }
    }

    private static func isUndefined(_ value: JSValue) -> Bool {
        if case .undefined = value { return true }
        return false
    }

    private static func isNullOrUndefined(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: true
        default: false
        }
    }

    private static func parseAlgorithm(_ value: JSValue, in context: JSContext) throws -> (
        name: String, object: JSObject?
    ) {
        if case .object(let obj) = value {
            let nameValue = try context.property("name", of: .object(obj))
            guard !isUndefined(nameValue) else {
                throw SubtleCryptoError.typeError("Algorithm dictionary requires a 'name' property")
            }
            let rawName = try context.string(nameValue)
            guard let canonical = canonicalAlgorithmName(rawName) else {
                throw SubtleCryptoError.notSupported("Unsupported algorithm '\(rawName)'")
            }
            return (canonical, obj)
        }
        if case .string = value {
            let rawName = try context.string(value)
            guard let canonical = canonicalAlgorithmName(rawName) else {
                throw SubtleCryptoError.notSupported("Unsupported algorithm '\(rawName)'")
            }
            return (canonical, nil)
        }
        let rawName = try context.string(value)
        guard let canonical = canonicalAlgorithmName(rawName) else {
            throw SubtleCryptoError.notSupported("Unsupported algorithm '\(rawName)'")
        }
        return (canonical, nil)
    }

    private static func parseHash(_ value: JSValue, in context: JSContext) throws -> CryptoHash {
        let alg = try parseAlgorithm(value, in: context)
        guard let hash = CryptoHash(rawValue: alg.name) else {
            throw SubtleCryptoError.notSupported("Unsupported hash algorithm '\(alg.name)'")
        }
        return hash
    }

    private static func requireHashMember(in obj: JSObject?, operation: String, context: JSContext) throws
        -> CryptoHash
    {
        guard let obj else {
            throw SubtleCryptoError.typeError("\(operation) requires algorithm parameters with 'hash'")
        }
        let hashValue = try context.property("hash", of: .object(obj))
        guard !isUndefined(hashValue) else {
            throw SubtleCryptoError.typeError("\(operation) requires a 'hash' parameter")
        }
        return try parseHash(hashValue, in: context)
    }

    private static func requireCurveMember(in obj: JSObject?, operation: String, context: JSContext) throws
        -> CryptoCurve
    {
        guard let obj else {
            throw SubtleCryptoError.typeError("\(operation) requires algorithm parameters with 'namedCurve'")
        }
        let curveVal = try context.property("namedCurve", of: .object(obj))
        guard !isUndefined(curveVal) else {
            throw SubtleCryptoError.typeError("\(operation) requires a 'namedCurve' parameter")
        }
        let name = try context.string(curveVal)
        guard let curve = CryptoCurve(rawValue: name) else {
            throw SubtleCryptoError.notSupported("Unsupported namedCurve '\(name)'")
        }
        return curve
    }

    private static func requireIntegerMember(
        _ key: String,
        in obj: JSObject?,
        operation: String,
        context: JSContext
    ) throws -> Int {
        guard let obj else {
            throw SubtleCryptoError.typeError("\(operation) requires '\(key)' parameter")
        }
        let value = try context.property(key, of: .object(obj))
        guard !isUndefined(value) else {
            throw SubtleCryptoError.typeError("\(operation) requires '\(key)' parameter")
        }
        let num = try context.number(value)
        guard num.isFinite, num >= 0, num <= Double(UInt32.max) else {
            throw SubtleCryptoError.operation("Invalid '\(key)' value for \(operation)")
        }
        return Int(num)
    }

    private static func optionalIntegerMember(
        _ key: String,
        in obj: JSObject?,
        context: JSContext
    ) throws -> Int? {
        guard let obj else { return nil }
        let value = try context.property(key, of: .object(obj))
        if isUndefined(value) { return nil }
        let num = try context.number(value)
        guard num.isFinite, num >= 0, num <= Double(UInt32.max) else {
            throw SubtleCryptoError.operation("Invalid '\(key)' value")
        }
        return Int(num)
    }

    private static func requireBufferMember(
        _ key: String,
        in obj: JSObject?,
        operation: String,
        context: JSContext
    ) throws -> [UInt8] {
        guard let obj else {
            throw SubtleCryptoError.typeError("\(operation) requires '\(key)' parameter")
        }
        let value = try context.property(key, of: .object(obj))
        guard !isUndefined(value) else {
            throw SubtleCryptoError.typeError("\(operation) requires '\(key)' parameter")
        }
        return try bufferBytes(value, operation: operation, in: context)
    }

    private static func optionalBufferMember(
        _ key: String,
        in obj: JSObject?,
        operation: String,
        context: JSContext
    ) throws -> [UInt8]? {
        guard let obj else { return nil }
        let value = try context.property(key, of: .object(obj))
        if isUndefined(value) { return nil }
        return try bufferBytes(value, operation: operation, in: context)
    }

    private static func bufferBytes(_ value: JSValue, operation: String, in context: JSContext) throws
        -> [UInt8]
    {
        try context.bufferSourceBytes(value, operation: operation, detachedAsEmpty: true)
    }

    private static func parseUsages(_ value: JSValue, in context: JSContext) throws -> [CryptoKeyUsage] {
        let items = try context.iterate(value)
        var result: [CryptoKeyUsage] = []
        for item in items {
            let name = try context.string(item)
            guard let usage = CryptoKeyUsage(rawValue: name) else {
                throw SubtleCryptoError.typeError("Invalid key usage '\(name)'")
            }
            if !result.contains(usage) {
                result.append(usage)
            }
        }
        return result
    }

    private static func validateUsages(
        _ usages: [CryptoKeyUsage],
        allowed: Set<CryptoKeyUsage>,
        allowEmpty: Bool
    ) throws -> [CryptoKeyUsage] {
        for usage in usages {
            guard allowed.contains(usage) else {
                throw SubtleCryptoError.syntax("Invalid key usage '\(usage.rawValue)'")
            }
        }
        if !allowEmpty && usages.isEmpty {
            throw SubtleCryptoError.syntax("Usages cannot be empty for this key")
        }
        return usages
    }

    private static func intersectUsages(
        _ usages: [CryptoKeyUsage],
        with allowed: Set<CryptoKeyUsage>
    ) -> [CryptoKeyUsage] {
        usages.filter { allowed.contains($0) }
    }

    private static func checkUsage(_ key: CryptoKeyState, requires usage: CryptoKeyUsage) throws {
        guard key.usages.contains(usage) else {
            throw SubtleCryptoError.invalidAccess("Key does not support '\(usage.rawValue)' operation")
        }
    }

    private static func checkAlgorithmMatch(_ algName: String, key: CryptoKeyState) throws {
        guard key.algorithm.name == algName else {
            throw SubtleCryptoError.invalidAccess(
                "Key algorithm '\(key.algorithm.name)' does not match '\(algName)'"
            )
        }
    }

    private static func requireRSAGenParams(
        in obj: JSObject?,
        operation: String,
        context: JSContext
    ) throws -> (modulusLength: Int, publicExponent: [UInt8], hash: CryptoHash) {
        let modulusLength = try requireIntegerMember(
            "modulusLength",
            in: obj,
            operation: operation,
            context: context
        )
        let publicExponent = try requireBufferMember(
            "publicExponent",
            in: obj,
            operation: operation,
            context: context
        )
        let hash = try requireHashMember(in: obj, operation: operation, context: context)
        guard !hash.isSHA3 else {
            throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for \(operation)")
        }
        return (modulusLength, publicExponent, hash)
    }

    // MARK: - 1. digest

    private static func handleDigest(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 2 else {
            throw SubtleCryptoError.typeError("digest requires 2 arguments")
        }
        let hash = try parseHash(args[0], in: context)
        let data = try bufferBytes(args[1], operation: "digest", in: context)
        let result = CryptoDigest.hash(hash, data: data)
        return try context.makeArrayBuffer(copying: result)
    }

    // MARK: - 2. generateKey

    private static func handleGenerateKey(
        _ args: [JSValue],
        in context: JSContext,
        keyPrototype: JSObject
    ) throws -> JSValue {
        guard args.count >= 3 else {
            throw SubtleCryptoError.typeError("generateKey requires 3 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let extractable = args[1].isTruthy
        let usages = try parseUsages(args[2], in: context)

        switch alg.name {
        case "HMAC":
            let valid = try validateUsages(usages, allowed: [.sign, .verify], allowEmpty: false)
            let hash = try requireHashMember(in: alg.object, operation: "HMAC", context: context)
            let bitLength: Int
            if let explicit = try optionalIntegerMember("length", in: alg.object, context: context) {
                guard explicit > 0 else {
                    throw SubtleCryptoError.operation("HMAC key length must be greater than 0")
                }
                bitLength = explicit
            } else {
                bitLength = hash.blockBitLength
            }
            let byteLength = (bitLength + 7) / 8
            var keyBytes = try CryptoRandom.bytes(count: byteLength)
            let unusedBits = byteLength * 8 - bitLength
            if unusedBits > 0 {
                keyBytes[keyBytes.count - 1] &= UInt8(0xFF) << unusedBits
            }
            let state = CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .hmac(hash: hash, bitLength: bitLength),
                usages: valid,
                material: .raw(bytes: keyBytes)
            )
            return makeKeyObject(state, prototype: keyPrototype, in: context)

        case "AES-GCM", "AES-CBC", "AES-CTR", "AES-KW":
            let allowed: Set<CryptoKeyUsage> =
                alg.name == "AES-KW"
                ? [.wrapKey, .unwrapKey]
                : [.encrypt, .decrypt, .wrapKey, .unwrapKey]
            let valid = try validateUsages(usages, allowed: allowed, allowEmpty: false)
            let length = try requireIntegerMember(
                "length",
                in: alg.object,
                operation: alg.name,
                context: context
            )
            guard length == 128 || length == 192 || length == 256 else {
                throw SubtleCryptoError.operation("AES key length must be 128, 192, or 256")
            }
            let bytes = try CryptoRandom.bytes(count: length / 8)
            let state = CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .aes(name: alg.name, bitLength: length),
                usages: valid,
                material: .raw(bytes: bytes)
            )
            return makeKeyObject(state, prototype: keyPrototype, in: context)

        case "ChaCha20-Poly1305":
            let valid = try validateUsages(
                usages,
                allowed: [.encrypt, .decrypt, .wrapKey, .unwrapKey],
                allowEmpty: false
            )
            let bytes = try CryptoRandom.bytes(count: CryptoChaCha20Poly1305.keyByteLength)
            let state = CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .chacha20Poly1305,
                usages: valid,
                material: .raw(bytes: bytes)
            )
            return makeKeyObject(state, prototype: keyPrototype, in: context)

        case "ECDSA":
            _ = try validateUsages(usages, allowed: [.sign, .verify], allowEmpty: true)
            let privUsages = intersectUsages(usages, with: [.sign])
            let pubUsages = intersectUsages(usages, with: [.verify])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax("ECDSA private key must have 'sign' usage")
            }
            let curve = try requireCurveMember(in: alg.object, operation: "ECDSA", context: context)
            let (privX963, privPKCS8, pubX963, pubSPKI) = generateECDSA(curve: curve)
            let info = KeyAlgorithmInfo.ec(name: "ECDSA", curve: curve)
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .ecdsaPrivate(curve: curve, x963: privX963, pkcs8: privPKCS8)
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: pubUsages,
                material: .ecdsaPublic(curve: curve, x963: pubX963, spki: pubSPKI)
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        case "ECDH":
            _ = try validateUsages(usages, allowed: [.deriveKey, .deriveBits], allowEmpty: true)
            let privUsages = intersectUsages(usages, with: [.deriveKey, .deriveBits])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax("ECDH private key must have 'deriveKey' or 'deriveBits' usage")
            }
            let curve = try requireCurveMember(in: alg.object, operation: "ECDH", context: context)
            let (privX963, privPKCS8, pubX963, pubSPKI) = generateECDH(curve: curve)
            let info = KeyAlgorithmInfo.ec(name: "ECDH", curve: curve)
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .ecdhPrivate(curve: curve, x963: privX963, pkcs8: privPKCS8)
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: [],
                material: .ecdhPublic(curve: curve, x963: pubX963, spki: pubSPKI)
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        case "Ed25519":
            _ = try validateUsages(usages, allowed: [.sign, .verify], allowEmpty: true)
            let privUsages = intersectUsages(usages, with: [.sign])
            let pubUsages = intersectUsages(usages, with: [.verify])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax("Ed25519 private key must have 'sign' usage")
            }
            let priv = Curve25519.Signing.PrivateKey()
            let privRaw = [UInt8](priv.rawRepresentation)
            let pubRaw = [UInt8](priv.publicKey.rawRepresentation)
            let info = KeyAlgorithmInfo.okp(name: "Ed25519")
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .ed25519Private(raw: privRaw, publicRaw: pubRaw)
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: pubUsages,
                material: .ed25519Public(raw: pubRaw)
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        case "X25519":
            _ = try validateUsages(usages, allowed: [.deriveKey, .deriveBits], allowEmpty: true)
            let privUsages = intersectUsages(usages, with: [.deriveKey, .deriveBits])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax(
                    "X25519 private key must have 'deriveKey' or 'deriveBits' usage"
                )
            }
            let priv = Curve25519.KeyAgreement.PrivateKey()
            let privRaw = [UInt8](priv.rawRepresentation)
            let pubRaw = [UInt8](priv.publicKey.rawRepresentation)
            let info = KeyAlgorithmInfo.okp(name: "X25519")
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .x25519Private(raw: privRaw, publicRaw: pubRaw)
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: [],
                material: .x25519Public(raw: pubRaw)
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        case "RSASSA-PKCS1-v1_5", "RSA-PSS":
            _ = try validateUsages(usages, allowed: [.sign, .verify], allowEmpty: true)
            let privUsages = intersectUsages(usages, with: [.sign])
            let pubUsages = intersectUsages(usages, with: [.verify])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax("\(alg.name) private key must have 'sign' usage")
            }
            let params = try requireRSAGenParams(in: alg.object, operation: alg.name, context: context)
            let (privKey, pubKey) = try CryptoRSA.generateKeyPair(
                modulusLength: params.modulusLength,
                publicExponent: params.publicExponent
            )
            let info = KeyAlgorithmInfo.rsa(
                name: alg.name,
                modulusLength: params.modulusLength,
                publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent),
                hash: params.hash
            )
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .rsaPrivate(
                    key: privKey,
                    publicKey: pubKey,
                    modulusBits: params.modulusLength,
                    publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent)
                )
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: pubUsages,
                material: .rsaPublic(
                    key: pubKey,
                    modulusBits: params.modulusLength,
                    publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent)
                )
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        case "RSA-OAEP":
            _ = try validateUsages(
                usages,
                allowed: [.encrypt, .decrypt, .wrapKey, .unwrapKey],
                allowEmpty: true
            )
            let privUsages = intersectUsages(usages, with: [.decrypt, .unwrapKey])
            let pubUsages = intersectUsages(usages, with: [.encrypt, .wrapKey])
            guard !privUsages.isEmpty else {
                throw SubtleCryptoError.syntax(
                    "RSA-OAEP private key must have 'decrypt' or 'unwrapKey' usage"
                )
            }
            let params = try requireRSAGenParams(in: alg.object, operation: "RSA-OAEP", context: context)
            let (privKey, pubKey) = try CryptoRSA.generateKeyPair(
                modulusLength: params.modulusLength,
                publicExponent: params.publicExponent
            )
            let info = KeyAlgorithmInfo.rsa(
                name: "RSA-OAEP",
                modulusLength: params.modulusLength,
                publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent),
                hash: params.hash
            )
            let privState = CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: privUsages,
                material: .rsaPrivate(
                    key: privKey,
                    publicKey: pubKey,
                    modulusBits: params.modulusLength,
                    publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent)
                )
            )
            let pubState = CryptoKeyState(
                type: .public,
                extractable: true,
                algorithm: info,
                usages: pubUsages,
                material: .rsaPublic(
                    key: pubKey,
                    modulusBits: params.modulusLength,
                    publicExponent: CryptoRSA.trimmedUnsigned(params.publicExponent)
                )
            )
            return try makeKeyPairObject(
                publicKey: pubState,
                privateKey: privState,
                prototype: keyPrototype,
                in: context
            )

        default:
            throw SubtleCryptoError.notSupported("generateKey is not supported for '\(alg.name)'")
        }
    }

    // MARK: - 3. importKey

    private static func handleImportKey(
        _ args: [JSValue],
        in context: JSContext,
        keyPrototype: JSObject
    ) throws -> JSValue {
        guard args.count >= 5 else {
            throw SubtleCryptoError.typeError("importKey requires 5 arguments")
        }
        let format = try context.string(args[0])
        let keyData = args[1]
        let alg = try parseAlgorithm(args[2], in: context)
        let extractable = args[3].isTruthy
        let usages = try parseUsages(args[4], in: context)

        let state = try importKeyState(
            format: format,
            keyData: keyData,
            alg: alg,
            extractable: extractable,
            usages: usages,
            in: context
        )
        return makeKeyObject(state, prototype: keyPrototype, in: context)
    }

    private static func importKeyState(
        format: String,
        keyData: JSValue,
        alg: (name: String, object: JSObject?),
        extractable: Bool,
        usages: [CryptoKeyUsage],
        in context: JSContext
    ) throws -> CryptoKeyState {
        guard format == "raw" || format == "pkcs8" || format == "spki" || format == "jwk" else {
            throw SubtleCryptoError.typeError("Unsupported key format '\(format)'")
        }
        let jwk: JSObject?
        let rawBytes: [UInt8]?
        if format == "jwk" {
            guard case .object(let obj) = keyData else {
                throw SubtleCryptoError.typeError("Expected a JWK object")
            }
            jwk = obj
            rawBytes = nil
        } else {
            jwk = nil
            rawBytes = try bufferBytes(keyData, operation: "importKey", in: context)
        }

        switch alg.name {
        case "HMAC":
            let valid = try validateUsages(usages, allowed: [.sign, .verify], allowEmpty: false)
            let hash = try requireHashMember(in: alg.object, operation: "HMAC", context: context)
            let bytes: [UInt8]
            if format == "raw" {
                bytes = rawBytes!
            } else if format == "jwk" {
                let obj = jwk!
                try validateJWKCommon(
                    obj,
                    expectedKty: "oct",
                    expectedAlg: hash.jwkHMACAlg,
                    extractable: extractable,
                    usages: valid,
                    context: context
                )
                bytes = try requireJWKBytes("k", in: obj, context: context)
            } else {
                throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for HMAC")
            }
            let maxBits = bytes.count * 8
            guard maxBits > 0 else {
                throw SubtleCryptoError.data("HMAC key must not be empty")
            }
            let bitLength: Int
            if let explicit = try optionalIntegerMember("length", in: alg.object, context: context) {
                guard explicit > 0, explicit <= maxBits, explicit > maxBits - 8 else {
                    throw SubtleCryptoError.data("Invalid HMAC key length")
                }
                bitLength = explicit
            } else {
                bitLength = maxBits
            }
            return CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .hmac(hash: hash, bitLength: bitLength),
                usages: valid,
                material: .raw(bytes: bytes)
            )

        case "AES-GCM", "AES-CBC", "AES-CTR", "AES-KW":
            let allowed: Set<CryptoKeyUsage> =
                alg.name == "AES-KW"
                ? [.wrapKey, .unwrapKey]
                : [.encrypt, .decrypt, .wrapKey, .unwrapKey]
            let valid = try validateUsages(usages, allowed: allowed, allowEmpty: false)
            let bytes: [UInt8]
            if format == "raw" {
                bytes = rawBytes!
            } else if format == "jwk" {
                let obj = jwk!
                bytes = try requireJWKBytes("k", in: obj, context: context)
                let expectedAlg = jwkAESAlgName(algName: alg.name, bitLength: bytes.count * 8)
                try validateJWKCommon(
                    obj,
                    expectedKty: "oct",
                    expectedAlg: expectedAlg,
                    extractable: extractable,
                    usages: valid,
                    context: context
                )
            } else {
                throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for \(alg.name)")
            }
            guard CryptoAES.validKeyByteLengths.contains(bytes.count) else {
                throw SubtleCryptoError.data("Invalid AES key length: \(bytes.count) bytes")
            }
            return CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .aes(name: alg.name, bitLength: bytes.count * 8),
                usages: valid,
                material: .raw(bytes: bytes)
            )

        case "ChaCha20-Poly1305":
            let valid = try validateUsages(
                usages,
                allowed: [.encrypt, .decrypt, .wrapKey, .unwrapKey],
                allowEmpty: false
            )
            let bytes: [UInt8]
            if format == "raw" {
                bytes = rawBytes!
            } else if format == "jwk" {
                let obj = jwk!
                try validateJWKCommon(
                    obj,
                    expectedKty: "oct",
                    expectedAlg: "C20P",
                    extractable: extractable,
                    usages: valid,
                    context: context
                )
                bytes = try requireJWKBytes("k", in: obj, context: context)
            } else {
                throw SubtleCryptoError.notSupported(
                    "Unsupported format '\(format)' for ChaCha20-Poly1305"
                )
            }
            guard bytes.count == CryptoChaCha20Poly1305.keyByteLength else {
                throw SubtleCryptoError.data(
                    "Invalid ChaCha20-Poly1305 key length: \(bytes.count) bytes"
                )
            }
            return CryptoKeyState(
                type: .secret,
                extractable: extractable,
                algorithm: .chacha20Poly1305,
                usages: valid,
                material: .raw(bytes: bytes)
            )

        case "PBKDF2", "HKDF":
            guard format == "raw" else {
                throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for \(alg.name)")
            }
            guard !extractable else {
                throw SubtleCryptoError.syntax("\(alg.name) keys cannot be extractable")
            }
            let valid = try validateUsages(usages, allowed: [.deriveKey, .deriveBits], allowEmpty: false)
            return CryptoKeyState(
                type: .secret,
                extractable: false,
                algorithm: .kdf(name: alg.name),
                usages: valid,
                material: .raw(bytes: rawBytes!)
            )

        case "ECDSA":
            let curve = try requireCurveMember(in: alg.object, operation: "ECDSA", context: context)
            return try importECKey(
                algName: "ECDSA",
                curve: curve,
                format: format,
                rawBytes: rawBytes,
                jwk: jwk,
                extractable: extractable,
                usages: usages,
                isSigning: true,
                in: context
            )

        case "ECDH":
            let curve = try requireCurveMember(in: alg.object, operation: "ECDH", context: context)
            return try importECKey(
                algName: "ECDH",
                curve: curve,
                format: format,
                rawBytes: rawBytes,
                jwk: jwk,
                extractable: extractable,
                usages: usages,
                isSigning: false,
                in: context
            )

        case "Ed25519":
            return try importOKPKey(
                algName: "Ed25519",
                format: format,
                rawBytes: rawBytes,
                jwk: jwk,
                extractable: extractable,
                usages: usages,
                isSigning: true,
                in: context
            )

        case "X25519":
            return try importOKPKey(
                algName: "X25519",
                format: format,
                rawBytes: rawBytes,
                jwk: jwk,
                extractable: extractable,
                usages: usages,
                isSigning: false,
                in: context
            )

        case "RSASSA-PKCS1-v1_5", "RSA-PSS", "RSA-OAEP":
            let hash = try requireHashMember(in: alg.object, operation: alg.name, context: context)
            guard !hash.isSHA3 else {
                throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for \(alg.name)")
            }
            return try importRSAKey(
                algName: alg.name,
                hash: hash,
                format: format,
                rawBytes: rawBytes,
                jwk: jwk,
                extractable: extractable,
                usages: usages,
                in: context
            )

        default:
            throw SubtleCryptoError.notSupported("importKey is not supported for '\(alg.name)'")
        }
    }

    // MARK: - 4. exportKey

    private static func handleExportKey(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 2 else {
            throw SubtleCryptoError.typeError("exportKey requires 2 arguments")
        }
        let format = try context.string(args[0])
        let key = try requireKeyArg(args[1])
        guard format == "raw" || format == "pkcs8" || format == "spki" || format == "jwk" else {
            throw SubtleCryptoError.typeError("Unsupported key format '\(format)'")
        }
        guard key.extractable else {
            throw SubtleCryptoError.invalidAccess("Key is not extractable")
        }
        return try exportKeyValue(format: format, key: key, in: context)
    }

    private static func exportKeyValue(format: String, key: CryptoKeyState, in context: JSContext) throws
        -> JSValue
    {
        if format == "jwk" {
            return .object(try exportJWK(key: key, in: context))
        }
        switch key.material {
        case .raw(let bytes):
            guard format == "raw" else {
                throw SubtleCryptoError.notSupported(
                    "Format '\(format)' is not supported for '\(key.algorithm.name)'"
                )
            }
            return try context.makeArrayBuffer(copying: bytes)

        case .ecdsaPublic(_, let x963, let spki), .ecdhPublic(_, let x963, let spki):
            switch format {
            case "raw": return try context.makeArrayBuffer(copying: x963)
            case "spki": return try context.makeArrayBuffer(copying: spki)
            default:
                throw SubtleCryptoError.invalidAccess("Public keys cannot be exported as '\(format)'")
            }

        case .ecdsaPrivate(_, _, let pkcs8), .ecdhPrivate(_, _, let pkcs8):
            guard format == "pkcs8" else {
                throw SubtleCryptoError.invalidAccess("Private keys cannot be exported as '\(format)'")
            }
            return try context.makeArrayBuffer(copying: pkcs8)

        case .ed25519Public(let raw):
            switch format {
            case "raw": return try context.makeArrayBuffer(copying: raw)
            case "spki":
                return try context.makeArrayBuffer(
                    copying: CryptoASN1.wrapOKPPublicKey(oid: CryptoASN1.oidEd25519, raw: raw)
                )
            default:
                throw SubtleCryptoError.invalidAccess("Public keys cannot be exported as '\(format)'")
            }

        case .ed25519Private(let raw, _):
            guard format == "pkcs8" else {
                throw SubtleCryptoError.invalidAccess("Private keys cannot be exported as '\(format)'")
            }
            return try context.makeArrayBuffer(
                copying: CryptoASN1.wrapOKPPrivateKey(oid: CryptoASN1.oidEd25519, raw: raw)
            )

        case .x25519Public(let raw):
            switch format {
            case "raw": return try context.makeArrayBuffer(copying: raw)
            case "spki":
                return try context.makeArrayBuffer(
                    copying: CryptoASN1.wrapOKPPublicKey(oid: CryptoASN1.oidX25519, raw: raw)
                )
            default:
                throw SubtleCryptoError.invalidAccess("Public keys cannot be exported as '\(format)'")
            }

        case .x25519Private(let raw, _):
            guard format == "pkcs8" else {
                throw SubtleCryptoError.invalidAccess("Private keys cannot be exported as '\(format)'")
            }
            return try context.makeArrayBuffer(
                copying: CryptoASN1.wrapOKPPrivateKey(oid: CryptoASN1.oidX25519, raw: raw)
            )

        case .rsaPublic(let secKey, _, _):
            guard format == "spki" else {
                throw SubtleCryptoError.invalidAccess("RSA public keys can only be exported as spki or jwk")
            }
            let pkcs1 = try CryptoRSA.exportExternal(secKey)
            let spki = CryptoASN1.wrapSPKI(
                oid: CryptoASN1.oidRSAEncryption,
                includeNull: true,
                keyBytes: pkcs1
            )
            return try context.makeArrayBuffer(copying: spki)

        case .rsaPrivate(let secKey, _, _, _):
            guard format == "pkcs8" else {
                throw SubtleCryptoError.invalidAccess("RSA private keys can only be exported as pkcs8 or jwk")
            }
            let pkcs1 = try CryptoRSA.exportExternal(secKey)
            let pkcs8 = CryptoASN1.wrapPKCS8(
                oid: CryptoASN1.oidRSAEncryption,
                includeNull: true,
                privateKeyBytes: pkcs1
            )
            return try context.makeArrayBuffer(copying: pkcs8)
        }
    }

    // MARK: - 5. sign & 6. verify

    private static func handleSign(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 3 else {
            throw SubtleCryptoError.typeError("sign requires 3 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let key = try requireKeyArg(args[1])
        let data = try bufferBytes(args[2], operation: "sign", in: context)

        try checkAlgorithmMatch(alg.name, key: key)
        try checkUsage(key, requires: .sign)

        let signature: [UInt8]
        switch key.material {
        case .raw(let keyBytes):
            guard case .hmac(let hash, _) = key.algorithm else {
                throw SubtleCryptoError.notSupported("sign is not supported for '\(alg.name)'")
            }
            signature = CryptoHMAC.sign(hash, key: keyBytes, data: data)

        case .ecdsaPrivate(let curve, let x963, _):
            let hash = try requireHashMember(in: alg.object, operation: "ECDSA", context: context)
            guard !hash.isSHA3 else {
                throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for ECDSA")
            }
            signature = try signECDSA(curve: curve, x963: x963, hash: hash, data: data)

        case .ed25519Private(let raw, _):
            guard let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
                let sig = try? priv.signature(for: data)
            else {
                throw SubtleCryptoError.operation("Ed25519 signing failed")
            }
            signature = [UInt8](sig)

        case .rsaPrivate(let secKey, _, let modulusBits, _):
            switch key.algorithm {
            case .rsa("RSASSA-PKCS1-v1_5", _, _, let hash):
                signature = try CryptoRSA.signPKCS1v15(key: secKey, hash: hash, data: data)
            case .rsa("RSA-PSS", _, _, let hash):
                let saltLength = try requireIntegerMember(
                    "saltLength",
                    in: alg.object,
                    operation: "RSA-PSS",
                    context: context
                )
                signature = try CryptoRSA.signPSS(
                    key: secKey,
                    hash: hash,
                    modulusBits: modulusBits,
                    saltLength: saltLength,
                    data: data
                )
            default:
                throw SubtleCryptoError.notSupported("sign is not supported for '\(alg.name)'")
            }

        default:
            throw SubtleCryptoError.invalidAccess("Invalid key type for sign")
        }
        return try context.makeArrayBuffer(copying: signature)
    }

    private static func handleVerify(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 4 else {
            throw SubtleCryptoError.typeError("verify requires 4 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let key = try requireKeyArg(args[1])
        let signature = try bufferBytes(args[2], operation: "verify", in: context)
        let data = try bufferBytes(args[3], operation: "verify", in: context)

        try checkAlgorithmMatch(alg.name, key: key)
        try checkUsage(key, requires: .verify)

        let valid: Bool
        switch key.material {
        case .raw(let keyBytes):
            guard case .hmac(let hash, _) = key.algorithm else {
                throw SubtleCryptoError.notSupported("verify is not supported for '\(alg.name)'")
            }
            valid = CryptoHMAC.verify(hash, key: keyBytes, signature: signature, data: data)

        case .ecdsaPublic(let curve, let x963, _):
            let hash = try requireHashMember(in: alg.object, operation: "ECDSA", context: context)
            guard !hash.isSHA3 else {
                throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for ECDSA")
            }
            valid = verifyECDSA(curve: curve, x963: x963, hash: hash, signature: signature, data: data)

        case .ed25519Public(let raw):
            guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
                return .boolean(false)
            }
            valid = pub.isValidSignature(signature, for: data)

        case .rsaPublic(let secKey, let modulusBits, _):
            switch key.algorithm {
            case .rsa("RSASSA-PKCS1-v1_5", _, _, let hash):
                valid = CryptoRSA.verifyPKCS1v15(
                    key: secKey,
                    hash: hash,
                    signature: signature,
                    data: data
                )
            case .rsa("RSA-PSS", _, _, let hash):
                let saltLength = try requireIntegerMember(
                    "saltLength",
                    in: alg.object,
                    operation: "RSA-PSS",
                    context: context
                )
                valid = CryptoRSA.verifyPSS(
                    key: secKey,
                    hash: hash,
                    modulusBits: modulusBits,
                    saltLength: saltLength,
                    signature: signature,
                    data: data
                )
            default:
                throw SubtleCryptoError.notSupported("verify is not supported for '\(alg.name)'")
            }

        default:
            throw SubtleCryptoError.invalidAccess("Invalid key type for verify")
        }
        return .boolean(valid)
    }

    // MARK: - 7. encrypt & 8. decrypt

    private static func handleEncrypt(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 3 else {
            throw SubtleCryptoError.typeError("encrypt requires 3 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let key = try requireKeyArg(args[1])
        let data = try bufferBytes(args[2], operation: "encrypt", in: context)

        try checkAlgorithmMatch(alg.name, key: key)
        try checkUsage(key, requires: .encrypt)

        let ciphertext = try performEncrypt(alg: alg, key: key, plaintext: data, in: context)
        return try context.makeArrayBuffer(copying: ciphertext)
    }

    private static func handleDecrypt(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 3 else {
            throw SubtleCryptoError.typeError("decrypt requires 3 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let key = try requireKeyArg(args[1])
        let data = try bufferBytes(args[2], operation: "decrypt", in: context)

        try checkAlgorithmMatch(alg.name, key: key)
        try checkUsage(key, requires: .decrypt)

        let plaintext = try performDecrypt(alg: alg, key: key, ciphertext: data, in: context)
        return try context.makeArrayBuffer(copying: plaintext)
    }

    private static func performEncrypt(
        alg: (name: String, object: JSObject?),
        key: CryptoKeyState,
        plaintext: [UInt8],
        in context: JSContext
    ) throws -> [UInt8] {
        switch (alg.name, key.material) {
        case ("AES-GCM", .raw(let keyBytes)):
            let iv = try requireBufferMember("iv", in: alg.object, operation: "AES-GCM", context: context)
            let aad =
                try optionalBufferMember(
                    "additionalData",
                    in: alg.object,
                    operation: "AES-GCM",
                    context: context
                ) ?? []
            let tagLength = try optionalIntegerMember("tagLength", in: alg.object, context: context) ?? 128
            return try CryptoAES.encryptGCM(
                key: keyBytes,
                iv: iv,
                additionalData: aad,
                tagLength: tagLength,
                plaintext: plaintext
            )

        case ("ChaCha20-Poly1305", .raw(let keyBytes)):
            let iv = try requireBufferMember(
                "iv",
                in: alg.object,
                operation: "ChaCha20-Poly1305",
                context: context
            )
            let aad =
                try optionalBufferMember(
                    "additionalData",
                    in: alg.object,
                    operation: "ChaCha20-Poly1305",
                    context: context
                ) ?? []
            return try CryptoChaCha20Poly1305.encrypt(
                key: keyBytes,
                iv: iv,
                additionalData: aad,
                plaintext: plaintext
            )

        case ("AES-CBC", .raw(let keyBytes)):
            let iv = try requireBufferMember("iv", in: alg.object, operation: "AES-CBC", context: context)
            return try CryptoAES.encryptCBC(key: keyBytes, iv: iv, plaintext: plaintext)

        case ("AES-CTR", .raw(let keyBytes)):
            let counter = try requireBufferMember(
                "counter",
                in: alg.object,
                operation: "AES-CTR",
                context: context
            )
            let length = try requireIntegerMember(
                "length",
                in: alg.object,
                operation: "AES-CTR",
                context: context
            )
            return try CryptoAES.cryptCTR(
                key: keyBytes,
                initialCounter: counter,
                length: length,
                data: plaintext
            )

        case ("RSA-OAEP", .rsaPublic(let secKey, let modulusBits, _)):
            guard case .rsa("RSA-OAEP", _, _, let hash) = key.algorithm else {
                throw SubtleCryptoError.invalidAccess("Invalid RSA key algorithm")
            }
            let label =
                try optionalBufferMember("label", in: alg.object, operation: "RSA-OAEP", context: context)
                ?? []
            return try CryptoRSA.encryptOAEP(
                key: secKey,
                hash: hash,
                modulusBits: modulusBits,
                label: label,
                plaintext: plaintext
            )

        default:
            throw SubtleCryptoError.notSupported("encrypt is not supported for '\(alg.name)'")
        }
    }

    private static func performDecrypt(
        alg: (name: String, object: JSObject?),
        key: CryptoKeyState,
        ciphertext: [UInt8],
        in context: JSContext
    ) throws -> [UInt8] {
        switch (alg.name, key.material) {
        case ("AES-GCM", .raw(let keyBytes)):
            let iv = try requireBufferMember("iv", in: alg.object, operation: "AES-GCM", context: context)
            let aad =
                try optionalBufferMember(
                    "additionalData",
                    in: alg.object,
                    operation: "AES-GCM",
                    context: context
                ) ?? []
            let tagLength = try optionalIntegerMember("tagLength", in: alg.object, context: context) ?? 128
            return try CryptoAES.decryptGCM(
                key: keyBytes,
                iv: iv,
                additionalData: aad,
                tagLength: tagLength,
                ciphertextAndTag: ciphertext
            )

        case ("ChaCha20-Poly1305", .raw(let keyBytes)):
            let iv = try requireBufferMember(
                "iv",
                in: alg.object,
                operation: "ChaCha20-Poly1305",
                context: context
            )
            let aad =
                try optionalBufferMember(
                    "additionalData",
                    in: alg.object,
                    operation: "ChaCha20-Poly1305",
                    context: context
                ) ?? []
            return try CryptoChaCha20Poly1305.decrypt(
                key: keyBytes,
                iv: iv,
                additionalData: aad,
                ciphertextAndTag: ciphertext
            )

        case ("AES-CBC", .raw(let keyBytes)):
            let iv = try requireBufferMember("iv", in: alg.object, operation: "AES-CBC", context: context)
            return try CryptoAES.decryptCBC(key: keyBytes, iv: iv, ciphertext: ciphertext)

        case ("AES-CTR", .raw(let keyBytes)):
            let counter = try requireBufferMember(
                "counter",
                in: alg.object,
                operation: "AES-CTR",
                context: context
            )
            let length = try requireIntegerMember(
                "length",
                in: alg.object,
                operation: "AES-CTR",
                context: context
            )
            return try CryptoAES.cryptCTR(
                key: keyBytes,
                initialCounter: counter,
                length: length,
                data: ciphertext
            )

        case ("RSA-OAEP", .rsaPrivate(let secKey, _, let modulusBits, _)):
            guard case .rsa("RSA-OAEP", _, _, let hash) = key.algorithm else {
                throw SubtleCryptoError.invalidAccess("Invalid RSA key algorithm")
            }
            let label =
                try optionalBufferMember("label", in: alg.object, operation: "RSA-OAEP", context: context)
                ?? []
            return try CryptoRSA.decryptOAEP(
                key: secKey,
                hash: hash,
                modulusBits: modulusBits,
                label: label,
                ciphertext: ciphertext
            )

        default:
            throw SubtleCryptoError.notSupported("decrypt is not supported for '\(alg.name)'")
        }
    }

    // MARK: - 9. deriveBits & 10. deriveKey

    private static func handleDeriveBits(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 2 else {
            throw SubtleCryptoError.typeError("deriveBits requires at least 2 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let baseKey = try requireKeyArg(args[1])
        let requestedBits = try parseOptionalLength(args.count >= 3 ? args[2] : .undefined, in: context)

        try checkAlgorithmMatch(alg.name, key: baseKey)
        try checkUsage(baseKey, requires: .deriveBits)

        let bits = try performDeriveBits(
            alg: alg,
            baseKey: baseKey,
            bitLength: requestedBits,
            in: context
        )
        return try context.makeArrayBuffer(copying: bits)
    }

    private static func handleDeriveKey(
        _ args: [JSValue],
        in context: JSContext,
        keyPrototype: JSObject
    ) throws -> JSValue {
        guard args.count >= 5 else {
            throw SubtleCryptoError.typeError("deriveKey requires 5 arguments")
        }
        let alg = try parseAlgorithm(args[0], in: context)
        let baseKey = try requireKeyArg(args[1])
        let derivedAlg = try parseAlgorithm(args[2], in: context)
        let extractable = args[3].isTruthy
        let usages = try parseUsages(args[4], in: context)

        try checkAlgorithmMatch(alg.name, key: baseKey)
        try checkUsage(baseKey, requires: .deriveKey)

        let derivedBitLength: Int
        switch derivedAlg.name {
        case "AES-GCM", "AES-CBC", "AES-CTR", "AES-KW":
            let len = try requireIntegerMember(
                "length",
                in: derivedAlg.object,
                operation: derivedAlg.name,
                context: context
            )
            guard len == 128 || len == 192 || len == 256 else {
                throw SubtleCryptoError.operation("Derived AES key length must be 128, 192, or 256")
            }
            derivedBitLength = len
        case "ChaCha20-Poly1305":
            derivedBitLength = CryptoChaCha20Poly1305.keyByteLength * 8
        case "HMAC":
            let hash = try requireHashMember(in: derivedAlg.object, operation: "HMAC", context: context)
            if let len = try optionalIntegerMember("length", in: derivedAlg.object, context: context) {
                guard len > 0 else {
                    throw SubtleCryptoError.operation("Derived HMAC key length must be greater than 0")
                }
                derivedBitLength = len
            } else {
                derivedBitLength = hash.blockBitLength
            }
        default:
            throw SubtleCryptoError.notSupported("deriveKey target '\(derivedAlg.name)' is not supported")
        }

        let secretBytes = try performDeriveBits(
            alg: alg,
            baseKey: baseKey,
            bitLength: derivedBitLength,
            in: context
        )
        let derivedState = try importKeyState(
            format: "raw",
            keyData: try context.makeArrayBuffer(copying: secretBytes),
            alg: derivedAlg,
            extractable: extractable,
            usages: usages,
            in: context
        )
        return makeKeyObject(derivedState, prototype: keyPrototype, in: context)
    }

    private static func parseOptionalLength(_ value: JSValue, in context: JSContext) throws -> Int? {
        if isNullOrUndefined(value) { return nil }
        let num = try context.number(value)
        guard num.isFinite, num >= 0, num <= Double(Int32.max) else {
            throw SubtleCryptoError.operation("Invalid deriveBits length")
        }
        return Int(num)
    }

    private static func performDeriveBits(
        alg: (name: String, object: JSObject?),
        baseKey: CryptoKeyState,
        bitLength: Int?,
        in context: JSContext
    ) throws -> [UInt8] {
        switch (alg.name, baseKey.material) {
        case ("PBKDF2", .raw(let password)):
            guard let bitLength else {
                throw SubtleCryptoError.operation("PBKDF2 requires a non-null length")
            }
            let salt = try requireBufferMember("salt", in: alg.object, operation: "PBKDF2", context: context)
            let iterations = try requireIntegerMember(
                "iterations",
                in: alg.object,
                operation: "PBKDF2",
                context: context
            )
            let hash = try requireHashMember(in: alg.object, operation: "PBKDF2", context: context)
            guard iterations >= 1, iterations <= Int(UInt32.max) else {
                throw SubtleCryptoError.operation("PBKDF2 iterations must be at least 1")
            }
            return try CryptoKDF.derivePBKDF2(
                password: password,
                salt: salt,
                iterations: UInt32(iterations),
                hash: hash,
                bitLength: bitLength
            )

        case ("HKDF", .raw(let ikm)):
            guard let bitLength else {
                throw SubtleCryptoError.operation("HKDF requires a non-null length")
            }
            let hash = try requireHashMember(in: alg.object, operation: "HKDF", context: context)
            let salt = try requireBufferMember("salt", in: alg.object, operation: "HKDF", context: context)
            let info = try requireBufferMember("info", in: alg.object, operation: "HKDF", context: context)
            return try CryptoKDF.deriveHKDF(
                ikm: ikm,
                salt: salt,
                info: info,
                hash: hash,
                bitLength: bitLength
            )

        case ("ECDH", .ecdhPrivate(let curve, let privX963, _)):
            guard let obj = alg.object else {
                throw SubtleCryptoError.typeError("ECDH deriveBits requires a 'public' CryptoKey")
            }
            let pubValue = try context.property("public", of: .object(obj))
            let pubKey = try requireKeyArg(pubValue, label: "CryptoKey")
            guard pubKey.type == .public,
                case .ecdhPublic(let pubCurve, let pubX963, _) = pubKey.material
            else {
                throw SubtleCryptoError.invalidAccess("ECDH requires a public ECDH CryptoKey")
            }
            guard pubCurve == curve else {
                throw SubtleCryptoError.invalidAccess("ECDH keys must use the same curve")
            }
            let secret = try deriveECDH(curve: curve, privateX963: privX963, publicX963: pubX963)
            return try truncateDerivedBits(secret, requestedBits: bitLength)

        case ("X25519", .x25519Private(let privRaw, _)):
            guard let obj = alg.object else {
                throw SubtleCryptoError.typeError("X25519 deriveBits requires a 'public' CryptoKey")
            }
            let pubValue = try context.property("public", of: .object(obj))
            let pubKey = try requireKeyArg(pubValue, label: "CryptoKey")
            guard pubKey.type == .public, case .x25519Public(let pubRaw) = pubKey.material else {
                throw SubtleCryptoError.invalidAccess("X25519 requires a public X25519 CryptoKey")
            }
            guard let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privRaw),
                let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubRaw),
                let shared = try? priv.sharedSecretFromKeyAgreement(with: pub)
            else {
                throw SubtleCryptoError.operation("X25519 key agreement failed")
            }
            let secret = shared.withUnsafeBytes { Array($0) }
            return try truncateDerivedBits(secret, requestedBits: bitLength)

        default:
            throw SubtleCryptoError.notSupported("deriveBits is not supported for '\(alg.name)'")
        }
    }

    private static func truncateDerivedBits(_ secret: [UInt8], requestedBits: Int?) throws -> [UInt8] {
        guard let length = requestedBits else { return secret }
        if length == 0 { return [] }
        let availableBits = secret.count * 8
        guard length <= availableBits else {
            throw SubtleCryptoError.operation("Requested bit length exceeds shared secret size")
        }
        let byteLength = (length + 7) / 8
        var out = Array(secret.prefix(byteLength))
        let unusedBits = byteLength * 8 - length
        if unusedBits > 0 {
            out[out.count - 1] &= UInt8(0xFF) << unusedBits
        }
        return out
    }

    // MARK: - 11. wrapKey & 12. unwrapKey

    private static func handleWrapKey(_ args: [JSValue], in context: JSContext) throws -> JSValue {
        guard args.count >= 4 else {
            throw SubtleCryptoError.typeError("wrapKey requires 4 arguments")
        }
        let format = try context.string(args[0])
        let key = try requireKeyArg(args[1])
        let wrappingKey = try requireKeyArg(args[2])
        let wrapAlg = try parseAlgorithm(args[3], in: context)

        guard format == "raw" || format == "pkcs8" || format == "spki" || format == "jwk" else {
            throw SubtleCryptoError.typeError("Unsupported key format '\(format)'")
        }
        try checkAlgorithmMatch(wrapAlg.name, key: wrappingKey)
        try checkUsage(wrappingKey, requires: .wrapKey)
        guard key.extractable else {
            throw SubtleCryptoError.invalidAccess("Key to be wrapped is not extractable")
        }

        let exportedValue = try exportKeyValue(format: format, key: key, in: context)
        let bytesToWrap: [UInt8]
        if format == "jwk" {
            guard let json = try context.stringifyJSON(exportedValue) else {
                throw SubtleCryptoError.operation("Failed to serialize JWK")
            }
            bytesToWrap = Array(json.utf8)
        } else {
            bytesToWrap = try context.copiedArrayBufferBytes(exportedValue)
        }

        let wrapped: [UInt8]
        if wrapAlg.name == "AES-KW" {
            guard case .raw(let wrapKeyBytes) = wrappingKey.material else {
                throw SubtleCryptoError.invalidAccess("Invalid wrapping key")
            }
            wrapped = try CryptoAES.wrapKW(key: wrapKeyBytes, plaintext: bytesToWrap)
        } else {
            wrapped = try performEncrypt(
                alg: wrapAlg,
                key: wrappingKey,
                plaintext: bytesToWrap,
                in: context
            )
        }
        return try context.makeArrayBuffer(copying: wrapped)
    }

    private static func handleUnwrapKey(
        _ args: [JSValue],
        in context: JSContext,
        keyPrototype: JSObject
    ) throws -> JSValue {
        guard args.count >= 7 else {
            throw SubtleCryptoError.typeError("unwrapKey requires 7 arguments")
        }
        let format = try context.string(args[0])
        let wrappedData = try bufferBytes(args[1], operation: "unwrapKey", in: context)
        let unwrappingKey = try requireKeyArg(args[2])
        let unwrapAlg = try parseAlgorithm(args[3], in: context)
        let unwrappedKeyAlg = try parseAlgorithm(args[4], in: context)
        let extractable = args[5].isTruthy
        let usages = try parseUsages(args[6], in: context)

        guard format == "raw" || format == "pkcs8" || format == "spki" || format == "jwk" else {
            throw SubtleCryptoError.typeError("Unsupported key format '\(format)'")
        }
        try checkAlgorithmMatch(unwrapAlg.name, key: unwrappingKey)
        try checkUsage(unwrappingKey, requires: .unwrapKey)

        let unwrappedBytes: [UInt8]
        if unwrapAlg.name == "AES-KW" {
            guard case .raw(let unwrapKeyBytes) = unwrappingKey.material else {
                throw SubtleCryptoError.invalidAccess("Invalid unwrapping key")
            }
            unwrappedBytes = try CryptoAES.unwrapKW(key: unwrapKeyBytes, ciphertext: wrappedData)
        } else {
            unwrappedBytes = try performDecrypt(
                alg: unwrapAlg,
                key: unwrappingKey,
                ciphertext: wrappedData,
                in: context
            )
        }

        let keyDataValue: JSValue
        if format == "jwk" {
            guard let jsonText = String(bytes: unwrappedBytes, encoding: .utf8) else {
                throw SubtleCryptoError.data("Unwrapped JWK is not valid UTF-8")
            }
            do {
                keyDataValue = try context.parseJSON(jsonText)
            } catch {
                throw SubtleCryptoError.data("Unwrapped JWK is not valid JSON")
            }
        } else {
            keyDataValue = try context.makeArrayBuffer(copying: unwrappedBytes)
        }

        let state = try importKeyState(
            format: format,
            keyData: keyDataValue,
            alg: unwrappedKeyAlg,
            extractable: extractable,
            usages: usages,
            in: context
        )
        return makeKeyObject(state, prototype: keyPrototype, in: context)
    }

    // MARK: - EC Helpers (P-256 / P-384 / P-521)

    private static func generateECDSA(curve: CryptoCurve) -> (
        privX963: [UInt8], privPKCS8: [UInt8], pubX963: [UInt8], pubSPKI: [UInt8]
    ) {
        switch curve {
        case .p256:
            let k = P256.Signing.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        case .p384:
            let k = P384.Signing.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        case .p521:
            let k = P521.Signing.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        }
    }

    private static func generateECDH(curve: CryptoCurve) -> (
        privX963: [UInt8], privPKCS8: [UInt8], pubX963: [UInt8], pubSPKI: [UInt8]
    ) {
        switch curve {
        case .p256:
            let k = P256.KeyAgreement.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        case .p384:
            let k = P384.KeyAgreement.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        case .p521:
            let k = P521.KeyAgreement.PrivateKey()
            return (
                [UInt8](k.x963Representation),
                [UInt8](k.derRepresentation),
                [UInt8](k.publicKey.x963Representation),
                [UInt8](k.publicKey.derRepresentation)
            )
        }
    }

    private static func signECDSA(
        curve: CryptoCurve,
        x963: [UInt8],
        hash: CryptoHash,
        data: [UInt8]
    ) throws -> [UInt8] {
        do {
            switch curve {
            case .p256:
                let priv = try P256.Signing.PrivateKey(x963Representation: x963)
                switch hash {
                case .sha1:
                    return [UInt8](try priv.signature(for: Insecure.SHA1.hash(data: data)).rawRepresentation)
                case .sha256:
                    return [UInt8](try priv.signature(for: SHA256.hash(data: data)).rawRepresentation)
                case .sha384:
                    return [UInt8](try priv.signature(for: SHA384.hash(data: data)).rawRepresentation)
                case .sha512:
                    return [UInt8](try priv.signature(for: SHA512.hash(data: data)).rawRepresentation)
                case .sha3_256, .sha3_384, .sha3_512:
                    throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for ECDSA")
                }
            case .p384:
                let priv = try P384.Signing.PrivateKey(x963Representation: x963)
                switch hash {
                case .sha1:
                    return [UInt8](try priv.signature(for: Insecure.SHA1.hash(data: data)).rawRepresentation)
                case .sha256:
                    return [UInt8](try priv.signature(for: SHA256.hash(data: data)).rawRepresentation)
                case .sha384:
                    return [UInt8](try priv.signature(for: SHA384.hash(data: data)).rawRepresentation)
                case .sha512:
                    return [UInt8](try priv.signature(for: SHA512.hash(data: data)).rawRepresentation)
                case .sha3_256, .sha3_384, .sha3_512:
                    throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for ECDSA")
                }
            case .p521:
                let priv = try P521.Signing.PrivateKey(x963Representation: x963)
                switch hash {
                case .sha1:
                    return [UInt8](try priv.signature(for: Insecure.SHA1.hash(data: data)).rawRepresentation)
                case .sha256:
                    return [UInt8](try priv.signature(for: SHA256.hash(data: data)).rawRepresentation)
                case .sha384:
                    return [UInt8](try priv.signature(for: SHA384.hash(data: data)).rawRepresentation)
                case .sha512:
                    return [UInt8](try priv.signature(for: SHA512.hash(data: data)).rawRepresentation)
                case .sha3_256, .sha3_384, .sha3_512:
                    throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for ECDSA")
                }
            }
        } catch {
            throw SubtleCryptoError.operation("ECDSA signing failed")
        }
    }

    private static func verifyECDSA(
        curve: CryptoCurve,
        x963: [UInt8],
        hash: CryptoHash,
        signature: [UInt8],
        data: [UInt8]
    ) -> Bool {
        let expectedLen = curve.coordinateByteLength * 2
        guard signature.count == expectedLen else { return false }
        switch curve {
        case .p256:
            guard let pub = try? P256.Signing.PublicKey(x963Representation: x963),
                let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature)
            else { return false }
            return switch hash {
            case .sha1: pub.isValidSignature(sig, for: Insecure.SHA1.hash(data: data))
            case .sha256: pub.isValidSignature(sig, for: SHA256.hash(data: data))
            case .sha384: pub.isValidSignature(sig, for: SHA384.hash(data: data))
            case .sha512: pub.isValidSignature(sig, for: SHA512.hash(data: data))
            case .sha3_256, .sha3_384, .sha3_512: false
            }
        case .p384:
            guard let pub = try? P384.Signing.PublicKey(x963Representation: x963),
                let sig = try? P384.Signing.ECDSASignature(rawRepresentation: signature)
            else { return false }
            return switch hash {
            case .sha1: pub.isValidSignature(sig, for: Insecure.SHA1.hash(data: data))
            case .sha256: pub.isValidSignature(sig, for: SHA256.hash(data: data))
            case .sha384: pub.isValidSignature(sig, for: SHA384.hash(data: data))
            case .sha512: pub.isValidSignature(sig, for: SHA512.hash(data: data))
            case .sha3_256, .sha3_384, .sha3_512: false
            }
        case .p521:
            guard let pub = try? P521.Signing.PublicKey(x963Representation: x963),
                let sig = try? P521.Signing.ECDSASignature(rawRepresentation: signature)
            else { return false }
            return switch hash {
            case .sha1: pub.isValidSignature(sig, for: Insecure.SHA1.hash(data: data))
            case .sha256: pub.isValidSignature(sig, for: SHA256.hash(data: data))
            case .sha384: pub.isValidSignature(sig, for: SHA384.hash(data: data))
            case .sha512: pub.isValidSignature(sig, for: SHA512.hash(data: data))
            case .sha3_256, .sha3_384, .sha3_512: false
            }
        }
    }

    private static func deriveECDH(
        curve: CryptoCurve,
        privateX963: [UInt8],
        publicX963: [UInt8]
    ) throws -> [UInt8] {
        do {
            switch curve {
            case .p256:
                let priv = try P256.KeyAgreement.PrivateKey(x963Representation: privateX963)
                let pub = try P256.KeyAgreement.PublicKey(x963Representation: publicX963)
                return try priv.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Array($0) }
            case .p384:
                let priv = try P384.KeyAgreement.PrivateKey(x963Representation: privateX963)
                let pub = try P384.KeyAgreement.PublicKey(x963Representation: publicX963)
                return try priv.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Array($0) }
            case .p521:
                let priv = try P521.KeyAgreement.PrivateKey(x963Representation: privateX963)
                let pub = try P521.KeyAgreement.PublicKey(x963Representation: publicX963)
                return try priv.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Array($0) }
            }
        } catch {
            throw SubtleCryptoError.operation("ECDH key agreement failed")
        }
    }

    // MARK: - Asymmetric Import Helpers

    private static func importECKey(
        algName: String,
        curve: CryptoCurve,
        format: String,
        rawBytes: [UInt8]?,
        jwk: JSObject?,
        extractable: Bool,
        usages: [CryptoKeyUsage],
        isSigning: Bool,
        in context: JSContext
    ) throws -> CryptoKeyState {
        let info = KeyAlgorithmInfo.ec(name: algName, curve: curve)
        let allowedPrivate: Set<CryptoKeyUsage> = isSigning ? [.sign] : [.deriveKey, .deriveBits]
        let allowedPublic: Set<CryptoKeyUsage> = isSigning ? [.verify] : []

        switch format {
        case "raw":
            let valid = try validateUsages(usages, allowed: allowedPublic, allowEmpty: true)
            let x963 = rawBytes!
            let (normX963, spki) = try parseECPublicX963(curve: curve, x963: x963)
            return CryptoKeyState(
                type: .public,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning
                    ? .ecdsaPublic(curve: curve, x963: normX963, spki: spki)
                    : .ecdhPublic(curve: curve, x963: normX963, spki: spki)
            )

        case "spki":
            let valid = try validateUsages(usages, allowed: allowedPublic, allowEmpty: true)
            let spki = rawBytes!
            let (normX963, normSPKI) = try parseECPublicSPKI(curve: curve, spki: spki)
            return CryptoKeyState(
                type: .public,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning
                    ? .ecdsaPublic(curve: curve, x963: normX963, spki: normSPKI)
                    : .ecdhPublic(curve: curve, x963: normX963, spki: normSPKI)
            )

        case "pkcs8":
            let valid = try validateUsages(usages, allowed: allowedPrivate, allowEmpty: false)
            let pkcs8 = rawBytes!
            let (privX963, normPKCS8) = try parseECPrivatePKCS8(curve: curve, pkcs8: pkcs8)
            return CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning
                    ? .ecdsaPrivate(curve: curve, x963: privX963, pkcs8: normPKCS8)
                    : .ecdhPrivate(curve: curve, x963: privX963, pkcs8: normPKCS8)
            )

        case "jwk":
            let obj = jwk!
            let hasD =
                try context.hasProperty("d", of: .object(obj))
                && !isUndefined(try context.property("d", of: .object(obj)))
            let valid = try validateUsages(
                usages,
                allowed: hasD ? allowedPrivate : allowedPublic,
                allowEmpty: !hasD
            )
            try validateJWKCommon(
                obj,
                expectedKty: "EC",
                expectedAlg: isSigning ? curve.jwkECDSAAlg : nil,
                extractable: extractable,
                usages: valid,
                context: context
            )
            let crv = try requireJWKString("crv", in: obj, context: context)
            guard crv == curve.rawValue else {
                throw SubtleCryptoError.data("JWK crv '\(crv)' does not match '\(curve.rawValue)'")
            }
            let cLen = curve.coordinateByteLength
            let x = try requireJWKBytes("x", in: obj, context: context)
            let y = try requireJWKBytes("y", in: obj, context: context)
            guard x.count == cLen, y.count == cLen else {
                throw SubtleCryptoError.data("Invalid EC JWK coordinate length")
            }
            if hasD {
                let d = try requireJWKBytes("d", in: obj, context: context)
                guard d.count == cLen else {
                    throw SubtleCryptoError.data("Invalid EC JWK private scalar length")
                }
                let x963 = [0x04] + x + y + d
                let (normX963, pkcs8) = try parseECPrivateX963(curve: curve, x963: x963)
                return CryptoKeyState(
                    type: .private,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: isSigning
                        ? .ecdsaPrivate(curve: curve, x963: normX963, pkcs8: pkcs8)
                        : .ecdhPrivate(curve: curve, x963: normX963, pkcs8: pkcs8)
                )
            } else {
                let x963 = [0x04] + x + y
                let (normX963, spki) = try parseECPublicX963(curve: curve, x963: x963)
                return CryptoKeyState(
                    type: .public,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: isSigning
                        ? .ecdsaPublic(curve: curve, x963: normX963, spki: spki)
                        : .ecdhPublic(curve: curve, x963: normX963, spki: spki)
                )
            }

        default:
            throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for \(algName)")
        }
    }

    private static func parseECPublicX963(curve: CryptoCurve, x963: [UInt8]) throws -> (
        x963: [UInt8], spki: [UInt8]
    ) {
        do {
            switch curve {
            case .p256:
                let k = try P256.Signing.PublicKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p384:
                let k = try P384.Signing.PublicKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p521:
                let k = try P521.Signing.PublicKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            }
        } catch {
            throw SubtleCryptoError.data("Invalid EC public key")
        }
    }

    private static func parseECPublicSPKI(curve: CryptoCurve, spki: [UInt8]) throws -> (
        x963: [UInt8], spki: [UInt8]
    ) {
        do {
            switch curve {
            case .p256:
                let k = try P256.Signing.PublicKey(derRepresentation: spki)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p384:
                let k = try P384.Signing.PublicKey(derRepresentation: spki)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p521:
                let k = try P521.Signing.PublicKey(derRepresentation: spki)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            }
        } catch {
            throw SubtleCryptoError.data("Invalid EC SPKI public key")
        }
    }

    private static func parseECPrivateX963(curve: CryptoCurve, x963: [UInt8]) throws -> (
        x963: [UInt8], pkcs8: [UInt8]
    ) {
        do {
            switch curve {
            case .p256:
                let k = try P256.Signing.PrivateKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p384:
                let k = try P384.Signing.PrivateKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p521:
                let k = try P521.Signing.PrivateKey(x963Representation: x963)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            }
        } catch {
            throw SubtleCryptoError.data("Invalid EC private key")
        }
    }

    private static func parseECPrivatePKCS8(curve: CryptoCurve, pkcs8: [UInt8]) throws -> (
        x963: [UInt8], pkcs8: [UInt8]
    ) {
        do {
            switch curve {
            case .p256:
                let k = try P256.Signing.PrivateKey(derRepresentation: pkcs8)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p384:
                let k = try P384.Signing.PrivateKey(derRepresentation: pkcs8)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            case .p521:
                let k = try P521.Signing.PrivateKey(derRepresentation: pkcs8)
                return ([UInt8](k.x963Representation), [UInt8](k.derRepresentation))
            }
        } catch {
            throw SubtleCryptoError.data("Invalid EC PKCS#8 private key")
        }
    }

    private static func importOKPKey(
        algName: String,
        format: String,
        rawBytes: [UInt8]?,
        jwk: JSObject?,
        extractable: Bool,
        usages: [CryptoKeyUsage],
        isSigning: Bool,
        in context: JSContext
    ) throws -> CryptoKeyState {
        let info = KeyAlgorithmInfo.okp(name: algName)
        let oid = isSigning ? CryptoASN1.oidEd25519 : CryptoASN1.oidX25519
        let allowedPrivate: Set<CryptoKeyUsage> = isSigning ? [.sign] : [.deriveKey, .deriveBits]
        let allowedPublic: Set<CryptoKeyUsage> = isSigning ? [.verify] : []

        switch format {
        case "raw":
            let valid = try validateUsages(usages, allowed: allowedPublic, allowEmpty: true)
            let raw = rawBytes!
            guard raw.count == 32 else {
                throw SubtleCryptoError.data("Invalid \(algName) public key length")
            }
            return CryptoKeyState(
                type: .public,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning ? .ed25519Public(raw: raw) : .x25519Public(raw: raw)
            )

        case "spki":
            let valid = try validateUsages(usages, allowed: allowedPublic, allowEmpty: true)
            let parsed = try CryptoASN1.unwrapSPKI(rawBytes!)
            guard parsed.oid == oid, parsed.params == nil, parsed.keyBytes.count == 32 else {
                throw SubtleCryptoError.data("Invalid \(algName) SPKI public key")
            }
            return CryptoKeyState(
                type: .public,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning
                    ? .ed25519Public(raw: parsed.keyBytes)
                    : .x25519Public(raw: parsed.keyBytes)
            )

        case "pkcs8":
            let valid = try validateUsages(usages, allowed: allowedPrivate, allowEmpty: false)
            let privRaw = try CryptoASN1.unwrapOKPPrivateKey(rawBytes!, expectedOID: oid)
            let pubRaw = try deriveOKPPublic(isSigning: isSigning, privateRaw: privRaw)
            return CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: isSigning
                    ? .ed25519Private(raw: privRaw, publicRaw: pubRaw)
                    : .x25519Private(raw: privRaw, publicRaw: pubRaw)
            )

        case "jwk":
            let obj = jwk!
            let hasD =
                try context.hasProperty("d", of: .object(obj))
                && !isUndefined(try context.property("d", of: .object(obj)))
            let valid = try validateUsages(
                usages,
                allowed: hasD ? allowedPrivate : allowedPublic,
                allowEmpty: !hasD
            )
            try validateJWKCommon(
                obj,
                expectedKty: "OKP",
                expectedAlg: isSigning ? "EdDSA" : nil,
                extractable: extractable,
                usages: valid,
                context: context
            )
            let crv = try requireJWKString("crv", in: obj, context: context)
            guard crv == algName else {
                throw SubtleCryptoError.data("JWK crv '\(crv)' does not match '\(algName)'")
            }
            let x = try requireJWKBytes("x", in: obj, context: context)
            guard x.count == 32 else {
                throw SubtleCryptoError.data("Invalid \(algName) JWK public coordinate")
            }
            if hasD {
                let d = try requireJWKBytes("d", in: obj, context: context)
                guard d.count == 32 else {
                    throw SubtleCryptoError.data("Invalid \(algName) JWK private key")
                }
                let derivedPub = try deriveOKPPublic(isSigning: isSigning, privateRaw: d)
                guard CryptoHMAC.constantTimeEqual(derivedPub, x) else {
                    throw SubtleCryptoError.data("JWK public key does not match private key")
                }
                return CryptoKeyState(
                    type: .private,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: isSigning
                        ? .ed25519Private(raw: d, publicRaw: derivedPub)
                        : .x25519Private(raw: d, publicRaw: derivedPub)
                )
            } else {
                return CryptoKeyState(
                    type: .public,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: isSigning ? .ed25519Public(raw: x) : .x25519Public(raw: x)
                )
            }

        default:
            throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for \(algName)")
        }
    }

    private static func deriveOKPPublic(isSigning: Bool, privateRaw: [UInt8]) throws -> [UInt8] {
        do {
            if isSigning {
                return [UInt8](
                    try Curve25519.Signing.PrivateKey(rawRepresentation: privateRaw).publicKey
                        .rawRepresentation
                )
            } else {
                return [UInt8](
                    try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw).publicKey
                        .rawRepresentation
                )
            }
        } catch {
            throw SubtleCryptoError.data("Invalid OKP private key bytes")
        }
    }

    private static func importRSAKey(
        algName: String,
        hash: CryptoHash,
        format: String,
        rawBytes: [UInt8]?,
        jwk: JSObject?,
        extractable: Bool,
        usages: [CryptoKeyUsage],
        in context: JSContext
    ) throws -> CryptoKeyState {
        let isOAEP = algName == "RSA-OAEP"
        let allowedPrivate: Set<CryptoKeyUsage> = isOAEP ? [.decrypt, .unwrapKey] : [.sign]
        let allowedPublic: Set<CryptoKeyUsage> = isOAEP ? [.encrypt, .wrapKey] : [.verify]
        let expectedJWKAlg: String =
            switch algName {
            case "RSASSA-PKCS1-v1_5": hash.jwkRSAAlgPKCS1
            case "RSA-PSS": hash.jwkRSAAlgPSS
            default: hash.jwkRSAAlgOAEP
            }

        switch format {
        case "spki":
            let valid = try validateUsages(usages, allowed: allowedPublic, allowEmpty: true)
            let parsed = try CryptoASN1.unwrapSPKI(rawBytes!)
            guard parsed.oid == CryptoASN1.oidRSAEncryption else {
                throw SubtleCryptoError.data("SPKI AlgorithmIdentifier is not rsaEncryption")
            }
            let (key, n, e) = try CryptoRSA.importPublicPKCS1(parsed.keyBytes)
            let modBits = CryptoASN1.bitLength(of: n)
            let info = KeyAlgorithmInfo.rsa(
                name: algName,
                modulusLength: modBits,
                publicExponent: e,
                hash: hash
            )
            return CryptoKeyState(
                type: .public,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: .rsaPublic(key: key, modulusBits: modBits, publicExponent: e)
            )

        case "pkcs8":
            let valid = try validateUsages(usages, allowed: allowedPrivate, allowEmpty: false)
            let parsed = try CryptoASN1.unwrapPKCS8(rawBytes!)
            guard parsed.oid == CryptoASN1.oidRSAEncryption else {
                throw SubtleCryptoError.data("PKCS#8 AlgorithmIdentifier is not rsaEncryption")
            }
            let (key, pubKey, n, e) = try CryptoRSA.importPrivatePKCS1(parsed.privateKeyBytes)
            let modBits = CryptoASN1.bitLength(of: n)
            let info = KeyAlgorithmInfo.rsa(
                name: algName,
                modulusLength: modBits,
                publicExponent: e,
                hash: hash
            )
            return CryptoKeyState(
                type: .private,
                extractable: extractable,
                algorithm: info,
                usages: valid,
                material: .rsaPrivate(key: key, publicKey: pubKey, modulusBits: modBits, publicExponent: e)
            )

        case "jwk":
            let obj = jwk!
            let hasD =
                try context.hasProperty("d", of: .object(obj))
                && !isUndefined(try context.property("d", of: .object(obj)))
            let valid = try validateUsages(
                usages,
                allowed: hasD ? allowedPrivate : allowedPublic,
                allowEmpty: !hasD
            )
            try validateJWKCommon(
                obj,
                expectedKty: "RSA",
                expectedAlg: expectedJWKAlg,
                extractable: extractable,
                usages: valid,
                context: context
            )
            let n = try requireJWKBytes("n", in: obj, context: context)
            let e = try requireJWKBytes("e", in: obj, context: context)
            if hasD {
                let d = try requireJWKBytes("d", in: obj, context: context)
                let p = try requireJWKBytes("p", in: obj, context: context)
                let q = try requireJWKBytes("q", in: obj, context: context)
                let dp = try requireJWKBytes("dp", in: obj, context: context)
                let dq = try requireJWKBytes("dq", in: obj, context: context)
                let qi = try requireJWKBytes("qi", in: obj, context: context)
                let pkcs1 = CryptoASN1.encodeRSAPrivateKey(
                    CryptoASN1.RSAPrivateComponents(n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, qi: qi)
                )
                let (key, pubKey, normN, normE) = try CryptoRSA.importPrivatePKCS1(pkcs1)
                let modBits = CryptoASN1.bitLength(of: normN)
                let info = KeyAlgorithmInfo.rsa(
                    name: algName,
                    modulusLength: modBits,
                    publicExponent: normE,
                    hash: hash
                )
                return CryptoKeyState(
                    type: .private,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: .rsaPrivate(
                        key: key,
                        publicKey: pubKey,
                        modulusBits: modBits,
                        publicExponent: normE
                    )
                )
            } else {
                let pkcs1 = CryptoASN1.encodeRSAPublicKey(CryptoASN1.RSAPublicComponents(n: n, e: e))
                let (key, normN, normE) = try CryptoRSA.importPublicPKCS1(pkcs1)
                let modBits = CryptoASN1.bitLength(of: normN)
                let info = KeyAlgorithmInfo.rsa(
                    name: algName,
                    modulusLength: modBits,
                    publicExponent: normE,
                    hash: hash
                )
                return CryptoKeyState(
                    type: .public,
                    extractable: extractable,
                    algorithm: info,
                    usages: valid,
                    material: .rsaPublic(key: key, modulusBits: modBits, publicExponent: normE)
                )
            }

        default:
            throw SubtleCryptoError.notSupported("Unsupported format '\(format)' for \(algName)")
        }
    }

    // MARK: - JWK Helpers

    private static func jwkAESAlgName(algName: String, bitLength: Int) -> String {
        switch algName {
        case "AES-GCM": "A\(bitLength)GCM"
        case "AES-CBC": "A\(bitLength)CBC"
        case "AES-CTR": "A\(bitLength)CTR"
        case "AES-KW": "A\(bitLength)KW"
        default: ""
        }
    }

    private static func validateJWKCommon(
        _ jwk: JSObject,
        expectedKty: String,
        expectedAlg: String?,
        extractable: Bool,
        usages: [CryptoKeyUsage],
        context: JSContext
    ) throws {
        let kty = try requireJWKString("kty", in: jwk, context: context)
        guard kty == expectedKty else {
            throw SubtleCryptoError.data("JWK kty '\(kty)' does not match expected '\(expectedKty)'")
        }
        let algVal = try context.property("alg", of: .object(jwk))
        if !isUndefined(algVal), let expectedAlg {
            let algStr = try context.string(algVal)
            guard algStr == expectedAlg else {
                throw SubtleCryptoError.data("JWK alg '\(algStr)' does not match expected '\(expectedAlg)'")
            }
        }
        let extVal = try context.property("ext", of: .object(jwk))
        if !isUndefined(extVal) {
            if !extVal.isTruthy && extractable {
                throw SubtleCryptoError.data("JWK is not extractable")
            }
        }
        let useVal = try context.property("use", of: .object(jwk))
        if !isUndefined(useVal) {
            let useStr = try context.string(useVal)
            if useStr == "sig" {
                let validSig: Set<CryptoKeyUsage> = [.sign, .verify]
                guard usages.allSatisfy({ validSig.contains($0) }) else {
                    throw SubtleCryptoError.data("JWK 'use' is 'sig', incompatible with requested usages")
                }
            } else if useStr == "enc" {
                let validEnc: Set<CryptoKeyUsage> = [
                    .encrypt, .decrypt, .wrapKey, .unwrapKey, .deriveKey, .deriveBits,
                ]
                guard usages.allSatisfy({ validEnc.contains($0) }) else {
                    throw SubtleCryptoError.data("JWK 'use' is 'enc', incompatible with requested usages")
                }
            } else if !usages.isEmpty {
                throw SubtleCryptoError.data("Unsupported JWK 'use' value '\(useStr)'")
            }
        }
        let opsVal = try context.property("key_ops", of: .object(jwk))
        if !isUndefined(opsVal) {
            let ops = try parseUsages(opsVal, in: context)
            guard usages.allSatisfy({ ops.contains($0) }) else {
                throw SubtleCryptoError.data("Requested key usages are not permitted by JWK key_ops")
            }
        }
    }

    private static func requireJWKString(_ key: String, in jwk: JSObject, context: JSContext) throws -> String
    {
        let value = try context.property(key, of: .object(jwk))
        guard !isUndefined(value) else {
            throw SubtleCryptoError.data("Missing JWK field '\(key)'")
        }
        return try context.string(value)
    }

    private static func requireJWKBytes(_ key: String, in jwk: JSObject, context: JSContext) throws -> [UInt8]
    {
        let encoded = try requireJWKString(key, in: jwk, context: context)
        return try CryptoBase64URL.decode(encoded)
    }

    private static func exportJWK(key: CryptoKeyState, in context: JSContext) throws -> JSObject {
        let obj = try context.makeObject()
        obj["ext"] = .boolean(key.extractable)
        obj["key_ops"] = try context.makeArray(key.usages.map { .string($0.rawValue) })

        switch key.material {
        case .raw(let bytes):
            obj["kty"] = .string("oct")
            obj["k"] = .string(CryptoBase64URL.encode(bytes))
            switch key.algorithm {
            case .hmac(let hash, _):
                if let alg = hash.jwkHMACAlg {
                    obj["alg"] = .string(alg)
                }
            case .aes(let name, let bitLength):
                obj["alg"] = .string(jwkAESAlgName(algName: name, bitLength: bitLength))
            case .chacha20Poly1305:
                obj["alg"] = .string("C20P")
            default:
                break
            }

        case .ecdsaPublic(let curve, let x963, _), .ecdhPublic(let curve, let x963, _):
            let cLen = curve.coordinateByteLength
            guard x963.count == 1 + 2 * cLen else {
                throw SubtleCryptoError.operation("Invalid EC public key representation")
            }
            obj["kty"] = .string("EC")
            obj["crv"] = .string(curve.rawValue)
            obj["x"] = .string(CryptoBase64URL.encode(Array(x963[1..<(1 + cLen)])))
            obj["y"] = .string(CryptoBase64URL.encode(Array(x963[(1 + cLen)..<(1 + 2 * cLen)])))

        case .ecdsaPrivate(let curve, let x963, _), .ecdhPrivate(let curve, let x963, _):
            let cLen = curve.coordinateByteLength
            guard x963.count == 1 + 3 * cLen else {
                throw SubtleCryptoError.operation("Invalid EC private key representation")
            }
            obj["kty"] = .string("EC")
            obj["crv"] = .string(curve.rawValue)
            obj["x"] = .string(CryptoBase64URL.encode(Array(x963[1..<(1 + cLen)])))
            obj["y"] = .string(CryptoBase64URL.encode(Array(x963[(1 + cLen)..<(1 + 2 * cLen)])))
            obj["d"] = .string(CryptoBase64URL.encode(Array(x963[(1 + 2 * cLen)..<(1 + 3 * cLen)])))

        case .ed25519Public(let raw):
            obj["kty"] = .string("OKP")
            obj["crv"] = .string("Ed25519")
            obj["x"] = .string(CryptoBase64URL.encode(raw))

        case .ed25519Private(let raw, let pubRaw):
            obj["kty"] = .string("OKP")
            obj["crv"] = .string("Ed25519")
            obj["x"] = .string(CryptoBase64URL.encode(pubRaw))
            obj["d"] = .string(CryptoBase64URL.encode(raw))

        case .x25519Public(let raw):
            obj["kty"] = .string("OKP")
            obj["crv"] = .string("X25519")
            obj["x"] = .string(CryptoBase64URL.encode(raw))

        case .x25519Private(let raw, let pubRaw):
            obj["kty"] = .string("OKP")
            obj["crv"] = .string("X25519")
            obj["x"] = .string(CryptoBase64URL.encode(pubRaw))
            obj["d"] = .string(CryptoBase64URL.encode(raw))

        case .rsaPublic(let secKey, _, _):
            let pkcs1 = try CryptoRSA.exportExternal(secKey)
            let c = try CryptoASN1.decodeRSAPublicKey(pkcs1)
            obj["kty"] = .string("RSA")
            obj["n"] = .string(CryptoBase64URL.encode(c.n))
            obj["e"] = .string(CryptoBase64URL.encode(c.e))
            if case .rsa(let name, _, _, let hash) = key.algorithm {
                let algStr =
                    switch name {
                    case "RSASSA-PKCS1-v1_5": hash.jwkRSAAlgPKCS1
                    case "RSA-PSS": hash.jwkRSAAlgPSS
                    default: hash.jwkRSAAlgOAEP
                    }
                obj["alg"] = .string(algStr)
            }

        case .rsaPrivate(let secKey, _, _, _):
            let pkcs1 = try CryptoRSA.exportExternal(secKey)
            let c = try CryptoASN1.decodeRSAPrivateKey(pkcs1)
            obj["kty"] = .string("RSA")
            obj["n"] = .string(CryptoBase64URL.encode(c.n))
            obj["e"] = .string(CryptoBase64URL.encode(c.e))
            obj["d"] = .string(CryptoBase64URL.encode(c.d))
            obj["p"] = .string(CryptoBase64URL.encode(c.p))
            obj["q"] = .string(CryptoBase64URL.encode(c.q))
            obj["dp"] = .string(CryptoBase64URL.encode(c.dp))
            obj["dq"] = .string(CryptoBase64URL.encode(c.dq))
            obj["qi"] = .string(CryptoBase64URL.encode(c.qi))
            if case .rsa(let name, _, _, let hash) = key.algorithm {
                let algStr =
                    switch name {
                    case "RSASSA-PKCS1-v1_5": hash.jwkRSAAlgPKCS1
                    case "RSA-PSS": hash.jwkRSAAlgPSS
                    default: hash.jwkRSAAlgOAEP
                    }
                obj["alg"] = .string(algStr)
            }
        }
        return obj
    }
}
