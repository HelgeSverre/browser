import Foundation
import Testing

@testable import WebRTC

@Suite("STUN codec")
struct STUNCodecTests {
    @Test("RFC 5769 request validates integrity and fingerprint")
    func rfc5769Request() throws {
        let packet = try #require(
            Data(
                hex: """
                    000100582112a442b7e7a701bc34d686fa87dfae
                    802200105354554e207465737420636c69656e74
                    002400046e0001ff80290008932ff9b151263b36
                    000600096576746a3a68367659202020
                    000800149aeaa70cbfd8cb56781ef2b5b2d3f249c1b571a2
                    80280004e57a3bcf
                    """
            )
        )
        let message = try STUNCodec.decode(packet)

        #expect(message.type == .bindingRequest)
        #expect(message.attributes.contains(.username("evtj:h6vY")))
        try message.validate(
            integrityKey: Data("VOkJxbRl1RmTxUk/WvJxBt".utf8),
            requireIntegrity: true,
            requireFingerprint: true
        )
    }

    @Test("encoding round trips integrity, fingerprint and IPv6 XOR address")
    func roundTrip() throws {
        let transactionID = STUNTransactionID((0..<12).map(UInt8.init))
        let address = try STUNAddress(
            family: .ipv6,
            port: 3478,
            address: [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
        )
        let original = STUNMessage(
            type: .bindingSuccess,
            transactionID: transactionID,
            attributes: [.xorMappedAddress(address), .software("browser")]
        )
        let encoded = try original.encoded(
            integrityKey: Data("local credential".utf8),
            includeFingerprint: true
        )
        let decoded = try STUNCodec.decode(encoded)

        try decoded.validate(
            integrityKey: Data("local credential".utf8),
            requireIntegrity: true,
            requireFingerprint: true
        )
        #expect(
            try decoded.validatedMappedAddress(
                integrityKey: Data("local credential".utf8),
                requireIntegrity: true
            ) == address
        )
    }

    @Test("malformed wire packets cannot reach the ICE agent")
    func rejectsMalformedPackets() throws {
        #expect(throws: STUNCodecError.truncatedHeader) {
            try STUNCodec.decode(Data(repeating: 0, count: 19))
        }

        var wrongCookie = try #require(Data(hex: "000100002112a443000000000000000000000000"))
        #expect(throws: STUNCodecError.invalidMagicCookie(0x2112_A443)) { try STUNCodec.decode(wrongCookie) }

        wrongCookie[2] = 0
        wrongCookie[3] = 4
        #expect(throws: STUNCodecError.invalidMessageLength(4)) { try STUNCodec.decode(wrongCookie) }
    }

    @Test("fingerprint detects trailing changes")
    func detectsFingerprintMismatch() throws {
        let message = STUNMessage(type: .bindingRequest, attributes: [.username("local")])
        var packet = try message.encoded(includeFingerprint: true)
        packet[20] ^= 1
        let decoded = try STUNCodec.decode(packet)
        #expect(throws: STUNCodecError.fingerprintMismatch) {
            try decoded.validate(requireFingerprint: true)
        }
    }

    @Test("SHA-256 integrity authenticates an RFC 8489 message")
    func validatesSHA256Integrity() throws {
        let message = STUNMessage(type: .bindingRequest, attributes: [.username("local")])
        let key = Data("short-lived password".utf8)
        let packet = try message.encoded(
            integrityKey: key,
            integrityAlgorithm: .sha256,
            includeFingerprint: true
        )
        let decoded = try STUNCodec.decode(packet)
        try decoded.validate(integrityKey: key, requireIntegrity: true, requireFingerprint: true)
    }
}

extension Data {
    fileprivate init?(hex input: String) {
        let digits = input.filter { $0.isHexDigit }
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        var index = digits.startIndex
        while index < digits.endIndex {
            let end = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<end], radix: 16) else { return nil }
            bytes.append(byte)
            index = end
        }
        self = bytes
    }
}
