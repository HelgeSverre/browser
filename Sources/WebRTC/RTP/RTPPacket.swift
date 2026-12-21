import Foundation

/// RFC 3550 RTP packet. Header extensions retain their wire profile and content.
public struct RTPPacket: Sendable, Equatable {
    public struct HeaderExtension: Sendable, Equatable {
        public let profile: UInt16
        public let data: Data
        public init(profile: UInt16, data: Data) {
            self.profile = profile
            self.data = data
        }
    }

    public let marker: Bool
    public let payloadType: UInt8
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let contributingSources: [UInt32]
    public let headerExtension: HeaderExtension?
    public let payload: Data

    public init(
        marker: Bool = false,
        payloadType: UInt8,
        sequenceNumber: UInt16,
        timestamp: UInt32,
        ssrc: UInt32,
        contributingSources: [UInt32] = [],
        headerExtension: HeaderExtension? = nil,
        payload: Data
    ) {
        self.marker = marker
        self.payloadType = payloadType
        self.sequenceNumber = sequenceNumber
        self.timestamp = timestamp
        self.ssrc = ssrc
        self.contributingSources = contributingSources
        self.headerExtension = headerExtension
        self.payload = payload
    }

    public init(wireData: Data) throws {
        guard wireData.count >= 12 else { throw RTPError.truncated }
        let first = wireData[wireData.startIndex]
        guard first >> 6 == 2 else { throw RTPError.invalidVersion }
        let padding = first & 0x20 != 0
        let hasExtension = first & 0x10 != 0
        let csrcCount = Int(first & 0x0F)
        let second = wireData[wireData.startIndex + 1]
        let baseHeaderLength = 12 + csrcCount * 4
        guard wireData.count >= baseHeaderLength,
            let sequenceNumber = wireData.rtcUInt16(at: 2),
            let timestamp = wireData.rtcUInt32(at: 4),
            let ssrc = wireData.rtcUInt32(at: 8)
        else { throw RTPError.truncated }

        var sources: [UInt32] = []
        sources.reserveCapacity(csrcCount)
        for index in 0..<csrcCount {
            guard let source = wireData.rtcUInt32(at: 12 + index * 4) else { throw RTPError.truncated }
            sources.append(source)
        }
        var offset = baseHeaderLength
        var extensionValue: HeaderExtension?
        if hasExtension {
            guard let profile = wireData.rtcUInt16(at: offset),
                let words = wireData.rtcUInt16(at: offset + 2)
            else { throw RTPError.truncated }
            offset += 4
            let byteCount = Int(words) * 4
            guard offset <= wireData.count - byteCount else { throw RTPError.truncated }
            extensionValue = HeaderExtension(
                profile: profile,
                data: wireData.subdata(in: offset..<(offset + byteCount))
            )
            offset += byteCount
        }
        let paddingCount: Int
        if padding {
            paddingCount = Int(wireData[wireData.index(before: wireData.endIndex)])
            guard paddingCount > 0, paddingCount <= wireData.count - offset else {
                throw RTPError.invalidPadding
            }
        } else {
            paddingCount = 0
        }
        self.init(
            marker: second & 0x80 != 0,
            payloadType: second & 0x7F,
            sequenceNumber: sequenceNumber,
            timestamp: timestamp,
            ssrc: ssrc,
            contributingSources: sources,
            headerExtension: extensionValue,
            payload: wireData.subdata(in: offset..<(wireData.count - paddingCount))
        )
    }

    public func wireData() throws -> Data {
        guard contributingSources.count <= 15 else { throw RTPError.truncated }
        var result = Data()
        var first: UInt8 = 0x80 | UInt8(contributingSources.count)
        if headerExtension != nil { first |= 0x10 }
        result.append(first)
        result.append((marker ? 0x80 : 0) | payloadType)
        result.appendNetwork(sequenceNumber)
        result.appendNetwork(timestamp)
        result.appendNetwork(ssrc)
        for source in contributingSources { result.appendNetwork(source) }
        if let headerExtension {
            guard headerExtension.data.count.isMultiple(of: 4),
                headerExtension.data.count / 4 <= Int(UInt16.max)
            else {
                throw RTPError.invalidExtension
            }
            result.appendNetwork(headerExtension.profile)
            result.appendNetwork(UInt16(headerExtension.data.count / 4))
            result.append(headerExtension.data)
        }
        result.append(payload)
        return result
    }
}
