import Foundation

/// Packetizes encoded media. It owns only RTP sequence numbers, never sockets or encryption.
public struct RTPPacketizer: Sendable {
    public let codec: RTPCodec
    public let ssrc: UInt32
    public private(set) var nextSequenceNumber: UInt16
    /// Caller-selected RTP datagram budget, including the RTP header.
    ///
    /// The ICE/DTLS transport derives this from its current path and accounts for lower-layer
    /// overhead. RTP has no universal safe MTU, so this value deliberately has no default.
    public let maximumPacketSize: Int

    public init(codec: RTPCodec, ssrc: UInt32, initialSequenceNumber: UInt16, maximumPacketSize: Int)
        throws
    {
        // A bare RTP packet consists of its fixed 12-octet header. Codecs that
        // need payload or FU-A headers validate their own minimum below.
        guard maximumPacketSize >= 12 else { throw RTPError.mtuTooSmall }
        self.codec = codec
        self.ssrc = ssrc
        nextSequenceNumber = initialSequenceNumber
        self.maximumPacketSize = maximumPacketSize
    }

    /// Packetizes an audio payload or a complete single-NAL video frame.
    public mutating func packetize(_ frame: RTPFrame) throws -> [RTPPacket] {
        if codec.isVP8 {
            return try packetizeVP8(frame)
        }
        if codec.isH264 {
            return try packetizeH264(
                nalUnits: [frame.payload],
                timestamp: frame.timestamp,
                marker: frame.marker
            )
        }
        return try packetizeGeneric(frame)
    }

    /// RFC 7741 packetization for one complete VP8 compressed frame.
    ///
    /// The encoder currently emits one logical token partition, so every
    /// packet carries partition ID zero. The first packet identifies the
    /// beginning of that partition and the RTP marker identifies the end of
    /// the frame. A later encoder can add extended descriptors or additional
    /// partitions without changing this framing contract.
    public mutating func packetizeVP8(_ frame: RTPFrame) throws -> [RTPPacket] {
        guard codec.isVP8 else { throw RTPError.unsupportedCodec }
        guard !frame.payload.isEmpty else { throw RTPError.invalidVP8Payload }
        // RFC 7741's mandatory descriptor consumes one payload octet after
        // the fixed RTP header. There must still be room for encoded data.
        let maximumEncodedBytes = maximumPacketSize - 12 - 1
        guard maximumEncodedBytes > 0 else { throw RTPError.mtuTooSmall }

        var packets: [RTPPacket] = []
        packets.reserveCapacity((frame.payload.count + maximumEncodedBytes - 1) / maximumEncodedBytes)
        var offset = frame.payload.startIndex
        var startsPartition = true
        while offset < frame.payload.endIndex {
            let end = frame.payload.index(
                offset,
                offsetBy: min(
                    maximumEncodedBytes,
                    frame.payload.distance(from: offset, to: frame.payload.endIndex)
                )
            )
            var payload = Data([startsPartition ? 0x10 : 0x00])
            payload.append(contentsOf: frame.payload[offset..<end])
            packets.append(
                nextPacket(
                    payload: payload,
                    timestamp: frame.timestamp,
                    marker: frame.marker && end == frame.payload.endIndex
                )
            )
            offset = end
            startsPartition = false
        }
        return packets
    }

