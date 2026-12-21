import CommonCrypto
import CryptoKit
import Foundation

/// The DTLS-negotiated SRTP protection profile offered by this implementation.
public enum SRTPCryptoProfile: Sendable, Equatable {
    case aes128CMHMACSHA1_80
    case aes128CMHMACSHA1_32

    var authenticationTagLength: Int {
        switch self {
        case .aes128CMHMACSHA1_80: 10
        case .aes128CMHMACSHA1_32: 4
        }
    }
}

public enum SRTPError: Error, Sendable, Equatable {
    case invalidMasterKeyLength
    case invalidMasterSaltLength
    case malformedRTPPacket
    case malformedRTCPPacket
    case authenticationFailed
    case replayedPacket
    case packetTooOld
    case unsupportedUnencryptedSRTCP
    case srtcpIndexExhausted
    case cryptographicFailure
}

/// Symmetric key material provided by RFC 5764's `EXTRACTOR-dtls_srtp` exporter.
/// This value never crosses into the DOM or application diagnostics.
public struct SRTPMasterKey: Sendable {
    public let key: Data
    public let salt: Data

    public init(key: Data, salt: Data) throws {
        guard key.count == 16 else { throw SRTPError.invalidMasterKeyLength }
        guard salt.count == 14 else { throw SRTPError.invalidMasterSaltLength }
        self.key = key
        self.salt = salt
    }
}

/// Stateful RFC 3711 AES-128-CM/HMAC-SHA1 protection for one direction of one
/// DTLS-SRTP association. A PeerSession serializes access to this value.
public struct SRTPContext: Sendable {
    private struct RTPReceiveState: Sendable {
        var highestIndex: UInt64 = 0
        var replayWindow: UInt64 = 0
        var initialized = false
    }

    private struct RTPSendState: Sendable {
        var rolloverCounter: UInt32 = 0
        var lastSequenceNumber: UInt16 = 0
        var initialized = false
    }

    private struct SRTCPReceiveState: Sendable {
        var highestIndex: UInt32 = 0
        var replayWindow: UInt64 = 0
        var initialized = false
    }

    private let profile: SRTPCryptoProfile
    private let rtpEncryptionKey: Data
    private let rtpAuthenticationKey: Data
    private let rtpSalt: Data
    private let rtcpEncryptionKey: Data
    private let rtcpAuthenticationKey: Data
    private let rtcpSalt: Data
    private var rtpSend: [UInt32: RTPSendState] = [:]
    private var rtpReceive: [UInt32: RTPReceiveState] = [:]
    private var rtcpSendIndex: [UInt32: UInt32] = [:]
    private var rtcpReceive: [UInt32: SRTCPReceiveState] = [:]

    public init(masterKey: SRTPMasterKey, profile: SRTPCryptoProfile) throws {
        self.profile = profile
        rtpEncryptionKey = try SRTPKeyDerivation.derive(masterKey, label: 0x00, outputLength: 16)
        rtpAuthenticationKey = try SRTPKeyDerivation.derive(masterKey, label: 0x01, outputLength: 20)
        rtpSalt = try SRTPKeyDerivation.derive(masterKey, label: 0x02, outputLength: 14)
        rtcpEncryptionKey = try SRTPKeyDerivation.derive(masterKey, label: 0x03, outputLength: 16)
        rtcpAuthenticationKey = try SRTPKeyDerivation.derive(masterKey, label: 0x04, outputLength: 20)
        rtcpSalt = try SRTPKeyDerivation.derive(masterKey, label: 0x05, outputLength: 14)
    }

    /// Creates a media-protection context from one direction of authenticated
    /// DTLS-SRTP exporter material. The caller selects local or remote keys;
    /// this type deliberately has no access to a DTLS association itself.
    public init(dtlsKeys: RTCDTLSSRTPKeys, profile: RTCDTLSSRTPProfile) throws {
        let cryptoProfile: SRTPCryptoProfile =
            switch profile {
            case .aes128CMHMACSHA1_80: .aes128CMHMACSHA1_80
            case .aes128CMHMACSHA1_32: .aes128CMHMACSHA1_32
            }
        try self.init(
            masterKey: SRTPMasterKey(key: dtlsKeys.masterKey, salt: dtlsKeys.masterSalt),
            profile: cryptoProfile
        )
    }

