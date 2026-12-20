import Foundation

/// Transport and media facts owned by the peer connection, ready to be encoded
/// into a JSEP offer or answer. Certificate generation and ICE gathering are
/// deliberately outside this value type.
public struct RTCJSEPConfiguration: Sendable, Hashable {
    public var origin: RTCSDPOrigin
    public var iceCredentials: ICECredentials
    public var fingerprint: RTCDTLSFingerprint
    public var tlsID: RTCDTLSTLSID?
    public var candidates: [RTCSDPCandidate]
    public var endOfCandidates: Bool
    public var media: [RTCJSEPMedia]
    public var bundle: Bool
    public var trickleICE: Bool

    public init(
        origin: RTCSDPOrigin,
        iceCredentials: ICECredentials,
        fingerprint: RTCDTLSFingerprint,
        tlsID: RTCDTLSTLSID? = nil,
        candidates: [RTCSDPCandidate] = [],
        endOfCandidates: Bool = false,
        media: [RTCJSEPMedia],
        bundle: Bool = true,
        trickleICE: Bool = true
    ) {
        self.origin = origin
        self.iceCredentials = iceCredentials
        self.fingerprint = fingerprint
        self.tlsID = tlsID
        self.candidates = candidates
        self.endOfCandidates = endOfCandidates
        self.media = media
        self.bundle = bundle
        self.trickleICE = trickleICE
    }
}

public struct RTCJSEPMedia: Sendable, Hashable {
    public var kind: RTCSDPMediaKind
    public var mid: String
    public var direction: RTCSDPDirection
    public var codecs: [RTCSDPCodec]
    public var streamIDs: [RTCSDPStreamID]
    public var sctpPort: UInt16?
    public var maxMessageSize: UInt64?
    public var extmaps: [RTCSDPExtMap]
    public var rtcpMux: Bool
    public var rtcpReducedSize: Bool
    /// Stable sender SSRC allocated before this description is signaled.
    public var localSSRC: UInt32?
    /// RTCP CNAME associated with `localSSRC`.
    public var cname: String?

    public init(
        kind: RTCSDPMediaKind,
        mid: String,
        direction: RTCSDPDirection = .sendRecv,
        codecs: [RTCSDPCodec] = [],
        streamIDs: [RTCSDPStreamID] = [],
        sctpPort: UInt16? = nil,
        maxMessageSize: UInt64? = nil,
        extmaps: [RTCSDPExtMap] = [],
        rtcpMux: Bool = true,
        rtcpReducedSize: Bool = true,
        localSSRC: UInt32? = nil,
        cname: String? = nil
    ) {
        self.kind = kind
        self.mid = mid
        self.direction = direction
        self.codecs = codecs
        self.streamIDs = streamIDs
        self.sctpPort = sctpPort
        self.maxMessageSize = maxMessageSize
        self.extmaps = extmaps
        self.rtcpMux = rtcpMux
        self.rtcpReducedSize = rtcpReducedSize
        self.localSSRC = localSSRC
        self.cname = cname
    }

    public static func dataChannel(mid: String = "0", sctpPort: UInt16 = 5000) -> Self {
        .init(kind: .application, mid: mid, sctpPort: sctpPort, maxMessageSize: 0)
    }
}

public enum RTCJSEPError: Error, Sendable, Equatable {
    case duplicateMID(String)
    case remoteDescriptionMissingMID
    case incompatibleBundle
    case missingDataChannelPort
}

public enum RTCJSEPNegotiator {
    public static func makeOffer(configuration: RTCJSEPConfiguration) throws -> RTCSDPDocument {
        try ensureUniqueMIDs(configuration.media.map(\.mid))
        let sections = try configuration.media.map { media in
            if media.kind == .application, media.sctpPort == nil {
                throw RTCJSEPError.missingDataChannelPort
            }
            return makeMediaSection(media, configuration: configuration, setupRole: .actpass)
        }
        return RTCSDPDocument(
            origin: configuration.origin,
            groups: configuration.bundle && !configuration.media.isEmpty
                ? [.init(semantics: "BUNDLE", identificationTags: configuration.media.map(\.mid))] : [],
            msidSemantic: .init(),
            media: sections
        )
    }

