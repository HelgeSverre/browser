import Foundation

public struct RTCPReceptionReport: Sendable, Equatable {
    public let ssrc: UInt32
    public let fractionLost: UInt8
    public let cumulativeLost: Int32
    public let highestSequenceNumber: UInt32
    public let jitter: UInt32
    public let lastSenderReport: UInt32
    public let delaySinceLastSenderReport: UInt32

    public init(
        ssrc: UInt32,
        fractionLost: UInt8,
        cumulativeLost: Int32,
        highestSequenceNumber: UInt32,
        jitter: UInt32,
        lastSenderReport: UInt32 = 0,
        delaySinceLastSenderReport: UInt32 = 0
    ) {
        self.ssrc = ssrc
        self.fractionLost = fractionLost
        self.cumulativeLost = cumulativeLost
        self.highestSequenceNumber = highestSequenceNumber
        self.jitter = jitter
        self.lastSenderReport = lastSenderReport
        self.delaySinceLastSenderReport = delaySinceLastSenderReport
    }
}

/// The RTCP packet types used by browser media transport, encoded as compound packets when needed.
public enum RTCPPacket: Sendable, Equatable {
    case senderReport(
        ssrc: UInt32,
        ntpTimestamp: UInt64,
        rtpTimestamp: UInt32,
        packetCount: UInt32,
        octetCount: UInt32,
        reports: [RTCPReceptionReport]
    )
    case receiverReport(ssrc: UInt32, reports: [RTCPReceptionReport])
    case sourceDescription(chunks: [SourceDescription])
    case goodbye(sources: [UInt32], reason: String?)
    case genericNack(senderSSRC: UInt32, mediaSSRC: UInt32, sequenceNumbers: [UInt16])
    case pictureLossIndication(senderSSRC: UInt32, mediaSSRC: UInt32)

    public struct SourceDescription: Sendable, Equatable {
        public let ssrc: UInt32
        public let canonicalName: String
        public init(ssrc: UInt32, canonicalName: String) {
            self.ssrc = ssrc
            self.canonicalName = canonicalName
        }
    }

    public func wireData() throws -> Data {
        switch self {
        case .senderReport(let ssrc, let ntp, let rtp, let packets, let octets, let reports):
            guard reports.count <= 31 else { throw RTPError.unsupportedRTCP }
            var body = Data()
            body.appendNetwork(ssrc)
            body.appendNetwork(ntp)
            body.appendNetwork(rtp)
            body.appendNetwork(packets)
            body.appendNetwork(octets)
            for report in reports { Self.append(report, to: &body) }
            return Self.withHeader(count: reports.count, packetType: 200, body: body)
        case .receiverReport(let ssrc, let reports):
            guard reports.count <= 31 else { throw RTPError.unsupportedRTCP }
            var body = Data()
            body.appendNetwork(ssrc)
            for report in reports { Self.append(report, to: &body) }
            return Self.withHeader(count: reports.count, packetType: 201, body: body)
        case .sourceDescription(let chunks):
            guard chunks.count <= 31 else { throw RTPError.unsupportedRTCP }
            var body = Data()
            for chunk in chunks {
                guard let cname = chunk.canonicalName.data(using: .utf8), cname.count <= 255 else {
                    throw RTPError.unsupportedRTCP
                }
                body.appendNetwork(chunk.ssrc)
                body.append(1)
                body.append(UInt8(cname.count))
                body.append(cname)
                body.append(0)
                while !body.count.isMultiple(of: 4) { body.append(0) }
            }
            return Self.withHeader(count: chunks.count, packetType: 202, body: body)
        case .goodbye(let sources, let reason):
            guard sources.count <= 31 else { throw RTPError.unsupportedRTCP }
            var body = Data()
            for source in sources { body.appendNetwork(source) }
            if let reason {
                guard let utf8 = reason.data(using: .utf8), utf8.count <= 255 else {
                    throw RTPError.unsupportedRTCP
                }
                body.append(UInt8(utf8.count))
                body.append(utf8)
                while !body.count.isMultiple(of: 4) { body.append(0) }
            }
            return Self.withHeader(count: sources.count, packetType: 203, body: body)
        case .pictureLossIndication(let sender, let media):
            var body = Data()
            body.appendNetwork(sender)
            body.appendNetwork(media)
            return Self.withHeader(count: 1, packetType: 206, body: body)
        case .genericNack(let sender, let media, let sequenceNumbers):
            let fields = nackFields(sequenceNumbers)
            var body = Data()
            body.appendNetwork(sender)
            body.appendNetwork(media)
            for (pid, bitmask) in fields {
                body.appendNetwork(pid)
                body.appendNetwork(bitmask)
            }
            return Self.withHeader(count: 1, packetType: 205, body: body)
        }
    }