    /// Encrypts RTP payload octets and appends the profile authentication tag.
    public mutating func protectRTP(_ packet: Data) throws -> Data {
        let headerLength = try SRTPWire.rtpHeaderLength(packet)
        let sequenceNumber = try SRTPWire.uint16(packet, at: 2)
        let ssrc = try SRTPWire.uint32(packet, at: 8)
        var state = rtpSend[ssrc] ?? RTPSendState()
        if state.initialized, sequenceNumber < state.lastSequenceNumber,
            state.lastSequenceNumber &- sequenceNumber > 0x8000
        {
            state.rolloverCounter &+= 1
        }
        state.lastSequenceNumber = sequenceNumber
        state.initialized = true
        rtpSend[ssrc] = state

        let index = (UInt64(state.rolloverCounter) << 16) | UInt64(sequenceNumber)
        var protected = packet
        let ciphertext = try SRTPCipher.crypt(
            Data(protected[headerLength...]),
            key: rtpEncryptionKey,
            salt: rtpSalt,
            ssrc: ssrc,
            index: index
        )
        protected.replaceSubrange(headerLength..<protected.count, with: ciphertext)
        let tag = SRTPAuthentication.tag(
            key: rtpAuthenticationKey,
            packet: protected,
            rolloverCounter: state.rolloverCounter,
            length: profile.authenticationTagLength
        )
        protected.append(tag)
        return protected
    }

    /// Verifies an SRTP packet before updating replay state, then decrypts its RTP payload.
    public mutating func unprotectRTP(_ packet: Data) throws -> Data {
        let tagLength = profile.authenticationTagLength
        guard packet.count >= 12 + tagLength else { throw SRTPError.malformedRTPPacket }
        let protectedLength = packet.count - tagLength
        let protected = Data(packet.prefix(protectedLength))
        let receivedTag = Data(packet.suffix(tagLength))
        let headerLength = try SRTPWire.rtpHeaderLength(protected)
        let sequenceNumber = try SRTPWire.uint16(protected, at: 2)
        let ssrc = try SRTPWire.uint32(protected, at: 8)
        var state = rtpReceive[ssrc] ?? RTPReceiveState()
        let index = guessedIndex(sequenceNumber: sequenceNumber, state: state)
        let guessedROC = UInt32(index >> 16)
        let expectedTag = SRTPAuthentication.tag(
            key: rtpAuthenticationKey,
            packet: protected,
            rolloverCounter: guessedROC,
            length: tagLength
        )
        guard SRTPAuthentication.constantTimeEqual(expectedTag, receivedTag) else {
            throw SRTPError.authenticationFailed
        }
        try checkRTPReplay(index: index, state: state)
        let plaintext = try SRTPCipher.crypt(
            Data(protected[headerLength...]),
            key: rtpEncryptionKey,
            salt: rtpSalt,
            ssrc: ssrc,
            index: index
        )
        var result = protected
        result.replaceSubrange(headerLength..<result.count, with: plaintext)
        updateRTPReplay(index: index, state: &state)
        rtpReceive[ssrc] = state
        return result
    }

    /// Encrypts SRTCP payload after the first eight RTCP octets and appends its index and tag.
    public mutating func protectRTCP(_ packet: Data) throws -> Data {
        guard packet.count >= 8, packet.first.map({ $0 >> 6 == 2 }) == true else {
            throw SRTPError.malformedRTCPPacket
        }
        let ssrc = try SRTPWire.uint32(packet, at: 4)
        let index = rtcpSendIndex[ssrc] ?? 0
        guard index <= 0x7FFF_FFFF else { throw SRTPError.srtcpIndexExhausted }
        var protected = packet
        let encrypted = try SRTPCipher.crypt(
            Data(protected.dropFirst(8)),
            key: rtcpEncryptionKey,
            salt: rtcpSalt,
            ssrc: ssrc,
            index: UInt64(index)
        )
        protected.replaceSubrange(8..<protected.count, with: encrypted)
        let encodedIndex = index | 0x8000_0000
        protected.append(SRTPWire.bytes(encodedIndex))
        protected.append(
            SRTPAuthentication.tag(
                key: rtcpAuthenticationKey,
                packet: protected,
                rolloverCounter: nil,
                length: profile.authenticationTagLength
            )
        )
        rtcpSendIndex[ssrc] = index &+ 1
        return protected
    }

