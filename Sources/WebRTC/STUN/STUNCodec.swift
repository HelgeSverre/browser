import CryptoKit
import Foundation

/// RFC 8489 packet framing shared by ICE and TURN.
/// Socket ownership, transactions and retry policy belong to the caller.
package enum STUNCodec {
    package static let magicCookie: UInt32 = 0x2112_A442

    package static func decode(_ bytes: Data) throws -> STUNMessage {
        try STUNMessage(decoding: bytes)
    }
}

package enum STUNCodecError: Error, Equatable, Sendable {
    case truncatedHeader
    case invalidMessageType(UInt16)
    case invalidMagicCookie(UInt32)
    case invalidMessageLength(Int)
    case truncatedAttribute
    case invalidAttributePadding
    case malformedAttribute(UInt16)
    case duplicateAttribute(UInt16)
    case integrityMissing
    case integrityMismatch
    case fingerprintMissing
    case fingerprintMismatch
}

package struct STUNTransactionID: Hashable, Sendable {
    package static let byteCount = 12
    package let bytes: [UInt8]

    package init(_ bytes: [UInt8]) {
        precondition(bytes.count == Self.byteCount)
        self.bytes = bytes
    }

    package init() {
        var generator = SystemRandomNumberGenerator()
        self.init((0..<Self.byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

package enum STUNMessageClass: UInt8, Sendable {
    case request = 0
    case indication = 1
    case successResponse = 2
    case errorResponse = 3
}

package enum STUNIntegrityAlgorithm: Sendable {
    case sha1
    case sha256
}

package struct STUNMessageType: Hashable, Sendable {
    package let method: UInt16
    package let messageClass: STUNMessageClass

    package init(method: UInt16, messageClass: STUNMessageClass) throws {
        guard method <= 0x0FFF else { throw STUNCodecError.invalidMessageType(method) }
        self.method = method
        self.messageClass = messageClass
    }

    package static let bindingRequest = STUNMessageType(uncheckedMethod: 0x001, messageClass: .request)
    package static let bindingSuccess = STUNMessageType(
        uncheckedMethod: 0x001,
        messageClass: .successResponse
    )
    package static let bindingError = STUNMessageType(uncheckedMethod: 0x001, messageClass: .errorResponse)

    private init(uncheckedMethod: UInt16, messageClass: STUNMessageClass) {
        method = uncheckedMethod
        self.messageClass = messageClass
    }

    fileprivate init(wireValue: UInt16) throws {
        guard wireValue & 0xC000 == 0 else { throw STUNCodecError.invalidMessageType(wireValue) }
        let method = (wireValue & 0x000F) | ((wireValue & 0x00E0) >> 1) | ((wireValue & 0x3E00) >> 2)
        let encodedClass = ((wireValue >> 4) & 0x01) | ((wireValue >> 7) & 0x02)
        guard let messageClass = STUNMessageClass(rawValue: UInt8(encodedClass)) else {
            throw STUNCodecError.invalidMessageType(wireValue)
        }
        try self.init(method: method, messageClass: messageClass)
    }

    fileprivate var wireValue: UInt16 {
        method & 0x000F
            | ((method & 0x0070) << 1)
            | ((method & 0x0F80) << 2)
            | (UInt16(messageClass.rawValue & 0x01) << 4)
            | (UInt16(messageClass.rawValue & 0x02) << 7)
    }
}

package struct STUNAddress: Hashable, Sendable {
    package enum Family: UInt8, Sendable {
        case ipv4 = 0x01
        case ipv6 = 0x02

        fileprivate var byteCount: Int { self == .ipv4 ? 4 : 16 }
    }

    package let family: Family
    package let port: UInt16
    package let address: [UInt8]

    package init(family: Family, port: UInt16, address: [UInt8]) throws {
        guard address.count == family.byteCount else { throw STUNCodecError.malformedAttribute(0) }
        self.family = family
        self.port = port
        self.address = address
    }
}

package struct STUNErrorCode: Hashable, Sendable {
    package let code: UInt16
    package let reason: String

    package init(code: UInt16, reason: String) throws {
        guard (300...699).contains(code) else { throw STUNCodecError.malformedAttribute(0x0009) }
        self.code = code
        self.reason = reason
    }
}

package enum STUNAttribute: Hashable, Sendable {
    case mappedAddress(STUNAddress)
    case xorMappedAddress(STUNAddress)
    case xorRelayedAddress(STUNAddress)
    case xorPeerAddress(STUNAddress)
    case username(String)
    case realm(String)
    case nonce(String)
    case software(String)
    case messageIntegrity(Data)
    case messageIntegritySHA256(Data)
    case fingerprint(UInt32)
    case errorCode(STUNErrorCode)
    case priority(UInt32)
    case useCandidate
    case iceControlling(UInt64)
    case iceControlled(UInt64)
    case requestedTransport(UInt8)
    case evenPort(reserveNext: Bool)
    case dontFragment
    case lifetime(UInt32)
    case channelNumber(UInt16)
    case data(Data)
    case unknown(type: UInt16, value: Data)

    fileprivate var type: UInt16 {
        switch self {
        case .mappedAddress: 0x0001
        case .username: 0x0006
        case .messageIntegrity: 0x0008
        case .messageIntegritySHA256: 0x001C
        case .errorCode: 0x0009
        case .channelNumber: 0x000C
        case .lifetime: 0x000D
        case .data: 0x0013
        case .realm: 0x0014
        case .nonce: 0x0015
        case .xorRelayedAddress: 0x0016
        case .xorPeerAddress: 0x0012
        case .requestedTransport: 0x0019
        case .evenPort: 0x0018
        case .dontFragment: 0x001A
        case .xorMappedAddress: 0x0020
        case .priority: 0x0024
        case .useCandidate: 0x0025
        case .software: 0x8022
        case .fingerprint: 0x8028
        case .iceControlled: 0x8029
        case .iceControlling: 0x802A
        case .unknown(let type, _): type
        }
    }
}

package struct STUNMessage: Hashable, Sendable {
    package let type: STUNMessageType
    package let transactionID: STUNTransactionID
    package let attributes: [STUNAttribute]

    package init(
        type: STUNMessageType,
        transactionID: STUNTransactionID = .init(),
        attributes: [STUNAttribute] = []
    ) {
        self.type = type
        self.transactionID = transactionID
        self.attributes = attributes
        originalPacket = nil
    }

    package static func bindingRequest(
        transactionID: STUNTransactionID = .init(),
        username: String,
        integrityKey: Data,
        useCandidate: Bool = false,
        priority: UInt32? = nil,
        iceControlling: UInt64? = nil,
        iceControlled: UInt64? = nil
    ) -> STUNMessage {
        _ = integrityKey
        var attributes: [STUNAttribute] = [.username(username)]
        if let priority { attributes.append(.priority(priority)) }
        if let iceControlling { attributes.append(.iceControlling(iceControlling)) }
        if let iceControlled { attributes.append(.iceControlled(iceControlled)) }
        if useCandidate { attributes.append(.useCandidate) }
        return STUNMessage(type: .bindingRequest, transactionID: transactionID, attributes: attributes)
    }

    /// Encodes RFC 8489 message integrity then FINGERPRINT.
    package func encoded(
        integrityKey: Data? = nil,
        integrityAlgorithm: STUNIntegrityAlgorithm = .sha1,
        includeFingerprint: Bool = false
    ) throws -> Data {
        guard
            !attributes.contains(where: {
                if case .messageIntegrity = $0 { return true }
                if case .messageIntegritySHA256 = $0 { return true }
                return false
            })
        else {
            throw STUNCodecError.duplicateAttribute(0x0008)
        }
        guard
            !attributes.contains(where: {
                if case .fingerprint = $0 { return true }
                return false
            })
        else {
            throw STUNCodecError.duplicateAttribute(0x8028)
        }

        var packet = header(length: 0)
        for attribute in attributes { try append(attribute, to: &packet, transactionID: transactionID) }

        if let integrityKey {
            let length = integrityAlgorithm == .sha1 ? 20 : 32
            setLength(packet.count - Self.headerLength + 4 + length, in: &packet)
            let integrity = Self.hmac(integrityAlgorithm, key: integrityKey, message: packet)
            let attribute: STUNAttribute =
                integrityAlgorithm == .sha1
                ? .messageIntegrity(integrity)
                : .messageIntegritySHA256(integrity)
            try append(attribute, to: &packet, transactionID: transactionID)
        }
        if includeFingerprint {
            setLength(packet.count - Self.headerLength + 8, in: &packet)
            try append(.fingerprint(crc32(packet) ^ 0x5354_554E), to: &packet, transactionID: transactionID)
        }
        setLength(packet.count - Self.headerLength, in: &packet)
        return packet
    }

    package func validatedMappedAddress(
        integrityKey: Data? = nil,
        requireIntegrity: Bool = false,
        requireFingerprint: Bool = false
    ) throws -> STUNAddress? {
        guard let originalPacket else { throw STUNCodecError.integrityMissing }
        try Self.validate(
            originalPacket,
            integrityKey: integrityKey,
            requireIntegrity: requireIntegrity,
            requireFingerprint: requireFingerprint
        )
        return attributes.compactMap { attribute in
            switch attribute {
            case .xorMappedAddress(let address), .mappedAddress(let address): address
            default: nil
            }
        }.first
    }

    package func validate(
        integrityKey: Data? = nil,
        requireIntegrity: Bool = false,
        requireFingerprint: Bool = false
    ) throws {
        guard let originalPacket else { throw STUNCodecError.integrityMissing }
        try Self.validate(
            originalPacket,
            integrityKey: integrityKey,
            requireIntegrity: requireIntegrity,
            requireFingerprint: requireFingerprint
        )
    }

    package func firstAttribute(matching predicate: (STUNAttribute) -> Bool) -> STUNAttribute? {
        attributes.first(where: predicate)
    }

    /// Unknown attributes below `0x8000` are comprehension-required. A STUN
    /// server can use this list to construct a 420 Unknown Attribute error.
    package var unknownComprehensionRequiredAttributes: [UInt16] {
        attributes.compactMap { attribute in
            guard case .unknown(let type, _) = attribute, type < 0x8000 else { return nil }
            return type
        }
    }

    private static let headerLength = 20
    private let originalPacket: Data?

    private init(
        type: STUNMessageType,
        transactionID: STUNTransactionID,
        attributes: [STUNAttribute],
        originalPacket: Data
    ) {
        self.type = type
        self.transactionID = transactionID
        self.attributes = attributes
        self.originalPacket = originalPacket
    }

    package init(decoding packet: Data) throws {
        guard packet.count >= Self.headerLength else { throw STUNCodecError.truncatedHeader }
        let wireType = packet.rtcUInt16(at: 0)!
        let bodyLength = Int(packet.rtcUInt16(at: 2)!)
        guard bodyLength.isMultiple(of: 4), packet.count == Self.headerLength + bodyLength else {
            throw STUNCodecError.invalidMessageLength(bodyLength)
        }
        let cookie = packet.rtcUInt32(at: 4)!
        guard cookie == STUNCodec.magicCookie else { throw STUNCodecError.invalidMagicCookie(cookie) }
        let type = try STUNMessageType(wireValue: wireType)
        let transactionID = STUNTransactionID(Array(packet[8..<20]))

        var offset = Self.headerLength
        var attributes: [STUNAttribute] = []
        while offset < packet.count {
            guard offset + 4 <= packet.count else { throw STUNCodecError.truncatedAttribute }
            let attributeType = packet.rtcUInt16(at: offset)!
            let length = Int(packet.rtcUInt16(at: offset + 2)!)
            let valueStart = offset + 4
            let valueEnd = valueStart + length
            guard valueEnd <= packet.count else { throw STUNCodecError.truncatedAttribute }
            let paddedEnd = valueEnd + ((4 - length % 4) % 4)
            // RFC 8489 §6 permits arbitrary padding octets. They are not part
            // of an attribute value and must be ignored by a receiver.
            guard paddedEnd <= packet.count else { throw STUNCodecError.invalidAttributePadding }
            let value = Data(packet[valueStart..<valueEnd])
            attributes.append(
                try Self.decodeAttribute(attributeType, value: value, transactionID: transactionID)
            )
            offset = paddedEnd
        }
        self.init(type: type, transactionID: transactionID, attributes: attributes, originalPacket: packet)
    }

    private func header(length: Int) -> Data {
        var packet = Data()
        packet.appendNetwork(type.wireValue)
        packet.appendNetwork(UInt16(length))
        packet.appendNetwork(STUNCodec.magicCookie)
        packet.append(contentsOf: transactionID.bytes)
        return packet
    }

    private func setLength(_ length: Int, in packet: inout Data) {
        precondition(length >= 0 && length <= Int(UInt16.max))
        packet[2] = UInt8(length >> 8)
        packet[3] = UInt8(length)
    }

    private func append(_ attribute: STUNAttribute, to packet: inout Data, transactionID: STUNTransactionID)
        throws
    {
        let value = try Self.encodeAttribute(attribute, transactionID: transactionID)
        guard value.count <= Int(UInt16.max) else { throw STUNCodecError.malformedAttribute(attribute.type) }
        packet.appendNetwork(attribute.type)
        packet.appendNetwork(UInt16(value.count))
        packet.append(value)
        packet.append(contentsOf: repeatElement(0, count: (4 - value.count % 4) % 4))
    }

    private static func encodeAttribute(_ attribute: STUNAttribute, transactionID: STUNTransactionID) throws
        -> Data
    {
        switch attribute {
        case .mappedAddress(let address):
            return encodeAddress(address, xor: false, transactionID: transactionID)
        case .xorMappedAddress(let address), .xorRelayedAddress(let address), .xorPeerAddress(let address):
            return encodeAddress(address, xor: true, transactionID: transactionID)
        case .username(let value), .realm(let value), .nonce(let value), .software(let value):
            return Data(value.utf8)
        case .messageIntegrity(let value):
            guard value.count == 20 else { throw STUNCodecError.malformedAttribute(0x0008) }
            return value
        case .messageIntegritySHA256(let value):
            guard (16...32).contains(value.count) else { throw STUNCodecError.malformedAttribute(0x001C) }
            return value
        case .fingerprint(let value):
            var data = Data()
            data.appendNetwork(value)
            return data
        case .errorCode(let error):
            var data = Data([0, 0, UInt8(error.code / 100), UInt8(error.code % 100)])
            data.append(Data(error.reason.utf8))
            return data
        case .priority(let value), .lifetime(let value):
            var data = Data()
            data.appendNetwork(value)
            return data
        case .useCandidate: return Data()
        case .iceControlling(let value), .iceControlled(let value):
            var data = Data()
            data.appendNetwork(value)
            return data
        case .requestedTransport(let value): return Data([value, 0, 0, 0])
        case .evenPort(let reserveNext): return Data([reserveNext ? 0x80 : 0])
        case .dontFragment: return Data()
        case .channelNumber(let value):
            var data = Data()
            data.appendNetwork(value)
            data.appendNetwork(UInt16(0))
            return data
        case .data(let value), .unknown(_, let value): return value
        }
    }

    private static func decodeAttribute(_ type: UInt16, value: Data, transactionID: STUNTransactionID) throws
        -> STUNAttribute
    {
        switch type {
        case 0x0001:
            return .mappedAddress(
                try decodeAddress(value, xor: false, transactionID: transactionID, type: type)
            )
        case 0x0020:
            return .xorMappedAddress(
                try decodeAddress(value, xor: true, transactionID: transactionID, type: type)
            )
        case 0x0016:
            return .xorRelayedAddress(
                try decodeAddress(value, xor: true, transactionID: transactionID, type: type)
            )
        case 0x0012:
            return .xorPeerAddress(
                try decodeAddress(value, xor: true, transactionID: transactionID, type: type)
            )
        case 0x0006: return .username(try string(value, type: type))
        case 0x0014: return .realm(try string(value, type: type))
        case 0x0015: return .nonce(try string(value, type: type))
        case 0x8022: return .software(try string(value, type: type))
        case 0x0008:
            guard value.count == 20 else { throw STUNCodecError.malformedAttribute(type) }
            return .messageIntegrity(value)
        case 0x001C:
            guard (16...32).contains(value.count) else { throw STUNCodecError.malformedAttribute(type) }
            return .messageIntegritySHA256(value)
        case 0x8028:
            guard value.count == 4, let fingerprint = value.rtcUInt32(at: 0) else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return .fingerprint(fingerprint)
        case 0x0009:
            guard value.count >= 4, value[0] == 0, value[1] == 0, value[2] & 0xF8 == 0 else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return .errorCode(
                try STUNErrorCode(
                    code: UInt16(value[2]) * 100 + UInt16(value[3]),
                    reason: try string(Data(value.dropFirst(4)), type: type)
                )
            )
        case 0x0024, 0x000D:
            guard value.count == 4, let number = value.rtcUInt32(at: 0) else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return type == 0x0024 ? .priority(number) : .lifetime(number)
        case 0x0025:
            guard value.isEmpty else { throw STUNCodecError.malformedAttribute(type) }
            return .useCandidate
        case 0x8029, 0x802A:
            guard value.count == 8, let number = value.rtcUInt64(at: 0) else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return type == 0x8029 ? .iceControlled(number) : .iceControlling(number)
        case 0x0019:
            guard value.count == 4, value[1] == 0, value[2] == 0, value[3] == 0 else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return .requestedTransport(value[0])
        case 0x0018:
            guard value.count == 1, value[0] & 0x7F == 0 else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return .evenPort(reserveNext: value[0] == 0x80)
        case 0x001A:
            guard value.isEmpty else { throw STUNCodecError.malformedAttribute(type) }
            return .dontFragment
        case 0x000C:
            guard value.count == 4, value[2] == 0, value[3] == 0, let channel = value.rtcUInt16(at: 0) else {
                throw STUNCodecError.malformedAttribute(type)
            }
            return .channelNumber(channel)
        case 0x0013: return .data(value)
        default: return .unknown(type: type, value: value)
        }
    }

    private static func encodeAddress(_ address: STUNAddress, xor: Bool, transactionID: STUNTransactionID)
        -> Data
    {
        var data = Data([0, address.family.rawValue])
        let portMask = UInt16(truncatingIfNeeded: STUNCodec.magicCookie >> 16)
        data.appendNetwork(xor ? address.port ^ portMask : address.port)
        var bytes = address.address
        if xor {
            let mask = cookieAndTransaction(transactionID)
            for index in bytes.indices { bytes[index] ^= mask[index] }
        }
        data.append(contentsOf: bytes)
        return data
    }

    private static func decodeAddress(
        _ value: Data,
        xor: Bool,
        transactionID: STUNTransactionID,
        type: UInt16
    ) throws -> STUNAddress {
        guard value.count >= 4, value[0] == 0, let family = STUNAddress.Family(rawValue: value[1]),
            value.count == 4 + family.byteCount,
            let encodedPort = value.rtcUInt16(at: 2)
        else { throw STUNCodecError.malformedAttribute(type) }
        let portMask = UInt16(truncatingIfNeeded: STUNCodec.magicCookie >> 16)
        var address = Array(value.dropFirst(4))
        if xor {
            let mask = cookieAndTransaction(transactionID)
            for index in address.indices { address[index] ^= mask[index] }
        }
        return try STUNAddress(family: family, port: encodedPort ^ (xor ? portMask : 0), address: address)
    }

    private static func cookieAndTransaction(_ transactionID: STUNTransactionID) -> [UInt8] {
        [0x21, 0x12, 0xA4, 0x42] + transactionID.bytes
    }

    private static func string(_ value: Data, type: UInt16) throws -> String {
        guard let string = String(data: value, encoding: .utf8) else {
            throw STUNCodecError.malformedAttribute(type)
        }
        return string
    }

    private static func hmac(_ algorithm: STUNIntegrityAlgorithm, key: Data, message: Data) -> Data {
        let key = SymmetricKey(data: key)
        switch algorithm {
        case .sha1:
            return Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256:
            return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
        }
    }

    private static func validate(
        _ packet: Data,
        integrityKey: Data?,
        requireIntegrity: Bool,
        requireFingerprint: Bool
    ) throws {
        var offset = headerLength
        var sha1Integrity: (offset: Int, value: Data)?
        var sha256Integrity: (offset: Int, value: Data)?
        var fingerprint: (offset: Int, value: UInt32)?
        while offset < packet.count {
            let type = packet.rtcUInt16(at: offset)!
            let length = Int(packet.rtcUInt16(at: offset + 2)!)
            let valueStart = offset + 4
            let valueEnd = valueStart + length
            if type == 0x0008 {
                guard sha1Integrity == nil, length == 20 else {
                    throw STUNCodecError.duplicateAttribute(type)
                }
                sha1Integrity = (offset, Data(packet[valueStart..<valueEnd]))
            } else if type == 0x001C {
                guard sha256Integrity == nil, (16...32).contains(length) else {
                    throw STUNCodecError.duplicateAttribute(type)
                }
                sha256Integrity = (offset, Data(packet[valueStart..<valueEnd]))
            } else if type == 0x8028 {
                guard fingerprint == nil, length == 4 else { throw STUNCodecError.duplicateAttribute(type) }
                fingerprint = (offset, packet.rtcUInt32(at: valueStart)!)
            }
            offset = valueEnd + ((4 - length % 4) % 4)
        }
        let integrity: (algorithm: STUNIntegrityAlgorithm, offset: Int, value: Data)? =
            if let sha256Integrity {
                (.sha256, sha256Integrity.offset, sha256Integrity.value)
            } else if let sha1Integrity {
                (.sha1, sha1Integrity.offset, sha1Integrity.value)
            } else {
                nil
            }
        if requireIntegrity && integrity == nil { throw STUNCodecError.integrityMissing }
        if let integrity {
            guard let integrityKey else { throw STUNCodecError.integrityMissing }
            var covered = Data(packet[0..<integrity.offset])
            let hmacLength = integrity.offset + 4 + integrity.value.count - headerLength
            covered[2] = UInt8(hmacLength >> 8)
            covered[3] = UInt8(hmacLength)
            let expected = hmac(integrity.algorithm, key: integrityKey, message: covered)
            guard constantTimeEqual(Data(expected.prefix(integrity.value.count)), integrity.value) else {
                throw STUNCodecError.integrityMismatch
            }
        }
        if requireFingerprint && fingerprint == nil { throw STUNCodecError.fingerprintMissing }
        if let fingerprint {
            guard fingerprint.offset + 8 == packet.count,
                crc32(packet[0..<fingerprint.offset]) ^ 0x5354_554E == fingerprint.value
            else { throw STUNCodecError.fingerprintMismatch }
        }
    }
}

private func crc32(_ bytes: some Collection<UInt8>) -> UInt32 {
    var checksum: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        checksum ^= UInt32(byte)
        for _ in 0..<8 { checksum = checksum & 1 == 0 ? checksum >> 1 : checksum >> 1 ^ 0xEDB8_8320 }
    }
    return ~checksum
}

private func constantTimeEqual(_ left: Data, _ right: Data) -> Bool {
    guard left.count == right.count else { return false }
    return zip(left, right).reduce(0) { $0 | UInt($1.0 ^ $1.1) } == 0
}
