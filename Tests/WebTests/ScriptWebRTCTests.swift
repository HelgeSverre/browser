import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("WebRTC interfaces")
struct ScriptWebRTCTests {
    /// A bare JavaScript realm still needs the same realm-local Blob and
    /// transport event bridge that `ScriptBridge` installs for a document.
    private func installWebRTC(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers
    ) -> ScriptRTCConnections {
        let streams = ScriptStreams.install(in: context)
        let blobs = ScriptBlob.install(in: context, streams: streams)
        let connections = ScriptRTCConnections(events: events, now: timers.now)
        ScriptWebRTC.install(
            in: context,
            events: events,
            timers: timers,
            connections: connections,
            blobPrototype: blobs.blob
        )
        return connections
    }

    @Test func sessionDescriptionValidatesTypeAndSerializes() async throws {
        let page = Page(
            html: """
                <script>
                const offer = new RTCSessionDescription({ type: "offer", sdp: "v=0\\r\\n" });
                const coerced = new RTCSessionDescription({ type: { toString() { return "answer"; } } });
                const json = offer.toJSON();
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  RTCSessionDescription.length,
                  offer.type,
                  offer.sdp === "v=0\\r\\n",
                  coerced.type,
                  coerced.sdp === "",
                  json.type === "offer" && json.sdp === "v=0\\r\\n",
                  throwsTypeError(() => new RTCSessionDescription()),
                  throwsTypeError(() => new RTCSessionDescription({})),
                  throwsTypeError(() => new RTCSessionDescription({ type: "invalid" }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "1,offer,true,answer,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func iceCandidateParsesGrammarValidatesKeysAndRejectsMalformedStrings() async throws {
        let page = Page(
            html: """
                <script>
                const udp = new RTCIceCandidate({
                  candidate: "candidate:1905690388 1 UDP 2113937151 2001:db8::1 58041 typ HOST generation 0",
                  sdpMid: "audio",
                  usernameFragment: "ufrag1",
                  relayProtocol: "udp",
                  url: "stun:stun.example.test"
                });
                const tcp = new RTCIceCandidate({
                  candidate: "candidate:435653019 2 TCP 1845501695 192.0.2.10 4444 typ srflx raddr 198.51.100.1 rport 22222 tcptype ACTIVE",
                  sdpMLineIndex: 1
                });
                const tagged = new RTCIceCandidate({
                  candidate: "candidate:2 1 udp 100 192.0.2.2 5001 typ host ufrag candidateUfrag",
                  sdpMid: "audio",
                  usernameFragment: "dictionaryUfrag"
                });
                const bad = new RTCIceCandidate({
                  candidate: "candidate:1 1 tcp 100 192.0.2.10 4444 typ host",
                  sdpMid: "data"
                });
                const cloned = new RTCIceCandidate(udp);
                const signaled = new RTCIceCandidate(JSON.parse(JSON.stringify(udp)));
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  udp.foundation, udp.component, udp.protocol, udp.priority, udp.address, udp.port, udp.type,
                  tcp.component, tcp.protocol, tcp.type, tcp.relatedAddress, tcp.relatedPort, tcp.tcpType,
                  tagged.usernameFragment === "dictionaryUfrag" && tagged.toJSON().usernameFragment === "dictionaryUfrag",
                  bad.foundation === null && bad.address === null && bad.candidate.startsWith("candidate:"),
                  cloned.relayProtocol === "udp" && cloned.url === "stun:stun.example.test",
                  signaled.relayProtocol === null && signaled.url === null,
                  throwsTypeError(() => new RTCIceCandidate()),
                  throwsTypeError(() => new RTCIceCandidate({ candidate: "candidate:1 1 udp 100 192.0.2.1 5000 typ host" }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == "1905690388,rtp,udp,2113937151,2001:db8::1,58041,host,"
                + "rtcp,tcp,srflx,198.51.100.1,22222,active,true,true,true,true,true,true"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func iceEventValidatesCandidateAndInheritsEvent() async throws {
        let page = Page(
            html: """
                <script>
                const candidate = new RTCIceCandidate({ sdpMid: "0" });
                const event = new RTCPeerConnectionIceEvent("icecandidate", {
                  candidate,
                  url: "stun:example.test",
                  bubbles: true,
                  cancelable: true
                });
                const empty = new RTCPeerConnectionIceEvent("icecandidate");
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  event instanceof Event,
                  event.candidate === candidate,
                  event.url,
                  event.bubbles,
                  event.cancelable,
                  empty.candidate === null,
                  empty.url === null,
                  throwsTypeError(() => new RTCPeerConnectionIceEvent()),
                  throwsTypeError(() => new RTCPeerConnectionIceEvent("icecandidate", { candidate: { sdpMid: "0" } }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,stun:example.test,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func trickleCandidateUsernameFragmentSelectsItsRemoteICEGeneration() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const result = async promise => {
                    try { await promise; return "ok"; } catch (error) { return error.name; }
                  };
                  const source = new RTCPeerConnection();
                  const target = new RTCPeerConnection();
                  source.createDataChannel("data");
                  const first = await source.createOffer();
                  await target.setRemoteDescription(first);
                  source.restartIce();
                  const second = await source.createOffer();
                  await target.setRemoteDescription(second);
                  const firstUfrag = first.sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)[1];
                  const secondUfrag = second.sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)[1];
                  const candidate = "candidate:1 1 udp 100 192.0.2.1 5000 typ host";
                  const stale = await result(target.addIceCandidate({
                    candidate: candidate + " ufrag " + firstUfrag,
                    sdpMid: "data",
                    usernameFragment: secondUfrag
                  }));
                  const current = await result(target.addIceCandidate({
                    candidate: candidate + " ufrag " + secondUfrag,
                    sdpMid: "data",
                    usernameFragment: firstUfrag
                  }));
                  source.close();
                  target.close();
                  document.title = [stale, current].join(",");
                })();
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }

        try await page.prepare(session: session)
        #expect(page.title == "OperationError,ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func transportDiagnosticsDoNotRewriteTypedConnectionStates() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { .now })
        DOMException.install(in: context)
        let connections = installWebRTC(in: context, events: events, timers: timers)
        defer {
            connections.discard()
            withExtendedLifetime(events) { context.invalidate() }
        }

        guard case .object(let object) = try context.evaluate("new RTCPeerConnection()"),
            let connection = object.hostState as? ScriptRTCPeerConnection,
            let artifacts = connections.artifacts
        else {
            Issue.record("Expected an RTCPeerConnection host object")
            return
        }

        try connection.deliverTransportEvent(
            .error("DTLS authentication failed"),
            on: object,
            in: context,
            events: events,
            artifacts: artifacts
        )
        #expect(connection.iceConnectionState == .new)
        #expect(connection.connectionState == .new)

        try connection.deliverTransportEvent(
            .iceState(.connected),
            on: object,
            in: context,
            events: events,
            artifacts: artifacts
        )
        try connection.deliverTransportEvent(
            .connectionState(.failed),
            on: object,
            in: context,
            events: events,
            artifacts: artifacts
        )
        #expect(connection.iceConnectionState == .connected)
        #expect(connection.connectionState == .failed)
    }

    @Test func peerConnectionValidatesConfigurationAndUpdatesMutableFields() async throws {
        let page = Page(
            html: """
                <script>
                const errorName = fn => {
                  try { fn(); return "ok"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; }
                };
                const pc = new RTCPeerConnection();
                const def = pc.getConfiguration();
                const configured = new RTCPeerConnection({
                  iceServers: [
                    { urls: "STUN:stun.example.test:3478" },
                    { urls: ["stuns:[2001:db8::1]:5349", "turn:turn.example.test:3478?transport=tcp"], username: "u", credential: "p" }
                  ],
                  iceTransportPolicy: "relay",
                  bundlePolicy: "max-bundle",
                  rtcpMuxPolicy: "require",
                  iceCandidatePoolSize: 4
                });
                const cfg = configured.getConfiguration();
                configured.setConfiguration({
                  iceServers: [{ urls: "stun:alt.example.test" }],
                  iceTransportPolicy: "all",
                  bundlePolicy: "max-bundle",
                  rtcpMuxPolicy: "require",
                  iceCandidatePoolSize: 2
                });
                const updated = configured.getConfiguration();
                const checks = [
                  pc instanceof EventTarget,
                  pc.signalingState,
                  pc.iceGatheringState,
                  pc.iceConnectionState,
                  pc.connectionState,
                  pc.localDescription === null && pc.remoteDescription === null && pc.canTrickleIceCandidates === null,
                  def.iceServers.length === 0 && def.iceTransportPolicy === "all" && def.bundlePolicy === "balanced" && def.rtcpMuxPolicy === "require" && def.iceCandidatePoolSize === 0,
                  cfg.iceServers.length === 2 && cfg.iceServers[0].urls[0] === "STUN:stun.example.test:3478" && cfg.iceServers[1].username === "u" && cfg.iceCandidatePoolSize === 4,
                  updated.iceServers.length === 1 && updated.iceTransportPolicy === "all" && updated.iceCandidatePoolSize === 2,
                  errorName(() => RTCPeerConnection()),
                  errorName(() => new RTCPeerConnection({ iceTransportPolicy: "invalid" })),
                  errorName(() => new RTCPeerConnection({ bundlePolicy: "invalid" })),
                  errorName(() => new RTCPeerConnection({ rtcpMuxPolicy: "negotiate" })),
                  errorName(() => new RTCPeerConnection({ iceCandidatePoolSize: 256 })),
                  errorName(() => new RTCPeerConnection({ iceCandidatePoolSize: -1 })),
                  errorName(() => new RTCPeerConnection({ iceServers: [{}] })),
                  errorName(() => new RTCPeerConnection({ iceServers: [{ urls: "https://example.test" }] })),
                  errorName(() => new RTCPeerConnection({ iceServers: [{ urls: "stun://stun.example.test" }] })),
                  errorName(() => new RTCPeerConnection({ iceServers: [{ urls: "stun:stun.example.test?transport=udp" }] })),
                  errorName(() => new RTCPeerConnection({ iceServers: [{ urls: "turn:turn.example.test" }] })),
                  errorName(() => configured.setConfiguration({ bundlePolicy: "balanced" }))
                ];
                configured.close();
                checks.push(errorName(() => configured.setConfiguration({})));
                pc.close();
                document.title = checks.join("|");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|stable|new|new|new|true|true|true|true|"
                + "TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|"
                + "SyntaxError|SyntaxError|SyntaxError|InvalidAccessError|"
                + "InvalidModificationError|InvalidStateError"
        )
    }

    @Test func idlePageKeepsListeningForTransportEventsUntilPeerCloses() async throws {
        let session = BrowserSession()
        let page = Page(
            html: "<script>const pc = new RTCPeerConnection();</script>",
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let (_, wake) = AsyncStream<Void>.makeStream()
        defer { wake.finish() }

        #expect(page.observeTasks(wake).fetching)
        #expect(page.observeTasks(wake, waitForPaint: true).fetching)
        let scripts = try #require(page.scripts)
        _ = try scripts.context.evaluate("pc.close()")
        #expect(!page.observeTasks(wake).fetching)
    }

    @Test func dataChannelPropertiesValidationNegotiationAndClosing() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                const errorName = fn => {
                  try { fn(); return "ok"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; }
                };
                const pc = new RTCPeerConnection();
                let negotiationCount = 0;
                pc.onnegotiationneeded = () => { negotiationCount += 1; };

                const dc = pc.createDataChannel("chat", {
                  ordered: false,
                  maxRetransmits: 3,
                  protocol: "json"
                });
                const neg = pc.createDataChannel("sync", { negotiated: true, id: 7 });
                const dcEvent = new RTCDataChannelEvent("datachannel", { channel: dc });
                const iceErr = new RTCPeerConnectionIceErrorEvent("icecandidateerror", {
                  errorCode: 701,
                  address: "192.0.2.1",
                  port: 3478,
                  url: "stun:stun.example.test",
                  errorText: "timeout"
                });

                dc.bufferedAmountLowThreshold = 1024;
                dc.binaryType = "blob";
                dc.binaryType = "invalid";

                let closedFired = 0;
                dc.onclose = () => { closedFired += 1; };

                const syncChecks = [
                  dc instanceof RTCDataChannel && dc instanceof EventTarget,
                  dc.label === "chat" && dc.ordered === false && dc.maxPacketLifeTime === null && dc.maxRetransmits === 3,
                  dc.protocol === "json" && dc.negotiated === false && dc.id === null,
                  dc.readyState === "connecting" && dc.bufferedAmount === 0 && dc.bufferedAmountLowThreshold === 1024 && dc.binaryType === "blob",
                  neg.negotiated === true && neg.id === 7 && neg.binaryType === "arraybuffer",
                  dcEvent instanceof Event && dcEvent.channel === dc,
                  iceErr instanceof Event && iceErr.errorCode === 701 && iceErr.address === "192.0.2.1" && iceErr.port === 3478,
                  errorName(() => new RTCDataChannel()),
                  errorName(() => dc.send("hello")),
                  errorName(() => pc.createDataChannel("bad", { maxPacketLifeTime: 10, maxRetransmits: 2 })),
                  errorName(() => pc.createDataChannel("bad", { negotiated: true })),
                  errorName(() => pc.createDataChannel("bad", { negotiated: true, id: 7 })),
                  errorName(() => pc.createDataChannel("bad", { negotiated: true, id: 65535 })),
                  errorName(() => new RTCDataChannelEvent("datachannel", { channel: {} }))
                ];

                dc.close();
                const closingState = dc.readyState;

                setTimeout(() => {
                  const afterDcClose = [
                    closingState === "closing",
                    dc.readyState === "closing" || dc.readyState === "closed",
                    closedFired === (dc.readyState === "closed" ? 1 : 0),
                    negotiationCount === 1
                  ];
                  pc.close();
                  afterDcClose.push(neg.readyState, errorName(() => pc.createDataChannel("late")));
                  document.title = syncChecks.concat(afterDcClose).join("|");
                }, 0);
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|true|true|true|true|"
                + "TypeError|InvalidStateError|TypeError|TypeError|OperationError|TypeError|TypeError|"
                + "true|true|true|true|closed|InvalidStateError"
        )
    }

    @Test func sctpTransportAppearsWhenDataIsNegotiatedAndKeepsItsIdentity() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const offerer = new RTCPeerConnection();
                  const answerer = new RTCPeerConnection();
                  offerer.createDataChannel("data");
                  const absentBeforeNegotiation = offerer.sctp === null && answerer.sctp === null;
                  const offer = await offerer.createOffer();
                  await offerer.setLocalDescription(offer);
                  const localTransport = offerer.sctp;
                  await answerer.setRemoteDescription(offer);
                  const remoteTransport = answerer.sctp;
                  const answer = await answerer.createAnswer();
                  await answerer.setLocalDescription(answer);
                  await offerer.setRemoteDescription(answer);
                  const checks = [
                    absentBeforeNegotiation,
                    localTransport instanceof RTCSctpTransport && localTransport instanceof EventTarget,
                    localTransport === offerer.sctp && remoteTransport === answerer.sctp,
                    localTransport.state === "connecting" && remoteTransport.state === "connecting",
                    localTransport.maxMessageSize > 0 && remoteTransport.maxMessageSize > 0,
                    localTransport.maxChannels === null && remoteTransport.maxChannels === null
                  ];
                  offerer.close();
                  checks.push(offerer.sctp === localTransport && localTransport.state === "closed");
                  answerer.close();
                  document.title = checks.join(",");
                })();
                </script>
                """,
            url: URL(string: "https://sctp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func sctpTransportExposesStableDTLSAndICEObjectGraph() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const connection = new RTCPeerConnection();
                  const audio = connection.addTransceiver("audio");
                  const before = audio.sender.transport;
                  connection.createDataChannel("channel");
                  await connection.setLocalDescription(await connection.createOffer());
                  const sctp = connection.sctp;
                  const dtls = sctp.transport;
                  const ice = dtls.iceTransport;
                  const initialStates = ["new", "checking", "connected", "completed", "disconnected", "failed", "closed"];
                  const checks = [
                    sctp instanceof RTCSctpTransport && sctp instanceof EventTarget,
                    dtls instanceof RTCDtlsTransport && dtls instanceof EventTarget,
                    ice instanceof RTCIceTransport && ice instanceof EventTarget,
                    sctp.transport === dtls,
                    dtls.iceTransport === ice,
                    before === null && audio.sender.transport === dtls && audio.receiver.transport === dtls,
                    ice.getLocalParameters().usernameFragment === connection.localDescription.sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)[1],
                    ice.getRemoteParameters() === null && ice.getRemoteCandidates().length === 0,
                    Array.isArray(ice.getLocalCandidates()) && ice.getSelectedCandidatePair() === null,
                    dtls.getRemoteCertificates().length === 0,
                    initialStates.includes(ice.state),
                    ["new", "connecting", "connected", "closed", "failed"].includes(dtls.state),
                    ["new", "gathering", "complete"].includes(ice.gatheringState)
                  ];
                  await connection.setLocalDescription({type: "rollback"});
                  checks.push(connection.sctp === null && ice.getLocalParameters() === null);
                  connection.close();
                  checks.push(
                    sctp.state === "closed" && dtls.state === "closed" && ice.state === "closed"
                  );
                  window.peer = connection;
                  window.keptTransport = sctp;
                  ice.onstatechange = Math.abs;
                  document.title = checks.join(",");
                })();
                </script>
                """,
            url: URL(string: "https://transport.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == Array(repeating: "true", count: 15).joined(separator: ","))
        #expect(page.diagnostics.isEmpty)
        let context = try #require(page.scripts?.context)
        weak var peer: JSObject?
        try autoreleasepool {
            if case .object(let object) = try context.evaluate("peer") { peer = object }
            #expect(peer != nil)
            try context.evaluate("peer = undefined")
        }
        context.collectCycles()
        #expect(peer == nil)
        let retained = try context.evaluate(
            "keptTransport.transport?.iceTransport?.onstatechange === Math.abs"
        )
        #expect(retained.description == "true")
    }

    @Test func signalingOfferAnswerIceGatheringAndAddIceCandidate() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                (async () => {
                  const rejectName = async p => {
                    try { await p; return "ok"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; }
                  };
                  const pc1 = new RTCPeerConnection();
                  const pc2 = new RTCPeerConnection();
                  pc1.createDataChannel("data");

                  const pc1States = [];
                  const pc1Gathering = [];
                  const pc1Candidates = [];
                  pc1.onsignalingstatechange = () => pc1States.push(pc1.signalingState);
                  pc1.onicegatheringstatechange = () => pc1Gathering.push(pc1.iceGatheringState);

                  const gatheringDone = new Promise(resolve => {
                    pc1.onicecandidate = event => {
                      pc1Candidates.push(
                        (event instanceof RTCPeerConnectionIceEvent) + ":" + event.isTrusted + ":" + (event.candidate === null) + ":" + pc1.iceGatheringState
                      );
                      if (event.candidate === null) resolve();
                    };
                  });

                  const earlyAnswerErr = await rejectName(pc2.createAnswer());
                  const earlyCandErr = await rejectName(pc2.addIceCandidate({ candidate: "candidate:1 1 udp 100 192.0.2.1 5000 typ host", sdpMid: "0" }));

                  const offer = await pc1.createOffer();
                  await pc1.setLocalDescription(offer);
                  const pendingMatches = pc1.localDescription === pc1.pendingLocalDescription && pc1.currentLocalDescription === null && pc1.localDescription instanceof RTCSessionDescription;

                  await gatheringDone;
                  const realCandidateSequence =
                    pc1Candidates.length > 1 &&
                    pc1Candidates.slice(0, -1).every(entry => entry === "true:true:false:gathering") &&
                    pc1Candidates[pc1Candidates.length - 1] === "true:true:true:complete";

                  await pc2.setRemoteDescription(offer);
                  const trickle = pc2.canTrickleIceCandidates;
                  const answer = await pc2.createAnswer();
                  await pc2.setLocalDescription(answer);
                  await pc1.setRemoteDescription(answer);

                  const stablePromoted =
                    pc1.signalingState === "stable" &&
                    pc1.pendingLocalDescription === null &&
                    pc1.currentLocalDescription !== null &&
                    pc1.currentRemoteDescription !== null &&
                    pc2.signalingState === "stable" &&
                    pc2.currentLocalDescription.type === "answer" &&
                    pc2.currentRemoteDescription.type === "offer";

                  const addNull = await rejectName(pc1.addIceCandidate(null));
                  const addEmpty = await rejectName(pc1.addIceCandidate({ candidate: "", sdpMid: "0" }));
                  const addValid = await rejectName(pc1.addIceCandidate({
                    candidate: "candidate:1 1 udp 100 192.0.2.1 5000 typ host",
                    sdpMid: "0"
                  }));
                  const ice = pc1.sctp.transport.iceTransport;
                  const remote = ice.getRemoteCandidates();
                  const parameters = ice.getRemoteParameters();
                  parameters.password = "changed";
                  const received = remote.pop();
                  const snapshots = received instanceof RTCIceCandidate && received.address === "192.0.2.1" &&
                    ice.getRemoteCandidates().length === 1 && ice.getLocalCandidates().length > 0 &&
                    ice.getRemoteParameters().password === pc2.sctp.transport.iceTransport.getLocalParameters().password &&
                    ice.role === "controlling" && pc2.sctp.transport.iceTransport.role === "controlled";
                  const addMissingMid = await rejectName(pc1.addIceCandidate({
                    candidate: "candidate:1 1 udp 100 192.0.2.1 5000 typ host"
                  }));
                  const addMalformed = await rejectName(pc1.addIceCandidate({
                    candidate: "not-a-candidate",
                    sdpMid: "0"
                  }));
                  const candidateErrors = [];
                  pc1.onicecandidateerror = event => candidateErrors.push(event.errorCode);
                  const addUnsupported = await rejectName(pc1.addIceCandidate({
                    candidate: "candidate:1 1 tcp 2113937151 192.0.2.1 5000 typ host tcptype passive",
                    sdpMid: "0"
                  }));
                  await new Promise(resolve => setTimeout(resolve, 0));
                  await new Promise(resolve => setTimeout(resolve, 0));

                  // Implicit setLocalDescription and rollback
                  await pc1.setLocalDescription();
                  const implicitState = pc1.signalingState;
                  await pc1.setLocalDescription({ type: "rollback" });
                  const afterRollback = pc1.signalingState;

                  // Legacy callback overload on createOffer
                  const legacyOffer = await new Promise((resolve, reject) => {
                    pc1.createOffer(resolve, reject);
                  });

                  // restartIce rotates ICE ufrag
                  const oldUfrag = offer.sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)?.[1];
                  pc1.restartIce();
                  const restartedOffer = await pc1.createOffer();
                  const newUfrag = restartedOffer.sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)?.[1];

                  const remoteBefore = ice.getRemoteCandidates().map(c => c.candidate).join("|");
                  await pc1.setLocalDescription(restartedOffer);
                  const rotated = ice.getLocalParameters().usernameFragment === newUfrag;
                  await pc1.setLocalDescription({type: "rollback"});
                  const restored = ice.getLocalParameters().usernameFragment === oldUfrag &&
                    ice.getRemoteCandidates().map(c => c.candidate).join("|") === remoteBefore;
                  pc1.close();
                  pc2.close();

                  document.title = [
                    offer.type === "offer" && offer.sdp.includes("v=0") && offer.sdp.includes("m=application"),
                    answer.type === "answer" && answer.sdp.includes("a=setup:active"),
                    pendingMatches,
                    pc1States.join(">"),
                    pc1Gathering.join(">"),
                    realCandidateSequence,
                    earlyAnswerErr,
                    earlyCandErr,
                    trickle,
                    stablePromoted, snapshots,
                    addNull, addEmpty, addValid, addMissingMid, addMalformed,
                    addUnsupported, candidateErrors.length === 0,
                    implicitState, afterRollback,
                    legacyOffer.type === "offer",
                    Boolean(oldUfrag && newUfrag && oldUfrag !== newUfrag && rotated && restored)
                  ].join("|");
                })();
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|have-local-offer>stable>have-local-offer>stable>have-local-offer>stable|gathering>complete|true|"
                + "InvalidStateError|InvalidStateError|true|true|true|"
                + "ok|ok|ok|TypeError|OperationError|ok|true|"
                + "have-local-offer|stable|true|true"
        )
    }

    @Test func offersRetainTLSIDAcrossAnICERestart() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const pc = new RTCPeerConnection();
                  pc.createDataChannel("data");
                  const first = await pc.createOffer();
                  pc.restartIce();
                  const restarted = await pc.createOffer();
                  const tlsID = sdp => sdp.match(/a=tls-id:([^\\r\\n]+)/)?.[1] ?? "";
                  const firstID = tlsID(first.sdp);
                  const restartedID = tlsID(restarted.sdp);
                  document.title = [
                    /^[A-Za-z0-9+/_-]{20,255}$/.test(firstID),
                    firstID === restartedID
                  ].join("|");
                  pc.close();
                })();
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true")
    }

    @Test func negotiationFencingRollbackReentrancyAndRejectedSetLocalDescription() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                (async () => {
                  const flushTasks = () => new Promise(resolve => setTimeout(resolve, 0));
                  const rejectName = async p => {
                    try { await p; return "ok"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; }
                  };
                  const extractUfrag = sdp => sdp.match(/a=ice-ufrag:([^\\r\\n]+)/)?.[1] ?? "";

                  // 1. Rollback clears negotiationneeded (both after stale task aborts and before tasks drain)
                  const pc1 = new RTCPeerConnection();
                  let pc1NegCount = 0;
                  pc1.onnegotiationneeded = () => { pc1NegCount += 1; };
                  pc1.createDataChannel("a");
                  const offer1 = await pc1.createOffer();
                  await pc1.setLocalDescription(offer1);
                  await flushTasks();
                  await pc1.setLocalDescription({ type: "rollback" });
                  pc1.restartIce();
                  await flushTasks();
                  const rollbackAfterAbort = pc1NegCount === 1;

                  const pc1b = new RTCPeerConnection();
                  let pc1bNegCount = 0;
                  pc1b.onnegotiationneeded = () => { pc1bNegCount += 1; };
                  pc1b.createDataChannel("b");
                  const offer1b = await pc1b.createOffer();
                  await pc1b.setLocalDescription(offer1b);
                  await pc1b.setLocalDescription({ type: "rollback" });
                  pc1b.restartIce();
                  await flushTasks();
                  const rollbackBeforeAbort = pc1bNegCount === 1;

                  // 2. Offer/answer completion + restartIce before macrotasks drain fires negotiationneeded once
                  const pc2a = new RTCPeerConnection();
                  const pc2b = new RTCPeerConnection();
                  let pc2NegCount = 0;
                  pc2a.onnegotiationneeded = () => { pc2NegCount += 1; };
                  pc2a.createDataChannel("c");
                  const offer2 = await pc2a.createOffer();
                  await pc2a.setLocalDescription(offer2);
                  await pc2b.setRemoteDescription(offer2);
                  const answer2 = await pc2b.createAnswer();
                  await pc2b.setLocalDescription(answer2);
                  await pc2a.setRemoteDescription(answer2);
                  pc2a.restartIce();
                  await flushTasks();
                  const fencedAfterAnswer = pc2NegCount === 1;

                  // 3. Reentrant rollback inside onsignalingstatechange suppresses ICE gathering
                  const pc3 = new RTCPeerConnection();
                  let pc3GatheringEvents = 0;
                  let pc3CandidateEvents = 0;
                  pc3.onicegatheringstatechange = () => { pc3GatheringEvents += 1; };
                  pc3.onicecandidate = () => { pc3CandidateEvents += 1; };
                  pc3.onsignalingstatechange = () => {
                    if (pc3.signalingState === "have-local-offer") {
                      pc3.setLocalDescription({ type: "rollback" });
                    }
                  };
                  await pc3.setLocalDescription();
                  await flushTasks();
                  await flushTasks();
                  const reentrantRollbackClean =
                    pc3.signalingState === "stable" &&
                    pc3.localDescription === null &&
                    pc3.iceGatheringState === "new" &&
                    pc3GatheringEvents === 0 &&
                    pc3CandidateEvents === 0;

                  // 4. Failed setLocalDescription({ type: "offer" }) in have-remote-offer preserves iceRestartPending
                  const pc4Remote = new RTCPeerConnection();
                  const pc4 = new RTCPeerConnection();
                  pc4Remote.createDataChannel("d");
                  const remoteOffer4 = await pc4Remote.createOffer();
                  await pc4.setRemoteDescription(remoteOffer4);
                  const answerBefore = await pc4.createAnswer();
                  const ufragBefore = extractUfrag(answerBefore.sdp);
                  pc4.restartIce();
                  const badLocalOfferErr = await rejectName(pc4.setLocalDescription({ type: "offer" }));
                  const answerAfter = await pc4.createAnswer();
                  const ufragAfterReject = extractUfrag(answerAfter.sdp);
                  await pc4.setLocalDescription(answerAfter);
                  const restartedOffer4 = await pc4.createOffer({ offerToReceiveAudio: true });
                  const ufragAfterRestart = extractUfrag(restartedOffer4.sdp);
                  const preservedIceRestart =
                    badLocalOfferErr === "InvalidStateError" &&
                    ufragBefore.length > 0 &&
                    ufragAfterReject === ufragBefore &&
                    ufragAfterRestart.length > 0 &&
                    ufragAfterRestart !== ufragBefore;

                  // 5. Reentrant setRemoteDescription inside setLocalDescription's signalingstatechange still runs ICE gathering
                  const pc5a = new RTCPeerConnection();
                  const pc5b = new RTCPeerConnection();
                  pc5a.createDataChannel("e");
                  const offer5 = await pc5a.createOffer();
                  await pc5b.setRemoteDescription(offer5);
                  const answer5 = await pc5b.createAnswer();
                  let pc5Complete = false;
                  const pc5GatheringDone = new Promise(resolve => {
                    pc5a.onicecandidate = ev => {
                      if (ev.candidate === null) {
                        pc5Complete = true;
                        resolve();
                      }
                    };
                  });
                  pc5a.onsignalingstatechange = () => {
                    if (pc5a.signalingState === "have-local-offer") {
                      pc5a.setRemoteDescription(answer5);
                    }
                  };
                  await pc5a.setLocalDescription(offer5);
                  await pc5GatheringDone;
                  const reentrantRemoteGathers =
                    pc5a.signalingState === "stable" &&
                    pc5a.iceGatheringState === "complete" &&
                    pc5Complete;
                  pc5a.close();
                  pc5b.close();

                  pc1.close();
                  pc1b.close();
                  pc2a.close();
                  pc2b.close();
                  pc3.close();
                  pc4Remote.close();
                  pc4.close();

                  document.title = [
                    rollbackAfterAbort,
                    rollbackBeforeAbort,
                    fencedAfterAnswer,
                    reentrantRollbackClean,
                    preservedIceRestart,
                    reentrantRemoteGathers
                  ].join("|");
                })();
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|true")
    }

    @Test func statsReportCertificatesAndClosedStateRejections() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const rejectName = async p => {
                    try { await p; return "ok"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; }
                  };
                  const cert = await RTCPeerConnection.generateCertificate({ name: "ECDSA", namedCurve: "P-256" });
                  const fps = cert.getFingerprints();
                  const badAlgo = await rejectName(RTCPeerConnection.generateCertificate({ name: "UNKNOWN" }));
                  const badExpires = await rejectName(RTCPeerConnection.generateCertificate({ name: "ECDSA", expires: -1 }));

                  const pc = new RTCPeerConnection({ certificates: [cert] });
                  const stats = await pc.getStats();
                  const badStats = await rejectName(pc.getStats({}));
                  const keys = [...stats.keys()];
                  let visited = 0;
                  stats.forEach(() => { visited += 1; });

                  const preClose = [
                    cert instanceof RTCCertificate && cert.expires > Date.now(),
                    fps.length === 1 && fps[0].algorithm === "sha-256" && fps[0].value.length === 95,
                    pc.getConfiguration().certificates[0] === cert,
                    stats instanceof RTCStatsReport && stats.size === 0 && stats.has("x") === false && stats.get("x") === undefined,
                    keys.length === 0 && [...stats].length === 0 && visited === 0,
                    pc.getSenders().length === 0 && pc.getReceivers().length === 0 && pc.getTransceivers().length === 0,
                    badAlgo,
                    badExpires,
                    badStats
                  ];

                  pc.close();
                  pc.close(); // idempotent
                  const closing = new RTCPeerConnection();
                  const transceiver = closing.addTransceiver("audio", { direction: "sendonly" });
                  closing.close();

                  const postClose = [
                    pc.signalingState,
                    pc.iceConnectionState,
                    pc.connectionState,
                    pc.iceGatheringState,
                    transceiver.stopped && transceiver.direction === "inactive" && transceiver.currentDirection === "inactive",
                    await rejectName(pc.createOffer()),
                    await rejectName(pc.createAnswer()),
                    await rejectName(pc.setLocalDescription()),
                    await rejectName(pc.setRemoteDescription({ type: "offer", sdp: "v=0\\r\\n" })),
                    await rejectName(pc.addIceCandidate(null))
                  ];
                  document.title = preClose.concat(postClose).join("|");
                })();
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|true|true|true|NotSupportedError|TypeError|TypeError|"
                + "closed|closed|closed|new|true|"
                + "InvalidStateError|InvalidStateError|InvalidStateError|InvalidStateError|InvalidStateError"
        )
    }

    @Test func webrtcInterfacesAreExposedOnlyInWindowRealmsNotWorkers() async throws {
        let names = """
            [
              "RTCPeerConnection",
              "RTCDataChannel",
              "RTCSctpTransport",
              "RTCDataChannelEvent",
              "RTCSessionDescription",
              "RTCIceCandidate",
              "RTCPeerConnectionIceEvent",
              "RTCPeerConnectionIceErrorEvent",
              "RTCStatsReport",
              "RTCCertificate"
            ]
            """
        let page = Page(
            html: "<script>document.title = \(names).map(n => typeof globalThis[n]).join(',');</script>",
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "function,function,function,function,function,function,function,function,function,function"
        )

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let workerResult = await worker.run("\(names).map(n => typeof globalThis[n]).join(',')")
        #expect(
            workerResult
                == .value(
                    "undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined"
                )
        )
    }

    @Test func retainedReceiverKeepsItsTrackAcrossCycleCollection() async throws {
        let page = Page(html: "<script></script>", url: URL(string: "https://example.test/")!)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let context = try #require(page.scripts?.context)
        weak var transceiver: JSObject?
        weak var track: JSObject?
        try autoreleasepool {
            let value = try context.evaluate(
                """
                (() => {
                  const pc = new RTCPeerConnection();
                  const pair = pc.addTransceiver("audio");
                  globalThis.receiver = pair.receiver;
                  pc.close();
                  return pair;
                })()
                """
            )
            if case .object(let object) = value { transceiver = object }
            if case .object(let object) = try context.evaluate("receiver.track") { track = object }
            #expect(transceiver != nil)
            #expect(track != nil)
        }
        context.collectCycles()
        #expect(transceiver == nil)
        try autoreleasepool {
            guard case .object(let object) = try context.evaluate("receiver.track") else {
                Issue.record("A reachable receiver lost its track")
                return
            }
            #expect(object === track)
        }
        try context.evaluate("receiver = undefined")
        context.collectCycles()
        #expect(track == nil)
    }

    @Test(arguments: [
        "pc.onconnectionstatechange = () => pc",
        "channel.onmessage = () => channel",
        "pc.sctp.onstatechange = () => pc",
        "pc.sctp.transport.iceTransport.onstatechange = () => pc",
    ])
    func observedPeerConnectionSurvivesCycleCollectionUntilClosed(_ observe: String) throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { .now })
        DOMException.install(in: context)
        let connections = installWebRTC(in: context, events: events, timers: timers)
        defer {
            connections.discard()
            withExtendedLifetime(events) { context.invalidate() }
        }
        weak var connection: JSObject?
        weak var channel: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments[0] { connection = object }
            if case .object(let object) = arguments[1] { channel = object }
            return .undefined
        }
        context.setHostFunction("connection") { _ in connection.map { .object($0) } ?? .undefined }
        try autoreleasepool {
            try context.evaluate(
                """
                (() => {
                  const pc = new RTCPeerConnection();
                  const channel = pc.createDataChannel("probe");
                  pc.setLocalDescription();
                  \(observe);
                  track(pc, channel);
                })();
                """
            )
            try context.performMicrotaskCheckpoint()
        }
        context.collectCycles()
        #expect(connection != nil)
        // A channel without a listener of its own may go.
        #expect((channel != nil) == observe.hasPrefix("channel."))

        try autoreleasepool { _ = try context.evaluate("connection().close()") }
        context.collectCycles()
        #expect(connection == nil)
        #expect(channel == nil)
    }

    @Test func peerConnectionAndDataChannelReleaseOnCycleCollectionAndPageClose() async throws {
        // 1. Transport work must not retain wrappers after the realm drops them.
        do {
            let context = JSContext()
            let events = EventInterfaces(context: context)
            let timers = ScriptTimers(now: { .now })
            DOMException.install(in: context)
            let connections = installWebRTC(in: context, events: events, timers: timers)
            defer {
                connections.discard()
                withExtendedLifetime(events) { context.invalidate() }
            }
            weak var weakPC: JSObject?
            weak var weakDC: JSObject?
            context.setHostFunction("track") { args in
                if case .object(let pc) = args.first { weakPC = pc }
                if case .object(let dc) = args.dropFirst().first { weakDC = dc }
                return .undefined
            }
            try autoreleasepool {
                try context.evaluate(
                    """
                    (() => {
                      const pc = new RTCPeerConnection();
                      const dc = pc.createDataChannel("loop");
                      track(pc, dc);
                    })();
                    """
                )
                try context.performMicrotaskCheckpoint()
            }
            context.collectCycles()
            #expect(weakPC == nil)
            #expect(weakDC == nil)
            #expect(!connections.hasActiveConnections)
            #expect(!timers.isDue)
        }

        // 1b. Closing an unnegotiated channel also leaves no synthetic task alive.
        do {
            let context = JSContext()
            let events = EventInterfaces(context: context)
            let timers = ScriptTimers(now: { .now })
            DOMException.install(in: context)
            let connections = installWebRTC(in: context, events: events, timers: timers)
            defer {
                connections.discard()
                withExtendedLifetime(events) { context.invalidate() }
            }
            weak var weakPC: JSObject?
            weak var weakDC: JSObject?
            context.setHostFunction("track") { args in
                if case .object(let pc) = args.first { weakPC = pc }
                if case .object(let dc) = args.dropFirst().first { weakDC = dc }
                return .undefined
            }
            try autoreleasepool {
                try context.evaluate(
                    """
                    (() => {
                      const pc = new RTCPeerConnection();
                      globalThis.live = new RTCPeerConnection();
                      const dc = pc.createDataChannel("ephemeral");
                      track(pc, dc);
                      pc.setLocalDescription();
                      dc.close();
                    })();
                    """
                )
                try context.performMicrotaskCheckpoint()
            }
            context.collectCycles()
            #expect(weakPC == nil)
            #expect(weakDC == nil)
            #expect(connections.hasActiveConnections)
            try context.evaluate("live.close()")
            #expect(!connections.hasActiveConnections)
            #expect(!timers.isDue)
        }

        // 2. Page.close() releases active peer connections, channels, descriptions, and pending tasks.
        weak var weakPagePC: JSObject?
        weak var weakPageDC: JSObject?
        weak var weakPageDesc: JSObject?
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                const pc = new RTCPeerConnection();
                const dc = pc.createDataChannel("state");
                pc.onicecandidate = () => pc.signalingState;
                dc.onclose = () => pc.close();
                pc.setLocalDescription();
                window.__rtcRefs = [pc, dc, pc.localDescription];
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        autoreleasepool {
            if let scripts = page.scripts,
                case .object(let refs) = try? scripts.context.evaluate("window.__rtcRefs")
            {
                if case .object(let pc) = try? scripts.context.property("0", of: .object(refs)) {
                    weakPagePC = pc
                }
                if case .object(let dc) = try? scripts.context.property("1", of: .object(refs)) {
                    weakPageDC = dc
                }
                if case .object(let desc) = try? scripts.context.property("2", of: .object(refs)) {
                    weakPageDesc = desc
                }
            }
            #expect(weakPagePC != nil)
            #expect(weakPageDC != nil)
            #expect(weakPageDesc != nil)
            page.close()
        }
        #expect(weakPagePC == nil)
        #expect(weakPageDC == nil)
        #expect(weakPageDesc == nil)
    }

    @Test func rtcErrorAndRtcErrorEventValidateAndInheritProperly() async throws {
        let page = Page(
            html: """
                <script>
                  const errorName = fn => { try { fn(); return "ok"; } catch (e) { return e.name; } };
                  const err = new RTCError({
                    errorDetail: "dtls-failure",
                    sdpLineNumber: 12,
                    sctpCauseCode: 3,
                    receivedAlert: 40,
                    sentAlert: 42,
                  }, "handshake failed");
                  const minimal = new RTCError({ errorDetail: "sdp-syntax-error" });
                  const ev = new RTCErrorEvent("error", { error: err });
                  const detailGetter = Object.getOwnPropertyDescriptor(RTCError.prototype, "errorDetail").get;
                  const evErrorGetter = Object.getOwnPropertyDescriptor(RTCErrorEvent.prototype, "error").get;

                  document.title = [
                    err instanceof Error && err instanceof DOMException && err instanceof RTCError,
                    Object.getPrototypeOf(RTCError) === DOMException && RTCError.length === 1,
                    err.name === "OperationError" && err.message === "handshake failed" && err.code === 0,
                    err.errorDetail === "dtls-failure" && err.sdpLineNumber === 12 &&
                      err.sctpCauseCode === 3 && err.receivedAlert === 40 && err.sentAlert === 42,
                    minimal.message === "" && minimal.sdpLineNumber === null &&
                      minimal.sctpCauseCode === null && minimal.receivedAlert === null && minimal.sentAlert === null,
                    errorName(() => new RTCError()) === "TypeError",
                    errorName(() => new RTCError({})) === "TypeError",
                    errorName(() => new RTCError({ errorDetail: "not-a-valid-detail" })) === "TypeError",
                    errorName(() => detailGetter.call(new DOMException("x"))) === "TypeError",
                    ev instanceof Event && ev instanceof RTCErrorEvent && RTCErrorEvent.length === 2,
                    ev.error === err,
                    errorName(() => new RTCErrorEvent("error")) === "TypeError",
                    errorName(() => new RTCErrorEvent("error", { error: new DOMException("x") })) === "TypeError",
                    errorName(() => new RTCErrorEvent("error", { error: { errorDetail: "dtls-failure" } })) === "TypeError",
                    errorName(() => evErrorGetter.call(new Event("error"))) === "TypeError",
                  ].join("|");
                </script>
                """,
            url: URL(string: "https://webrtc.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|true|true|true|true|true|true|true|true|true|true|true|true"
        )
    }
}