    /// Verifies SRTCP authentication and replay state before decrypting RTCP payload.
    public mutating func unprotectRTCP(_ packet: Data) throws -> Data {
        let tagLength = profile.authenticationTagLength
        guard packet.count >= 8 + 4 + tagLength, packet.first.map({ $0 >> 6 == 2 }) == true else {
            throw SRTPError.malformedRTCPPacket
        }
        let contentLength = packet.count - tagLength
        let protected = Data(packet.prefix(contentLength))
        let receivedTag = Data(packet.suffix(tagLength))
        let indexOffset = protected.count - 4
        let encodedIndex = try SRTPWire.uint32(protected, at: indexOffset)
        guard encodedIndex & 0x8000_0000 != 0 else { throw SRTPError.unsupportedUnencryptedSRTCP }
        let index = encodedIndex & 0x7FFF_FFFF
        let expectedTag = SRTPAuthentication.tag(
            key: rtcpAuthenticationKey,
            packet: protected,
            rolloverCounter: nil,
            length: tagLength
        )
        guard SRTPAuthentication.constantTimeEqual(expectedTag, receivedTag) else {
            throw SRTPError.authenticationFailed
        }
        let ssrc = try SRTPWire.uint32(protected, at: 4)
        var state = rtcpReceive[ssrc] ?? SRTCPReceiveState()
        try checkSRTCPReplay(index: index, state: state)
        var result = Data(protected.prefix(indexOffset))
        let decrypted = try SRTPCipher.crypt(
            Data(result.dropFirst(8)),
            key: rtcpEncryptionKey,
            salt: rtcpSalt,
            ssrc: ssrc,
            index: UInt64(index)
        )
        result.replaceSubrange(8..<result.count, with: decrypted)
        updateSRTCPReplay(index: index, state: &state)
        rtcpReceive[ssrc] = state
        return result
    }

    private func guessedIndex(sequenceNumber: UInt16, state: RTPReceiveState) -> UInt64 {
        guard state.initialized else { return UInt64(sequenceNumber) }
        let highestSequence = UInt16(state.highestIndex & 0xFFFF)
        var roc = UInt32(state.highestIndex >> 16)
        if highestSequence < 0x8000 {
            if sequenceNumber &- highestSequence > 0x8000 { roc &-= 1 }
        } else if highestSequence &- 0x8000 > sequenceNumber {
            roc &+= 1
        }
        return (UInt64(roc) << 16) | UInt64(sequenceNumber)
    }

    private func checkRTPReplay(index: UInt64, state: RTPReceiveState) throws {
        guard state.initialized else { return }
        if index > state.highestIndex { return }
        let delta = state.highestIndex - index
        guard delta < 64 else { throw SRTPError.packetTooOld }
        guard state.replayWindow & (UInt64(1) << delta) == 0 else { throw SRTPError.replayedPacket }
    }

    private func updateRTPReplay(index: UInt64, state: inout RTPReceiveState) {
        guard state.initialized else {
            state.highestIndex = index
            state.replayWindow = 1
            state.initialized = true
            return
        }
        if index > state.highestIndex {
            let delta = index - state.highestIndex
            state.replayWindow = delta >= 64 ? 1 : (state.replayWindow << delta) | 1
            state.highestIndex = index
        } else {
            state.replayWindow |= UInt64(1) << (state.highestIndex - index)
        }
    }

    private func checkSRTCPReplay(index: UInt32, state: SRTCPReceiveState) throws {
        guard state.initialized else { return }
        if index > state.highestIndex { return }
        let delta = state.highestIndex - index
        guard delta < 64 else { throw SRTPError.packetTooOld }
        guard state.replayWindow & (UInt64(1) << delta) == 0 else { throw SRTPError.replayedPacket }
    }

    private func updateSRTCPReplay(index: UInt32, state: inout SRTCPReceiveState) {
        guard state.initialized else {
            state.highestIndex = index
            state.replayWindow = 1
            state.initialized = true
            return
        }
        if index > state.highestIndex {
            let delta = UInt64(index - state.highestIndex)
            state.replayWindow = delta >= 64 ? 1 : (state.replayWindow << delta) | 1
            state.highestIndex = index
        } else {
            state.replayWindow |= UInt64(1) << UInt64(state.highestIndex - index)
        }
    }
}

