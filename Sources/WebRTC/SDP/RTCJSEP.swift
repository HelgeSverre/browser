import Foundation

extension RTCSDPDirection {
    public var canSend: Bool { self == .sendRecv || self == .sendOnly }
    public var canReceive: Bool { self == .sendRecv || self == .recvOnly }
}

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
    /// Codecs this endpoint can encode. If omitted, `codecs` applies in both
    /// directions for compatibility with callers that have symmetric codec
    /// support.
    public var sendCodecs: [RTCSDPCodec]?
    /// Codecs this endpoint can decode. If omitted, `codecs` applies in both
    /// directions for compatibility with callers that have symmetric codec
    /// support.
    public var receiveCodecs: [RTCSDPCodec]?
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
        sendCodecs: [RTCSDPCodec]? = nil,
        receiveCodecs: [RTCSDPCodec]? = nil,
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
        self.sendCodecs = sendCodecs
        self.receiveCodecs = receiveCodecs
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

    fileprivate var supportedSendCodecs: [RTCSDPCodec] { sendCodecs ?? codecs }
    fileprivate var supportedReceiveCodecs: [RTCSDPCodec] { receiveCodecs ?? codecs }

    fileprivate func codecs(for direction: RTCSDPDirection) -> [RTCSDPCodec] {
        switch direction {
        case .sendOnly: return supportedSendCodecs
        case .recvOnly: return supportedReceiveCodecs
        case .sendRecv, .inactive:
            // Even an inactive RTP m-line needs a format list. Keep receive
            // preferences first, with a single entry per payload type.
            var seen = Set<UInt8>()
            return (supportedReceiveCodecs + supportedSendCodecs).filter {
                seen.insert($0.payloadType).inserted
            }
        }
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
        let direction =
            isDataChannel
            ? media.direction
            : constrainedDirection(
                media.direction,
                canSend: !media.supportedSendCodecs.isEmpty,
                canReceive: !media.supportedReceiveCodecs.isEmpty
            )
        let codecs = isDataChannel ? [] : media.codecs(for: direction)
        let formats = isDataChannel ? ["webrtc-datachannel"] : codecs.map { String($0.payloadType) }
        return RTCSDPMediaSection(
            kind: media.kind,
            port: 9,
            protocolName: isDataChannel ? "UDP/DTLS/SCTP" : "UDP/TLS/RTP/SAVPF",
            formats: formats,
            connection: .init(networkType: "IN", addressType: "IP4", address: "0.0.0.0"),
            mid: media.mid,
            direction: direction,
            transport: transport(configuration, setupRole: setupRole),
            rtcpMux: !isDataChannel && media.rtcpMux,
            rtcpReducedSize: !isDataChannel && media.rtcpReducedSize,
            codecs: codecs,
            extmaps: media.extmaps,
            streamIDs: direction.canSend ? media.streamIDs : [],
            ssrcAttributes: direction.canSend ? ssrcAttributes(for: media) : [],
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
        let direction: RTCSDPDirection
        let codecs: [RTCSDPCodec]
        if isDataChannel {
            direction = local.direction
            codecs = []
        } else {
            let receive = negotiatedCodecs(offered: offered.codecs, local: local.supportedReceiveCodecs)
            let send = negotiatedCodecs(offered: offered.codecs, local: local.supportedSendCodecs)
            direction = constrainedDirection(
                local.direction,
                canSend: offered.direction.canReceive && !send.isEmpty,
                canReceive: offered.direction.canSend && !receive.isEmpty
            )
            switch direction {
            case .sendOnly: codecs = send
            case .recvOnly: codecs = receive
            case .sendRecv, .inactive:
                codecs = negotiatedCodecs(offered: offered.codecs, local: local.codecs(for: direction))
            }
        }
        if !isDataChannel, codecs.isEmpty, offered.direction != .inactive {
            return rejectedAnswer(to: offered, mid: mid, configuration: configuration)
        }
        let formats: [String]
        if isDataChannel {
            formats = ["webrtc-datachannel"]
        } else if codecs.isEmpty, offered.direction == .inactive {
            formats = offered.formats
        } else {
            formats = codecs.map { String($0.payloadType) }
        }
        return RTCSDPMediaSection(
            kind: offered.kind,
            port: 9,
            protocolName: offered.protocolName,
            formats: formats,
            connection: .init(networkType: "IN", addressType: "IP4", address: "0.0.0.0"),
            mid: mid,
            direction: direction,
            transport: transport(
                configuration,
                setupRole: answerSetup,
                includeTLSID: offeredTransport.tlsID != nil
            ),
            rtcpMux: !isDataChannel && offered.rtcpMux && local.rtcpMux,
            rtcpReducedSize: !isDataChannel && offered.rtcpReducedSize && local.rtcpReducedSize,
            codecs: codecs,
            extmaps: negotiatedExtMaps(offered: offered.extmaps, local: local.extmaps),
            streamIDs: direction.canSend ? local.streamIDs : [],
            ssrcAttributes: direction.canSend ? ssrcAttributes(for: local) : [],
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

    /// The answer selects what we can send. The local description also
    /// establishes the payload types we can decode (RFC 9429, section 5.10).
    package static func rtpCodecs(
        local: RTCSDPMediaSection,
        remote: RTCSDPMediaSection,
        localIsAnswer: Bool
    ) -> (negotiated: [RTPCodec], payloads: [RTPCodec]) {
        let answer = localIsAnswer ? local : remote
        let offer = localIsAnswer ? remote : local
        let pli = RTCSDPFeedback(type: "nack", parameter: "pli")
        func format(_ codec: RTCSDPCodec, supportsPLI: Bool) -> RTPCodec {
            RTPCodec(
                mimeType: "\(local.kind.token)/\(codec.name)",
                clockRate: codec.clockRate,
                channels: codec.channels ?? (local.kind == .audio ? 1 : nil),
                payloadType: codec.payloadType,
                formatParameters: codec.formatParameterValues,
                supportsPictureLossIndication: supportsPLI
            )
        }
        let negotiated = answer.codecs.compactMap { codec -> RTPCodec? in
            guard
                let offered = offer.codecs.first(where: {
                    $0.payloadType == codec.payloadType
                        && $0.name.caseInsensitiveCompare(codec.name) == .orderedSame
                        && $0.clockRate == codec.clockRate
                        && ($0.channels ?? 1) == (codec.channels ?? 1)
                })
            else { return nil }
            return format(codec, supportsPLI: codec.feedback.contains(pli) && offered.feedback.contains(pli))
        }
        guard !localIsAnswer, local.direction.canReceive, remote.direction.canSend else {
            return (negotiated, negotiated)
        }
        let supported = RTPCodec.supported(for: local.kind)
        var payloads = negotiated
        for codec in local.codecs
        where !answer.codecs.contains(where: { $0.payloadType == codec.payloadType }) {
            let incoming = format(codec, supportsPLI: false)
            if supported.contains(where: {
                $0.mimeType == incoming.mimeType && $0.clockRate == incoming.clockRate
                    && $0.channels == incoming.channels
            }) {
                payloads.append(incoming)
            }
        }
        return (negotiated, payloads)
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

    private static func constrainedDirection(
        _ direction: RTCSDPDirection,
        canSend: Bool,
        canReceive: Bool
    ) -> RTCSDPDirection {
        let sends = direction.canSend && canSend
        let receives = direction.canReceive && canReceive
        return switch (sends, receives) {
        case (true, true): .sendRecv
        case (true, false): .sendOnly
        case (false, true): .recvOnly
        case (false, false): .inactive
        }
    }

    private static func ensureUniqueMIDs(_ mids: [String]) throws {
        var found = Set<String>()
        for mid in mids where !found.insert(mid).inserted { throw RTCJSEPError.duplicateMID(mid) }
    }
}