    public static func makeAnswer(
        to offer: RTCSDPDocument,
        configuration: RTCJSEPConfiguration
    ) throws -> RTCSDPDocument {
        try ensureUniqueMIDs(configuration.media.map(\.mid))
        let bundled = offer.bundledMediaIDs
        if !bundled.isEmpty, !configuration.bundle { throw RTCJSEPError.incompatibleBundle }

        var sections: [RTCSDPMediaSection] = []
        for offered in offer.media {
            guard let mid = offered.mid else { throw RTCJSEPError.remoteDescriptionMissingMID }
            let local =
                configuration.media.first(where: { $0.mid == mid && $0.kind == offered.kind })
                ?? configuration.media.first(where: {
                    $0.kind == offered.kind && !sections.compactMap(\.mid).contains($0.mid)
                })
            guard let local else {
                sections.append(rejectedAnswer(to: offered, mid: mid, configuration: configuration))
                continue
            }
            sections.append(
                try makeAnswerSection(
                    to: offered,
                    in: offer,
                    local: local,
                    mid: mid,
                    configuration: configuration
                )
            )
        }
        let answerMIDs = sections.compactMap(\.mid)
        return RTCSDPDocument(
            origin: configuration.origin,
            groups: configuration.bundle && !answerMIDs.isEmpty
                ? [.init(semantics: "BUNDLE", identificationTags: answerMIDs)] : [],
            msidSemantic: .init(),
            media: sections
        )
    }

    private static func makeMediaSection(
        _ media: RTCJSEPMedia,
        configuration: RTCJSEPConfiguration,
        setupRole: RTCDTLSSetupRole
    ) -> RTCSDPMediaSection {
        let isDataChannel = media.kind == .application
        let formats = isDataChannel ? ["webrtc-datachannel"] : media.codecs.map { String($0.payloadType) }
        return RTCSDPMediaSection(
            kind: media.kind,
            port: 9,
            protocolName: isDataChannel ? "UDP/DTLS/SCTP" : "UDP/TLS/RTP/SAVPF",
            formats: formats,
            connection: .init(networkType: "IN", addressType: "IP4", address: "0.0.0.0"),
            mid: media.mid,
            direction: media.direction,
            transport: transport(configuration, setupRole: setupRole),
            rtcpMux: !isDataChannel && media.rtcpMux,
            rtcpReducedSize: !isDataChannel && media.rtcpReducedSize,
            codecs: media.codecs,
            extmaps: media.extmaps,
            streamIDs: media.streamIDs,
            ssrcAttributes: ssrcAttributes(for: media),
            sctpPort: media.sctpPort,
            maxMessageSize: media.maxMessageSize
        )
    }

    private static func makeAnswerSection(
        to offered: RTCSDPMediaSection,
        in offer: RTCSDPDocument,
        local: RTCJSEPMedia,
        mid: String,
        configuration: RTCJSEPConfiguration
    ) throws -> RTCSDPMediaSection {
        let isDataChannel = offered.kind == .application
        let offeredTransport = try RTCSDP.effectiveTransport(for: offered, in: offer)
        let remoteSetup = offeredTransport.setupRole
        let answerSetup: RTCDTLSSetupRole = remoteSetup == .active ? .passive : .active
        if isDataChannel, offered.sctpPort == nil || local.sctpPort == nil {
            throw RTCJSEPError.missingDataChannelPort
        }
        let codecs = isDataChannel ? [] : negotiatedCodecs(offered: offered.codecs, local: local.codecs)
        if !isDataChannel, codecs.isEmpty {
            return rejectedAnswer(to: offered, mid: mid, configuration: configuration)
        }
        let formats = isDataChannel ? ["webrtc-datachannel"] : codecs.map { String($0.payloadType) }
        return RTCSDPMediaSection(
            kind: offered.kind,
            port: 9,
            protocolName: offered.protocolName,
            formats: formats,
            connection: .init(networkType: "IN", addressType: "IP4", address: "0.0.0.0"),
            mid: mid,
            direction: answerDirection(for: offered.direction, local: local.direction),
            transport: transport(
                configuration,
                setupRole: answerSetup,
                includeTLSID: offeredTransport.tlsID != nil
            ),
            rtcpMux: !isDataChannel && offered.rtcpMux && local.rtcpMux,
            rtcpReducedSize: !isDataChannel && offered.rtcpReducedSize && local.rtcpReducedSize,
            codecs: codecs,
            extmaps: negotiatedExtMaps(offered: offered.extmaps, local: local.extmaps),
            streamIDs: local.streamIDs,
            ssrcAttributes: ssrcAttributes(for: local),
            sctpPort: isDataChannel ? local.sctpPort : nil,
            maxMessageSize: isDataChannel ? local.maxMessageSize : nil
        )
    }

    private static func ssrcAttributes(for media: RTCJSEPMedia) -> [RTCSDPSSRCAttribute] {
        guard let ssrc = media.localSSRC else { return [] }
        var attributes: [RTCSDPSSRCAttribute] = []
        if let cname = media.cname, !cname.isEmpty {
            attributes.append(.init(ssrc: ssrc, attribute: .init(name: "cname", value: cname)))
        }
        for stream in media.streamIDs {
            let value = stream.trackID.map { "\(stream.streamID) \($0)" } ?? stream.streamID
            attributes.append(.init(ssrc: ssrc, attribute: .init(name: "msid", value: value)))
        }
        return attributes
    }