enum SRTPKeyDerivation {
    static func derive(_ master: SRTPMasterKey, label: UInt8, outputLength: Int) throws -> Data {
        var counter = [UInt8](master.salt)
        counter[7] ^= label
        counter += [0, 0]
        return try SRTPCipher.crypt(
            Data(repeating: 0, count: outputLength),
            key: master.key,
            initialCounter: counter
        )
    }
}

private enum SRTPAuthentication {
    static func tag(key: Data, packet: Data, rolloverCounter: UInt32?, length: Int) -> Data {
        var input = packet
        if let rolloverCounter { input.append(SRTPWire.bytes(rolloverCounter)) }
        let tag = HMAC<Insecure.SHA1>.authenticationCode(for: input, using: SymmetricKey(data: key))
        return Data(tag.prefix(length))
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
        return difference == 0
    }
}

enum SRTPCipher {
    static func crypt(_ input: Data, key: Data, salt: Data, ssrc: UInt32, index: UInt64) throws -> Data {
        var counter = [UInt8](salt)
        counter += [0, 0]
        let ssrcBytes = SRTPWire.bytes(ssrc)
        for offset in 0..<4 { counter[4 + offset] ^= ssrcBytes[offset] }
        let indexBytes = SRTPWire.bytes(index & 0x0000_FFFF_FFFF_FFFF)
        for offset in 0..<6 { counter[8 + offset] ^= indexBytes[2 + offset] }
        return try crypt(input, key: key, initialCounter: counter)
    }

    static func crypt(_ input: Data, key: Data, initialCounter: [UInt8]) throws -> Data {
        guard key.count == 16, initialCounter.count == 16 else { throw SRTPError.cryptographicFailure }
        guard !input.isEmpty else { return input }
        let blockCount = (input.count + 15) / 16
        var counters = [UInt8]()
        counters.reserveCapacity(blockCount * 16)
        var counter = initialCounter
        for _ in 0..<blockCount {
            counters += counter
            increment(&counter)
        }
        var output = [UInt8](repeating: 0, count: counters.count)
        let outputCapacity = output.count
        var outputLength = 0
        let status = key.withUnsafeBytes { keyBuffer in
            counters.withUnsafeBytes { inputBuffer in
                output.withUnsafeMutableBytes { outputBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress,
                        key.count,
                        nil,
                        inputBuffer.baseAddress,
                        counters.count,
                        outputBuffer.baseAddress,
                        outputCapacity,
                        &outputLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outputLength == counters.count else {
            throw SRTPError.cryptographicFailure
        }
        let keystream = output
        return Data(zip(input, keystream).map(^))
    }

    private static func increment(_ counter: inout [UInt8]) {
        for offset in counter.indices.reversed() {
            counter[offset] &+= 1
            if counter[offset] != 0 { return }
        }
    }
}

private enum SRTPWire {
    static func rtpHeaderLength(_ packet: Data) throws -> Int {
        guard packet.count >= 12, packet[0] >> 6 == 2 else { throw SRTPError.malformedRTPPacket }
        var length = 12 + Int(packet[0] & 0x0F) * 4
        if packet[0] & 0x10 != 0 {
            guard length + 4 <= packet.count else { throw SRTPError.malformedRTPPacket }
            let extensionWords = try uint16(packet, at: length + 2)
            length += 4 + Int(extensionWords) * 4
        }
        guard length <= packet.count else { throw SRTPError.malformedRTPPacket }
        return length
    }

    static func uint16(_ data: Data, at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { throw SRTPError.malformedRTPPacket }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    static func uint32(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { throw SRTPError.malformedRTPPacket }
        return UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }

    static func bytes(_ value: UInt32) -> Data {
        Data([
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ])
    }

    static func bytes(_ value: UInt64) -> Data {
        Data([
            UInt8(truncatingIfNeeded: value >> 56), UInt8(truncatingIfNeeded: value >> 48),
            UInt8(truncatingIfNeeded: value >> 40), UInt8(truncatingIfNeeded: value >> 32),
            UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
        ])
    }
}
