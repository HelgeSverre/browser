import Foundation
import Testing

@testable import WebRTC

@Suite("SRTP and SRTCP")
struct SRTPContextTests {
    @Test("RFC 3711 derives AES-CM session material")
    func derivesRFC3711SessionKeys() throws {
        let master = try SRTPMasterKey(
            key: hex("E1F97A0D3E018BE0D64FA32C06DE4139"),
            salt: hex("0EC675AD498AFEEBB6960B3AABE6")
        )

        #expect(
            try SRTPKeyDerivation.derive(master, label: 0, outputLength: 16)
                == hex("C61E7A93744F39EE10734AFE3FF7A087")
        )
        #expect(
            try SRTPKeyDerivation.derive(master, label: 2, outputLength: 14)
                == hex("30CBBC08863D8C85D49DB34A9AE1")
        )
        #expect(
            try SRTPKeyDerivation.derive(master, label: 1, outputLength: 20)
                == hex("CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4")
        )
    }

    @Test("RFC 3711 AES-CM counter-mode keystream")
    func producesRFC3711AESCMKeystream() throws {
        let keystream = try SRTPCipher.crypt(
            Data(repeating: 0, count: 16),
            key: hex("2B7E151628AED2A6ABF7158809CF4F3C"),
            initialCounter: Array(hex("F0F1F2F3F4F5F6F7F8F9FAFBFCFD0000"))
        )
        #expect(keystream == hex("E03EAD0935C95E80E166B16DD92B4EB4"))
    }

    @Test("RTP round trips, authenticates before replay state, and rejects replays")
    func protectsRTPAndRejectsInvalidPackets() throws {
        let material = try testMasterKey()
        var sender = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        var receiver = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        let packet = rtpPacket(sequenceNumber: 7, payload: Data("neutral payload".utf8))

        let protected = try sender.protectRTP(packet)
        #expect(protected.count == packet.count + 10)
        #expect(protected != packet)
        #expect(try receiver.unprotectRTP(protected) == packet)
        #expect(throws: SRTPError.replayedPacket) { try receiver.unprotectRTP(protected) }

        var altered = protected
        altered[12] ^= 1
        var freshReceiver = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        #expect(throws: SRTPError.authenticationFailed) { try freshReceiver.unprotectRTP(altered) }
    }

    @Test("RTP rollover selects the next rollover counter")
    func protectsRTPSendSequenceRollover() throws {
        let material = try testMasterKey()
        var sender = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_32)
        var receiver = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_32)
        let beforeRollover = rtpPacket(sequenceNumber: .max, payload: Data([1]))
        let afterRollover = rtpPacket(sequenceNumber: 0, payload: Data([2]))

        #expect(try receiver.unprotectRTP(sender.protectRTP(beforeRollover)) == beforeRollover)
        #expect(try receiver.unprotectRTP(sender.protectRTP(afterRollover)) == afterRollover)
    }

    @Test("SRTCP round trips and authenticates its encrypted index")
    func protectsSRTCPAndRejectsReplayAndTampering() throws {
        let material = try testMasterKey()
        var sender = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        var receiver = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        let packet = Data([0x80, 201, 0, 1, 0x01, 0x02, 0x03, 0x04])

        let protected = try sender.protectRTCP(packet)
        #expect(protected.count == packet.count + 4 + 10)
        #expect(try receiver.unprotectRTCP(protected) == packet)
        #expect(throws: SRTPError.replayedPacket) { try receiver.unprotectRTCP(protected) }

        var altered = protected
        altered[8] ^= 1
        var freshReceiver = try SRTPContext(masterKey: material, profile: .aes128CMHMACSHA1_80)
        #expect(throws: SRTPError.authenticationFailed) { try freshReceiver.unprotectRTCP(altered) }
    }

    @Test("DTLS exporter keys select a matching SRTP profile")
    func acceptsDTLSExporterKeys() throws {
        let keys = RTCDTLSSRTPKeys(
            masterKey: Data(repeating: 0xAB, count: 16),
            masterSalt: Data(repeating: 0xCD, count: 14)
        )
        var sender = try SRTPContext(dtlsKeys: keys, profile: .aes128CMHMACSHA1_80)
        var receiver = try SRTPContext(dtlsKeys: keys, profile: .aes128CMHMACSHA1_80)
        let packet = rtpPacket(sequenceNumber: 19, payload: Data([4, 5, 6]))
        #expect(try receiver.unprotectRTP(sender.protectRTP(packet)) == packet)
    }

    private func testMasterKey() throws -> SRTPMasterKey {
        try SRTPMasterKey(
            key: Data((0..<16).map(UInt8.init)),
            salt: Data((0..<14).map { UInt8($0 + 16) })
        )
    }

    private func rtpPacket(sequenceNumber: UInt16, payload: Data) -> Data {
        Data([
            0x80, 96,
            UInt8(sequenceNumber >> 8), UInt8(truncatingIfNeeded: sequenceNumber),
            0x01, 0x02, 0x03, 0x04,
            0x11, 0x22, 0x33, 0x44,
        ]) + payload
    }

    private func hex(_ input: String) -> Data {
        Data(hexadecimal: input)!
    }
}

extension Data {
    fileprivate init?(hexadecimal input: String) {
        let digits = input.filter(\.isHexDigit)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        var cursor = digits.startIndex
        while cursor < digits.endIndex {
            let next = digits.index(cursor, offsetBy: 2)
            guard let byte = UInt8(digits[cursor..<next], radix: 16) else { return nil }
            bytes.append(byte)
            cursor = next
        }
        self = bytes
    }
}
