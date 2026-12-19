import Foundation

/// Minimal DER/ASN.1 encoder and decoder for Web Crypto SPKI, PKCS#8, PKCS#1, and EC key serialization.
enum CryptoASN1 {
    struct Node {
        let tag: UInt8
        let valueOffset: Int
        let valueLength: Int
        let totalLength: Int
        let bytes: [UInt8]

        var valueBytes: [UInt8] {
            Array(bytes[valueOffset..<(valueOffset + valueLength)])
        }

        var children: [Node]? {
            // Constructed bit (0x20)
            guard (tag & 0x20) != 0 else { return nil }
            return try? parseAll(Array(bytes[valueOffset..<(valueOffset + valueLength)]))
        }
    }

    // Universal DER tags
    static let tagInteger: UInt8 = 0x02
    static let tagBitString: UInt8 = 0x03
    static let tagOctetString: UInt8 = 0x04
    static let tagNull: UInt8 = 0x05
    static let tagOID: UInt8 = 0x06
    static let tagSequence: UInt8 = 0x30
    static let tagContext0Constructed: UInt8 = 0xA0
    static let tagContext1Constructed: UInt8 = 0xA1

    // Well-known AlgorithmIdentifier OIDs (DER encoded value bytes, without tag/length)
    static let oidRSAEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
    static let oidECPublicKey: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
    static let oidPrime256v1: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    static let oidSecp384r1: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x22]
    static let oidSecp521r1: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x23]
    static let oidX25519: [UInt8] = [0x2B, 0x65, 0x6E]
    static let oidEd25519: [UInt8] = [0x2B, 0x65, 0x70]

    // MARK: - Encoding

    static func encodeLength(_ length: Int) -> [UInt8] {
        if length < 0x80 {
            return [UInt8(length)]
        }
        var remaining = length
        var lengthBytes: [UInt8] = []
        while remaining > 0 {
            lengthBytes.append(UInt8(remaining & 0xFF))
            remaining >>= 8
        }
        lengthBytes.reverse()
        return [UInt8(0x80 | lengthBytes.count)] + lengthBytes
    }

    static func tlv(tag: UInt8, content: [UInt8]) -> [UInt8] {
        [tag] + encodeLength(content.count) + content
    }

    static func sequence(_ items: [[UInt8]]) -> [UInt8] {
        tlv(tag: tagSequence, content: items.flatMap { $0 })
    }

    static func integer(unsigned: [UInt8]) -> [UInt8] {
        var trimmed = unsigned
        while trimmed.count > 1 && trimmed[0] == 0 {
            trimmed.removeFirst()
        }
        if trimmed.isEmpty {
            trimmed = [0]
        }
        if (trimmed[0] & 0x80) != 0 {
            trimmed.insert(0, at: 0)
        }
        return tlv(tag: tagInteger, content: trimmed)
    }

    static func octetString(_ bytes: [UInt8]) -> [UInt8] {
        tlv(tag: tagOctetString, content: bytes)
    }

    static func bitString(_ bytes: [UInt8]) -> [UInt8] {
        tlv(tag: tagBitString, content: [0x00] + bytes)
    }

    static func oid(_ value: [UInt8]) -> [UInt8] {
        tlv(tag: tagOID, content: value)
    }

    static func null() -> [UInt8] {
        [tagNull, 0x00]
    }

    // MARK: - Decoding

    static func parse(_ bytes: [UInt8]) throws -> Node {
        let node = try parseOne(bytes, offset: 0)
        guard node.totalLength == bytes.count else {
            throw SubtleCryptoError.data("Trailing bytes in DER structure")
        }
        return node
    }

    static func parseAll(_ bytes: [UInt8]) throws -> [Node] {
        var nodes: [Node] = []
        var offset = 0
        while offset < bytes.count {
            let node = try parseOne(bytes, offset: offset)
            nodes.append(node)
            offset += node.totalLength
        }
        return nodes
    }

    private static func parseOne(_ bytes: [UInt8], offset: Int) throws -> Node {
        guard offset + 2 <= bytes.count else {
            throw SubtleCryptoError.data("Truncated DER structure")
        }
        let tag = bytes[offset]
        let firstLen = bytes[offset + 1]
        var cursor = offset + 2
        let valueLength: Int
        if (firstLen & 0x80) == 0 {
            valueLength = Int(firstLen)
        } else {
            let count = Int(firstLen & 0x7F)
            guard count > 0, count <= MemoryLayout<Int>.size, cursor + count <= bytes.count else {
                throw SubtleCryptoError.data("Invalid DER length encoding")
            }
            var decoded = 0
            for i in 0..<count {
                let byte = bytes[cursor + i]
                // Reject non-minimal length encoding per DER
                if i == 0 && byte == 0 {
                    throw SubtleCryptoError.data("Non-minimal DER length encoding")
                }
                if decoded > (Int.max >> 8) {
                    throw SubtleCryptoError.data("DER length overflow")
                }
                decoded = (decoded << 8) | Int(byte)
            }
            guard decoded >= 0x80 else {
                throw SubtleCryptoError.data("Non-canonical DER length encoding")
            }
            valueLength = decoded
            cursor += count
        }
        guard valueLength <= bytes.count - cursor else {
            throw SubtleCryptoError.data("DER value exceeds input length")
        }
        let slice = Array(bytes[offset..<(cursor + valueLength)])
        return Node(
            tag: tag,
            valueOffset: cursor - offset,
            valueLength: valueLength,
            totalLength: (cursor - offset) + valueLength,
            bytes: slice
        )
    }

    /// Reads an unsigned big-endian integer from a DER INTEGER node, stripping any leading 0x00 sign byte.
    static func unsignedInteger(from node: Node) throws -> [UInt8] {
        guard node.tag == tagInteger else {
            throw SubtleCryptoError.data("Expected DER INTEGER")
        }
        var value = node.valueBytes
        guard !value.isEmpty else {
            throw SubtleCryptoError.data("Empty DER INTEGER")
        }
        if (value[0] & 0x80) != 0 {
            throw SubtleCryptoError.data("Negative DER INTEGER not allowed")
        }
        while value.count > 1 && value[0] == 0 {
            value.removeFirst()
        }
        return value
    }

    // MARK: - SPKI / PKCS#8 Wrapping & Unwrapping

    static func wrapSPKI(oid: [UInt8], includeNull: Bool, keyBytes: [UInt8]) -> [UInt8] {
        let algId =
            includeNull
            ? sequence([self.oid(oid), null()])
            : sequence([self.oid(oid)])
        return sequence([algId, bitString(keyBytes)])
    }

    static func unwrapSPKI(_ der: [UInt8]) throws -> (oid: [UInt8], params: Node?, keyBytes: [UInt8]) {
        let root = try parse(der)
        guard root.tag == tagSequence, let items = root.children, items.count == 2 else {
            throw SubtleCryptoError.data("Invalid SPKI structure")
        }
        let algSeq = items[0]
        guard algSeq.tag == tagSequence, let algItems = algSeq.children, !algItems.isEmpty,
            algItems.count <= 2, algItems[0].tag == tagOID
        else {
            throw SubtleCryptoError.data("Invalid SPKI AlgorithmIdentifier")
        }
        let bitStr = items[1]
        guard bitStr.tag == tagBitString, bitStr.valueLength >= 1, bitStr.valueBytes[0] == 0x00 else {
            throw SubtleCryptoError.data("Invalid SPKI BIT STRING")
        }
        let keyBytes = Array(bitStr.valueBytes.dropFirst())
        return (
            oid: algItems[0].valueBytes,
            params: algItems.count > 1 ? algItems[1] : nil,
            keyBytes: keyBytes
        )
    }

    static func wrapPKCS8(oid: [UInt8], includeNull: Bool, privateKeyBytes: [UInt8]) -> [UInt8] {
        let algId =
            includeNull
            ? sequence([self.oid(oid), null()])
            : sequence([self.oid(oid)])
        return sequence([integer(unsigned: [0]), algId, octetString(privateKeyBytes)])
    }

    static func unwrapPKCS8(_ der: [UInt8]) throws -> (
        oid: [UInt8], params: Node?, privateKeyBytes: [UInt8]
    ) {
        let root = try parse(der)
        guard root.tag == tagSequence, let items = root.children, items.count >= 3, items.count <= 4 else {
            throw SubtleCryptoError.data("Invalid PKCS#8 structure")
        }
        let version = try unsignedInteger(from: items[0])
        guard version == [0] else {
            throw SubtleCryptoError.data("Unsupported PKCS#8 version")
        }
        let algSeq = items[1]
        guard algSeq.tag == tagSequence, let algItems = algSeq.children, !algItems.isEmpty,
            algItems.count <= 2, algItems[0].tag == tagOID
        else {
            throw SubtleCryptoError.data("Invalid PKCS#8 AlgorithmIdentifier")
        }
        guard items[2].tag == tagOctetString else {
            throw SubtleCryptoError.data("Invalid PKCS#8 privateKey OCTET STRING")
        }
        return (
            oid: algItems[0].valueBytes,
            params: algItems.count > 1 ? algItems[1] : nil,
            privateKeyBytes: items[2].valueBytes
        )
    }

    // MARK: - RSA PKCS#1

    struct RSAPublicComponents {
        let n: [UInt8]
        let e: [UInt8]
    }

    struct RSAPrivateComponents {
        let n: [UInt8]
        let e: [UInt8]
        let d: [UInt8]
        let p: [UInt8]
        let q: [UInt8]
        let dp: [UInt8]
        let dq: [UInt8]
        let qi: [UInt8]
    }

    static func encodeRSAPublicKey(_ components: RSAPublicComponents) -> [UInt8] {
        sequence([integer(unsigned: components.n), integer(unsigned: components.e)])
    }

    static func decodeRSAPublicKey(_ der: [UInt8]) throws -> RSAPublicComponents {
        let root = try parse(der)
        guard root.tag == tagSequence, let items = root.children, items.count == 2 else {
            throw SubtleCryptoError.data("Invalid RSA public key DER")
        }
        return RSAPublicComponents(
            n: try unsignedInteger(from: items[0]),
            e: try unsignedInteger(from: items[1])
        )
    }

    static func encodeRSAPrivateKey(_ c: RSAPrivateComponents) -> [UInt8] {
        sequence([
            integer(unsigned: [0]),
            integer(unsigned: c.n),
            integer(unsigned: c.e),
            integer(unsigned: c.d),
            integer(unsigned: c.p),
            integer(unsigned: c.q),
            integer(unsigned: c.dp),
            integer(unsigned: c.dq),
            integer(unsigned: c.qi),
        ])
    }

    static func decodeRSAPrivateKey(_ der: [UInt8]) throws -> RSAPrivateComponents {
        let root = try parse(der)
        guard root.tag == tagSequence, let items = root.children, items.count >= 9 else {
            throw SubtleCryptoError.data("Invalid RSA private key DER")
        }
        let version = try unsignedInteger(from: items[0])
        guard version == [0] else {
            throw SubtleCryptoError.data("Unsupported RSA private key version")
        }
        return RSAPrivateComponents(
            n: try unsignedInteger(from: items[1]),
            e: try unsignedInteger(from: items[2]),
            d: try unsignedInteger(from: items[3]),
            p: try unsignedInteger(from: items[4]),
            q: try unsignedInteger(from: items[5]),
            dp: try unsignedInteger(from: items[6]),
            dq: try unsignedInteger(from: items[7]),
            qi: try unsignedInteger(from: items[8])
        )
    }

    /// Computes exact modulus bit length from big-endian unsigned modulus bytes.
    static func bitLength(of unsignedBytes: [UInt8]) -> Int {
        var idx = 0
        while idx < unsignedBytes.count && unsignedBytes[idx] == 0 { idx += 1 }
        guard idx < unsignedBytes.count else { return 0 }
        let leadingByte = unsignedBytes[idx]
        let topBits = 8 - leadingByte.leadingZeroBitCount
        return topBits + (unsignedBytes.count - idx - 1) * 8
    }

    // MARK: - OKP (Ed25519 / X25519)

    static func wrapOKPPublicKey(oid: [UInt8], raw: [UInt8]) -> [UInt8] {
        wrapSPKI(oid: oid, includeNull: false, keyBytes: raw)
    }

    static func wrapOKPPrivateKey(oid: [UInt8], raw: [UInt8]) -> [UInt8] {
        wrapPKCS8(oid: oid, includeNull: false, privateKeyBytes: octetString(raw))
    }

    static func unwrapOKPPrivateKey(_ der: [UInt8], expectedOID: [UInt8]) throws -> [UInt8] {
        let parsed = try unwrapPKCS8(der)
        guard parsed.oid == expectedOID, parsed.params == nil else {
            throw SubtleCryptoError.data("Unexpected OKP PKCS#8 AlgorithmIdentifier")
        }
        let inner = try parse(parsed.privateKeyBytes)
        guard inner.tag == tagOctetString, inner.valueLength == 32 else {
            throw SubtleCryptoError.data("Invalid OKP PKCS#8 private key material")
        }
        return inner.valueBytes
    }
}