    /// RFC 6184 packetization mode 1. NAL units must have no Annex-B start code.
    public mutating func packetizeH264(nalUnits: [Data], timestamp: UInt32, marker: Bool = true) throws
        -> [RTPPacket]
    {
        guard codec.isH264 else { throw RTPError.unsupportedCodec }
        var packets: [RTPPacket] = []
        let maxPayload = maximumPacketSize - 12
        for nalIndex in nalUnits.indices {
            let nal = nalUnits[nalIndex]
            guard let nalHeader = nal.first else { throw RTPError.invalidH264Payload }
            let type = nalHeader & 0x1F
            // RFC 6184 single-NAL packets carry a real H.264 NAL unit. RTP
            // aggregation and fragmentation types are packetization headers,
            // never input NAL units.
            guard nalHeader & 0x80 == 0, type > 0, type < 24 else {
                throw RTPError.invalidH264Payload
            }
            let isLast = nalIndex == nalUnits.index(before: nalUnits.endIndex)
            if nal.count <= maxPayload {
                packets.append(nextPacket(payload: nal, timestamp: timestamp, marker: marker && isLast))
                continue
            }
            guard maxPayload > 2 else { throw RTPError.mtuTooSmall }
            let fragmentSize = maxPayload - 2
            let forbidden = nalHeader & 0x80
            let nri = nalHeader & 0x60
            let fuIndicator = forbidden | nri | 28
            let body = nal.dropFirst()
            var cursor = body.startIndex
            var firstFragment = true
            while cursor < body.endIndex {
                let end = body.index(
                    cursor,
                    offsetBy: min(fragmentSize, body.distance(from: cursor, to: body.endIndex))
                )
                let lastFragment = end == body.endIndex
                var payload = Data([
                    fuIndicator, type | (firstFragment ? 0x80 : 0) | (lastFragment ? 0x40 : 0),
                ])
                payload.append(contentsOf: body[cursor..<end])
                packets.append(
                    nextPacket(
                        payload: payload,
                        timestamp: timestamp,
                        marker: marker && isLast && lastFragment
                    )
                )
                cursor = end
                firstFragment = false
            }
        }
        return packets
    }

    private mutating func packetizeGeneric(_ frame: RTPFrame) throws -> [RTPPacket] {
        let maxPayload = maximumPacketSize - 12
        if frame.payload.isEmpty {
            return [nextPacket(payload: Data(), timestamp: frame.timestamp, marker: frame.marker)]
        }
        guard maxPayload > 0 else { throw RTPError.mtuTooSmall }
        guard codec.mimeType == "audio/pcmu" || codec.mimeType == "audio/pcma" else {
            guard frame.payload.count <= maxPayload else { throw RTPError.frameTooLarge }
            return [nextPacket(payload: frame.payload, timestamp: frame.timestamp, marker: frame.marker)]
        }
        var packets: [RTPPacket] = []
        var offset = 0
        while offset < frame.payload.count {
            let end = min(offset + maxPayload, frame.payload.count)
            packets.append(
                nextPacket(
                    payload: frame.payload.subdata(in: offset..<end),
                    timestamp: frame.timestamp &+ UInt32(offset),
                    marker: frame.marker && end == frame.payload.count
                )
            )
            offset = end
        }
        return packets
    }

    private mutating func nextPacket(payload: Data, timestamp: UInt32, marker: Bool) -> RTPPacket {
        defer { nextSequenceNumber &+= 1 }
        return RTPPacket(
            marker: marker,
            payloadType: codec.payloadType,
            sequenceNumber: nextSequenceNumber,
            timestamp: timestamp,
            ssrc: ssrc,
            payload: payload
        )
    }
}

/// Reassembles complete encoded RTP frames. Missing H.264 fragments drop only the affected access unit.
public struct RTPDepacketizer: Sendable {
    public let codec: RTPCodec
    private var h264Assembly: H264Assembly?
    private enum H264Recovery { case initial, decoding, awaitingIDR }
    private var h264Recovery = H264Recovery.initial
    private var vp8Depacketizer: VP8Depacketizer?

    /// The media layer retries negotiated PLI feedback until a refresh arrives.
    public var needsKeyFrame: Bool {
        h264Recovery == .awaitingIDR || vp8Depacketizer?.needsKeyFrame == true
    }

    public init(codec: RTPCodec) {
        self.codec = codec
        vp8Depacketizer = codec.isVP8 ? VP8Depacketizer() : nil
    }

