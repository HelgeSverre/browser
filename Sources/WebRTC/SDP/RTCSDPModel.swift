import Foundation

/// A JSEP session-description type. `rollback` deliberately has no SDP body.
public enum RTCSessionDescriptionType: String, Sendable, Hashable {
    case offer
    case answer
    case pranswer
    case rollback
}

public struct RTCSessionDescription: Sendable, Hashable {
    public let type: RTCSessionDescriptionType
    public let sdp: RTCSDPDocument?

    public init(type: RTCSessionDescriptionType, sdp: RTCSDPDocument?) throws {
        if type == .rollback {
            guard sdp == nil else { throw RTCSDPError.rollbackMustNotContainSDP }
        } else {
            guard sdp != nil else { throw RTCSDPError.descriptionRequiresSDP(type) }
        }
        self.type = type
        self.sdp = sdp
    }
}

public struct RTCSDPDocument: Sendable, Hashable {
    public var origin: RTCSDPOrigin
    public var sessionName: String
    public var timing: RTCSDPTiming
    public var connection: RTCSDPConnection?
    public var groups: [RTCSDPGroup]
    public var msidSemantic: RTCSDPMSIDSemantic?
    public var transport: RTCSDPTransportDescription
    public var media: [RTCSDPMediaSection]
    /// Attributes this implementation does not need to interpret. Keeping them
    /// makes parsing and serialization lossless for extension attributes.
    public var attributes: [RTCSDPAttribute]
    public var fields: [RTCSDPField]

    public init(
        origin: RTCSDPOrigin,
        sessionName: String = "-",
        timing: RTCSDPTiming = .permanent,
        connection: RTCSDPConnection? = nil,
        groups: [RTCSDPGroup] = [],
        msidSemantic: RTCSDPMSIDSemantic? = nil,
        transport: RTCSDPTransportDescription = .init(),
        media: [RTCSDPMediaSection] = [],
        attributes: [RTCSDPAttribute] = [],
        fields: [RTCSDPField] = []
    ) {
        self.origin = origin
        self.sessionName = sessionName
        self.timing = timing
        self.connection = connection
        self.groups = groups
        self.msidSemantic = msidSemantic
        self.transport = transport
        self.media = media
        self.attributes = attributes
        self.fields = fields
    }

    /// The BUNDLE group is authoritative when present. The first MID is the
    /// transport's primary media section.
    public var bundledMediaIDs: [String] {
        groups.first(where: { $0.semantics.caseInsensitiveCompare("BUNDLE") == .orderedSame })?
            .identificationTags ?? []
    }

    public func mediaSection(mid: String) -> RTCSDPMediaSection? {
        media.first(where: { $0.mid == mid })
    }
}

public struct RTCSDPConnection: Sendable, Hashable {
    public var networkType: String
    public var addressType: String
    public var address: String

    public init(networkType: String, addressType: String, address: String) {
        self.networkType = networkType
        self.addressType = addressType
        self.address = address
    }
}

/// A non-attribute RFC 4566 field that this layer does not interpret yet.
/// Retaining it avoids changing an offer merely because it uses an extension.
public struct RTCSDPField: Sendable, Hashable {
    public var type: Character
    public var value: String

    public init(type: Character, value: String) {
        self.type = type
        self.value = value
    }
}

public struct RTCSDPOrigin: Sendable, Hashable {
    public var username: String
    public var sessionID: UInt64
    public var sessionVersion: UInt64
    public var networkType: String
    public var addressType: String
    public var unicastAddress: String

    public init(
        username: String = "-",
        sessionID: UInt64,
        sessionVersion: UInt64,
        networkType: String = "IN",
        addressType: String = "IP4",
        unicastAddress: String = "0.0.0.0"
    ) {
        self.username = username
        self.sessionID = sessionID
        self.sessionVersion = sessionVersion
        self.networkType = networkType
        self.addressType = addressType
        self.unicastAddress = unicastAddress
    }
}

public struct RTCSDPTiming: Sendable, Hashable {
    public var start: UInt64
    public var stop: UInt64

    public init(start: UInt64, stop: UInt64) {
        self.start = start
        self.stop = stop
    }

    public static let permanent = RTCSDPTiming(start: 0, stop: 0)
}

public struct RTCSDPGroup: Sendable, Hashable {
    public var semantics: String
    public var identificationTags: [String]

    public init(semantics: String, identificationTags: [String]) {
        self.semantics = semantics
        self.identificationTags = identificationTags
    }
}

public struct RTCSDPMSIDSemantic: Sendable, Hashable {
    public var semantic: String
    public var streamIDs: [String]

