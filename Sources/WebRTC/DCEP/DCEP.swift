import Foundation

/// The SCTP PPIDs assigned by RFC 8831 for WebRTC data channel traffic.
public enum RTCDataChannelPPID: UInt32, Sendable, Equatable {
    case dcep = 50
    case string = 51
    case binary = 53
    case emptyString = 56
    case emptyBinary = 57

    public var isDCEP: Bool { self == .dcep }

    public var isBinary: Bool {
        self == .binary || self == .emptyBinary
    }

    public var representsEmptyMessage: Bool {
        self == .emptyString || self == .emptyBinary
    }
}

/// The delivery contract encoded in a DATA_CHANNEL_OPEN message.
public enum RTCDataChannelReliability: Sendable, Equatable {
    case reliable
    case retransmissions(UInt32)
    case lifetime(milliseconds: UInt32)
}

public struct RTCDataChannelConfiguration: Sendable, Equatable {
    public var label: String
    public var protocolName: String
    public var ordered: Bool
    public var reliability: RTCDataChannelReliability
    public var priority: UInt16
    public var negotiated: Bool

    public init(
        label: String = "",
        protocolName: String = "",
        ordered: Bool = true,
        reliability: RTCDataChannelReliability = .reliable,
        priority: UInt16 = 256,
        negotiated: Bool = false
    ) {
        self.label = label
        self.protocolName = protocolName
        self.ordered = ordered
        self.reliability = reliability
        self.priority = priority
        self.negotiated = negotiated
    }
}

public enum DCEPMessage: Sendable, Equatable {
    case open(RTCDataChannelConfiguration)
    case acknowledgment
}

public enum DCEPError: Error, Sendable, Equatable {
    case truncated
    case invalidMessageType(UInt8)
    case invalidChannelType(UInt8)
    case invalidUTF8
    case fieldTooLong
    case invalidDCEPPayload
    case reservedStreamID
    case streamIDHasWrongParity
    case streamAlreadyInUse
    case unknownStream
    case channelNotWritable
    case invalidPPID(UInt32)
}

/// RFC 8832 DATA_CHANNEL_OPEN and DATA_CHANNEL_ACK wire codec.
public enum DCEPCodec {
    private static let openType: UInt8 = 0x03
    private static let acknowledgmentType: UInt8 = 0x02

    public static func encode(_ message: DCEPMessage) throws -> Data {
        switch message {
        case .open(let configuration):
            let label = Data(configuration.label.utf8)
            let protocolName = Data(configuration.protocolName.utf8)
            guard label.count <= Int(UInt16.max), protocolName.count <= Int(UInt16.max) else {
                throw DCEPError.fieldTooLong
            }
            let channel = try encodeChannelType(configuration)
            var data = Data([openType, channel])
            data.appendNetwork(configuration.priority)
            data.appendNetwork(reliabilityParameter(configuration.reliability))
            data.appendNetwork(UInt16(label.count))
            data.appendNetwork(UInt16(protocolName.count))
            data.append(label)
            data.append(protocolName)
            return data

        case .acknowledgment:
            return Data([acknowledgmentType])
        }
    }

    public static func decode(_ data: Data) throws -> DCEPMessage {
        guard let messageType = data.first else { throw DCEPError.truncated }
        switch messageType {
        case acknowledgmentType:
            guard data.count == 1 else { throw DCEPError.invalidDCEPPayload }
            return .acknowledgment

        case openType:
            guard data.count >= 12,
                let channelType = data.dropFirst().first,
                let priority = data.rtcUInt16(at: 2),
                let parameter = data.rtcUInt32(at: 4),
                let labelLength = data.rtcUInt16(at: 8),
                let protocolLength = data.rtcUInt16(at: 10)
            else {
                throw DCEPError.truncated
            }
            let labelStart = data.index(data.startIndex, offsetBy: 12)
            let labelEnd = data.index(labelStart, offsetBy: Int(labelLength), limitedBy: data.endIndex)
            guard let labelEnd else { throw DCEPError.invalidDCEPPayload }
            let protocolEnd = data.index(labelEnd, offsetBy: Int(protocolLength), limitedBy: data.endIndex)
            guard let protocolEnd, protocolEnd == data.endIndex else { throw DCEPError.invalidDCEPPayload }
            guard let label = String(data: data[labelStart..<labelEnd], encoding: .utf8),
                let protocolName = String(data: data[labelEnd..<protocolEnd], encoding: .utf8)
            else {
                throw DCEPError.invalidUTF8
            }
            let (ordered, reliability) = try decodeChannelType(channelType, parameter: parameter)
            return .open(
                RTCDataChannelConfiguration(
                    label: label,
                    protocolName: protocolName,
                    ordered: ordered,
                    reliability: reliability,
                    priority: priority
                )
            )

        default:
            throw DCEPError.invalidMessageType(messageType)
        }
    }