    public mutating func receive(_ packet: RTPPacket) throws -> [RTPFrame] {
        guard packet.payloadType == codec.payloadType else { return [] }
        if codec.isH264 {
            let frames = try receiveH264(packet)
            // Parameter sets can precede the first IDR. Request a refresh
            // only once a dependent slice arrives without a reference.
            for frame in frames {
                switch (frame.payload.first ?? 0) & 0x1F {
                case 5: h264Recovery = .decoding
                case 1...4 where h264Recovery == .initial: h264Recovery = .awaitingIDR
                default: break
                }
            }
            return frames
        }
        if codec.isVP8 {
            guard var vp8Depacketizer else { return [] }
            // Preserve recovery state even when descriptor parsing fails.
            // A malformed packet must request a fresh keyframe rather than
            // leaving the media stream with stale state.
            defer { self.vp8Depacketizer = vp8Depacketizer }
            return try vp8Depacketizer.receive(packet)
        }
        return [RTPFrame(timestamp: packet.timestamp, payload: packet.payload, marker: packet.marker)]
    }

    private mutating func receiveH264(_ packet: RTPPacket) throws -> [RTPFrame] {
        guard let first = packet.payload.first else { throw RTPError.invalidH264Payload }
        let type = first & 0x1F
        switch type {
        case 1...23:
            discardUnfinishedH264Unit()
            return [RTPFrame(timestamp: packet.timestamp, payload: packet.payload, marker: packet.marker)]
        case 24:
            discardUnfinishedH264Unit()
            return try unpackStapA(packet)
        case 28:
            return try unpackFUA(packet)
        default:
            throw RTPError.invalidH264Payload
        }
    }

    // RFC 6184 §5.8 requires consecutive fragments. A new NAL unit can
    // reveal a missing final fragment even without a broken continuation.
    private mutating func discardUnfinishedH264Unit() {
        guard h264Assembly != nil else { return }
        h264Assembly = nil
        h264Recovery = .awaitingIDR
    }

    private func unpackStapA(_ packet: RTPPacket) throws -> [RTPFrame] {
        var offset = 1
        var frames: [RTPFrame] = []
        while offset < packet.payload.count {
            guard let length = packet.payload.rtcUInt16(at: offset) else { throw RTPError.invalidH264Payload }
            offset += 2
            let end = offset + Int(length)
            guard length > 0, end <= packet.payload.count else { throw RTPError.invalidH264Payload }
            frames.append(
                RTPFrame(
                    timestamp: packet.timestamp,
                    payload: packet.payload.subdata(in: offset..<end),
                    marker: packet.marker && end == packet.payload.count
                )
            )
            offset = end
        }
        return frames
    }

    private mutating func unpackFUA(_ packet: RTPPacket) throws -> [RTPFrame] {
        guard packet.payload.count >= 2 else { throw RTPError.invalidH264Payload }
        let indicator = packet.payload[packet.payload.startIndex]
        let header = packet.payload[packet.payload.startIndex + 1]
        let starts = header & 0x80 != 0
        let ends = header & 0x40 != 0
        let reconstructed = (indicator & 0xE0) | (header & 0x1F)
        let fragment = packet.payload.dropFirst(2)
        if starts {
            discardUnfinishedH264Unit()
            h264Assembly = H264Assembly(
                timestamp: packet.timestamp,
                expectedSequence: packet.sequenceNumber &+ 1,
                payload: Data([reconstructed]) + fragment
            )
        } else {
            guard var assembly = h264Assembly,
                assembly.timestamp == packet.timestamp,
                assembly.expectedSequence == packet.sequenceNumber
            else {
                h264Assembly = nil
                h264Recovery = .awaitingIDR
                return []
            }
            assembly.payload.append(fragment)
            assembly.expectedSequence &+= 1
            h264Assembly = assembly
        }
        guard ends, let completed = h264Assembly else { return [] }
        h264Assembly = nil
        return [RTPFrame(timestamp: completed.timestamp, payload: completed.payload, marker: packet.marker)]
    }

    private struct H264Assembly: Sendable {
        let timestamp: UInt32
        var expectedSequence: UInt16
        var payload: Data
    }
}
