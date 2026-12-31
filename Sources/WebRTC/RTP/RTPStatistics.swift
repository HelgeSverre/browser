import Foundation
import Synchronization

/// RFC 3550 receive sequence and interarrival-jitter accounting for one SSRC.
public struct RTPReceiveStatistics: Sendable, Equatable {
    public private(set) var ssrc: UInt32?
    public private(set) var packetsReceived: UInt64 = 0
    public private(set) var octetsReceived: UInt64 = 0
    public private(set) var packetsLost: Int64 = 0
    public private(set) var jitter: UInt32 = 0
    public private(set) var highestExtendedSequenceNumber: UInt32 = 0

    private var baseSequence: UInt16?
    private var maxSequence: UInt16 = 0
    private var cycles: UInt32 = 0
    private var lastTransit: Int64?
    private var expectedPrior: UInt32 = 0
    private var receivedPrior: UInt64 = 0

    public init() {}

    /// `arrivalTimestamp` is measured in this codec's RTP clock units.
    public mutating func receive(_ packet: RTPPacket, arrivalTimestamp: UInt32) {
        guard ssrc == nil || ssrc == packet.ssrc else { return }
        ssrc = packet.ssrc
        if baseSequence == nil {
            baseSequence = packet.sequenceNumber
            maxSequence = packet.sequenceNumber
        } else if sequenceIsNewer(packet.sequenceNumber, than: maxSequence) {
            if packet.sequenceNumber < maxSequence { cycles &+= 1 << 16 }
            maxSequence = packet.sequenceNumber
        }
        packetsReceived &+= 1
        octetsReceived &+= UInt64(packet.payload.count)
        highestExtendedSequenceNumber = cycles | UInt32(maxSequence)
        guard let baseSequence else { return }
        let expected = highestExtendedSequenceNumber &- UInt32(baseSequence) &+ 1
        packetsLost = Int64(expected) - Int64(packetsReceived)
        let transit = Int64(arrivalTimestamp) - Int64(packet.timestamp)
        if let lastTransit {
            let difference = abs(transit - lastTransit)
            let updated = Int64(jitter) + (difference - Int64(jitter)) / 16
            jitter = UInt32(clamping: updated)
        }
        self.lastTransit = transit
    }

    public mutating func reportInterval() -> RTPReportInterval? {
        guard baseSequence != nil else { return nil }
        let expected = highestExtendedSequenceNumber &- UInt32(baseSequence!) &+ 1
        let expectedInterval = expected &- expectedPrior
        let receivedInterval = packetsReceived &- receivedPrior
        let lostInterval = Int64(expectedInterval) - Int64(receivedInterval)
        let fractionLost: UInt8
        if expectedInterval == 0 || lostInterval <= 0 {
            fractionLost = 0
        } else {
            fractionLost = UInt8(min(255, (lostInterval << 8) / Int64(expectedInterval)))
        }
        expectedPrior = expected
        receivedPrior = packetsReceived
        return RTPReportInterval(
            fractionLost: fractionLost,
            cumulativeLost: Int32(clamping: packetsLost),
            highestSequenceNumber: highestExtendedSequenceNumber,
            jitter: jitter
        )
    }

    private func sequenceIsNewer(_ candidate: UInt16, than reference: UInt16) -> Bool {
        let distance = candidate &- reference
        return distance != 0 && distance < 0x8000
    }
}

public struct RTPReportInterval: Sendable, Equatable {
    public let fractionLost: UInt8
    public let cumulativeLost: Int32
    public let highestSequenceNumber: UInt32
    public let jitter: UInt32
}

/// A send-side accounting snapshot usable by WebRTC statistics bindings.
public struct RTPSendStatistics: Sendable, Equatable {
    public private(set) var packetsSent: UInt64 = 0
    public private(set) var octetsSent: UInt64 = 0
    public private(set) var lastRTPTime: UInt32?

    public init() {}

    public mutating func sent(_ packet: RTPPacket) {
        packetsSent &+= 1
        octetsSent &+= UInt64(packet.payload.count)
        lastRTPTime = packet.timestamp
    }
}

public struct RTPSessionStatistics: Sendable, Equatable {
    public let sent: RTPSendStatistics
    public let received: RTPReceiveStatistics
    public init(sent: RTPSendStatistics, received: RTPReceiveStatistics) {
        self.sent = sent
        self.received = received
    }
}

/// Transport totals for one video source. The same reference follows the SSRC
/// through renegotiation, and its changing values never affect media equality.
package final class RTPVideoTraffic: Sendable, Hashable {
    private struct State: Sendable {
        var bytesReceived: UInt64?
        var framesSent: UInt64 = 0
        var timestamp: UInt32?
        var hasPicture = false
        var interrupted = false
    }
    private let state = Mutex(State())
    package init() {}

    package static func == (lhs: RTPVideoTraffic, rhs: RTPVideoTraffic) -> Bool { lhs === rhs }
    package func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    package var bytesReceived: UInt64? { state.withLock { $0.bytesReceived } }
    package var framesSent: UInt64 { state.withLock { $0.framesSent } }

    package static func isH264Slice(_ unit: Data) -> Bool {
        (1...5).contains((unit.first ?? 0) & 0x1F)
    }

    func received(_ packet: RTPPacket) {
        state.withLock { $0.bytesReceived = ($0.bytesReceived ?? 0) &+ UInt64(packet.payload.count) }
    }

    /// Each H.264 NAL is a separate send. Count the picture at its marker
    /// only if all its sends completed, including every packet of each NAL.
    func sent(_ frame: RTPFrame, codec: RTPCodec, complete: Bool) {
        state.withLock { totals in
            if totals.timestamp != frame.timestamp {
                totals.timestamp = frame.timestamp
                totals.hasPicture = false
                totals.interrupted = false
            }
            if !complete { totals.interrupted = true }
            if codec.isVP8 || (codec.isH264 && Self.isH264Slice(frame.payload)) {
                totals.hasPicture = true
            }
            if frame.marker {
                if totals.hasPicture && !totals.interrupted { totals.framesSent &+= 1 }
                totals.timestamp = nil
            }
        }
    }
}
