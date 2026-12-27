import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Web Crypto errors mapped to standard DOMException names or TypeError.
enum SubtleCryptoError: Error {
    case domException(name: String, message: String)
    case typeError(String)

    static func notSupported(_ message: String) -> SubtleCryptoError {
        .domException(name: "NotSupportedError", message: message)
    }

    static func data(_ message: String) -> SubtleCryptoError {
        .domException(name: "DataError", message: message)
    }

    static func invalidAccess(_ message: String) -> SubtleCryptoError {
        .domException(name: "InvalidAccessError", message: message)
    }

    static func operation(_ message: String) -> SubtleCryptoError {
        .domException(name: "OperationError", message: message)
    }

    static func syntax(_ message: String) -> SubtleCryptoError {
        .domException(name: "SyntaxError", message: message)
    }
}

enum CryptoHash: String, Sendable {
    case sha1 = "SHA-1"
    case sha256 = "SHA-256"
    case sha384 = "SHA-384"
    case sha512 = "SHA-512"
    case sha3_256 = "SHA3-256"
    case sha3_384 = "SHA3-384"
    case sha3_512 = "SHA3-512"

    init?(caseInsensitive name: String) {
        switch Self.asciiLowercased(name) {
        case "sha-1": self = .sha1
        case "sha-256": self = .sha256
        case "sha-384": self = .sha384
        case "sha-512": self = .sha512
        case "sha3-256": self = .sha3_256
        case "sha3-384": self = .sha3_384
        case "sha3-512": self = .sha3_512
        default: return nil
        }
    }

    var isSHA3: Bool {
        switch self {
        case .sha3_256, .sha3_384, .sha3_512: true
        case .sha1, .sha256, .sha384, .sha512: false
        }
    }

    static func asciiLowercased(_ value: String) -> String {
        String(
            value.unicodeScalars.map { scalar in
                scalar.value >= 0x41 && scalar.value <= 0x5A
                    ? Character(Unicode.Scalar(scalar.value + 0x20)!)
                    : Character(scalar)
            }
        )
    }

    var byteLength: Int {
        switch self {
        case .sha1: 20
        case .sha256, .sha3_256: 32
        case .sha384, .sha3_384: 48
        case .sha512, .sha3_512: 64
        }
    }

    /// Block size in bits for HMAC (sponge rate in bits for FIPS 202 SHA-3).
    var blockBitLength: Int {
        switch self {
        case .sha1, .sha256: 512
        case .sha384, .sha512: 1024
        case .sha3_256: 1088
        case .sha3_384: 832
        case .sha3_512: 576
        }
    }

    var jwkHMACAlg: String? {
        switch self {
        case .sha1: "HS1"
        case .sha256: "HS256"
        case .sha384: "HS384"
        case .sha512: "HS512"
        case .sha3_256, .sha3_384, .sha3_512: nil
        }
    }

    var jwkRSAAlgPKCS1: String {
        switch self {
        case .sha1: "RS1"
        case .sha256: "RS256"
        case .sha384: "RS384"
        case .sha512: "RS512"
        case .sha3_256, .sha3_384, .sha3_512: ""
        }
    }

    var jwkRSAAlgPSS: String {
        switch self {
        case .sha1: "PS1"
        case .sha256: "PS256"
        case .sha384: "PS384"
        case .sha512: "PS512"
        case .sha3_256, .sha3_384, .sha3_512: ""
        }
    }

    var jwkRSAAlgOAEP: String {
        switch self {
        case .sha1: "RSA-OAEP"
        case .sha256: "RSA-OAEP-256"
        case .sha384: "RSA-OAEP-384"
        case .sha512: "RSA-OAEP-512"
        case .sha3_256, .sha3_384, .sha3_512: ""
        }
    }
}

enum CryptoCurve: String, Sendable {
    case p256 = "P-256"
    case p384 = "P-384"
    case p521 = "P-521"

    var coordinateByteLength: Int {
        switch self {
        case .p256: 32
        case .p384: 48
        case .p521: 66
        }
    }

    var sharedSecretBitLength: Int {
        switch self {
        case .p256: 256
        case .p384: 384
        case .p521: 528
        }
    }

    var oid: [UInt8] {
        switch self {
        case .p256: CryptoASN1.oidPrime256v1
        case .p384: CryptoASN1.oidSecp384r1
        case .p521: CryptoASN1.oidSecp521r1
        }
    }

    var jwkECDSAAlg: String {
        switch self {
        case .p256: "ES256"
        case .p384: "ES384"
        case .p521: "ES512"
        }
    }
}

enum CryptoKeyType: String, Sendable {
    case `secret`
    case `public`
    case `private`
}

enum CryptoKeyUsage: String, Sendable, CaseIterable {
    case encrypt
    case decrypt
    case sign
    case verify
    case deriveKey
    case deriveBits
    case wrapKey
    case unwrapKey
}

// MARK: - Base64URL

enum CryptoBase64URL {
    static func encode(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) throws -> [UInt8] {
        for scalar in string.unicodeScalars {
            let v = scalar.value
            let valid =
                (v >= 0x41 && v <= 0x5A)  // A-Z
                || (v >= 0x61 && v <= 0x7A)  // a-z
                || (v >= 0x30 && v <= 0x39)  // 0-9
                || v == 0x2D  // -
                || v == 0x5F  // _
            guard valid else {
                throw SubtleCryptoError.data("Invalid base64url character")
            }
        }
        var base64 =
            string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            throw SubtleCryptoError.data("Invalid base64url length")
        }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else {
            throw SubtleCryptoError.data("Invalid base64url encoding")
        }
        return [UInt8](data)
    }
}

// MARK: - Random Bytes

enum CryptoRandom {
    static func bytes(count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var output = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &output) == errSecSuccess else {
            throw SubtleCryptoError.operation("Failed to generate random bytes")
        }
        return output
    }
}

// MARK: - Digest & MGF1

enum CryptoDigest {
    static func hash(_ algorithm: CryptoHash, data: [UInt8]) -> [UInt8] {
        switch algorithm {
        case .sha1: Array(Insecure.SHA1.hash(data: data))
        case .sha256: Array(SHA256.hash(data: data))
        case .sha384: Array(SHA384.hash(data: data))
        case .sha512: Array(SHA512.hash(data: data))
        case .sha3_256: CryptoSHA3.hash(data, rateBytes: 136, outputBytes: 32)
        case .sha3_384: CryptoSHA3.hash(data, rateBytes: 104, outputBytes: 48)
        case .sha3_512: CryptoSHA3.hash(data, rateBytes: 72, outputBytes: 64)
        }
    }

