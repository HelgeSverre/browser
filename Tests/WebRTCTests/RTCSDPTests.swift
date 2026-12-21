import Foundation
import Testing

@testable import WebRTC

@Suite("WebRTC SDP")
struct RTCSDPTests {
    private static let sha256Fingerprint = Array(repeating: "AA", count: 32).joined(separator: ":")

    @Test func parsesAndSerializesBundledDataAndMedia() throws {
        let fingerprint = Self.sha256Fingerprint
        let source = """
            v=0\r
            o=- 11 2 IN IP4 127.0.0.1\r
            s=-\r
            t=0 0\r
            a=group:BUNDLE 0 1\r
            a=msid-semantic: WMS *\r
            m=audio 9 UDP/TLS/RTP/SAVPF 111 0\r
            c=IN IP4 0.0.0.0\r
            a=mid:0\r
            a=sendrecv\r
            a=ice-ufrag:local\r
            a=ice-pwd:longersecret0123456789AB\r
            a=ice-options:trickle renomination\r
            a=fingerprint:sha-256 \(fingerprint)\r
            a=setup:actpass\r
            a=rtcp-mux\r
            a=rtpmap:0 PCMU/8000\r
            a=rtpmap:111 opus/48000/2\r
            a=fmtp:111 minptime=10;useinbandfec=1\r
            a=rtcp-fb:111 transport-cc\r
            a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid\r
            a=msid:stream track\r
            a=ssrc:1234 cname:sender\r
            m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
            c=IN IP4 0.0.0.0\r
            a=mid:1\r
            a=ice-ufrag:local\r
            a=ice-pwd:longersecret0123456789AB\r
            a=fingerprint:sha-256 \(fingerprint)\r
            a=setup:actpass\r
            a=sctp-port:5000\r
            a=max-message-size:262144\r
            a=candidate:1 1 UDP 2130706431 192.0.2.7 5000 typ host generation 0\r
            a=end-of-candidates\r
            """
        let document = try RTCSDP.parse(source)
        #expect(document.bundledMediaIDs == ["0", "1"])
        #expect(document.media.count == 2)
        #expect(document.media[0].connection?.address == "0.0.0.0")
        #expect(document.media[0].codecs.map(\.name) == ["opus", "PCMU"])
        #expect(document.media[0].codecs[0].feedback == [.init(type: "transport-cc")])
        #expect(document.media[1].sctpPort == 5000)
        #expect(document.media[1].transport.candidates[0].endpoint.port == 5000)
        #expect(document.media[1].transport.endOfCandidates)
        let reparsed = try RTCSDP.parse(try RTCSDP.serialize(document))
        #expect(reparsed == document)
    }

    @Test func preservesCandidateTransportsOutsideLocalICECapabilities() throws {
        let fingerprint = Self.sha256Fingerprint
        let source = """
            v=0\r
            o=- 1 1 IN IP4 127.0.0.1\r
            s=-\r
            t=0 0\r
            m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
            a=mid:data\r
            a=ice-ufrag:aaaa\r
            a=ice-pwd:bbbbbbbbbbbbbbbbbbbbbb\r
            a=fingerprint:sha-256 \(fingerprint)\r
            a=setup:actpass\r
            a=sctp-port:5000\r
            a=candidate:2 1 TCP 1518280447 2001:db8::1 9 typ host tcptype passive\r
            """
        let candidate = try RTCSDP.parse(source).media[0].transport.candidates[0]
        #expect(candidate.transport == "tcp")
        #expect(candidate.iceCandidate == nil)
        #expect(candidate.tcpType == "passive")
    }

    @Test func acceptsLegacySCTPMapForAnApplicationSection() throws {
        let fingerprint = Self.sha256Fingerprint
        let document = try RTCSDP.parse(
            "v=0\r\n" + "o=- 1 1 IN IP4 127.0.0.1\r\n" + "s=-\r\n" + "t=0 0\r\n"
                + "m=application 9 DTLS/SCTP 5000\r\n" + "a=mid:data\r\n" + "a=ice-ufrag:legacy\r\n"
                + "a=ice-pwd:legacypassword0123456789AB\r\n" + "a=fingerprint:sha-256 \(fingerprint)\r\n"
                + "a=sctpmap:5000 webrtc-datachannel 1024\r\n"
        )
        #expect(document.media[0].sctpPort == 5000)
    }

    @Test func offerWithoutMediaDoesNotCreateAnEmptyBundleGroup() throws {
        let fingerprint = try RTCDTLSFingerprint(value: Self.sha256Fingerprint)
        let offer = try RTCJSEPNegotiator.makeOffer(
            configuration: .init(
                origin: .init(sessionID: 1, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "local", password: "localpassword0123456789AB"),
                fingerprint: fingerprint,
                media: []
            )
        )

        #expect(offer.groups.isEmpty)
        #expect(try RTCSDP.parse(RTCSDP.serialize(offer)) == offer)
    }