    private static func encodeChannelType(_ configuration: RTCDataChannelConfiguration) throws -> UInt8 {
        let unordered: UInt8 = configuration.ordered ? 0 : 0x80
        switch configuration.reliability {
        case .reliable:
            return unordered
        case .retransmissions:
            return 0x01 | unordered
        case .lifetime:
            return 0x02 | unordered
        }
    }

    private static func reliabilityParameter(_ reliability: RTCDataChannelReliability) -> UInt32 {
        switch reliability {
        case .reliable: 0
        case .retransmissions(let value), .lifetime(milliseconds: let value): value
        }
    }

    private static func decodeChannelType(_ value: UInt8, parameter: UInt32) throws -> (
        Bool, RTCDataChannelReliability
    ) {
        let ordered = value & 0x80 == 0
        switch value & 0x7F {
        case 0x00:
            return (ordered, .reliable)
        case 0x01:
            return (ordered, .retransmissions(parameter))
        case 0x02:
            return (ordered, .lifetime(milliseconds: parameter))
        default:
            throw DCEPError.invalidChannelType(value)
        }
    }
}

/// The DTLS role chooses the in-band DCEP stream-id parity required by RFC 8832.
public enum RTCDTLSRole: Sendable, Equatable {
    case client
    case server

    var localParity: UInt16 { self == .client ? 0 : 1 }
}

public enum RTCDataChannelState: Sendable, Equatable {
    case connecting
    case open
    case closing
    case closed
}

public struct RTCDataChannel: Sendable, Equatable {
    public let streamID: UInt16
    public let configuration: RTCDataChannelConfiguration
    public fileprivate(set) var state: RTCDataChannelState
    public let initiatedLocally: Bool
}

public enum RTCDataChannelValue: Sendable, Equatable {
    case string(String)
    case binary(Data)
}

/// A command sent from the DCEP layer to the SCTP association.
public enum DCEPAction: Sendable, Equatable {
    case send(
        streamID: UInt16,
        ppid: UInt32,
        payload: Data,
        ordered: Bool,
        reliability: RTCDataChannelReliability
    )
    case reset(streamID: UInt16)
    case opened(RTCDataChannel)
    case received(streamID: UInt16, value: RTCDataChannelValue)
    case closed(streamID: UInt16)
    case failed(streamID: UInt16?, error: DCEPError)
}

/// Manages DCEP channel establishment above SCTP. Its caller owns SCTP timers, congestion
/// control and stream resets, and passes SCTP PPIDs through unchanged.
public struct DCEPChannelManager: Sendable {
    private var channels: [UInt16: RTCDataChannel] = [:]
    private var sentOpenStreamIDs: Set<UInt16> = []
    private var nextLocalStreamID: UInt16
    private let role: RTCDTLSRole
    private var associationIsEstablished = false

    public init(role: RTCDTLSRole) {
        self.role = role
        nextLocalStreamID = role.localParity
    }

    public func channel(streamID: UInt16) -> RTCDataChannel? {
        channels[streamID]
    }

    /// Makes explicitly negotiated channels writable after the SCTP association is established.
    public mutating func associationEstablished() throws -> [DCEPAction] {
        guard !associationIsEstablished else { return [] }
        associationIsEstablished = true
        var actions: [DCEPAction] = []
        for streamID in channels.keys.sorted() {
            guard var channel = channels[streamID], channel.state == .connecting else { continue }
            if channel.configuration.negotiated {
                channel.state = .open
                channels[streamID] = channel
                actions.append(.opened(channel))
            } else if channel.initiatedLocally, sentOpenStreamIDs.insert(streamID).inserted {
                actions.append(try openAction(for: channel))
            }
        }
        return actions
    }