    /// RFC 8017 Appendix B.2.1 Mask Generation Function (MGF1).
    static func mgf1(_ hashAlgorithm: CryptoHash, seed: [UInt8], maskLength: Int) -> [UInt8] {
        var mask: [UInt8] = []
        mask.reserveCapacity(maskLength + hashAlgorithm.byteLength)
        var counter: UInt32 = 0
        while mask.count < maskLength {
            var input = seed
            input.append(UInt8((counter >> 24) & 0xFF))
            input.append(UInt8((counter >> 16) & 0xFF))
            input.append(UInt8((counter >> 8) & 0xFF))
            input.append(UInt8(counter & 0xFF))
            mask.append(contentsOf: hash(hashAlgorithm, data: input))
            counter &+= 1
        }
        return Array(mask.prefix(maskLength))
    }
}

// MARK: - FIPS 202 SHA-3 (Keccak-f[1600])

enum CryptoSHA3 {
    private static let roundConstants: [UInt64] = [
        0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000,
        0x0000_0000_0000_808B, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009,
        0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A,
        0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003,
        0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800A, 0x8000_0000_8000_000A,
        0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
    ]

    // Rotation offsets r[x + 5*y] from FIPS 202 Table 2.
    private static let rhoOffsets: [Int] = [
        0, 1, 62, 28, 27,
        36, 44, 6, 55, 20,
        3, 10, 43, 25, 39,
        41, 45, 15, 21, 8,
        18, 2, 61, 56, 14,
    ]

    // Pi lane destination index: (x, y) -> (y, (2*x + 3*y) % 5).
    private static let piDestinations: [Int] = [
        0, 10, 20, 5, 15,
        16, 1, 11, 21, 6,
        7, 17, 2, 12, 22,
        23, 8, 18, 3, 13,
        14, 24, 9, 19, 4,
    ]

    static func hash(_ data: [UInt8], rateBytes: Int, outputBytes: Int) -> [UInt8] {
        var state = [UInt64](repeating: 0, count: 25)
        var offset = 0
        while offset + rateBytes <= data.count {
            absorbBlock(data, start: offset, rateBytes: rateBytes, into: &state)
            keccakF1600(&state)
            offset += rateBytes
        }

        // FIPS 202 SHA-3 domain separation (0x06) + pad10*1 (0x80).
        var finalBlock = [UInt8](repeating: 0, count: rateBytes)
        let remaining = data.count - offset
        for i in 0..<remaining {
            finalBlock[i] = data[offset + i]
        }
        finalBlock[remaining] ^= 0x06
        finalBlock[rateBytes - 1] ^= 0x80
        absorbBlock(finalBlock, start: 0, rateBytes: rateBytes, into: &state)
        keccakF1600(&state)

        // Squeeze outputBytes (for SHA3-256/384/512, outputBytes <= rateBytes so one block suffices).
        var output = [UInt8](repeating: 0, count: outputBytes)
        for i in 0..<outputBytes {
            let lane = state[i >> 3]
            output[i] = UInt8((lane >> ((i & 7) * 8)) & 0xFF)
        }
        return output
    }

    @inline(__always)
    private static func absorbBlock(
        _ bytes: [UInt8],
        start: Int,
        rateBytes: Int,
        into state: inout [UInt64]
    ) {
        let laneCount = rateBytes >> 3
        for lane in 0..<laneCount {
            let base = start + (lane << 3)
            let word =
                UInt64(bytes[base])
                | (UInt64(bytes[base + 1]) << 8)
                | (UInt64(bytes[base + 2]) << 16)
                | (UInt64(bytes[base + 3]) << 24)
                | (UInt64(bytes[base + 4]) << 32)
                | (UInt64(bytes[base + 5]) << 40)
                | (UInt64(bytes[base + 6]) << 48)
                | (UInt64(bytes[base + 7]) << 56)
            state[lane] ^= word
        }
    }

    @inline(__always)
    private static func rotl64(_ value: UInt64, _ shift: Int) -> UInt64 {
        guard shift != 0 else { return value }
        return (value << shift) | (value >> (64 - shift))
    }

    private static func keccakF1600(_ s: inout [UInt64]) {
        var b = [UInt64](repeating: 0, count: 25)
        for round in 0..<24 {
            // Theta
            let c0 = s[0] ^ s[5] ^ s[10] ^ s[15] ^ s[20]
            let c1 = s[1] ^ s[6] ^ s[11] ^ s[16] ^ s[21]
            let c2 = s[2] ^ s[7] ^ s[12] ^ s[17] ^ s[22]
            let c3 = s[3] ^ s[8] ^ s[13] ^ s[18] ^ s[23]
            let c4 = s[4] ^ s[9] ^ s[14] ^ s[19] ^ s[24]

            let d0 = c4 ^ rotl64(c1, 1)
            let d1 = c0 ^ rotl64(c2, 1)
            let d2 = c1 ^ rotl64(c3, 1)
            let d3 = c2 ^ rotl64(c4, 1)
            let d4 = c3 ^ rotl64(c0, 1)

            for row in stride(from: 0, to: 25, by: 5) {
                s[row] ^= d0
                s[row + 1] ^= d1
                s[row + 2] ^= d2
                s[row + 3] ^= d3
                s[row + 4] ^= d4
            }

            // Rho and Pi
            for i in 0..<25 {
                b[piDestinations[i]] = rotl64(s[i], rhoOffsets[i])
            }

            // Chi
            for row in stride(from: 0, to: 25, by: 5) {
                let b0 = b[row]
                let b1 = b[row + 1]
                let b2 = b[row + 2]
                let b3 = b[row + 3]
                let b4 = b[row + 4]
                s[row] = b0 ^ (~b1 & b2)
                s[row + 1] = b1 ^ (~b2 & b3)
                s[row + 2] = b2 ^ (~b3 & b4)
                s[row + 3] = b3 ^ (~b4 & b0)
                s[row + 4] = b4 ^ (~b0 & b1)
            }

            // Iota
            s[0] ^= roundConstants[round]
        }
    }
}

// MARK: - ChaCha20-Poly1305 (RFC 8439 via CryptoKit.ChaChaPoly)

enum CryptoChaCha20Poly1305 {
    static let keyByteLength = 32
    static let ivByteLength = 12
    static let tagByteLength = 16

    static func encrypt(
        key: [UInt8],
        iv: [UInt8],
        additionalData: [UInt8],
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        guard key.count == keyByteLength else {
            throw SubtleCryptoError.data("ChaCha20-Poly1305 key must be 32 bytes")
        }
        guard iv.count == ivByteLength else {
            throw SubtleCryptoError.operation("ChaCha20-Poly1305 iv must be 12 bytes")
        }
        do {
            let symKey = SymmetricKey(data: key)
            let nonce = try ChaChaPoly.Nonce(data: iv)
            let sealed = try ChaChaPoly.seal(
                plaintext,
                using: symKey,
                nonce: nonce,
                authenticating: additionalData
            )
            return Array(sealed.ciphertext) + Array(sealed.tag)
        } catch {
            throw SubtleCryptoError.operation("ChaCha20-Poly1305 encryption failed")
        }
    }

