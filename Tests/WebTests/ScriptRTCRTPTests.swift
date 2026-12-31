import Foundation
import JavaScript
import Networking
import Synchronization
import Testing
import WebRTC

@testable import Web

@Suite("WebRTC RTP binding state")
struct ScriptRTCRTPTests {
    @Test func queuedMessagesRunInOrderWithCheckpointsAndYieldToOtherSources() {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let queue = ScriptRTCEventQueue { clock.withLock { $0 } }
        let channel = UUID()
        for i in 1...3 {
            queue.inbox.post(.init(identifier: i, event: .message(channel, Data(), binary: true)), at: start)
        }
        queue.inbox.post(.init(identifier: 4, event: .bufferedAmountDrained(channel, bytes: 1)), at: start)
        queue.inbox.post(.init(identifier: 5, event: .channelClosed(channel)), at: start)
        var order: [Int] = []
        func turn(_ deadline: ContinuousClock.Instant) -> Bool {
            queue.deliver(before: deadline, checkpoint: { order.append(0) }) { reply in
                order.append(reply.identifier)
                if reply.identifier == 2 { clock.withLock { $0 += .milliseconds(50) } }
            }
        }
        #expect(turn(start))
        #expect(order == [1, 0, 2])
        #expect(!turn(start + .milliseconds(10)))
        #expect(turn(start + .milliseconds(50)))
        #expect(order == [1, 0, 2, 3, 0, 4])
        #expect(turn(start + .milliseconds(50)))
        #expect(order == [1, 0, 2, 3, 0, 4, 5])
    }

    private final class FrameSource: ScriptMediaRawFrameSource {
        private(set) var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]