    public init(semantic: String = "WMS", streamIDs: [String] = []) {
        self.semantic = semantic
        self.streamIDs = streamIDs
    }
}

public struct RTCSDPAttribute: Sendable, Hashable {
    public var name: String
    public var value: String?

    public init(name: String, value: String? = nil) {
        self.name = name
        self.value = value
    }
}

/// An RFC 8842 DTLS association identifier.
///
/// A tls-id identifies a DTLS association independently of ICE credentials,
/// allowing an ICE restart to retain an authenticated association when all
/// other reuse conditions remain satisfied.
public struct RTCDTLSTLSID: Sendable, Hashable {
    public let value: String

    public init(value: String) throws {
        let bytes = value.utf8
        guard
            (20...255).contains(bytes.count),
            bytes.allSatisfy({ byte in
                switch byte {
                case 0x2B, 0x2D, 0x2F, 0x30...0x39, 0x41...0x5A, 0x5F, 0x61...0x7A:
                    true
                default:
                    false
                }
            })
        else {
            throw RTCSDPError.invalidTLSID(value)
        }
        self.value = value
    }
}

public struct RTCSDPTransportDescription: Sendable, Hashable {
    public var iceCredentials: ICECredentials?
    public var iceOptions: Set<String>
    public var fingerprints: [RTCDTLSFingerprint]
    public var setupRole: RTCDTLSSetupRole?
    /// RFC 8842 identifier for the DTLS association represented by this
    /// transport. Session-level values inherit into media transports.
    public var tlsID: RTCDTLSTLSID?
    /// Candidate syntax is represented independently from the local ICE agent.
    /// SDP can legitimately contain transports the initial local agent does not
    /// yet support, and parsing remote SDP must retain rather than discard it.
    public var candidates: [RTCSDPCandidate]
    public var endOfCandidates: Bool

    public init(
        iceCredentials: ICECredentials? = nil,
        iceOptions: Set<String> = [],
        fingerprints: [RTCDTLSFingerprint] = [],
        setupRole: RTCDTLSSetupRole? = nil,
        tlsID: RTCDTLSTLSID? = nil,
        candidates: [RTCSDPCandidate] = [],
        endOfCandidates: Bool = false
    ) {
        self.iceCredentials = iceCredentials
        self.iceOptions = iceOptions
        self.fingerprints = fingerprints
        self.setupRole = setupRole
        self.tlsID = tlsID
        self.candidates = candidates
        self.endOfCandidates = endOfCandidates
    }

    public var supportsTrickleICE: Bool { iceOptions.contains("trickle") }

    public var hasCompleteICECredentials: Bool {
        guard let iceCredentials else { return false }
        return !iceCredentials.usernameFragment.isEmpty && !iceCredentials.password.isEmpty
    }
}

public struct RTCSDPCandidate: Sendable, Hashable {
    public var foundation: String
    public var component: UInt16
    public var transport: String
    public var priority: UInt32
    public var endpoint: ICEEndpoint
    public var type: String
    public var relatedEndpoint: ICEEndpoint?
    public var tcpType: String?
    public var generation: UInt32?
    public var networkCost: UInt16?
    public var extensions: [String]

    public init(
        foundation: String,
        component: UInt16,
        transport: String,
        priority: UInt32,
        endpoint: ICEEndpoint,
        type: String,
        relatedEndpoint: ICEEndpoint? = nil,
        tcpType: String? = nil,
        generation: UInt32? = nil,
        networkCost: UInt16? = nil,
        extensions: [String] = []
    ) {
        self.foundation = foundation
        self.component = component
        self.transport = transport.lowercased()
        self.priority = priority
        self.endpoint = endpoint
        self.type = type.lowercased()
        self.relatedEndpoint = relatedEndpoint
        self.tcpType = tcpType?.lowercased()
        self.generation = generation
        self.networkCost = networkCost
        self.extensions = extensions
    }

    public var iceCandidate: ICECandidate? {
        guard transport == "udp", let type = ICECandidateType(rawValue: type) else { return nil }
        return ICECandidate(
            foundation: foundation,
            component: component,
            priority: priority,
            endpoint: endpoint,
            type: type,
            relatedEndpoint: relatedEndpoint,
            tcpType: tcpType
        )
    }
}

public struct RTCDTLSFingerprint: Sendable, Hashable {
    public var algorithm: String
    /// Uppercase, colon-separated hexadecimal form from RFC 4572.
    public var value: String

