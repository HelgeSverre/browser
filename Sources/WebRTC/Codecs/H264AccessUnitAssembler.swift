import Foundation

/// Converts depacketized H.264 RTP NAL units into decoder-ready access units.
/// One instance is bound to one negotiated MID/SSRC pair and receives NALs in
/// RTP order from that stream's depacketizer.
public struct RTCH264AccessUnitAssembler: Sendable {
    public enum Event: Sendable, Equatable {
        /// The sender moved to a new RTP timestamp before finishing the prior
        /// access unit. The partial unit cannot safely be decoded.
        case discarded(timestamp: UInt32)
        case accessUnit(RTCH264AccessUnit)
    }

    public let mid: String
    public let ssrc: UInt32
    private var activeTimestamp: UInt32?
    private var activeNALUnits: [Data] = []
    private var sequenceParameterSet: Data?
    private var pictureParameterSet: Data?

    public init(mid: String, ssrc: UInt32, parameterSets: [Data] = []) throws {
        self.mid = mid
        self.ssrc = ssrc
        for parameterSet in parameterSets { try learn(parameterSet) }
    }

    /// Parameter sets learned from SDP or in-band keyframes, in SPS/PPS order.
    public var parameterSets: [Data]? {
        guard let sequenceParameterSet, let pictureParameterSet else { return nil }
        return [sequenceParameterSet, pictureParameterSet]
    }

    public var isDecoderReady: Bool { parameterSets != nil }

    /// Adds a single complete NAL from `RTPDepacketizer`. `marker` terminates
    /// the H.264 access unit, never merely an RTP packet.
    public mutating func append(_ frame: RTPFrame) throws -> [Event] {
        guard !frame.payload.isEmpty else { throw WebRTCCodecError.malformedAccessUnit }
        var events: [Event] = []
        if let activeTimestamp, activeTimestamp != frame.timestamp {
            events.append(.discarded(timestamp: activeTimestamp))
            activeNALUnits.removeAll(keepingCapacity: true)
        }
        if activeTimestamp == nil || activeTimestamp != frame.timestamp {
            activeTimestamp = frame.timestamp
        }
        try learn(frame.payload)
        activeNALUnits.append(frame.payload)
        guard frame.marker, let timestamp = activeTimestamp else { return events }
        let nalUnits = activeNALUnits
        activeNALUnits.removeAll(keepingCapacity: true)
        activeTimestamp = nil
        let isKeyFrame = nalUnits.contains { ($0.first ?? 0) & 0x1F == 5 }
        let accessUnit = try RTCH264AccessUnit(
            timestamp: try RTCMediaTime(value: Int64(timestamp), timescale: 90_000),
            isKeyFrame: isKeyFrame,
            nalUnits: nalUnits,
            parameterSets: isKeyFrame ? parameterSets ?? [] : []
        )
        events.append(.accessUnit(accessUnit))
        return events
    }

    /// Drops a partial unit after the RTP layer observes packet loss. The next
    /// complete marked unit starts a clean decoder boundary.
    public mutating func discardPartialAccessUnit() -> Event? {
        guard let timestamp = activeTimestamp else { return nil }
        activeTimestamp = nil
        activeNALUnits.removeAll(keepingCapacity: true)
        return .discarded(timestamp: timestamp)
    }

    private mutating func learn(_ nalUnit: Data) throws {
        guard let header = nalUnit.first else { throw WebRTCCodecError.malformedAccessUnit }
        switch header & 0x1F {
        case 7: sequenceParameterSet = nalUnit
        case 8: pictureParameterSet = nalUnit
        default: break
        }
    }
}