    /// Creates a local channel. In-band channels send their OPEN immediately after SCTP starts,
    /// as permitted by RFC 8832. Explicitly negotiated channels use the supplied stream id.
    public mutating func createChannel(
        configuration: RTCDataChannelConfiguration,
        streamID requestedStreamID: UInt16? = nil
    ) throws -> [DCEPAction] {
        let streamID = try allocateLocalStreamID(requestedStreamID, forDCEP: !configuration.negotiated)
        guard channels[streamID] == nil else { throw DCEPError.streamAlreadyInUse }
        if !configuration.negotiated {
            _ = try DCEPCodec.encode(.open(configuration))
        }
        let channel = RTCDataChannel(
            streamID: streamID,
            configuration: configuration,
            state: .connecting,
            initiatedLocally: true
        )
        channels[streamID] = channel
        guard associationIsEstablished else { return [] }
        guard !configuration.negotiated else {
            return transitionToOpen(streamID)
        }
        sentOpenStreamIDs.insert(streamID)
        return [try openAction(for: channel)]
    }

    /// Handles exactly one SCTP user message. SCTP must preserve its PPID and message boundary.
    public mutating func receive(streamID: UInt16, ppid: UInt32, payload: Data) -> [DCEPAction] {
        if ppid == RTCDataChannelPPID.dcep.rawValue {
            return receiveDCEP(streamID: streamID, payload: payload)
        }
        return receiveUserValue(streamID: streamID, ppid: ppid, payload: payload)
    }

    /// Queues one JavaScript-visible message. A locally initiated in-band channel may send before
    /// ACK by RFC 8832. A remotely initiated or negotiated channel needs to be open first.
    public mutating func send(streamID: UInt16, value: RTCDataChannelValue) -> [DCEPAction] {
        guard let channel = channels[streamID] else {
            return [.failed(streamID: streamID, error: .unknownStream)]
        }
        guard associationIsEstablished else {
            return [.failed(streamID: streamID, error: .channelNotWritable)]
        }
        let writable =
            channel.state == .open
            || (channel.state == .connecting && channel.initiatedLocally && !channel.configuration.negotiated)
        guard writable else { return [.failed(streamID: streamID, error: .channelNotWritable)] }
        let (ppid, payload) = userPayload(value)
        let ordered = channel.state == .connecting ? true : channel.configuration.ordered
        return [
            .send(
                streamID: streamID,
                ppid: ppid.rawValue,
                payload: payload,
                ordered: ordered,
                reliability: channel.configuration.reliability
            )
        ]
    }

    public mutating func close(streamID: UInt16) -> [DCEPAction] {
        guard var channel = channels[streamID] else {
            return [.failed(streamID: streamID, error: .unknownStream)]
        }
        guard channel.state != .closing, channel.state != .closed else { return [] }
        channel.state = .closing
        channels[streamID] = channel
        return [.reset(streamID: streamID)]
    }

    /// Call for a completed local or peer initiated SCTP stream reset.
    public mutating func streamDidReset(_ streamID: UInt16) -> [DCEPAction] {
        guard var channel = channels[streamID] else { return [] }
        channel.state = .closed
        channels[streamID] = channel
        channels.removeValue(forKey: streamID)
        sentOpenStreamIDs.remove(streamID)
        return [.closed(streamID: streamID)]
    }

    /// The peer reset its outgoing stream. RFC 8831 requires resetting the local counterpart.
    public mutating func peerDidReset(_ streamID: UInt16) -> [DCEPAction] {
        guard var channel = channels[streamID], channel.state != .closed else { return [] }
        channel.state = .closing
        channels[streamID] = channel
        return [.reset(streamID: streamID)]
    }

    /// Ends every channel when its SCTP association reaches a terminal state.
    /// An association-wide shutdown has no per-stream reset exchange to drive
    /// `streamDidReset`, but every script-visible data channel still closes.
    public mutating func associationDidClose() -> [DCEPAction] {
        let streams = channels.keys.sorted()
        channels.removeAll()
        sentOpenStreamIDs.removeAll()
        associationIsEstablished = false
        return streams.map { .closed(streamID: $0) }
    }

