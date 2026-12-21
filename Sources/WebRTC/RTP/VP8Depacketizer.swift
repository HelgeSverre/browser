import Foundation

/// RFC 7741 payload descriptor carried before each VP8 RTP payload.
///
/// The descriptor is transport metadata. It is removed before a completed
/// VP8 frame reaches the decoder.
struct VP8PayloadDescriptor: Sendable, Equatable {
    let length: Int
    let startsPartition: Bool
    let partitionID: UInt8

    init(payload: Data) throws {
        guard let first = payload.first else { throw RTPError.invalidVP8Payload }

        startsPartition = first & 0x10 != 0
        // The R bit is reserved and MUST be ignored by receivers. PID is the
        // low three bits, not the low nibble. RFC 7741 §4.2.
        partitionID = first & 0x07
        var offset = 1

        guard first & 0x80 != 0 else {
            length = offset
            return
        }
        guard offset < payload.count else { throw RTPError.invalidVP8Payload }
        let extensionBits = payload[payload.startIndex + offset]
        offset += 1

        // RFC 7741 requires TL0PICIDX only with a temporal layer ID.
        guard extensionBits & 0x40 == 0 || extensionBits & 0x20 != 0 else {
            throw RTPError.invalidVP8Payload
        }

        if extensionBits & 0x80 != 0 {
            guard offset < payload.count else { throw RTPError.invalidVP8Payload }
            let pictureID = payload[payload.startIndex + offset]
            offset += 1
            if pictureID & 0x80 != 0 {
                guard offset < payload.count else { throw RTPError.invalidVP8Payload }
                offset += 1
            }
        }
        if extensionBits & 0x40 != 0 {
            guard offset < payload.count else { throw RTPError.invalidVP8Payload }
            offset += 1
        }
        if extensionBits & 0x30 != 0 {
            guard offset < payload.count else { throw RTPError.invalidVP8Payload }
            offset += 1
        }
        length = offset
    }
}

/// Reassembles a complete VP8 frame from RFC 7741 RTP payloads.
///
/// RTP packets are delivered in sequence by the media stream. A missing or
/// malformed packet invalidates its complete frame, then delta frames are
/// held until a partition-zero keyframe can reestablish decoder state.
struct VP8Depacketizer: Sendable {
    private struct Assembly: Sendable {
        let timestamp: UInt32
        let isKeyFrame: Bool
        var payload: Data
    }

    private var assembly: Assembly?
    /// Expected RTP sequence number even between completed frames. A gap
    /// outside an in-progress assembly can still lose a reference frame.
    private var expectedSequence: UInt16?
    /// A complete intra picture is still in flight when `assembly` holds a
    /// key frame. Do not issue a redundant PLI for that valid startup path.
    var needsKeyFrame: Bool { awaitingKeyFrame && assembly?.isKeyFrame != true }
    private var awaitingKeyFrame = true

    mutating func receive(_ packet: RTPPacket) throws -> [RTPFrame] {
        if let expectedSequence, packet.sequenceNumber != expectedSequence {
            // Compare in the 16-bit RTP sequence space. A late retransmission
            // must not replay an old picture or discard a newer partial one.
            let distance = Int16(bitPattern: packet.sequenceNumber &- expectedSequence)
            if distance < 0 { return [] }
            discardPartialFrame()
        }
        expectedSequence = packet.sequenceNumber &+ 1
        // RTP padding consumes a sequence number but has no codec payload.
        guard !packet.payload.isEmpty else { return [] }

        let descriptor: VP8PayloadDescriptor
        do {
            descriptor = try VP8PayloadDescriptor(payload: packet.payload)
        } catch {
            discardPartialFrame()
            throw error
        }
        let data = packet.payload.dropFirst(descriptor.length)
        guard !data.isEmpty else {
            discardPartialFrame()
            throw RTPError.invalidVP8Payload
        }
        let startsFrame = descriptor.startsPartition && descriptor.partitionID == 0
        if let timestamp = assembly?.timestamp, timestamp != packet.timestamp || startsFrame {
            discardPartialFrame()
        }
        if assembly != nil {
            assembly?.payload.append(contentsOf: data)
        } else {
            guard startsFrame, let first = data.first else {
                awaitingKeyFrame = true
                return []
            }
            let isKeyFrame = first & 1 == 0
            guard !awaitingKeyFrame || isKeyFrame else { return [] }
            assembly = Assembly(timestamp: packet.timestamp, isKeyFrame: isKeyFrame, payload: Data(data))
        }
        guard packet.marker, let assembly else { return [] }
        self.assembly = nil
        if assembly.isKeyFrame { awaitingKeyFrame = false }
        return [RTPFrame(timestamp: assembly.timestamp, payload: assembly.payload, marker: true)]
    }

    private mutating func discardPartialFrame() {
        assembly = nil
        awaitingKeyFrame = true
    }
}