    public static func decodeCompound(_ data: Data) throws -> [RTCPPacket] {
        var offset = 0
        var packets: [RTCPPacket] = []
        while offset < data.count {
            guard data.count - offset >= 4 else { throw RTPError.truncated }
            let first = data[data.startIndex + offset]
            guard first >> 6 == 2 else { throw RTPError.invalidVersion }
            let count = Int(first & 0x1F)
            let type = data[data.startIndex + offset + 1]
            guard let words = data.rtcUInt16(at: offset + 2) else { throw RTPError.truncated }
            let bytes = (Int(words) + 1) * 4
            guard bytes >= 4, bytes <= data.count - offset else { throw RTPError.truncated }
            let body = data.subdata(in: (offset + 4)..<(offset + bytes))
            packets.append(try decode(type: type, count: count, body: body))
            offset += bytes
        }
        return packets
    }

    private static func withHeader(count: Int, packetType: UInt8, body: Data) -> Data {
        precondition(body.count.isMultiple(of: 4))
        var result = Data([0x80 | UInt8(count), packetType])
        result.appendNetwork(UInt16((body.count + 4) / 4 - 1))
        result.append(body)
        return result
    }

    private static func append(_ report: RTCPReceptionReport, to body: inout Data) {
        body.appendNetwork(report.ssrc)
        body.append(report.fractionLost)
        let loss = UInt32(bitPattern: report.cumulativeLost) & 0x00FF_FFFF
        body.append(UInt8((loss >> 16) & 0xFF))
        body.append(UInt8((loss >> 8) & 0xFF))
        body.append(UInt8(loss & 0xFF))
        body.appendNetwork(report.highestSequenceNumber)
        body.appendNetwork(report.jitter)
        body.appendNetwork(report.lastSenderReport)
        body.appendNetwork(report.delaySinceLastSenderReport)
    }

    private static func decode(type: UInt8, count: Int, body: Data) throws -> RTCPPacket {
        switch type {
        case 200:
            guard body.count == 24 + count * 24, let ssrc = body.rtcUInt32(at: 0),
                let ntp = body.rtcUInt64(at: 4),
                let rtp = body.rtcUInt32(at: 12), let packetCount = body.rtcUInt32(at: 16),
                let octetCount = body.rtcUInt32(at: 20)
            else { throw RTPError.truncated }
            return .senderReport(
                ssrc: ssrc,
                ntpTimestamp: ntp,
                rtpTimestamp: rtp,
                packetCount: packetCount,
                octetCount: octetCount,
                reports: try reports(from: body, offset: 24, count: count)
            )
        case 201:
            guard body.count == 4 + count * 24, let ssrc = body.rtcUInt32(at: 0) else {
                throw RTPError.truncated
            }
            return .receiverReport(ssrc: ssrc, reports: try reports(from: body, offset: 4, count: count))
        case 206 where count == 1:
            guard body.count == 8, let sender = body.rtcUInt32(at: 0), let media = body.rtcUInt32(at: 4)
            else { throw RTPError.truncated }
            return .pictureLossIndication(senderSSRC: sender, mediaSSRC: media)
        case 205 where count == 1:
            guard body.count >= 8, (body.count - 8).isMultiple(of: 4), let sender = body.rtcUInt32(at: 0),
                let media = body.rtcUInt32(at: 4)
            else { throw RTPError.truncated }
            var sequences: [UInt16] = []
            var offset = 8
            while offset < body.count {
                guard let pid = body.rtcUInt16(at: offset), let bitmask = body.rtcUInt16(at: offset + 2)
                else {
                    throw RTPError.truncated
                }
                sequences.append(pid)
                for shift in 0..<16 where bitmask & (UInt16(1) << UInt16(shift)) != 0 {
                    sequences.append(pid &+ UInt16(shift + 1))
                }
                offset += 4
            }
            return .genericNack(senderSSRC: sender, mediaSSRC: media, sequenceNumbers: sequences)
        case 202:
            return .sourceDescription(chunks: try sourceDescriptions(from: body, count: count))
        case 203:
            guard body.count >= count * 4 else { throw RTPError.truncated }
            var sources: [UInt32] = []
            for index in 0..<count {
                guard let source = body.rtcUInt32(at: index * 4) else { throw RTPError.truncated }
                sources.append(source)
            }
            let offset = count * 4
            let reason: String?
            if offset == body.count {
                reason = nil
            } else {
                let length = Int(body[body.startIndex + offset])
                guard offset + 1 + length <= body.count else { throw RTPError.truncated }
                reason = String(data: body.subdata(in: (offset + 1)..<(offset + 1 + length)), encoding: .utf8)
            }
            return .goodbye(sources: sources, reason: reason)
        default:
            throw RTPError.unsupportedRTCP
        }
    }