    public init(algorithm: String = "sha-256", value: String) throws {
        let normalizedAlgorithm = algorithm.lowercased()
        guard
            normalizedAlgorithm == "sha-256" || normalizedAlgorithm == "sha-384"
                || normalizedAlgorithm == "sha-512"
        else {
            throw RTCSDPError.unsupportedFingerprintAlgorithm(algorithm)
        }
        guard Self.isValidFingerprint(value, algorithm: normalizedAlgorithm) else {
            throw RTCSDPError.invalidFingerprint(value)
        }
        self.algorithm = normalizedAlgorithm
        self.value = value.uppercased()
    }

    private static func isValidFingerprint(_ value: String, algorithm: String) -> Bool {
        let groups = value.split(separator: ":", omittingEmptySubsequences: false)
        let expectedByteCount: Int
        switch algorithm {
        case "sha-256": expectedByteCount = 32
        case "sha-384": expectedByteCount = 48
        case "sha-512": expectedByteCount = 64
        default: return false
        }
        guard groups.count == expectedByteCount, groups.allSatisfy({ $0.count == 2 }) else { return false }
        return groups.allSatisfy { group in
            group.allSatisfy { character in
                character.isASCII && character.isHexDigit
            }
        }
    }
}

public enum RTCDTLSSetupRole: String, Sendable, Hashable {
    case active
    case passive
    case actpass
    case holdconn
}

public enum RTCSDPMediaKind: Sendable, Hashable {
    case audio
    case video
    case application
    case unknown(String)

    public init(token: String) {
        switch token.lowercased() {
        case "audio": self = .audio
        case "video": self = .video
        case "application": self = .application
        default: self = .unknown(token)
        }
    }

    public var token: String {
        switch self {
        case .audio: "audio"
        case .video: "video"
        case .application: "application"
        case .unknown(let value): value
        }
    }
}

public enum RTCSDPDirection: String, Sendable, Hashable {
    case sendRecv = "sendrecv"
    case sendOnly = "sendonly"
    case recvOnly = "recvonly"
    case inactive
}

public struct RTCSDPMediaSection: Sendable, Hashable {
    public var kind: RTCSDPMediaKind
    public var port: UInt16
    public var portCount: UInt16?
    public var protocolName: String
    public var formats: [String]
    public var connection: RTCSDPConnection?
    public var mid: String?
    public var direction: RTCSDPDirection
    public var transport: RTCSDPTransportDescription
    public var rtcpMux: Bool
    public var rtcpReducedSize: Bool
    public var codecs: [RTCSDPCodec]
    public var extmaps: [RTCSDPExtMap]
    public var streamIDs: [RTCSDPStreamID]
    public var ssrcGroups: [RTCSDPSSRCGroup]
    public var ssrcAttributes: [RTCSDPSSRCAttribute]
    public var sctpPort: UInt16?
    public var maxMessageSize: UInt64?
    public var attributes: [RTCSDPAttribute]
    public var fields: [RTCSDPField]

    public init(
        kind: RTCSDPMediaKind,
        port: UInt16,
        portCount: UInt16? = nil,
        protocolName: String,
        formats: [String],
        connection: RTCSDPConnection? = nil,
        mid: String? = nil,
        direction: RTCSDPDirection = .sendRecv,
        transport: RTCSDPTransportDescription = .init(),
        rtcpMux: Bool = false,
        rtcpReducedSize: Bool = false,
        codecs: [RTCSDPCodec] = [],
        extmaps: [RTCSDPExtMap] = [],
        streamIDs: [RTCSDPStreamID] = [],
        ssrcGroups: [RTCSDPSSRCGroup] = [],
        ssrcAttributes: [RTCSDPSSRCAttribute] = [],
        sctpPort: UInt16? = nil,
        maxMessageSize: UInt64? = nil,
        attributes: [RTCSDPAttribute] = [],
        fields: [RTCSDPField] = []
    ) {
        self.kind = kind
        self.port = port
        self.portCount = portCount
        self.protocolName = protocolName
        self.formats = formats
        self.connection = connection
        self.mid = mid
        self.direction = direction
        self.transport = transport
        self.rtcpMux = rtcpMux
        self.rtcpReducedSize = rtcpReducedSize
        self.codecs = codecs
        self.extmaps = extmaps
        self.streamIDs = streamIDs
        self.ssrcGroups = ssrcGroups
        self.ssrcAttributes = ssrcAttributes
        self.sctpPort = sctpPort
        self.maxMessageSize = maxMessageSize
        self.attributes = attributes
        self.fields = fields
    }

    public var isRejected: Bool { port == 0 }
}

public struct RTCSDPCodec: Sendable, Hashable {
    public var payloadType: UInt8
    public var name: String
    public var clockRate: UInt32
    public var channels: UInt16?
    public var formatParameters: String?
    public var feedback: [RTCSDPFeedback]

