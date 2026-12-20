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
    private var requestedKeyFrame = false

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
            requestedKeyFrame = false
        }
        receiveStatistics.receive(packet, arrivalTimestamp: arrivalTimestamp)
        var frames = try depacketizer.receive(packet)
        if !depacketizer.needsKeyFrame { requestedKeyFrame = false }
        for index in frames.indices { frames[index].receivedCodec = depacketizer.codec }
        return frames
    }

    /// Ask once per loss episode, including joining in the middle of a stream.
    mutating func pictureLossIndication() -> RTCPPacket? {
        guard depacketizer.codec.supportsPictureLossIndication, depacketizer.needsKeyFrame,
            !requestedKeyFrame, let source = section.remoteSSRC
        else { return nil }
        requestedKeyFrame = true
        return .pictureLossIndication(senderSSRC: section.localSSRC, mediaSSRC: source)
    }

    public func statistics() -> RTPSessionStatistics {
        RTPSessionStatistics(sent: sendStatistics, received: receiveStatistics)
    }
}