    private static func reports(from data: Data, offset: Int, count: Int) throws -> [RTCPReceptionReport] {
        var result: [RTCPReceptionReport] = []
        for index in 0..<count {
            let start = offset + index * 24
            guard let ssrc = data.rtcUInt32(at: start), let highest = data.rtcUInt32(at: start + 8),
                let jitter = data.rtcUInt32(at: start + 12), let last = data.rtcUInt32(at: start + 16),
                let delay = data.rtcUInt32(at: start + 20)
            else { throw RTPError.truncated }
            let loss =
                Int32(data[data.startIndex + start + 5]) << 16 | Int32(data[data.startIndex + start + 6]) << 8
                | Int32(data[data.startIndex + start + 7])
            let signedLoss = loss & 0x0080_0000 == 0 ? loss : loss | Int32(bitPattern: 0xFF00_0000)
            result.append(
                RTCPReceptionReport(
                    ssrc: ssrc,
                    fractionLost: data[data.startIndex + start + 4],
                    cumulativeLost: signedLoss,
                    highestSequenceNumber: highest,
                    jitter: jitter,
                    lastSenderReport: last,
                    delaySinceLastSenderReport: delay
                )
            )
        }
        return result
    }

    private static func sourceDescriptions(from data: Data, count: Int) throws -> [SourceDescription] {
        var offset = 0
        var chunks: [SourceDescription] = []
        for _ in 0..<count {
            guard let ssrc = data.rtcUInt32(at: offset) else { throw RTPError.truncated }
            offset += 4
            var canonicalName: String?
            while true {
                guard offset < data.count else { throw RTPError.truncated }
                let itemType = data[data.startIndex + offset]
                offset += 1
                if itemType == 0 {
                    while !offset.isMultiple(of: 4) { offset += 1 }
                    guard offset <= data.count else { throw RTPError.truncated }
                    break
                }
                guard offset < data.count else { throw RTPError.truncated }
                let length = Int(data[data.startIndex + offset])
                offset += 1
                guard offset + length <= data.count else { throw RTPError.truncated }
                if itemType == 1 {
                    guard
                        let value = String(
                            data: data.subdata(in: offset..<(offset + length)),
                            encoding: .utf8
                        )
                    else {
                        throw RTPError.unsupportedRTCP
                    }
                    canonicalName = value
                }
                offset += length
            }
            guard let canonicalName else { throw RTPError.unsupportedRTCP }
            chunks.append(SourceDescription(ssrc: ssrc, canonicalName: canonicalName))
        }
        guard offset == data.count else { throw RTPError.unsupportedRTCP }
        return chunks
    }

    private func nackFields(_ sequenceNumbers: [UInt16]) -> [(UInt16, UInt16)] {
        var seen = Set<UInt16>()
        var remaining = sequenceNumbers.filter { seen.insert($0).inserted }
        var fields: [(UInt16, UInt16)] = []
        while let pid = remaining.first {
            remaining.removeFirst()
            var bitmask: UInt16 = 0
            var retained: [UInt16] = []
            for sequence in remaining {
                let distance = sequence &- pid
                if distance > 0, distance <= 16 {
                    bitmask |= UInt16(1) << UInt16(distance - 1)
                } else {
                    retained.append(sequence)
                }
            }
            fields.append((pid, bitmask))
            remaining = retained
        }
        return fields
    }
}