    static func decrypt(
        key: [UInt8],
        iv: [UInt8],
        additionalData: [UInt8],
        ciphertextAndTag: [UInt8]
    ) throws -> [UInt8] {
        guard key.count == keyByteLength else {
            throw SubtleCryptoError.data("ChaCha20-Poly1305 key must be 32 bytes")
        }
        guard iv.count == ivByteLength else {
            throw SubtleCryptoError.operation("ChaCha20-Poly1305 iv must be 12 bytes")
        }
        guard ciphertextAndTag.count >= tagByteLength else {
            throw SubtleCryptoError.operation("ChaCha20-Poly1305 ciphertext shorter than 16-byte tag")
        }
        do {
            let symKey = SymmetricKey(data: key)
            let nonce = try ChaChaPoly.Nonce(data: iv)
            let split = ciphertextAndTag.count - tagByteLength
            let box = try ChaChaPoly.SealedBox(
                nonce: nonce,
                ciphertext: ciphertextAndTag[..<split],
                tag: ciphertextAndTag[split...]
            )
            return Array(try ChaChaPoly.open(box, using: symKey, authenticating: additionalData))
        } catch {
            throw SubtleCryptoError.operation("ChaCha20-Poly1305 decryption failed")
        }
    }
}

// MARK: - HMAC