        func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
            let identifier = UUID()
            handlers[identifier] = handler
            return identifier
        }

        func removeRawFrameHandler(_ identifier: UUID) { handlers.removeValue(forKey: identifier) }
        func stop() {}
    }

    @Test func transceiverBindingsExposeStableSenderReceiverAndLifecycle() async throws {
        let page = Page(
            html: """
                <script>
                const pc = new RTCPeerConnection();
                const transceiver = pc.addTransceiver("audio", { direction: "sendonly" });
                const sender = transceiver.sender;
                const receiver = transceiver.receiver;
                const typeError = callback => {
                  try { callback(); return false; } catch (error) { return error instanceof TypeError; }
                };
                const initial = sender.getParameters();
                const stableLists = pc.getTransceivers()[0] === transceiver
                  && pc.getSenders()[0] === sender
                  && pc.getReceivers()[0] === receiver;
                const receiverTrack = receiver.track;
                const invalidDirection = typeError(() => { transceiver.direction = "invalid"; });
                pc.removeTrack(sender);
                const afterRemoval = pc.getSenders()[0] === sender
                  && sender.track === null
                  && transceiver.stopped === false;
                const wasSendOnly = transceiver.direction === "sendonly";
                transceiver.stop();
                document.title = [
                  transceiver instanceof RTCRtpTransceiver,
                  sender instanceof RTCRtpSender,
                  receiver instanceof RTCRtpReceiver,
                  Array.isArray(RTCRtpSender.getCapabilities("audio").codecs),
                  Array.isArray(RTCRtpReceiver.getCapabilities("video").headerExtensions),
                  stableLists,
                  receiverTrack && receiverTrack.kind === "audio",
                  transceiver.mid === null,
                  wasSendOnly,
                  invalidDirection,
                  typeof initial.transactionId === "string" && initial.encodings.length === 1,
                  afterRemoval,
                  transceiver.stopped && transceiver.direction === "inactive"
                ].join(",");
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true,true,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func transceiverDirectionIsRepresentedInTheGeneratedOffer() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const pc = new RTCPeerConnection();
                  pc.addTransceiver("audio", { direction: "sendonly" });
                  const offer = await pc.createOffer();
                  const audio = offer.sdp.split("m=audio")[1];
                  document.title = [
                    offer.type === "offer",
                    audio.includes("a=sendonly"),
                    !audio.includes("a=recvonly")
                  ].join(",");
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func offerToReceiveOptionsCreateAndAdjustMediaDirections() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const receiving = new RTCPeerConnection();
                  const empty = await receiving.createOffer();
                  const audio = await receiving.createOffer({ offerToReceiveAudio: true });
                  const repeated = await receiving.createOffer({ offerToReceiveAudio: 1 });
                  const oneAudioTransceiver = receiving.getTransceivers().length === 1;
                  const video = await receiving.createOffer({ offerToReceiveVideo: true });
                  const disabled = await receiving.createOffer({ offerToReceiveAudio: false });
                  const sending = new RTCPeerConnection();
                  const sender = sending.addTransceiver("audio");
                  await sending.createOffer({ offerToReceiveAudio: false });
                  document.title = [
                    !empty.sdp.includes("m=audio"),
                    audio.sdp.includes("m=audio") && audio.sdp.includes("a=recvonly"),
                    repeated.sdp.includes("m=audio") && oneAudioTransceiver,
                    video.sdp.includes("m=video") && video.sdp.includes("a=recvonly"),
                    disabled.sdp.includes("a=inactive") && receiving.getTransceivers()[0].direction === "inactive",
                    sender.direction === "sendonly" && sending.getTransceivers().length === 1
                  ].join(",");
                  receiving.close();
                  sending.close();
                })();
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func negotiatedDirectionReversesTheRemoteMediaDirection() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const offerer = new RTCPeerConnection();
                  const answerer = new RTCPeerConnection();
                  const transceiver = offerer.addTransceiver("audio");
                  const arrivals = [];
                  offerer.ontrack = event => arrivals.push(event.track);
                  const offer = await offerer.createOffer();
                  await offerer.setLocalDescription(offer);
                  await answerer.setRemoteDescription(offer);
                  const generated = await answerer.createAnswer();
                  const answer = {
                    type: "answer",
                    sdp: generated.sdp.replace("a=recvonly", "a=sendonly")
                  };
                  await answerer.setLocalDescription(answer);
                  await offerer.setRemoteDescription(answer);
                  document.title = [
                    transceiver.currentDirection === "recvonly",
                    answerer.getTransceivers()[0].currentDirection === "sendonly",
                    arrivals.length === 1 && arrivals[0] === transceiver.receiver.track
                  ].join(",");
                  offerer.close();
                  answerer.close();
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func codecCapabilitiesValidatePreferencesAndOrderTheGeneratedOffer() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const errorName = callback => {
                    try { callback(); return "ok"; } catch (error) { return error.name; }
                  };
                  const send = RTCRtpSender.getCapabilities("audio");
                  const receive = RTCRtpReceiver.getCapabilities("audio");
                  const pc = new RTCPeerConnection();
                  const transceiver = pc.addTransceiver("audio");
                  const video = pc.addTransceiver("video");
                  const videoSend = RTCRtpSender.getCapabilities("video");
                  const videoReceive = RTCRtpReceiver.getCapabilities("video");
                  const sendOnly = new RTCPeerConnection();
                  sendOnly.addTransceiver("video", { direction: "sendonly" });
                  const codec = videoSend.codecs[0];
                  const vp8 = videoReceive.codecs.find(codec => codec.mimeType === "video/VP8");
                  video.setCodecPreferences([vp8, {...codec, mimeType: codec.mimeType.toLowerCase()}]);
                  const preferences = send.codecs.map(codec => ({...codec}));
                  transceiver.setCodecPreferences([preferences[1], preferences[0], preferences[1]]);
                  const offer = await pc.createOffer();
                  const sendOnlyOffer = await sendOnly.createOffer();
                  const ordered = offer.sdp.split("\\r\\n").find(line => line.startsWith("m=audio"));
                  const videoLine = offer.sdp.split("\\r\\n").find(line => line.startsWith("m=video"));
                  transceiver.setCodecPreferences([]);
                  const reset = await pc.createOffer();
                  const defaultOrder = reset.sdp.split("\\r\\n").find(line => line.startsWith("m=audio"));
                  document.title = [
                    send.codecs.length === 3 && send.codecs[0].mimeType === "audio/opus"
                      && send.codecs[1].mimeType === "audio/PCMU" && send.codecs[2].mimeType === "audio/PCMA"
                      && send.codecs[2].clockRate === 8_000 && send.codecs[2].channels === 1,
                    receive.codecs.length === 3 && receive.codecs[2].mimeType === "audio/PCMA"
                      && RTCRtpSender.getCapabilities("application") === null,
                    ordered.endsWith(" 0 111"),
                    defaultOrder.endsWith(" 111 0 8"),
                    offer.sdp.includes(" H264/90000") && offer.sdp.includes(" PCMU/8000")
                      && reset.sdp.includes(" PCMA/8000"),
                    videoSend.codecs.map(codec => codec.mimeType).join(",") === "video/H264,video/VP8"
                      && videoReceive.codecs.map(codec => codec.mimeType).join(",") === "video/H264,video/VP8",
                    videoLine.endsWith(" 97 96") && offer.sdp.includes("a=rtcp-fb:97 nack pli")
                      && offer.sdp.includes("a=rtcp-fb:96 nack pli"),
                    sendOnlyOffer.sdp.includes("a=sendonly") && sendOnlyOffer.sdp.includes(" H264/90000")
                      && sendOnlyOffer.sdp.includes(" VP8/90000"),
                    errorName(() => transceiver.setCodecPreferences([{ mimeType: "audio/opus", clockRate: 8_000, channels: 2 }])) === "InvalidModificationError"
                  ].join(",");
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func remoteOfferCreatesStableReceiverAndTrackEventForEachReceivingSection() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const sender = new RTCPeerConnection();
                  const shared = new MediaStream();
                  const options = { direction: "sendonly", streams: [shared] };
                  sender.addTransceiver("audio", options);
                  sender.addTransceiver("video", options);
                  sender.addTransceiver("audio", { direction: "sendonly" });
                  const offer = await sender.createOffer();

                  const receiver = new RTCPeerConnection();
                  const received = [];
                  let first;
                  receiver.ontrack = event => {
                    const stream = event.streams[0];
                    if (stream && !first) first = stream;
                    received.push([
                      event.track.kind,
                      event.track === event.receiver.track,
                      event.transceiver.receiver === event.receiver,
                      stream ? stream === first && stream.id === shared.id && stream.getTracks().length === 2 : 0
                    ].join(":"));
                  };
                  await receiver.setRemoteDescription(offer);

                  const transceivers = receiver.getTransceivers();
                  const tracks = receiver.getReceivers().map(item => item.track);
                  document.title = [
                    transceivers.length === 3,
                    tracks.length === 3,
                    tracks[0] !== null && tracks[1] !== null,
                    transceivers.every(item => item.direction === "recvonly" && item.mid !== null),
                    received.slice().sort().join(",") === "audio:true:true:0,audio:true:true:true,video:true:true:true",
                    tracks[0] === receiver.getReceivers()[0].track,
                    tracks[1] === receiver.getReceivers()[1].track
                  ].join(",");
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func addTrackReusesAnIdleReceiverOfTheSameKind() async throws {
        let page = Page(
            html: """
                <canvas></canvas><script>
                const pc = new RTCPeerConnection();
                pc.addTransceiver('audio');
                const stopped = pc.addTransceiver('video');
                stopped.stop();
                const receiver = pc.addTransceiver('video', {direction: 'recvonly'});
                const inactive = pc.addTransceiver('video', {direction: 'inactive'});
                const stream = document.querySelector('canvas').captureStream();
                const track = stream.getVideoTracks()[0];
                const first = pc.addTrack(track, stream);
                const second = pc.addTrack(track.clone(), stream);
                document.title = [first === receiver.sender, first.track === track,
                  receiver.direction, second === inactive.sender, inactive.direction,
                  pc.getTransceivers().length].join(',');
                pc.close();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,sendrecv,true,sendonly,4")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func addingMediaKeepsTheNegotiatedDataSectionAndMID() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const a = new RTCPeerConnection();
                  const b = new RTCPeerConnection();
                  a.createDataChannel('text');
                  const first = await a.createOffer();
                  await a.setLocalDescription(first);
                  await b.setRemoteDescription(first);
                  await b.setLocalDescription(await b.createAnswer());
                  await a.setRemoteDescription(b.localDescription);
                  for (const pc of [a,b]) {
                    pc.addTransceiver('audio');
                    pc.addTransceiver('video');
                  }
                  const next = await a.createOffer();
                  await a.setLocalDescription(next);
                  await b.setRemoteDescription(next);
                  const answer = await b.createAnswer();
                  await b.setLocalDescription(answer);
                  await a.setRemoteDescription(answer);
                  const sections = d => d.sdp.split('m=').slice(1).map(m =>
                    m.split(' ')[0] + ':' + m.split('a=mid:')[1].split('\\r')[0]).join(',');
                  document.title = [next, answer, await b.createOffer()].map(sections).join('|');
                  a.close();
                  b.close();
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title == Array(repeating: "application:0,audio:1,video:2", count: 3).joined(separator: "|")
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func renegotiationAddsTracksToExistingRemoteStreamsAndRemovesDisassociatedTracks() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const source = new RTCPeerConnection();
                  const destination = new RTCPeerConnection();
                  const shared = new MediaStream();
                  const firstSender = source.addTransceiver("audio", {
                    direction: "sendonly", streams: [shared]
                  }).sender;
                  const observed = [];
                  let remoteStream;
                  destination.ontrack = event => {
                    remoteStream ??= event.streams[0];
                    observed.push([event.track.kind, event.streams[0] === remoteStream].join(":"));
                  };

                  const offer = await source.createOffer();
                  await source.setLocalDescription(offer);
                  await destination.setRemoteDescription(offer);
                  const answer = await destination.createAnswer();
                  await destination.setLocalDescription(answer);
                  await source.setRemoteDescription(answer);

                  const removedTracks = [];
                  const addedTracks = [];
                  remoteStream.onremovetrack = event => removedTracks.push(event.track);
                  remoteStream.onaddtrack = event => addedTracks.push(event.track);
                  source.addTransceiver("video", { direction: "sendonly", streams: [shared] });
                  const added = await source.createOffer();
                  await source.setLocalDescription(added);
                  await destination.setRemoteDescription(added);

                  firstSender.setStreams();
                  const removed = await source.createOffer();
                  await source.setLocalDescription(removed);
                  await destination.setRemoteDescription(removed);

                  firstSender.setStreams(shared);
                  const rejoined = await source.createOffer();
                  await source.setLocalDescription(rejoined);
                  await destination.setRemoteDescription(rejoined);

                  const inactive = {
                    type: "offer",
                    sdp: rejoined.sdp.replace("m=audio 9 ", "m=audio 0 ")
                  };
                  await destination.setRemoteDescription(inactive);

                  const receivers = destination.getReceivers();
                  const audio = receivers.find(receiver => receiver.track.kind === "audio").track;
                  const video = receivers.find(receiver => receiver.track.kind === "video").track;
                  document.title = [
                    observed.join(",") === "audio:true,video:true,audio:true",
                    remoteStream.id === shared.id,
                    remoteStream.getTracks().map(track => track.kind).join(",") === "video",
                    removedTracks.length === 2 && removedTracks.every(track => track === audio),
                    addedTracks.length === 2 && addedTracks[0] === video && addedTracks[1] === audio,
                    receivers.length === 2
                  ].join(",");
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func senderRemovalKeepsTheSenderAndTransceiverObservable() throws {
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: nil)
        let transceiver = ScriptRTCRtpTransceiver(kind: "audio", sender: sender, receiver: receiver)
        let peer = ScriptRTCRtpPeerState()
        peer.addTransceiver(transceiver)

        #expect(try !peer.removeSender(sender))

        #expect(peer.senders().count == 1)
        #expect(peer.receivers().count == 1)
        #expect(sender.trackObject == nil)
        #expect(transceiver.stopped == false)
        #expect(transceiver.direction == "sendrecv")
    }

    @Test func removingOneOfTwoVideoSendersOnlyStopsSendingOnItsOwnSection() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const pc = new RTCPeerConnection();
                  const camera = pc.addTransceiver("video");
                  const display = pc.addTransceiver("video", { direction: "sendonly" });
                  await camera.sender.replaceTrack(display.receiver.track);
                  await display.sender.replaceTrack(camera.receiver.track);
                  const other = new RTCPeerConnection();
                  other.removeTrack(camera.sender);
                  pc.removeTrack(display.sender);
                  const sections = (await pc.createOffer()).sdp.split("m=video");
                  const keptCamera = camera.sender.track === display.receiver.track;
                  pc.removeTrack(camera.sender);
                  document.title = [
                    keptCamera, sections[1].includes("a=sendrecv"),
                    sections[2].includes("a=inactive"), display.sender.track === null,
                    camera.direction === "recvonly", pc.getSenders().length === 2
                  ].join(",");
                  pc.close();
                  other.close();
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func transceiverDirectionRequiresValidLiveDirection() throws {
        let sender = ScriptRTCRtpSender(kind: "video", trackObject: nil, streamObjects: [])
        let receiver = ScriptRTCRtpReceiver(kind: "video", trackObject: nil)
        let transceiver = ScriptRTCRtpTransceiver(kind: "video", sender: sender, receiver: receiver)

        try transceiver.setDirection("recvonly")
        #expect(transceiver.direction == "recvonly")
        #expect(throws: JSError.self) { try transceiver.setDirection("duplex") }

        transceiver.stop()
        #expect(transceiver.stopped)
        #expect(transceiver.direction == "inactive")
        #expect(transceiver.currentDirection == "inactive")
        #expect(throws: JSHostException.self) { try transceiver.setDirection("sendonly") }
    }

    @Test func changedRTPStateNotifiesItsOwningPeerOncePerMutation() throws {
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: nil)
        let transceiver = ScriptRTCRtpTransceiver(kind: "audio", sender: sender, receiver: receiver)
        let peer = ScriptRTCRtpPeerState()
        var mutations = 0
        peer.onMutation = { mutations += 1 }
        peer.addTransceiver(transceiver)

        try transceiver.setDirection("recvonly")
        try transceiver.setDirection("recvonly")
        let codec = try #require(ScriptRTCRtpCodecCapability.capabilities(for: "audio")?.first)
        try transceiver.setCodecPreferences([codec])
        transceiver.stop()
        transceiver.stop()
        try transceiver.setCodecPreferences([codec])

        // WebRTC's setCodecPreferences algorithm changes its own preferred
        // codec slot; it does not update the negotiation-needed flag. It also
        // has no stopped-transceiver exception.
        #expect(mutations == 2)
        #expect(transceiver.preferredCodecs == [codec])
    }

    @Test func replacingACompatibleSenderTrackRefreshesMediaWithoutNegotiation() throws {
        let context = JSContext()
        guard case .object(let first) = try context.evaluate("({})"),
            case .object(let second) = try context.evaluate("({})")
        else {
            Issue.record("Expected object values")
            return
        }
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: nil)
        let transceiver = ScriptRTCRtpTransceiver(kind: "audio", sender: sender, receiver: receiver)
        let peer = ScriptRTCRtpPeerState()
        var changes = 0
        var mutations = 0
        peer.onTrackChanged = { changes += 1 }
        peer.onMutation = { mutations += 1 }
        peer.addTransceiver(transceiver)

        try sender.replaceTrack(first, kind: "audio")
        try sender.replaceTrack(second, kind: "audio")
        try sender.replaceTrack(nil, kind: nil)

        #expect(changes == 3)
        #expect(mutations == 0)
    }

    @Test func incomingAudioKeepsDecodingAcrossSenderChangesWithoutDocumentTasks() async throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let track = ScriptMediaTrack(kind: .audio, events: events)
        guard case .object(let object) = try context.evaluate("({})") else {
            Issue.record("Expected track object")
            return
        }
        object.hostState = track
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: object)
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let transport = PeerTransport(identity: identity, interfacePolicy: .loopbackOnly)
        let bridge = ScriptRTCMediaBridge(transport: transport)
        // The transport acquires this callback before SDP configures a receiver.
        let receive = bridge.receiveFrame
        defer {
            bridge.remove(mid: "0", sender: sender, receiver: receiver)
            transport.close()
            context.invalidate()
        }
        let samples = Mutex(0)
        let resume = DispatchSemaphore(value: 0)
        track.addIncomingFrameHandler(for: receiver) { frame in
            guard case .audio(let pcm, _) = frame else { return }
            let first = samples.withLock { total in
                defer { total += pcm.samples.count }
                return total == 0
            }
            if first { _ = resume.wait(timeout: .now() + 2) }
        }
        bridge.configure(
            mid: "0",
            codec: .pcmu,
            remoteSSRC: 42,
            sender: sender,
            receiver: receiver,
            sends: false,
            receives: true
        )
        let frame = RTPFrame(timestamp: 0, payload: Data(repeating: 0xff, count: 160))
        receive("unknown", frame)
        receive("0", frame)
        for _ in 0..<100 {
            if samples.withLock({ $0 > 0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(samples.withLock { $0 } == 160)
        // Leave the second frame queued on the serial decoder while the
        // sender starts. Its receiver and SSRC have not changed.
        receive("0", RTPFrame(timestamp: 160, payload: frame.payload))
        try sender.replaceTrack(object, kind: "audio")
        bridge.configure(
            mid: "0",
            codec: .pcmu,
            remoteSSRC: 42,
            sender: sender,
            receiver: receiver,
            sends: true,
            receives: true
        )
        resume.signal()
        for _ in 0..<100 {
            if samples.withLock({ $0 >= 320 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(samples.withLock { $0 } == 320)
    }

    @Test func mediaBridgeBindsOnlyNegotiatedSendAndReceiveDirections() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let source = FrameSource()
        let localTrack = ScriptMediaTrack(kind: .audio, source: source, events: events)
        let remoteTrack = ScriptMediaTrack(kind: .audio, events: events)
        guard case .object(let localTrackObject) = try context.evaluate("({})"),
            case .object(let remoteTrackObject) = try context.evaluate("({})"),
            case .object(let senderObject) = try context.evaluate("({})")
        else {
            Issue.record("Expected host objects")
            return
        }
        localTrackObject.hostState = localTrack
        remoteTrackObject.hostState = remoteTrack
        senderObject.hostState = nil
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: localTrackObject, streamObjects: [])
        sender.wrapperObject = senderObject
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: remoteTrackObject)
        receiver.setTrack(remoteTrackObject, streams: [])
        var delivered = 0
        let retiredSink = remoteTrack.makeIncomingFrameSink { _ in delivered += 1 }
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let transport = PeerTransport(identity: identity, interfacePolicy: .loopbackOnly)
        let bridge = ScriptRTCMediaBridge(transport: transport)
        defer {
            bridge.remove(mid: "0", sender: sender, receiver: receiver)
            transport.close()
            context.invalidate()
        }

        bridge.configure(
            mid: "0",
            codec: .opus,
            remoteSSRC: nil,
            sender: sender,
            receiver: receiver,
            sends: false,
            receives: false
        )
        #expect(source.handlers.isEmpty)
        retiredSink.deliver(
            .audio(try RTCPCMFrame(samples: [1], sampleRate: 8_000, channelCount: 1), timestamp: 0)
        )
        #expect(delivered == 0)

        bridge.configure(
            mid: "0",
            codec: .opus,
            remoteSSRC: nil,
            sender: sender,
            receiver: receiver,
            sends: true,
            receives: false
        )
        #expect(source.handlers.isEmpty)
        bridge.transportStateChanged(mid: "0", state: .active)
        #expect(source.handlers.count == 1)
        bridge.transportStateChanged(mid: "0", state: .stopped)
        #expect(source.handlers.isEmpty)
        bridge.transportStateChanged(mid: "0", state: .active)
        #expect(source.handlers.count == 1)
    }

    @Test func senderRejectsAStaleParametersTransaction() throws {
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        #expect(throws: JSHostException.self) {
            try sender.setEncodings([.init()], transactionID: "old-transaction")
        }

        let encoding = ScriptRTCRtpSender.Encoding(rid: "low", active: false, maxBitrate: 24_000)
        try sender.setEncodings([encoding], transactionID: sender.transactionID)
        #expect(sender.encodings == [encoding])
    }

    @Test func senderRejectsTracksOfAnotherMediaKind() throws {
        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        #expect(throws: JSError.self) { try sender.replaceTrack(nil, kind: "video") }
        try sender.replaceTrack(nil, kind: nil)
    }

    @Test func dtmfSenderSurfaceValidationAndNegotiatedState() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const errName = fn => {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  };
                  const pc = new RTCPeerConnection();
                  const audioTx = pc.addTransceiver("audio", { direction: "sendonly" });
                  const videoTx = pc.addTransceiver("video", { direction: "sendonly" });
                  // Accessing sender.dtmf without holding a JS local reference must preserve wrapper identity and handlers.
                  const handler = () => {};
                  audioTx.sender.dtmf.ontonechange = handler;
                  audioTx.sender.dtmf.marker = 42;
                  const unretainedOk = audioTx.sender.dtmf.ontonechange === handler
                    && audioTx.sender.dtmf.marker === 42;
                  const dtmf = audioTx.sender.dtmf;
                  const sameInstance = audioTx.sender.dtmf === dtmf && unretainedOk;
                  const videoNull = videoTx.sender.dtmf === null;
                  const nonConstructible = errName(() => new RTCDTMFSender()) === "TypeError";
                  const beforeNeg = !dtmf.canInsertDTMF
                    && errName(() => dtmf.insertDTMF("123")) === "InvalidStateError";

                  // Negotiate sendonly audio transceiver so canInsertDTMF becomes true.
                  const answerer = new RTCPeerConnection();
                  const offer = await pc.createOffer();
                  await pc.setLocalDescription(offer);
                  await answerer.setRemoteDescription(offer);
                  const answer = await answerer.createAnswer();
                  await answerer.setLocalDescription(answer);
                  await pc.setRemoteDescription(answer);

                  const afterNeg = dtmf.canInsertDTMF;
                  const badChar = errName(() => dtmf.insertDTMF("12X")) === "InvalidCharacterError";
                  dtmf.insertDTMF("1a#,");
                  const normalized = dtmf.toneBuffer === "1A#,";
                  dtmf.insertDTMF("");
                  const cleared = dtmf.toneBuffer === "";

                  const customEvent = new RTCDTMFToneChangeEvent("tonechange", { tone: "9" });
                  const defaultEvent = new RTCDTMFToneChangeEvent("tonechange");
                  const eventOk = customEvent instanceof Event
                    && customEvent instanceof RTCDTMFToneChangeEvent
                    && customEvent.tone === "9"
                    && defaultEvent.tone === ""
                    && !customEvent.bubbles
                    && !customEvent.cancelable;

                  audioTx.stop();
                  const afterStop = !dtmf.canInsertDTMF
                    && errName(() => dtmf.insertDTMF("1")) === "InvalidStateError";

                  document.title = [
                    dtmf instanceof RTCDTMFSender,
                    dtmf instanceof EventTarget,
                    sameInstance,
                    videoNull,
                    nonConstructible,
                    beforeNeg,
                    afterNeg,
                    badChar,
                    normalized,
                    cleared,
                    eventOk,
                    afterStop,
                  ].join(",");
                  pc.close();
                  answerer.close();
                })();
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,true,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func dtmfSenderClampsTimingFiresToneSequenceWithCommaPauseAndReplacesBuffer() throws {
        final class ManualClock: @unchecked Sendable {
            var current = ContinuousClock.now
        }
        let clock = ManualClock()
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { clock.current })
        let dtmfArtifacts = ScriptRTCDTMFBindings.install(in: context, events: events)
        defer {
            timers.cancelAll()
            context.invalidate()
        }

        let sender = ScriptRTCRtpSender(kind: "audio", trackObject: nil, streamObjects: [])
        let receiver = ScriptRTCRtpReceiver(kind: "audio", trackObject: nil)
        let transceiver = ScriptRTCRtpTransceiver(kind: "audio", sender: sender, receiver: receiver)
        transceiver.updateNegotiated(mid: "0", currentDirection: "sendrecv")

        let dtmf = ScriptRTCDTMFSender(
            sender: sender,
            context: context,
            events: events,
            timers: timers,
            toneEventPrototype: dtmfArtifacts.toneEventPrototype,
            toneSlot: dtmfArtifacts.toneSlot
        )
        let wrapper = context.makeHostObject(prototype: dtmfArtifacts.senderPrototype)
        wrapper.hostState = dtmf
        dtmf.wrapperObject = wrapper
        sender.dtmfSender = dtmf

        // Install JS ontonechange listener recording (tone, elapsedMs).
        context.globalObject["dtmf"] = .object(wrapper)
        try context.evaluate(
            """
            globalThis.tones = [];
            dtmf.ontonechange = e => { globalThis.tones.push(e.tone); };
            """
        )

        func advance(by duration: Duration) throws {
            clock.current += duration
            while let next = timers.nextDeadline, next <= clock.current {
                try timers.runNext(in: context)
            }
        }
        func recordedTones() throws -> String {
            guard case .string(let value) = try context.evaluate("globalThis.tones.join('|')") else {
                return ""
            }
            return value.text
        }

        // Clamping: duration clamped to [40, 6000], interToneGap clamped to >= 30.
        try dtmf.insertDTMF("1", duration: 10, interToneGap: 5)
        #expect(dtmf.lastDurationMs == 40)
        #expect(dtmf.lastInterToneGapMs == 30)
        try dtmf.insertDTMF("1,b", duration: 99_999, interToneGap: 10)
        #expect(dtmf.lastDurationMs == 6000)
        #expect(dtmf.lastInterToneGapMs == 30)
        #expect(dtmf.toneBuffer == "1,B")

        // Play "1" at t=0, pause 2000ms for ",", play "B", then final "".
        try advance(by: .zero)
        #expect(try recordedTones() == "1")
        #expect(dtmf.toneBuffer == ",B")

        // After 6030ms (duration + gap), "," is dequeued (2000ms pause, no tonechange emitted).
        try advance(by: .milliseconds(6029))
        #expect(try recordedTones() == "1")
        try advance(by: .milliseconds(1))
        #expect(try recordedTones() == "1")
        #expect(dtmf.toneBuffer == "B")

        // After 1999ms, still pausing; at 2000ms, "B" fires.
        try advance(by: .milliseconds(1999))
        #expect(try recordedTones() == "1")
        try advance(by: .milliseconds(1))
        #expect(try recordedTones() == "1|B")
        #expect(dtmf.toneBuffer == "")

        // Final empty tonechange fires after duration + gap.
        try advance(by: .milliseconds(6030))
        #expect(try recordedTones() == "1|B|")

        // Replacing toneBuffer mid-playout cancels old sequence.
        try context.evaluate("globalThis.tones = [];")
        try dtmf.insertDTMF("123", duration: 50, interToneGap: 50)
        try advance(by: .zero)
        #expect(try recordedTones() == "1")
        try dtmf.insertDTMF("9", duration: 40, interToneGap: 30)
        try advance(by: .zero)
        #expect(try recordedTones() == "1|9")
        try advance(by: .milliseconds(70))
        #expect(try recordedTones() == "1|9|")
        // Old pending timer from "123" must not fire.
        try advance(by: .milliseconds(500))
        #expect(try recordedTones() == "1|9|")
    }
}
