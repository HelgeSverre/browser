import Foundation

/// One negotiated unencrypted RTP media stream.
///
/// Its caller owns serialization and applies SRTP after `outgoingPackets()` and before
/// `receiveProtectedPacket(_:)` presents an authenticated packet here.
public struct RTPMediaStream: Sendable {
    public let section: NegotiatedMediaSection
    public private(set) var state: State = .new
    public private(set) var sendStatistics = RTPSendStatistics()
    public private(set) var receiveStatistics = RTPReceiveStatistics()

    private var packetizer: RTPPacketizer
    private var depacketizer: RTPDepacketizer
    private var hasReceivedIncomingPacket = false
    private var nextPictureLossIndicationAt: UInt64?

    /// This transport has no regular RTCP scheduler yet. Retry an unresolved
    /// PLI demand at this modest cadence rather than once per RTP packet:
    /// a PLI can make the sender produce a costly intra frame. The peer
    /// session's transport timer owns the actual wakeups.
    private static let pictureLossIndicationRetryIntervalMilliseconds: UInt64 = 1_000

    public enum State: Sendable, Equatable { case new, active, stopped }

    public init(
        section: NegotiatedMediaSection,
        codec: RTPCodec,
        initialSequenceNumber: UInt16,
        maximumPacketSize: Int
    ) throws {
        self.section = section
        packetizer = try RTPPacketizer(
            codec: codec,
            ssrc: section.localSSRC,
            initialSequenceNumber: initialSequenceNumber,
            maximumPacketSize: maximumPacketSize
        )
        depacketizer = RTPDepacketizer(codec: codec)
    }

    public var codec: RTPCodec { packetizer.codec }

    public mutating func start() {
        guard state == .new else { return }
        state = .active
    }

    public mutating func stop() { state = .stopped }

    public mutating func outgoingPackets(for frame: RTPFrame) throws -> [RTPPacket] {
        guard state == .active else { return [] }
        let packets = try packetizer.packetize(frame)
        for packet in packets { sendStatistics.sent(packet) }
        return packets
    }

    public mutating func outgoingPackets(
        forH264NALUnits nalUnits: [Data],
        timestamp: UInt32,
        marker: Bool = true
    ) throws -> [RTPPacket] {
        guard state == .active else { return [] }
        let packets = try packetizer.packetizeH264(nalUnits: nalUnits, timestamp: timestamp, marker: marker)
        for packet in packets { sendStatistics.sent(packet) }
        return packets
    }

    public mutating func receiveAuthenticatedPacket(_ packet: RTPPacket, arrivalTimestamp: UInt32) throws
        -> [RTPFrame]
    {
        guard state == .active else { return [] }
        if depacketizer.codec.payloadType != packet.payloadType {
            guard let incoming = section.codecs.first(where: { $0.payloadType == packet.payloadType })
            else { return [] }
            depacketizer = RTPDepacketizer(codec: incoming)
            nextPictureLossIndicationAt = nil
        }
        receiveStatistics.receive(packet, arrivalTimestamp: arrivalTimestamp)
        hasReceivedIncomingPacket = true
        var frames = try depacketizer.receive(packet)
        if !depacketizer.needsKeyFrame { nextPictureLossIndicationAt = nil }
        for index in frames.indices { frames[index].receivedCodec = depacketizer.codec }
        return frames
    }

    /// Requests an intra frame while decoded state is unavailable.
    ///
    /// `time` is the peer transport's monotonic millisecond clock. A request
    /// remains pending until a complete key frame arrives, so a lost RTCP
    /// datagram is retried without flooding the sender for every media packet.
    mutating func pictureLossIndication(at time: UInt64) -> RTCPPacket? {
        guard depacketizer.codec.supportsPictureLossIndication, depacketizer.needsKeyFrame,
            hasReceivedIncomingPacket, state == .active, let source = section.remoteSSRC
        else { return nil }
        guard nextPictureLossIndicationAt.map({ time >= $0 }) ?? true else { return nil }
        nextPictureLossIndicationAt = time &+ Self.pictureLossIndicationRetryIntervalMilliseconds
        return .pictureLossIndication(senderSSRC: section.localSSRC, mediaSSRC: source)
    }

    /// The next transport-clock instant at which an unresolved PLI demand
    /// should be retried. `nil` means the stream is healthy or cannot
    /// negotiate PLI feedback.
    var pictureLossIndicationDeadline: UInt64? {
        guard depacketizer.codec.supportsPictureLossIndication, depacketizer.needsKeyFrame,
            hasReceivedIncomingPacket, state == .active, section.remoteSSRC != nil
        else { return nil }
        return nextPictureLossIndicationAt
    }

    public func statistics() -> RTPSessionStatistics {
        RTPSessionStatistics(sent: sendStatistics, received: receiveStatistics)
    }
}