enum CryptoHMAC {
    static func sign(_ hash: CryptoHash, key: [UInt8], data: [UInt8]) -> [UInt8] {
        let symKey = SymmetricKey(data: key)
        switch hash {
        case .sha1:
            return Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symKey))
        case .sha256:
            return Array(HMAC<SHA256>.authenticationCode(for: data, using: symKey))
        case .sha384:
            return Array(HMAC<SHA384>.authenticationCode(for: data, using: symKey))
        case .sha512:
            return Array(HMAC<SHA512>.authenticationCode(for: data, using: symKey))
        case .sha3_256, .sha3_384, .sha3_512:
            return rfc2104HMAC(hash: hash, key: key, data: data)
        }
    }

    private static func rfc2104HMAC(hash: CryptoHash, key: [UInt8], data: [UInt8]) -> [UInt8] {
        let blockSize = hash.blockBitLength / 8
        var keyBlock = key.count > blockSize ? CryptoDigest.hash(hash, data: key) : key
        if keyBlock.count < blockSize {
            keyBlock.append(contentsOf: repeatElement(0, count: blockSize - keyBlock.count))
        }
        var inner = [UInt8](repeating: 0, count: blockSize + data.count)
        var outer = [UInt8](repeating: 0, count: blockSize + hash.byteLength)
        for i in 0..<blockSize {
            inner[i] = keyBlock[i] ^ 0x36
            outer[i] = keyBlock[i] ^ 0x5C
        }
        for i in 0..<data.count {
            inner[blockSize + i] = data[i]
        }
        let innerDigest = CryptoDigest.hash(hash, data: inner)
        for i in 0..<innerDigest.count {
            outer[blockSize + i] = innerDigest[i]
        }
        return CryptoDigest.hash(hash, data: outer)
    }

    static func verify(_ hash: CryptoHash, key: [UInt8], signature: [UInt8], data: [UInt8]) -> Bool {
        let expected = sign(hash, key: key, data: data)
        return constantTimeEqual(expected, signature)
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

// MARK: - AES (ECB helper, GCM, CBC, CTR, KW)

enum CryptoAES {
    static let validKeyByteLengths: Set<Int> = [16, 24, 32]
    static let validGCMTagLengths: Set<Int> = [32, 64, 96, 104, 112, 120, 128]

    /// Single-block (or multi-block) AES-ECB encryption without padding.
    static func ecbEncrypt(key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        guard validKeyByteLengths.contains(key.count) else {
            throw SubtleCryptoError.data("Invalid AES key length")
        }
        guard input.count % kCCBlockSizeAES128 == 0 else {
            throw SubtleCryptoError.operation("Invalid AES block length")
        }
        if input.isEmpty { return [] }
        let capacity = input.count
        var output = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let status = key.withUnsafeBytes { keyBuf in
            input.withUnsafeBytes { inBuf in
                output.withUnsafeMutableBytes { outBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        key.count,
                        nil,
                        inBuf.baseAddress,
                        input.count,
                        outBuf.baseAddress,
                        capacity,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SubtleCryptoError.operation("AES-ECB encryption failed")
        }
        return Array(output.prefix(outLength))
    }

    // MARK: AES-CBC (PKCS#7)

    static func encryptCBC(key: [UInt8], iv: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        guard iv.count == 16 else {
            throw SubtleCryptoError.operation("AES-CBC iv must be 16 bytes")
        }
        let capacity = plaintext.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let status = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                plaintext.withUnsafeBytes { inBuf in
                    output.withUnsafeMutableBytes { outBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            plaintext.count,
                            outBuf.baseAddress,
                            capacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw SubtleCryptoError.operation("AES-CBC encryption failed")
        }
        return Array(output.prefix(outLength))
    }

    static func decryptCBC(key: [UInt8], iv: [UInt8], ciphertext: [UInt8]) throws -> [UInt8] {
        guard iv.count == 16 else {
            throw SubtleCryptoError.operation("AES-CBC iv must be 16 bytes")
        }
        guard !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else {
            throw SubtleCryptoError.operation("AES-CBC ciphertext must be a non-empty multiple of 16 bytes")
        }
        let capacity = ciphertext.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let status = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                ciphertext.withUnsafeBytes { inBuf in
                    output.withUnsafeMutableBytes { outBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            ciphertext.count,
                            outBuf.baseAddress,
                            capacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw SubtleCryptoError.operation("AES-CBC decryption failed")
        }
        return Array(output.prefix(outLength))
    }

    // MARK: AES-CTR

    static func cryptCTR(key: [UInt8], initialCounter: [UInt8], length: Int, data: [UInt8]) throws
        -> [UInt8]
    {
        guard initialCounter.count == 16 else {
            throw SubtleCryptoError.operation("AES-CTR counter must be 16 bytes")
        }
        guard length >= 1, length <= 128 else {
            throw SubtleCryptoError.operation("AES-CTR length must be between 1 and 128")
        }
        if data.isEmpty { return [] }
        let blockCount = (data.count + 15) / 16
        if length < 63 {
            let maxBlocks = UInt64(1) << length
            guard UInt64(blockCount) <= maxBlocks else {
                throw SubtleCryptoError.operation("AES-CTR counter would overflow")
            }
        }
        var counter = initialCounter
        var output = [UInt8](repeating: 0, count: data.count)
        // Generate keystream blocks and XOR in one pass.
        var keystreamInput = [UInt8]()
        keystreamInput.reserveCapacity(blockCount * 16)
        for _ in 0..<blockCount {
            keystreamInput.append(contentsOf: counter)
            incrementCounter(&counter, bitLength: length)
        }
        let keystream = try ecbEncrypt(key: key, input: keystreamInput)
        for i in 0..<data.count {
            output[i] = data[i] ^ keystream[i]
        }
        return output
    }

    private static func incrementCounter(_ counter: inout [UInt8], bitLength: Int) {
        var remainingBits = bitLength
        var byteIndex = 15
        while remainingBits > 0 && byteIndex >= 0 {
            if remainingBits >= 8 {
                let sum = UInt16(counter[byteIndex]) + 1
                counter[byteIndex] = UInt8(sum & 0xFF)
                if sum <= 0xFF { return }
                remainingBits -= 8
                byteIndex -= 1
            } else {
                let mask = UInt8((1 << remainingBits) - 1)
                let preserved = counter[byteIndex] & ~mask
                let low = (counter[byteIndex] & mask) &+ 1
                counter[byteIndex] = preserved | (low & mask)
                return
            }
        }
    }

    // MARK: AES-GCM (fast path CryptoKit + NIST SP 800-38D GHASH for arbitrary IV / tagLength)

    static func encryptGCM(
        key: [UInt8],
        iv: [UInt8],
        additionalData: [UInt8],
        tagLength: Int,
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        guard !iv.isEmpty else {
            throw SubtleCryptoError.operation("AES-GCM iv must not be empty")
        }
        guard validGCMTagLengths.contains(tagLength) else {
            throw SubtleCryptoError.operation("Invalid AES-GCM tagLength")
        }
        if iv.count == 12 && tagLength == 128 {
            do {
                let symKey = SymmetricKey(data: key)
                let nonce = try AES.GCM.Nonce(data: iv)
                let sealed = try AES.GCM.seal(
                    plaintext,
                    using: symKey,
                    nonce: nonce,
                    authenticating: additionalData
                )
                return Array(sealed.ciphertext) + Array(sealed.tag)
            } catch {
                throw SubtleCryptoError.operation("AES-GCM encryption failed")
            }
        }
        return try gcmEncryptGeneric(
            key: key,
            iv: iv,
            aad: additionalData,
            tagBytes: tagLength / 8,
            plaintext: plaintext
        )
    }

    static func decryptGCM(
        key: [UInt8],
        iv: [UInt8],
        additionalData: [UInt8],
        tagLength: Int,
        ciphertextAndTag: [UInt8]
    ) throws -> [UInt8] {
        guard !iv.isEmpty else {
            throw SubtleCryptoError.operation("AES-GCM iv must not be empty")
        }
        guard validGCMTagLengths.contains(tagLength) else {
            throw SubtleCryptoError.operation("Invalid AES-GCM tagLength")
        }
        let tagBytes = tagLength / 8
        guard ciphertextAndTag.count >= tagBytes else {
            throw SubtleCryptoError.operation("AES-GCM ciphertext shorter than tagLength")
        }
        if iv.count == 12 && tagLength == 128 {
            do {
                let symKey = SymmetricKey(data: key)
                let nonce = try AES.GCM.Nonce(data: iv)
                let split = ciphertextAndTag.count - 16
                let box = try AES.GCM.SealedBox(
                    nonce: nonce,
                    ciphertext: ciphertextAndTag[..<split],
                    tag: ciphertextAndTag[split...]
                )
                return Array(try AES.GCM.open(box, using: symKey, authenticating: additionalData))
            } catch {
                throw SubtleCryptoError.operation("AES-GCM decryption failed")
            }
        }
        return try gcmDecryptGeneric(
            key: key,
            iv: iv,
            aad: additionalData,
            tagBytes: tagBytes,
            ciphertextAndTag: ciphertextAndTag
        )
    }

    private static func gcmEncryptGeneric(
        key: [UInt8],
        iv: [UInt8],
        aad: [UInt8],
        tagBytes: Int,
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        let h = try ecbEncrypt(key: key, input: [UInt8](repeating: 0, count: 16))
        let j0 = computeJ0(h: h, iv: iv)
        var counter = j0
        incrementCounter(&counter, bitLength: 32)
        let ciphertext = try cryptCTR(key: key, initialCounter: counter, length: 32, data: plaintext)
        let s = ghashAuth(h: h, aad: aad, ciphertext: ciphertext)
        let ej0 = try ecbEncrypt(key: key, input: j0)
        var fullTag = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { fullTag[i] = s[i] ^ ej0[i] }
        return ciphertext + Array(fullTag.prefix(tagBytes))
    }

    private static func gcmDecryptGeneric(
        key: [UInt8],
        iv: [UInt8],
        aad: [UInt8],
        tagBytes: Int,
        ciphertextAndTag: [UInt8]
    ) throws -> [UInt8] {
        let split = ciphertextAndTag.count - tagBytes
        let ciphertext = Array(ciphertextAndTag[..<split])
        let providedTag = Array(ciphertextAndTag[split...])
        let h = try ecbEncrypt(key: key, input: [UInt8](repeating: 0, count: 16))
        let j0 = computeJ0(h: h, iv: iv)
        let s = ghashAuth(h: h, aad: aad, ciphertext: ciphertext)
        let ej0 = try ecbEncrypt(key: key, input: j0)
        var fullTag = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { fullTag[i] = s[i] ^ ej0[i] }
        guard CryptoHMAC.constantTimeEqual(Array(fullTag.prefix(tagBytes)), providedTag) else {
            throw SubtleCryptoError.operation("AES-GCM authentication failed")
        }
        var counter = j0
        incrementCounter(&counter, bitLength: 32)
        return try cryptCTR(key: key, initialCounter: counter, length: 32, data: ciphertext)
    }

    private static func computeJ0(h: [UInt8], iv: [UInt8]) -> [UInt8] {
        if iv.count == 12 {
            return iv + [0, 0, 0, 1]
        }
        var input = iv
        let pad = (16 - (iv.count % 16)) % 16
        if pad > 0 { input.append(contentsOf: repeatElement(0, count: pad)) }
        input.append(contentsOf: repeatElement(0, count: 8))
        let bitLen = UInt64(iv.count) * 8
        for shift in stride(from: 56, through: 0, by: -8) {
            input.append(UInt8((bitLen >> shift) & 0xFF))
        }
        return ghash(h: h, data: input)
    }

    private static func ghashAuth(h: [UInt8], aad: [UInt8], ciphertext: [UInt8]) -> [UInt8] {
        var input = aad
        let aadPad = (16 - (aad.count % 16)) % 16
        if aadPad > 0 { input.append(contentsOf: repeatElement(0, count: aadPad)) }
        input.append(contentsOf: ciphertext)
        let ctPad = (16 - (ciphertext.count % 16)) % 16
        if ctPad > 0 { input.append(contentsOf: repeatElement(0, count: ctPad)) }
        let aadBits = UInt64(aad.count) * 8
        let ctBits = UInt64(ciphertext.count) * 8
        for shift in stride(from: 56, through: 0, by: -8) {
            input.append(UInt8((aadBits >> shift) & 0xFF))
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            input.append(UInt8((ctBits >> shift) & 0xFF))
        }
        return ghash(h: h, data: input)
    }

    private static func ghash(h: [UInt8], data: [UInt8]) -> [UInt8] {
        let hHi = readBE64(h, offset: 0)
        let hLo = readBE64(h, offset: 8)
        var yHi: UInt64 = 0
        var yLo: UInt64 = 0
        var offset = 0
        while offset < data.count {
            yHi ^= readBE64(data, offset: offset)
            yLo ^= readBE64(data, offset: offset + 8)
            (yHi, yLo) = gf128Multiply(yHi, yLo, hHi, hLo)
            offset += 16
        }
        var out = [UInt8](repeating: 0, count: 16)
        writeBE64(yHi, into: &out, offset: 0)
        writeBE64(yLo, into: &out, offset: 8)
        return out
    }

    /// Multiplication in GF(2^128) with reduction polynomial x^128 + x^7 + x^2 + x + 1 (0xE1).
    private static func gf128Multiply(
        _ xHi: UInt64,
        _ xLo: UInt64,
        _ yHi: UInt64,
        _ yLo: UInt64
    ) -> (UInt64, UInt64) {
        var zHi: UInt64 = 0
        var zLo: UInt64 = 0
        var vHi = yHi
        var vLo = yLo
        for i in 0..<128 {
            let bit: UInt64
            if i < 64 {
                bit = (xHi >> (63 - i)) & 1
            } else {
                bit = (xLo >> (127 - i)) & 1
            }
            if bit != 0 {
                zHi ^= vHi
                zLo ^= vLo
            }
            let lsb = vLo & 1
            vLo = (vLo >> 1) | ((vHi & 1) << 63)
            vHi >>= 1
            if lsb != 0 {
                vHi ^= 0xE100_0000_0000_0000
            }
        }
        return (zHi, zLo)
    }

    private static func readBE64(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(bytes[offset + i])
        }
        return v
    }

    private static func writeBE64(_ value: UInt64, into bytes: inout [UInt8], offset: Int) {
        for i in 0..<8 {
            bytes[offset + i] = UInt8((value >> (56 - i * 8)) & 0xFF)
        }
    }

    // MARK: AES-KW (RFC 3394)

    private static let kwDefaultIV: UInt64 = 0xA6A6_A6A6_A6A6_A6A6

    static func wrapKW(key: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        guard plaintext.count >= 16, plaintext.count % 8 == 0 else {
            throw SubtleCryptoError.operation(
                "AES-KW plaintext must be a multiple of 8 bytes and at least 16 bytes"
            )
        }
        let n = plaintext.count / 8
        var a = kwDefaultIV
        var r = [[UInt8]](repeating: [], count: n)
        for i in 0..<n {
            r[i] = Array(plaintext[(i * 8)..<((i + 1) * 8)])
        }
        var block = [UInt8](repeating: 0, count: 16)
        for j in 0...5 {
            for i in 0..<n {
                writeBE64(a, into: &block, offset: 0)
                for k in 0..<8 { block[8 + k] = r[i][k] }
                let b = try ecbEncrypt(key: key, input: block)
                let t = UInt64(n * j + i + 1)
                a = readBE64(b, offset: 0) ^ t
                r[i] = Array(b[8..<16])
            }
        }
        var out = [UInt8](repeating: 0, count: (n + 1) * 8)
        writeBE64(a, into: &out, offset: 0)
        for i in 0..<n {
            for k in 0..<8 { out[(i + 1) * 8 + k] = r[i][k] }
        }
        return out
    }

    static func unwrapKW(key: [UInt8], ciphertext: [UInt8]) throws -> [UInt8] {
        guard ciphertext.count >= 24, ciphertext.count % 8 == 0 else {
            throw SubtleCryptoError.operation(
                "AES-KW ciphertext must be a multiple of 8 bytes and at least 24 bytes"
            )
        }
        let n = (ciphertext.count / 8) - 1
        var a = readBE64(ciphertext, offset: 0)
        var r = [[UInt8]](repeating: [], count: n)
        for i in 0..<n {
            r[i] = Array(ciphertext[((i + 1) * 8)..<((i + 2) * 8)])
        }
        var block = [UInt8](repeating: 0, count: 16)
        for j in stride(from: 5, through: 0, by: -1) {
            for i in stride(from: n - 1, through: 0, by: -1) {
                let t = UInt64(n * j + i + 1)
                writeBE64(a ^ t, into: &block, offset: 0)
                for k in 0..<8 { block[8 + k] = r[i][k] }
                let b = try ecbDecrypt(key: key, input: block)
                a = readBE64(b, offset: 0)
                r[i] = Array(b[8..<16])
            }
        }
        guard a == kwDefaultIV else {
            throw SubtleCryptoError.operation("AES-KW integrity check failed")
        }
        var out = [UInt8](repeating: 0, count: n * 8)
        for i in 0..<n {
            for k in 0..<8 { out[i * 8 + k] = r[i][k] }
        }
        return out
    }

    static func ecbDecrypt(key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        guard validKeyByteLengths.contains(key.count) else {
            throw SubtleCryptoError.data("Invalid AES key length")
        }
        guard input.count % kCCBlockSizeAES128 == 0 else {
            throw SubtleCryptoError.operation("Invalid AES block length")
        }
        if input.isEmpty { return [] }
        let capacity = input.count
        var output = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let status = key.withUnsafeBytes { keyBuf in
            input.withUnsafeBytes { inBuf in
                output.withUnsafeMutableBytes { outBuf in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        key.count,
                        nil,
                        inBuf.baseAddress,
                        input.count,
                        outBuf.baseAddress,
                        capacity,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SubtleCryptoError.operation("AES-ECB decryption failed")
        }
        return Array(output.prefix(outLength))
    }
}

// MARK: - KDF (PBKDF2, HKDF)

enum CryptoKDF {
    static func derivePBKDF2(
        password: [UInt8],
        salt: [UInt8],
        iterations: UInt32,
        hash: CryptoHash,
        bitLength: Int
    ) throws -> [UInt8] {
        guard bitLength > 0, bitLength % 8 == 0 else {
            throw SubtleCryptoError.operation("PBKDF2 length must be a positive multiple of 8")
        }
        guard iterations >= 1 else {
            throw SubtleCryptoError.operation("PBKDF2 iterations must be at least 1")
        }
        let byteLength = bitLength / 8
        if hash.isSHA3 {
            return derivePBKDF2WithHMAC(
                password: password,
                salt: salt,
                iterations: iterations,
                hash: hash,
                byteLength: byteLength
            )
        }
        let prf: CCPseudoRandomAlgorithm =
            switch hash {
            case .sha1: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
            case .sha256: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            case .sha384: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA384)
            case .sha512: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
            case .sha3_256, .sha3_384, .sha3_512: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            }
        var derived = [UInt8](repeating: 0, count: byteLength)
        let status = derived.withUnsafeMutableBytes { outBuf in
            let outPtr = outBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let pwBytes = password.isEmpty ? [0] : password
            let saltBytes = salt.isEmpty ? [0] : salt
            return pwBytes.withUnsafeBytes { pwBuf in
                saltBytes.withUnsafeBytes { saltBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwBuf.baseAddress!.assumingMemoryBound(to: Int8.self),
                        password.count,
                        saltBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        prf,
                        iterations,
                        outPtr,
                        byteLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SubtleCryptoError.operation("PBKDF2 key derivation failed")
        }
        return derived
    }

    private static func derivePBKDF2WithHMAC(
        password: [UInt8],
        salt: [UInt8],
        iterations: UInt32,
        hash: CryptoHash,
        byteLength: Int
    ) -> [UInt8] {
        let hLen = hash.byteLength
        let blockCount = (byteLength + hLen - 1) / hLen
        var derived: [UInt8] = []
        derived.reserveCapacity(blockCount * hLen)
        for blockIndex in 1...blockCount {
            var saltAndIndex = salt
            let beIndex = UInt32(blockIndex)
            saltAndIndex.append(UInt8((beIndex >> 24) & 0xFF))
            saltAndIndex.append(UInt8((beIndex >> 16) & 0xFF))
            saltAndIndex.append(UInt8((beIndex >> 8) & 0xFF))
            saltAndIndex.append(UInt8(beIndex & 0xFF))
            var u = CryptoHMAC.sign(hash, key: password, data: saltAndIndex)
            var t = u
            if iterations > 1 {
                for _ in 2...iterations {
                    u = CryptoHMAC.sign(hash, key: password, data: u)
                    for j in 0..<hLen { t[j] ^= u[j] }
                }
            }
            derived.append(contentsOf: t)
        }
        return Array(derived.prefix(byteLength))
    }

    static func deriveHKDF(
        ikm: [UInt8],
        salt: [UInt8],
        info: [UInt8],
        hash: CryptoHash,
        bitLength: Int
    ) throws -> [UInt8] {
        guard bitLength >= 0, bitLength % 8 == 0 else {
            throw SubtleCryptoError.operation("HKDF length must be a non-negative multiple of 8")
        }
        let hashLen = hash.byteLength
        let byteLength = bitLength / 8
        guard byteLength <= 255 * hashLen else {
            throw SubtleCryptoError.operation("HKDF derived length exceeds maximum")
        }
        if byteLength == 0 { return [] }
        // RFC 5869 Extract
        let effectiveSalt = salt.isEmpty ? [UInt8](repeating: 0, count: hashLen) : salt
        let prk = CryptoHMAC.sign(hash, key: effectiveSalt, data: ikm)
        // RFC 5869 Expand
        let n = (byteLength + hashLen - 1) / hashLen
        var previous: [UInt8] = []
        var okm: [UInt8] = []
        okm.reserveCapacity(n * hashLen)
        for i in 1...n {
            var input = previous
            input.append(contentsOf: info)
            input.append(UInt8(i))
            previous = CryptoHMAC.sign(hash, key: prk, data: input)
            okm.append(contentsOf: previous)
        }
        return Array(okm.prefix(byteLength))
    }
}

// MARK: - RSA (Security.framework + RFC 8017 OAEP/PSS helpers)

enum CryptoRSA {
    static func generateKeyPair(modulusLength: Int, publicExponent: [UInt8]) throws -> (
        privateKey: SecKey, publicKey: SecKey
    ) {
        guard modulusLength >= 256, modulusLength % 8 == 0 else {
            throw SubtleCryptoError.operation("Invalid RSA modulusLength")
        }
        let exp = trimmedUnsigned(publicExponent)
        // macOS SecKeyCreateRandomKey always generates keys with public exponent 65537 (0x010001).
        guard exp == [0x01, 0x00, 0x01] else {
            throw SubtleCryptoError.notSupported("Only RSA publicExponent 65537 is supported")
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: modulusLength,
        ]
        guard let privateKey = SecKeyCreateRandomKey(attrs as CFDictionary, nil),
            let publicKey = SecKeyCopyPublicKey(privateKey)
        else {
            throw SubtleCryptoError.operation("RSA key generation failed")
        }
        return (privateKey, publicKey)
    }

    static func importPublicPKCS1(_ pkcs1: [UInt8]) throws -> (key: SecKey, n: [UInt8], e: [UInt8]) {
        let components = try CryptoASN1.decodeRSAPublicKey(pkcs1)
        let modulusBits = CryptoASN1.bitLength(of: components.n)
        guard modulusBits >= 256 else {
            throw SubtleCryptoError.data("RSA modulus too small")
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: modulusBits,
        ]
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attrs as CFDictionary, nil) else {
            throw SubtleCryptoError.data("Invalid RSA public key")
        }
        return (key, components.n, components.e)
    }

    static func importPrivatePKCS1(_ pkcs1: [UInt8]) throws -> (
        key: SecKey, publicKey: SecKey, n: [UInt8], e: [UInt8]
    ) {
        let components = try CryptoASN1.decodeRSAPrivateKey(pkcs1)
        let modulusBits = CryptoASN1.bitLength(of: components.n)
        guard modulusBits >= 256 else {
            throw SubtleCryptoError.data("RSA modulus too small")
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: modulusBits,
        ]
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attrs as CFDictionary, nil),
            let pub = SecKeyCopyPublicKey(key)
        else {
            throw SubtleCryptoError.data("Invalid RSA private key")
        }
        return (key, pub, components.n, components.e)
    }

    static func exportExternal(_ key: SecKey) throws -> [UInt8] {
        guard let data = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            throw SubtleCryptoError.operation("Failed to export RSA key")
        }
        return [UInt8](data)
    }

    static func trimmedUnsigned(_ bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        while out.count > 1 && out[0] == 0 { out.removeFirst() }
        return out
    }

    // RSASSA-PKCS1-v1_5
    static func signPKCS1v15(key: SecKey, hash: CryptoHash, data: [UInt8]) throws -> [UInt8] {
        let alg: SecKeyAlgorithm
        switch hash {
        case .sha1: alg = .rsaSignatureMessagePKCS1v15SHA1
        case .sha256: alg = .rsaSignatureMessagePKCS1v15SHA256
        case .sha384: alg = .rsaSignatureMessagePKCS1v15SHA384
        case .sha512: alg = .rsaSignatureMessagePKCS1v15SHA512
        case .sha3_256, .sha3_384, .sha3_512:
            throw SubtleCryptoError.notSupported("\(hash.rawValue) is not supported for RSASSA-PKCS1-v1_5")
        }
        guard let sig = SecKeyCreateSignature(key, alg, Data(data) as CFData, nil) as Data? else {
            throw SubtleCryptoError.operation("RSASSA-PKCS1-v1_5 signing failed")
        }
        return [UInt8](sig)
    }

    static func verifyPKCS1v15(key: SecKey, hash: CryptoHash, signature: [UInt8], data: [UInt8]) -> Bool {
        let alg: SecKeyAlgorithm
        switch hash {
        case .sha1: alg = .rsaSignatureMessagePKCS1v15SHA1
        case .sha256: alg = .rsaSignatureMessagePKCS1v15SHA256
        case .sha384: alg = .rsaSignatureMessagePKCS1v15SHA384
        case .sha512: alg = .rsaSignatureMessagePKCS1v15SHA512
        case .sha3_256, .sha3_384, .sha3_512: return false
        }
        return SecKeyVerifySignature(key, alg, Data(data) as CFData, Data(signature) as CFData, nil)
    }

    // RSA-PSS (RFC 8017)
    static func signPSS(
        key: SecKey,
        hash: CryptoHash,
        modulusBits: Int,
        saltLength: Int,
        data: [UInt8]
    ) throws -> [UInt8] {
        if saltLength == hash.byteLength, !hash.isSHA3 {
            let alg: SecKeyAlgorithm =
                switch hash {
                case .sha1: .rsaSignatureMessagePSSSHA1
                case .sha256: .rsaSignatureMessagePSSSHA256
                case .sha384: .rsaSignatureMessagePSSSHA384
                case .sha512: .rsaSignatureMessagePSSSHA512
                case .sha3_256, .sha3_384, .sha3_512: .rsaSignatureMessagePSSSHA256
                }
            guard let sig = SecKeyCreateSignature(key, alg, Data(data) as CFData, nil) as Data? else {
                throw SubtleCryptoError.operation("RSA-PSS signing failed")
            }
            return [UInt8](sig)
        }
        let em = try emsaPSSEncode(message: data, emBits: modulusBits - 1, hash: hash, saltLength: saltLength)
        let k = (modulusBits + 7) / 8
        var padded = em
        if padded.count < k {
            padded = [UInt8](repeating: 0, count: k - padded.count) + padded
        }
        guard
            let sig = SecKeyCreateDecryptedData(key, .rsaEncryptionRaw, Data(padded) as CFData, nil)
                as Data?
        else {
            throw SubtleCryptoError.operation("RSA-PSS signing failed")
        }
        return [UInt8](sig)
    }

    static func verifyPSS(
        key: SecKey,
        hash: CryptoHash,
        modulusBits: Int,
        saltLength: Int,
        signature: [UInt8],
        data: [UInt8]
    ) -> Bool {
        let k = (modulusBits + 7) / 8
        guard signature.count == k else { return false }
        if saltLength == hash.byteLength, !hash.isSHA3 {
            let alg: SecKeyAlgorithm =
                switch hash {
                case .sha1: .rsaSignatureMessagePSSSHA1
                case .sha256: .rsaSignatureMessagePSSSHA256
                case .sha384: .rsaSignatureMessagePSSSHA384
                case .sha512: .rsaSignatureMessagePSSSHA512
                case .sha3_256, .sha3_384, .sha3_512: .rsaSignatureMessagePSSSHA256
                }
            return SecKeyVerifySignature(key, alg, Data(data) as CFData, Data(signature) as CFData, nil)
        }
        guard
            let emData = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, Data(signature) as CFData, nil)
                as Data?
        else {
            return false
        }
        let emLen = (modulusBits - 1 + 7) / 8
        var em = [UInt8](emData)
        if em.count > emLen {
            guard em.prefix(em.count - emLen).allSatisfy({ $0 == 0 }) else { return false }
            em = Array(em.suffix(emLen))
        }
        return emsaPSSVerify(
            message: data,
            em: em,
            emBits: modulusBits - 1,
            hash: hash,
            saltLength: saltLength
        )
    }

    private static func emsaPSSEncode(
        message: [UInt8],
        emBits: Int,
        hash: CryptoHash,
        saltLength: Int
    ) throws -> [UInt8] {
        let mHash = CryptoDigest.hash(hash, data: message)
        let hLen = hash.byteLength
        let emLen = (emBits + 7) / 8
        guard saltLength >= 0, emLen >= hLen + saltLength + 2 else {
            throw SubtleCryptoError.operation("RSA-PSS saltLength too large for modulus")
        }
        let salt = try CryptoRandom.bytes(count: saltLength)
        let mPrime = [UInt8](repeating: 0, count: 8) + mHash + salt
        let h = CryptoDigest.hash(hash, data: mPrime)
        let ps = [UInt8](repeating: 0, count: emLen - saltLength - hLen - 2)
        let db = ps + [0x01] + salt
        let dbMask = CryptoDigest.mgf1(hash, seed: h, maskLength: emLen - hLen - 1)
        var maskedDB = [UInt8](repeating: 0, count: db.count)
        for i in 0..<db.count { maskedDB[i] = db[i] ^ dbMask[i] }
        let unusedBits = 8 * emLen - emBits
        if unusedBits > 0 {
            maskedDB[0] &= UInt8(0xFF >> unusedBits)
        }
        return maskedDB + h + [0xBC]
    }

    private static func emsaPSSVerify(
        message: [UInt8],
        em: [UInt8],
        emBits: Int,
        hash: CryptoHash,
        saltLength: Int
    ) -> Bool {
        let hLen = hash.byteLength
        let emLen = (emBits + 7) / 8
        guard saltLength >= 0, em.count == emLen, emLen >= hLen + saltLength + 2 else { return false }
        guard em[emLen - 1] == 0xBC else { return false }
        let maskedDBLen = emLen - hLen - 1
        var maskedDB = Array(em[0..<maskedDBLen])
        let h = Array(em[maskedDBLen..<(maskedDBLen + hLen)])
        let unusedBits = 8 * emLen - emBits
        if unusedBits > 0 {
            let highMask = UInt8(0xFF) << (8 - unusedBits)
            guard (maskedDB[0] & highMask) == 0 else { return false }
        }
        let dbMask = CryptoDigest.mgf1(hash, seed: h, maskLength: maskedDBLen)
        for i in 0..<maskedDBLen { maskedDB[i] ^= dbMask[i] }
        if unusedBits > 0 {
            maskedDB[0] &= UInt8(0xFF >> unusedBits)
        }
        let zeroCount = emLen - hLen - saltLength - 2
        for i in 0..<zeroCount {
            if maskedDB[i] != 0 { return false }
        }
        guard maskedDB[zeroCount] == 0x01 else { return false }
        let salt = Array(maskedDB[(zeroCount + 1)...])
        let mHash = CryptoDigest.hash(hash, data: message)
        let mPrime = [UInt8](repeating: 0, count: 8) + mHash + salt
        let hPrime = CryptoDigest.hash(hash, data: mPrime)
        return CryptoHMAC.constantTimeEqual(h, hPrime)
    }

    // RSA-OAEP (RFC 8017)
    static func encryptOAEP(
        key: SecKey,
        hash: CryptoHash,
        modulusBits: Int,
        label: [UInt8],
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        if label.isEmpty, !hash.isSHA3 {
            let alg: SecKeyAlgorithm =
                switch hash {
                case .sha1: .rsaEncryptionOAEPSHA1
                case .sha256: .rsaEncryptionOAEPSHA256
                case .sha384: .rsaEncryptionOAEPSHA384
                case .sha512: .rsaEncryptionOAEPSHA512
                case .sha3_256, .sha3_384, .sha3_512: .rsaEncryptionOAEPSHA256
                }
            guard
                let encrypted = SecKeyCreateEncryptedData(key, alg, Data(plaintext) as CFData, nil)
                    as Data?
            else {
                throw SubtleCryptoError.operation("RSA-OAEP encryption failed")
            }
            return [UInt8](encrypted)
        }
        let k = (modulusBits + 7) / 8
        let hLen = hash.byteLength
        guard plaintext.count <= k - 2 * hLen - 2 else {
            throw SubtleCryptoError.operation("RSA-OAEP plaintext too long")
        }
        let lHash = CryptoDigest.hash(hash, data: label)
        let ps = [UInt8](repeating: 0, count: k - plaintext.count - 2 * hLen - 2)
        let db = lHash + ps + [0x01] + plaintext
        let seed = try CryptoRandom.bytes(count: hLen)
        let dbMask = CryptoDigest.mgf1(hash, seed: seed, maskLength: k - hLen - 1)
        var maskedDB = [UInt8](repeating: 0, count: db.count)
        for i in 0..<db.count { maskedDB[i] = db[i] ^ dbMask[i] }
        let seedMask = CryptoDigest.mgf1(hash, seed: maskedDB, maskLength: hLen)
        var maskedSeed = [UInt8](repeating: 0, count: hLen)
        for i in 0..<hLen { maskedSeed[i] = seed[i] ^ seedMask[i] }
        let em = [0x00] + maskedSeed + maskedDB
        guard
            let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, Data(em) as CFData, nil)
                as Data?
        else {
            throw SubtleCryptoError.operation("RSA-OAEP encryption failed")
        }
        return [UInt8](encrypted)
    }

    static func decryptOAEP(
        key: SecKey,
        hash: CryptoHash,
        modulusBits: Int,
        label: [UInt8],
        ciphertext: [UInt8]
    ) throws -> [UInt8] {
        let k = (modulusBits + 7) / 8
        guard ciphertext.count == k else {
            throw SubtleCryptoError.operation("Invalid RSA-OAEP ciphertext length")
        }
        if label.isEmpty, !hash.isSHA3 {
            let alg: SecKeyAlgorithm =
                switch hash {
                case .sha1: .rsaEncryptionOAEPSHA1
                case .sha256: .rsaEncryptionOAEPSHA256
                case .sha384: .rsaEncryptionOAEPSHA384
                case .sha512: .rsaEncryptionOAEPSHA512
                case .sha3_256, .sha3_384, .sha3_512: .rsaEncryptionOAEPSHA256
                }
            guard
                let decrypted = SecKeyCreateDecryptedData(key, alg, Data(ciphertext) as CFData, nil)
                    as Data?
            else {
                throw SubtleCryptoError.operation("RSA-OAEP decryption failed")
            }
            return [UInt8](decrypted)
        }
        let hLen = hash.byteLength
        guard k >= 2 * hLen + 2 else {
            throw SubtleCryptoError.operation("RSA-OAEP decryption error")
        }
        guard
            let emData = SecKeyCreateDecryptedData(key, .rsaEncryptionRaw, Data(ciphertext) as CFData, nil)
                as Data?
        else {
            throw SubtleCryptoError.operation("RSA-OAEP decryption failed")
        }
        var em = [UInt8](emData)
        if em.count < k {
            em = [UInt8](repeating: 0, count: k - em.count) + em
        }
        guard em.count == k else {
            throw SubtleCryptoError.operation("RSA-OAEP decryption failed")
        }
        let y = em[0]
        let maskedSeed = Array(em[1..<(1 + hLen)])
        let maskedDB = Array(em[(1 + hLen)...])
        let seedMask = CryptoDigest.mgf1(hash, seed: maskedDB, maskLength: hLen)
        var seed = [UInt8](repeating: 0, count: hLen)
        for i in 0..<hLen { seed[i] = maskedSeed[i] ^ seedMask[i] }
        let dbMask = CryptoDigest.mgf1(hash, seed: seed, maskLength: k - hLen - 1)
        var db = [UInt8](repeating: 0, count: maskedDB.count)
        for i in 0..<maskedDB.count { db[i] = maskedDB[i] ^ dbMask[i] }
        let lHash = CryptoDigest.hash(hash, data: label)
        let lHashPrime = Array(db[0..<hLen])
        let lHashMatch = CryptoHMAC.constantTimeEqual(lHash, lHashPrime)
        var sepIndex = -1
        var bad = (y != 0) || !lHashMatch
        for i in hLen..<db.count {
            if sepIndex == -1 {
                if db[i] == 0x01 {
                    sepIndex = i
                } else if db[i] != 0x00 {
                    bad = true
                }
            }
        }
        if bad || sepIndex == -1 {
            throw SubtleCryptoError.operation("RSA-OAEP decryption failed")
        }
        return Array(db[(sepIndex + 1)...])
    }
}