    public init(
        payloadType: UInt8,
        name: String,
        clockRate: UInt32,
        channels: UInt16? = nil,
        formatParameters: String? = nil,
        feedback: [RTCSDPFeedback] = []
    ) {
        self.payloadType = payloadType
        self.name = name
        self.clockRate = clockRate
        self.channels = channels
        self.formatParameters = formatParameters
        self.feedback = feedback
    }

    public var formatParameterValues: [String: String] {
        guard let formatParameters else { return [:] }
        return formatParameters.split(separator: ";").reduce(into: [:]) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { return }
            result[name] =
                pair.count == 2
                ? pair[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
    }

    /// SDP's `sprop-parameter-sets` conveys the raw SPS then PPS NAL units.
    /// Keeping them decoded here lets a receiver configure its H.264 decoder
    /// before the first keyframe without depending on a JavaScript object.
    public var h264ParameterSets: [Data]? {
        guard name.caseInsensitiveCompare("H264") == .orderedSame,
            let value = formatParameterValues["sprop-parameter-sets"]
        else { return nil }
        let sets = value.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
        guard sets.count == value.split(separator: ",").count, sets.count >= 2 else { return nil }
        return sets
    }
}

public struct RTCSDPFeedback: Sendable, Hashable {
    public var type: String
    public var parameter: String?

    public init(type: String, parameter: String? = nil) {
        self.type = type
        self.parameter = parameter
    }
}

public struct RTCSDPExtMap: Sendable, Hashable {
    public var id: UInt8
    public var direction: RTCSDPDirection?
    public var uri: String
    public var attributes: String?

    public init(id: UInt8, direction: RTCSDPDirection? = nil, uri: String, attributes: String? = nil) {
        self.id = id
        self.direction = direction
        self.uri = uri
        self.attributes = attributes
    }
}

public struct RTCSDPStreamID: Sendable, Hashable {
    public var streamID: String
    public var trackID: String?

    public init(streamID: String, trackID: String? = nil) {
        self.streamID = streamID
        self.trackID = trackID
    }
}

public struct RTCSDPSSRCGroup: Sendable, Hashable {
    public var semantics: String
    public var ssrcs: [UInt32]

    public init(semantics: String, ssrcs: [UInt32]) {
        self.semantics = semantics
        self.ssrcs = ssrcs
    }
}

public struct RTCSDPSSRCAttribute: Sendable, Hashable {
    public var ssrc: UInt32
    public var attribute: RTCSDPAttribute

    public init(ssrc: UInt32, attribute: RTCSDPAttribute) {
        self.ssrc = ssrc
        self.attribute = attribute
    }
}

public enum RTCSDPError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidLine(Int)
    case missingRequiredLine(Character)
    case duplicateRequiredLine(Character)
    case invalidOrigin
    case invalidTiming
    case invalidMediaDescription
    case invalidAttribute(String)
    case invalidTLSID(String)
    case invalidFingerprint(String)
    case unsupportedFingerprintAlgorithm(String)
    case duplicateMID(String)
    case unknownBundleMID(String)
    case conflictingTransportCredentials
    case incompleteICECredentials
    case descriptionRequiresSDP(RTCSessionDescriptionType)
    case rollbackMustNotContainSDP

    public var description: String {
        switch self {
        case .invalidLine(let line): "Invalid SDP line at \(line)"
        case .missingRequiredLine(let kind): "Missing SDP \(kind)= line"
        case .duplicateRequiredLine(let kind): "Duplicate SDP \(kind)= line"
        case .invalidOrigin: "Invalid SDP origin"
        case .invalidTiming: "Invalid SDP timing"
        case .invalidMediaDescription: "Invalid SDP media description"
        case .invalidAttribute(let attribute): "Invalid SDP attribute \(attribute)"
        case .invalidTLSID(let value): "Invalid SDP tls-id \(value)"
        case .invalidFingerprint(let value): "Invalid SDP fingerprint \(value)"
        case .unsupportedFingerprintAlgorithm(let algorithm):
            "Unsupported SDP fingerprint algorithm \(algorithm)"
        case .duplicateMID(let mid): "Duplicate SDP MID \(mid)"
        case .unknownBundleMID(let mid): "Unknown BUNDLE MID \(mid)"
        case .conflictingTransportCredentials: "Conflicting ICE transport credentials"
        case .incompleteICECredentials: "Incomplete ICE transport credentials"
        case .descriptionRequiresSDP(let type): "\(type.rawValue) requires SDP"
        case .rollbackMustNotContainSDP: "rollback must not contain SDP"
        }
    }
}