    private static func rejectedAnswer(
        to offered: RTCSDPMediaSection,
        mid: String,
        configuration: RTCJSEPConfiguration
    ) -> RTCSDPMediaSection {
        RTCSDPMediaSection(
            kind: offered.kind,
            port: 0,
            protocolName: offered.protocolName,
            formats: offered.formats,
            connection: .init(networkType: "IN", addressType: "IP4", address: "0.0.0.0"),
            mid: mid,
            direction: .inactive,
            transport: transport(configuration, setupRole: .active)
        )
    }

    private static func transport(
        _ configuration: RTCJSEPConfiguration,
        setupRole: RTCDTLSSetupRole,
        includeTLSID: Bool = true
    ) -> RTCSDPTransportDescription {
        .init(
            iceCredentials: configuration.iceCredentials,
            iceOptions: configuration.trickleICE ? ["trickle"] : [],
            fingerprints: [configuration.fingerprint],
            setupRole: setupRole,
            tlsID: includeTLSID ? configuration.tlsID : nil,
            candidates: configuration.candidates,
            endOfCandidates: configuration.endOfCandidates
        )
    }

    private static func negotiatedCodecs(offered: [RTCSDPCodec], local: [RTCSDPCodec]) -> [RTCSDPCodec] {
        offered.compactMap { remote in
            guard let own = local.first(where: { codecMatches(remote: remote, local: $0) }) else {
                return nil
            }
            return RTCSDPCodec(
                payloadType: remote.payloadType,
                name: remote.name,
                clockRate: remote.clockRate,
                channels: remote.channels,
                formatParameters: negotiateFormatParameters(
                    remote: remote.formatParameters,
                    local: own.formatParameters
                ),
                feedback: remote.feedback.filter { own.feedback.contains($0) }
            )
        }
    }

    private static func codecMatches(remote: RTCSDPCodec, local: RTCSDPCodec) -> Bool {
        guard
            remote.name.caseInsensitiveCompare(local.name) == .orderedSame
                && remote.clockRate == local.clockRate
                && remote.channels == local.channels
        else { return false }
        guard remote.name.caseInsensitiveCompare("H264") == .orderedSame else { return true }
        let remoteParameters = remote.formatParameterValues
        let localParameters = local.formatParameterValues
        let remoteMode = remoteParameters["packetization-mode"] ?? "0"
        let localMode = localParameters["packetization-mode"] ?? "0"
        guard remoteMode == localMode else { return false }
        guard let remoteProfile = remoteParameters["profile-level-id"],
            let localProfile = localParameters["profile-level-id"]
        else { return true }
        // The profile and constraint bits must agree. Level negotiation is
        // codec-specific and may use level-asymmetry-allowed.
        return remoteProfile.count == 6 && localProfile.count == 6
            && String(remoteProfile.prefix(4)).caseInsensitiveCompare(String(localProfile.prefix(4)))
                == .orderedSame
    }

    private static func negotiateFormatParameters(remote: String?, local: String?) -> String? {
        guard let remote else { return local }
        guard let local else { return remote }
        // RFC-specific compatibility rules belong to codecs. Preserve the
        // offered parameters until a codec capability says otherwise.
        return remote == local ? remote : remote
    }

    private static func negotiatedExtMaps(offered: [RTCSDPExtMap], local: [RTCSDPExtMap]) -> [RTCSDPExtMap] {
        offered.filter { remote in
            local.contains {
                $0.uri == remote.uri
                    && ($0.direction == nil || remote.direction == nil || $0.direction == remote.direction)
            }
        }
    }

    private static func answerDirection(for offered: RTCSDPDirection, local: RTCSDPDirection)
        -> RTCSDPDirection
    {
        let canSend = local == .sendRecv || local == .sendOnly
        let canReceive = local == .sendRecv || local == .recvOnly
        switch offered {
        case .sendRecv:
            if canSend && canReceive { return .sendRecv }
            if canSend { return .sendOnly }
            if canReceive { return .recvOnly }
        case .sendOnly:
            if canReceive { return .recvOnly }
        case .recvOnly:
            if canSend { return .sendOnly }
        case .inactive:
            break
        }
        return .inactive
    }

    private static func ensureUniqueMIDs(_ mids: [String]) throws {
        var found = Set<String>()
        for mid in mids where !found.insert(mid).inserted { throw RTCJSEPError.duplicateMID(mid) }
    }
}