    private mutating func receiveDCEP(streamID: UInt16, payload: Data) -> [DCEPAction] {
        do {
            switch try DCEPCodec.decode(payload) {
            case .open(let configuration):
                guard streamID != UInt16.max else { throw DCEPError.reservedStreamID }
                guard streamID & 1 != role.localParity else { throw DCEPError.streamIDHasWrongParity }
                guard channels[streamID] == nil else { throw DCEPError.streamAlreadyInUse }
                var remoteConfiguration = configuration
                remoteConfiguration.negotiated = false
                let channel = RTCDataChannel(
                    streamID: streamID,
                    configuration: remoteConfiguration,
                    state: .open,
                    initiatedLocally: false
                )
                channels[streamID] = channel
                return [
                    .send(
                        streamID: streamID,
                        ppid: RTCDataChannelPPID.dcep.rawValue,
                        payload: try DCEPCodec.encode(.acknowledgment),
                        ordered: true,
                        reliability: .reliable
                    ),
                    .opened(channel),
                ]

            case .acknowledgment:
                guard let channel = channels[streamID], channel.initiatedLocally,
                    !channel.configuration.negotiated, channel.state == .connecting
                else {
                    throw DCEPError.invalidDCEPPayload
                }
                return transitionToOpen(streamID)
            }
        } catch let error as DCEPError {
            return [.failed(streamID: streamID, error: error), .reset(streamID: streamID)]
        } catch {
            return [.failed(streamID: streamID, error: .invalidDCEPPayload), .reset(streamID: streamID)]
        }
    }

    private mutating func receiveUserValue(streamID: UInt16, ppid: UInt32, payload: Data) -> [DCEPAction] {
        guard var channel = channels[streamID] else {
            return [.failed(streamID: streamID, error: .unknownStream), .reset(streamID: streamID)]
        }
        if channel.state == .connecting, channel.initiatedLocally, !channel.configuration.negotiated {
            channel.state = .open
            channels[streamID] = channel
        }
        guard channel.state == .open else {
            return [.failed(streamID: streamID, error: .channelNotWritable), .reset(streamID: streamID)]
        }
        guard let ppid = RTCDataChannelPPID(rawValue: ppid) else {
            return [.failed(streamID: streamID, error: .invalidPPID(ppid)), .reset(streamID: streamID)]
        }
        switch ppid {
        case .dcep:
            return [.failed(streamID: streamID, error: .invalidDCEPPayload), .reset(streamID: streamID)]
        case .string:
            guard let value = String(data: payload, encoding: .utf8) else {
                return [.failed(streamID: streamID, error: .invalidUTF8), .reset(streamID: streamID)]
            }
            return [.received(streamID: streamID, value: .string(value))]
        case .emptyString:
            return [.received(streamID: streamID, value: .string(""))]
        case .binary:
            return [.received(streamID: streamID, value: .binary(payload))]
        case .emptyBinary:
            return [.received(streamID: streamID, value: .binary(Data()))]
        }
    }

    private mutating func allocateLocalStreamID(_ requested: UInt16?, forDCEP: Bool) throws -> UInt16 {
        if let requested {
            guard requested != UInt16.max else { throw DCEPError.reservedStreamID }
            guard !forDCEP || requested & 1 == role.localParity else {
                throw DCEPError.streamIDHasWrongParity
            }
            return requested
        }
        var candidate = nextLocalStreamID
        while channels[candidate] != nil {
            guard candidate <= UInt16.max - 2 else { throw DCEPError.reservedStreamID }
            candidate += 2
        }
        guard candidate != UInt16.max else { throw DCEPError.reservedStreamID }
        nextLocalStreamID = candidate <= UInt16.max - 2 ? candidate + 2 : candidate
        return candidate
    }

    private mutating func transitionToOpen(_ streamID: UInt16) -> [DCEPAction] {
        guard var channel = channels[streamID] else { return [] }
        channel.state = .open
        channels[streamID] = channel
        return [.opened(channel)]
    }

    private func openAction(for channel: RTCDataChannel) throws -> DCEPAction {
        .send(
            streamID: channel.streamID,
            ppid: RTCDataChannelPPID.dcep.rawValue,
            payload: try DCEPCodec.encode(.open(channel.configuration)),
            ordered: true,
            reliability: .reliable
        )
    }

    private func userPayload(_ value: RTCDataChannelValue) -> (RTCDataChannelPPID, Data) {
        switch value {
        case .string(let value):
            value.isEmpty ? (.emptyString, Data([0])) : (.string, Data(value.utf8))
        case .binary(let value):
            value.isEmpty ? (.emptyBinary, Data([0])) : (.binary, value)
        }
    }
}