    @Test func signalsStableLocalSSRCInOffersAndAnswers() throws {
        let fingerprint = try RTCDTLSFingerprint(value: Self.sha256Fingerprint)
        let tlsID = try RTCDTLSTLSID(value: "local_transport_id_0001")
        let media = RTCJSEPMedia(
            kind: .audio,
            mid: "audio",
            codecs: [.init(payloadType: 111, name: "opus", clockRate: 48_000, channels: 2)],
            streamIDs: [.init(streamID: "stream", trackID: "track")],
            localSSRC: 4_294,
            cname: "peer-cname"
        )
        let configuration = RTCJSEPConfiguration(
            origin: .init(sessionID: 1, sessionVersion: 1),
            iceCredentials: .init(usernameFragment: "local", password: "localpassword0123456789AB"),
            fingerprint: fingerprint,
            tlsID: tlsID,
            media: [media]
        )

        let offer = try RTCJSEPNegotiator.makeOffer(configuration: configuration)
        #expect(
            offer.media[0].ssrcAttributes.contains(
                .init(ssrc: 4_294, attribute: .init(name: "cname", value: "peer-cname"))
            )
        )
        #expect(
            offer.media[0].ssrcAttributes.contains(
                .init(ssrc: 4_294, attribute: .init(name: "msid", value: "stream track"))
            )
        )
        #expect(offer.media[0].transport.tlsID == tlsID)

        let answer = try RTCJSEPNegotiator.makeAnswer(to: offer, configuration: configuration)
        #expect(answer.media[0].ssrcAttributes == offer.media[0].ssrcAttributes)
        #expect(answer.media[0].transport.tlsID == tlsID)
    }

    @Test func negotiatesAnswerWithOfferedPayloadTypesAndDirections() throws {
        let fingerprint = try RTCDTLSFingerprint(value: Self.sha256Fingerprint)
        let local = RTCJSEPConfiguration(
            origin: .init(sessionID: 12, sessionVersion: 1),
            iceCredentials: .init(usernameFragment: "answer", password: "answerpassword0123456789"),
            fingerprint: fingerprint,
            media: [
                .init(
                    kind: .audio,
                    mid: "audio",
                    direction: .recvOnly,
                    codecs: [.init(payloadType: 109, name: "opus", clockRate: 48_000, channels: 2)]
                ),
                .dataChannel(mid: "data"),
            ]
        )
        let offered = try RTCSDP.parse(
            """
            v=0\r
            o=- 7 3 IN IP4 127.0.0.1\r
            s=-\r
            t=0 0\r
            a=group:BUNDLE audio data\r
            m=audio 9 UDP/TLS/RTP/SAVPF 111\r
            a=mid:audio\r
            a=sendonly\r
            a=ice-ufrag:offer\r
            a=ice-pwd:offerpassword0123456789AB\r
            a=fingerprint:sha-256 \(Self.sha256Fingerprint)\r
            a=setup:actpass\r
            a=rtcp-mux\r
            a=rtpmap:111 opus/48000/2\r
            m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
            a=mid:data\r
            a=ice-ufrag:offer\r
            a=ice-pwd:offerpassword0123456789AB\r
            a=fingerprint:sha-256 \(Self.sha256Fingerprint)\r
            a=setup:actpass\r
            a=sctp-port:5000\r
            """
        )
        let answer = try RTCJSEPNegotiator.makeAnswer(to: offered, configuration: local)
        #expect(answer.media[0].direction == .recvOnly)
        #expect(answer.media[0].codecs.map(\.payloadType) == [111])
        #expect(answer.media[0].transport.setupRole == .active)
        #expect(answer.media[1].sctpPort == 5000)
    }

    @Test func negotiatesVideoCodecsIndependentlyForSendingAndReceiving() throws {
        let fingerprint = try RTCDTLSFingerprint(value: Self.sha256Fingerprint)
        let h264 = RTCSDPCodec(
            payloadType: 96,
            name: "H264",
            clockRate: 90_000,
            formatParameters: "packetization-mode=1;profile-level-id=42e01f",
            feedback: [.init(type: "nack"), .init(type: "nack", parameter: "pli")]
        )
        let vp8 = RTCSDPCodec(
            payloadType: 97,
            name: "VP8",
            clockRate: 90_000,
            feedback: [.init(type: "nack"), .init(type: "nack", parameter: "pli")]
        )
        let local = RTCJSEPConfiguration(
            origin: .init(sessionID: 1, sessionVersion: 1),
            iceCredentials: .init(usernameFragment: "local", password: "localpassword0123456789AB"),
            fingerprint: fingerprint,
            media: [
                .init(
                    kind: .video,
                    mid: "video",
                    codecs: [h264, vp8],
                    sendCodecs: [h264],
                    receiveCodecs: [h264, vp8]
                )
            ]
        )
        let offered = try RTCJSEPNegotiator.makeOffer(
            configuration: .init(
                origin: .init(sessionID: 2, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "remote", password: "remotepassword0123456789A"),
                fingerprint: fingerprint,
                media: [.init(kind: .video, mid: "video", codecs: [h264, vp8])]
            )
        )

        let answer = try RTCJSEPNegotiator.makeAnswer(to: offered, configuration: local)
        #expect(answer.media[0].direction == .sendRecv)
        #expect(answer.media[0].codecs.map(\.name) == ["H264", "VP8"])
        #expect(
            answer.media[0].codecs.allSatisfy {
                $0.feedback == [.init(type: "nack"), .init(type: "nack", parameter: "pli")]
            }
        )

        var reducedAnswer = answer.media[0]
        reducedAnswer.codecs = [vp8]
        let offerer = RTCJSEPNegotiator.rtpCodecs(
            local: offered.media[0],
            remote: reducedAnswer,
            localIsAnswer: false
        )
        #expect(offerer.negotiated.map(\.payloadType) == [97])
        #expect(offerer.payloads.map(\.payloadType) == [97, 96])
        #expect(offerer.payloads.last?.supportsPictureLossIndication == false)

        let answerer = RTCJSEPNegotiator.rtpCodecs(
            local: reducedAnswer,
            remote: offered.media[0],
            localIsAnswer: true
        )
        #expect(answerer.payloads == answerer.negotiated)
        #expect(answerer.payloads.map(\.payloadType) == [97])

        let receiveOnlyOffer = try RTCJSEPNegotiator.makeOffer(
            configuration: .init(
                origin: .init(sessionID: 3, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "remote", password: "remotepassword0123456789A"),
                fingerprint: fingerprint,
                media: [.init(kind: .video, mid: "video", codecs: [vp8])]
            )
        )
        let receiveOnlyAnswer = try RTCJSEPNegotiator.makeAnswer(to: receiveOnlyOffer, configuration: local)
        #expect(receiveOnlyAnswer.media[0].direction == .recvOnly)
        #expect(receiveOnlyAnswer.media[0].codecs.map(\.name) == ["VP8"])

        let inactiveOffer = try RTCJSEPNegotiator.makeOffer(
            configuration: .init(
                origin: .init(sessionID: 4, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "remote", password: "remotepassword0123456789A"),
                fingerprint: fingerprint,
                media: [.init(kind: .video, mid: "video", direction: .inactive, codecs: [h264])]
            )
        )
        #expect(inactiveOffer.media[0].direction == .inactive)
        #expect(inactiveOffer.media[0].formats == ["96"])
        let inactiveAnswer = try RTCJSEPNegotiator.makeAnswer(to: inactiveOffer, configuration: local)
        #expect(inactiveAnswer.media[0].direction == .inactive)
        #expect(inactiveAnswer.media[0].formats == ["96"])

        let inactiveWithoutCodecs = try RTCJSEPNegotiator.makeAnswer(
            to: inactiveOffer,
            configuration: .init(
                origin: .init(sessionID: 5, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "local", password: "localpassword0123456789AB"),
                fingerprint: fingerprint,
                media: [.init(kind: .video, mid: "video", direction: .inactive)]
            )
        )
        #expect(!inactiveWithoutCodecs.media[0].isRejected)
        #expect(inactiveWithoutCodecs.media[0].formats == ["96"])
    }

    @Test func retainsH264ParametersForTheDecoder() {
        let codec = RTCSDPCodec(
            payloadType: 102,
            name: "H264",
            clockRate: 90_000,
            formatParameters:
                "packetization-mode=1;profile-level-id=42e01f;sprop-parameter-sets=Z0LgH9oCgPaEAAAAwAQAAAMA8DxgyAA=,aM48gA=="
        )
        #expect(codec.formatParameterValues["packetization-mode"] == "1")
        #expect(codec.h264ParameterSets?.count == 2)
        #expect(codec.h264ParameterSets?[0].first == 0x67)
        #expect(codec.h264ParameterSets?[1].first == 0x68)
    }

    @Test func retainsTLSIDsAcrossTransportInheritanceAndSerialization() throws {
        let fingerprint = Self.sha256Fingerprint
        let sessionTLSID = "session_transport_id_01"
        let mediaTLSID = "media_transport_id_0001"
        let source = """
            v=0\r
            o=- 1 1 IN IP4 127.0.0.1\r
            s=-\r
            t=0 0\r
            a=ice-ufrag:local\r
            a=ice-pwd:localpassword0123456789AB\r
            a=fingerprint:sha-256 \(fingerprint)\r
            a=setup:actpass\r
            a=tls-id:\(sessionTLSID)\r
            m=audio 9 UDP/TLS/RTP/SAVPF 111\r
            a=mid:audio\r
            a=rtpmap:111 opus/48000/2\r
            m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
            a=mid:data\r
            a=tls-id:\(mediaTLSID)\r
            a=sctp-port:5000\r
            """

        let document = try RTCSDP.parse(source)
        #expect(document.transport.tlsID?.value == sessionTLSID)
        #expect(
            try RTCSDP.effectiveTransport(for: document.media[0], in: document).tlsID?.value == sessionTLSID
        )
        #expect(
            try RTCSDP.effectiveTransport(for: document.media[1], in: document).tlsID?.value == mediaTLSID
        )
        #expect(try RTCSDP.parse(RTCSDP.serialize(document)) == document)
    }

    @Test func rejectsTLSIDsOutsideTheRFC8842Grammar() {
        #expect(throws: RTCSDPError.invalidTLSID("short")) {
            _ = try RTCDTLSTLSID(value: "short")
        }
        #expect(throws: RTCSDPError.invalidTLSID("valid-length-but.invalid")) {
            _ = try RTCDTLSTLSID(value: "valid-length-but.invalid")
        }
    }

    @Test func usesTLSIDsWhenBothPeersProvideThem() throws {
        let localTLSID = try RTCDTLSTLSID(value: "local_transport_id_0001")
        let remoteTLSID = try RTCDTLSTLSID(value: "remote_transport_id_001")
        let local = RTCSDPTransportDescription(tlsID: localTLSID)
        let remote = RTCSDPTransportDescription(tlsID: remoteTLSID)

        #expect(
            RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: localTLSID,
                activeRemoteTLSID: remoteTLSID,
                localTransport: local,
                remoteTransport: remote
            )
        )
        #expect(
            RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: nil,
                activeRemoteTLSID: nil,
                localTransport: .init(),
                remoteTransport: .init()
            )
        )
        #expect(
            RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: localTLSID,
                activeRemoteTLSID: remoteTLSID,
                localTransport: .init(),
                remoteTransport: remote
            )
        )
        #expect(
            RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: localTLSID,
                activeRemoteTLSID: nil,
                localTransport: local,
                remoteTransport: .init()
            )
        )
        #expect(
            !RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: localTLSID,
                activeRemoteTLSID: remoteTLSID,
                localTransport: .init(tlsID: try RTCDTLSTLSID(value: "changed_local_tls_id_01")),
                remoteTransport: remote
            )
        )
        #expect(
            !RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: localTLSID,
                activeRemoteTLSID: remoteTLSID,
                localTransport: local,
                remoteTransport: .init(tlsID: try RTCDTLSTLSID(value: "changed_remote_tls_id1"))
            )
        )
    }

    @Test func answerDoesNotInsertTLSIDWhenOfferOmitsIt() throws {
        let fingerprint = try RTCDTLSFingerprint(value: Self.sha256Fingerprint)
        let media: [RTCJSEPMedia] = [.dataChannel(mid: "data")]
        let offer = try RTCJSEPNegotiator.makeOffer(
            configuration: .init(
                origin: .init(sessionID: 1, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "offer", password: "offerpassword0123456789AB"),
                fingerprint: fingerprint,
                media: media
            )
        )
        let answer = try RTCJSEPNegotiator.makeAnswer(
            to: offer,
            configuration: .init(
                origin: .init(sessionID: 2, sessionVersion: 1),
                iceCredentials: .init(usernameFragment: "answer", password: "answerpassword0123456789"),
                fingerprint: fingerprint,
                tlsID: try RTCDTLSTLSID(value: "answer_transport_id_001"),
                media: media
            )
        )
        #expect(answer.media[0].transport.tlsID == nil)
    }

    @Test func rejectsMalformedSessionDescription() {
        #expect(throws: RTCSDPError.invalidOrigin) {
            _ = try RTCSDP.parse("v=0\r\no=- bad\r\ns=-\r\nt=0 0\r\n")
        }
        #expect(throws: RTCSDPError.unknownBundleMID("absent")) {
            _ = try RTCSDP.parse("v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\r\na=group:BUNDLE absent\r\n")
        }
    }
}
