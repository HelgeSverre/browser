import AVFAudio
import CoreVideo
import Foundation
import Networking
import Synchronization
import Testing
import WebRTC

@testable import Web

@Suite("Media Capture and Streams")
struct MediaStreamTests {
    @Test func remoteAudioRendersAcrossPacketBoundariesAndRecoversAfterSilence() throws {
        let source = RemoteAudioBuffer()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3))
        buffer.frameLength = 3
        let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let channels = try #require(buffer.floatChannelData)
        let packet = try RTCPCMFrame(
            samples: [16_384, -16_384, -32_768, 0],
            sampleRate: 48_000,
            channelCount: 2
        )
        #expect(source.render(3, into: buffers) == 0)
        source.enqueue(packet)
        source.enqueue(packet)
        #expect(source.render(3, into: buffers) == 3)
        #expect(Array(UnsafeBufferPointer(start: channels[0], count: 3)) == [0.5, -1, 0.5])
        #expect(Array(UnsafeBufferPointer(start: channels[1], count: 3)) == [-0.5, 0, -0.5])
        #expect(source.render(3, into: buffers) == 1)
        #expect(Array(UnsafeBufferPointer(start: channels[0], count: 3)) == [-1, 0, 0])
        source.enqueue(packet)
        #expect(source.render(3, into: buffers) == 2)
        #expect(channels[1][0] == -0.5)
    }

    private final class TestCaptureSource: ScriptMediaCaptureSource {
        private(set) var stopped = false
        var audioSettings: ScriptAudioSettings?
        func configureAudio(_ settings: ScriptAudioSettings) throws { audioSettings = settings }
        var videoSettings: ScriptVideoSettings?
        func configureVideo(_ settings: ScriptVideoSettings) throws { videoSettings = settings }
        func stop() { stopped = true }
    }

    private final class TestCaptureProvider: @unchecked Sendable, ScriptMediaCaptureProvider {
        private var granted: Bool
        private(set) var permissionRequests = 0
        /// Frames ask from their own threads.
        private let recordedRequesters = Mutex<[ScriptMediaRequester]>([])
        var requesters: [ScriptMediaRequester] { recordedRequesters.withLock { $0 } }
        let source = TestCaptureSource()
        var processingAvailable = true
        private(set) var selectedDeviceIDs: [ScriptMediaCaptureKind: String] = [:]
        private let completesOnBackgroundQueue: Bool

        init(granted: Bool = false, completesOnBackgroundQueue: Bool = false) {
            self.granted = granted
            self.completesOnBackgroundQueue = completesOnBackgroundQueue
        }

        func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
            granted ? "granted" : "prompt"
        }

        func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
            -> [ScriptMediaDevice]
        {
            recordedRequesters.withLock { $0.append(requester) }
            return kinds.flatMap { kind in
                ["first", "second"].map { id in
                    var modes = [ScriptVideoMode(width: 640, height: 480, frameRates: 15...30)]
                    if id == "second" { modes.append(.init(width: 1280, height: 720, frameRates: 30...60)) }
                    return ScriptMediaDevice(
                        kind: kind,
                        deviceID: id,
                        groupID: "group-" + id,
                        label: "Test input",
                        videoModes: kind == .video ? modes : [],
                        facingMode: kind == .video ? (id == "first" ? .user : .environment) : nil,
                        audioModes: kind == .audio
                            ? [false, true].map { processed in
                                ScriptAudioSettings(
                                    sampleRate: id == "first" ? 44_100 : 48_000,
                                    sampleSize: 16,
                                    channelCount: 1,
                                    latency: 0.01,
                                    echoCancellation: processed,
                                    autoGainControl: processed,
                                    noiseSuppression: processed,
                                    voiceIsolation: false
                                )
                            } : []
                    )
                }
            }
        }

        func requestPermission(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            completion: @escaping (Bool) -> Void
        ) {
            permissionRequests += 1
            granted = true
            if completesOnBackgroundQueue {
                DispatchQueue.global().sync { completion(true) }
            } else {
                completion(true)
            }
        }

        func startCapture(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
        ) throws -> [(
            kind: ScriptMediaCaptureKind, deviceID: String, label: String,
            source: (any ScriptMediaCaptureSource)?
        )] {
            selectedDeviceIDs = selections.mapValues(\.deviceID)
            if !processingAvailable, selections[.audio]?.audio?.echoCancellation == true {
                throw ScriptMediaCaptureError.audioProcessingUnavailable
            }
            source.videoSettings = selections[.video]?.video
            source.audioSettings = selections[.audio]?.audio
            return kinds.map { ($0, selectedDeviceIDs[$0] ?? "first", "Test input", source) }
        }
    }

    @Test func mediaDevicesAreSecureAndDenyCaptureWithoutShellGrant() async throws {
        let secure = Page(
            html: """
                <script>
                const devices = navigator.mediaDevices;
                const stream = new MediaStream();
                const constrained = new OverconstrainedError("width", "outside supported range");
                navigator.mediaDevices.getUserMedia({ audio: true }).then(
                  () => document.title = "granted",
                  error => document.title = [
                    devices === navigator.mediaDevices,
                    stream.active,
                    stream.getTracks().length,
                    error.name,
                    error instanceof DOMException,
                    constrained instanceof DOMException,
                    constrained.name,
                    constrained.constraint
                  ].join(",")
                );
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { secure.close() }
        try await secure.prepare(session: BrowserSession())
        #expect(secure.title == "true,false,0,NotAllowedError,true,true,OverconstrainedError,width")
        #expect(secure.diagnostics.isEmpty)

        let insecure = Page(
            html: "<script>document.title = typeof navigator.mediaDevices;</script>",
            url: URL(string: "http://media.example.test/")!
        )
        defer { insecure.close() }
        try await insecure.prepare(session: BrowserSession())
        #expect(insecure.title == "undefined")
        #expect(insecure.diagnostics.isEmpty)
    }

    @Test func streamsRetainTracksAndCloneIndependently() async throws {
        let page = Page(
            html: "<script>document.title = 'ready';</script>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        let track = try ScriptMedia.makeRemoteTrack(kind: .audio, in: bridge)
        bridge.context.setHostFunction("mediaTrack") { _ in .object(track) }
        let result = try bridge.context.evaluate(
            """
            const source = mediaTrack();
            const stream = new MediaStream([source]);
            let changes = 0;
            stream.onremovetrack = () => changes++;
            const cloned = stream.clone();
            stream.removeTrack(source);
            [
              stream.active, stream.getAudioTracks().length, stream.getVideoTracks().length,
              cloned.getTracks().length, cloned.getTracks()[0] !== source,
              cloned.getTracks()[0].kind, changes
            ].join(",");
            """
        )
        #expect(result.description == "false,0,0,1,true,audio,1")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func contentHintAcceptsOnlyHintsOfTheTrackKindAndSurvivesCloning() async throws {
        let page = Page(
            html: "<script>document.title = 'ready';</script>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        let audio = try ScriptMedia.makeRemoteTrack(kind: .audio, in: bridge)
        let video = try ScriptMedia.makeRemoteTrack(kind: .video, in: bridge)
        bridge.context.setHostFunction("audioTrack") { _ in .object(audio) }
        bridge.context.setHostFunction("videoTrack") { _ in .object(video) }
        let result = try bridge.context.evaluate(
            """
            const a = audioTrack(), v = videoTrack();
            const log = [a.contentHint === "", v.contentHint === ""];
            a.contentHint = "speech"; log.push(a.contentHint);
            a.contentHint = "motion"; log.push(a.contentHint);
            a.contentHint = "bogus"; log.push(a.contentHint);
            v.contentHint = "detail"; log.push(v.contentHint);
            v.contentHint = "music"; log.push(v.contentHint);
            log.push(a.clone().contentHint, v.clone().contentHint);
            a.contentHint = ""; log.push(a.contentHint === "");
            const get = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(a), "contentHint");
            try { get.get.call({}); } catch (e) { log.push(e instanceof TypeError); }
            log.join(",");
            """
        )
        #expect(result.description == "true,true,speech,speech,speech,detail,detail,speech,detail,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    /// The site's answer covers its frames where the page's policy delegates the device. Each frame still
    /// gets device identifiers of its own.
    @Test func aFrameUsesTheAnswerOfItsSiteWhereThePolicyDelegatesTheDevice() async throws {
        let provider = TestCaptureProvider(granted: true)
        let page = Page(
            html: """
                <script>
                const results = {};
                onmessage = ({ data }) => {
                  results[data.name] = data.result;
                  if (Object.keys(results).length === 3)
                    document.title = ["first", "second", "other"].map(name => results[name]).join("|");
                };
                </script>
                \(["first", "second", "other"].map { name in
                    """
                    <iframe sandbox="allow-scripts" allow="\(name == "other" ? "" : "camera *")" srcdoc="<script>
                    Promise.all([
                      navigator.permissions.query({ name: 'camera' }), navigator.mediaDevices.enumerateDevices()
                    ]).then(([status, devices]) => parent.postMessage(
                      { name: '\(name)', result: status.state + ':' + devices.map(device => device.kind) }, '*'));
                    </script>"></iframe>
                    """
                }.joined())
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) { $0.title.contains("|") }
        #expect(page.title == "granted:videoinput,videoinput|granted:videoinput,videoinput|denied:")
        #expect(provider.requesters.allSatisfy { $0.site == "https://media.example.test" })
        // The frame without the camera policy never asks for devices.
        #expect(Set(provider.requesters.map(\.origin)).count == 2)
    }

    /// Media Capture §9.2: a page without a grant learns that a kind of input exists, not which.
    @Test func devicesStayAnonymousUntilTheUserGrantsAccess() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const list = async () => (await navigator.mediaDevices.enumerateDevices())
                    .filter(device => device.kind !== "audiooutput")
                    .map(device => [device.kind, device.deviceId, device.label, device.groupId].join(":"));
                  const before = await list();
                  await navigator.mediaDevices.getUserMedia({ audio: true });
                  document.title = before + "|" + (await list()).length;
                })();
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = TestCaptureProvider()
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) { $0.title.contains("|") }
        #expect(page.title == "audioinput:::,videoinput:::|4")
    }

    @Test func userMediaRequestsAnExplicitShellGrantBeforeOpeningTheTrack() async throws {
        let provider = TestCaptureProvider()
        let page = Page(
            html: """
                <script>
                navigator.mediaDevices.getUserMedia({ audio: true }).then(stream => {
                  const track = stream.getAudioTracks()[0];
                  document.title = [track.kind, track.readyState].join(",");
                  track.stop();
                });
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)

        #expect(provider.permissionRequests == 1)
        #expect(page.title == "audio,live")
        #expect(provider.source.stopped)
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["audio", "video"], [false, true])
    func discardingDocumentStopsCaptureWithLiveClones(kind: String, detach: Bool) async throws {
        let provider = TestCaptureProvider(granted: true)
        let page = Page(
            html: """
                <script>
                navigator.mediaDevices.getUserMedia({ \(kind): true }).then(stream => {
                  window.copy = stream.clone();
                  stream.getTracks()[0].stop();
                  location.hash = 'preview';
                  document.title = copy.getTracks()[0].readyState;
                });
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        try #require(page.title == "live")
        #expect(!provider.source.stopped)

        if detach { page.detach() } else { page.close() }
        #expect(provider.source.stopped)
    }

    @Test func userMediaSelectsARequestedInputAndReportsItsDeviceID() async throws {
        let provider = TestCaptureProvider()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const stream = await navigator.mediaDevices.getUserMedia({video: {deviceId: {exact: "second"}}});
                  const track = stream.getVideoTracks()[0];
                  let rejected = false;
                  try {
                    await navigator.mediaDevices.getUserMedia({video: {deviceId: {exact: "missing"}}});
                  } catch (error) { rejected = error.name === "OverconstrainedError" && error.constraint === "deviceId"; }
                  const input = (await navigator.mediaDevices.enumerateDevices()).find(d => d.deviceId === "second");
                  const grouped = input.groupId === track.getSettings().groupId && input.groupId === track.getCapabilities().groupId;
                  let missing;
                  try {
                    await navigator.mediaDevices.getUserMedia({
                      video: {deviceId: {exact: "first"}, width: {min: 800}}
                    });
                  } catch (error) { missing = error.constraint; }
                  const required = await navigator.mediaDevices.getUserMedia({video: {facingMode: {exact: "user"}}});
                  const front = required.getVideoTracks()[0];
                  if (front.getSettings().deviceId !== "first" || front.getSettings().facingMode !== "user")
                    throw new Error("required orientation");
                  front.stop();
                  const preferred = await navigator.mediaDevices.getUserMedia({video: {facingMode: "environment"}});
                  if (preferred.getVideoTracks()[0].getSettings().deviceId !== "second") throw new Error("facing preference");
                  document.title = [track.getSettings().deviceId, rejected, missing, grouped].join("|");
                  track.stop();
                })();
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "second|true|width|true")
        #expect(provider.selectedDeviceIDs[.video] == "second")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func userMediaSettlesBackgroundPermissionRepliesOnTheDocumentQueue() async throws {
        let provider = TestCaptureProvider(completesOnBackgroundQueue: true)
        let page = Page(
            html: """
                <script>
                navigator.mediaDevices.getUserMedia({ video: true }).then(stream => {
                  document.title = stream.getVideoTracks()[0].readyState;
                  stream.getTracks()[0].stop();
                });
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)

        #expect(provider.permissionRequests == 1)
        #expect(page.title == "live")
        #expect(provider.source.stopped)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func unavailableProcessingRespectsRequiredAudioConstraints() async throws {
        let provider = TestCaptureProvider(granted: true)
        provider.processingAvailable = false
        let page = Page(
            html: """
                <script>
                async function capture(options) {
                  try {
                    const audio = {deviceId: {exact: "second"}, ...options};
                    const stream = await navigator.mediaDevices.getUserMedia({audio});
                    const track = stream.getAudioTracks()[0];
                    const settings = track.getSettings();
                    track.stop();
                    return [settings.deviceId, settings.echoCancellation, settings.noiseSuppression].join();
                  } catch (e) { return e.name; }
                }
                (async () => {
                  document.title = [
                    await capture({echoCancellation: true}),
                    await capture({echoCancellation: {exact: true}}),
                    await capture({echoCancellation: true, noiseSuppression: {exact: true}})
                  ].join("|");
                })();
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "second,false,false|NotReadableError|NotReadableError")
    }

    @Test func audioSettingsRespectRequiredFormatsAndSharedSourceProcessing() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const request = {
                    sampleRate: {min: 48000}, sampleSize: 16, channelCount: {exact: 1},
                    latency: {max: 0.02}, echoCancellation: {exact: true}, voiceIsolation: false
                  };
                  const stream = await navigator.mediaDevices.getUserMedia({audio: request});
                  const track = stream.getAudioTracks()[0];
                  const clone = track.clone();
                  const caps = track.getCapabilities();
                  function check(ok, name) { if (!ok) throw new Error(name); }
                  check(track.getSettings().deviceId === "second" && track.getSettings().sampleRate === 48000 &&
                    track.getSettings().autoGainControl && track.getSettings().latency === 0.01, "audio mode");
                  check(caps.channelCount.max === 1 && caps.voiceIsolation.join() === "false" &&
                    caps.echoCancellation.length === 2, "audio capabilities");
                  request.sampleRate.min = 1;
                  check(track.getConstraints().sampleRate.min === 48000, "snapshot");
                  async function reject(constraints, name) {
                    try { await track.applyConstraints(constraints); }
                    catch (e) {
                      check(e.name === "OverconstrainedError" && e.constraint === name, name);
                      return;
                    }
                    throw new Error("accepted " + name);
                  }
                  await reject({echoCancellation: {exact: false}}, "echoCancellation");
                  await reject({latency: {max: 0.001}}, "latency");
                  check(track.getSettings().echoCancellation, "rejection changed shared source");
                  clone.stop();
                  check(!("sampleRate" in clone.getSettings()), "ended settings");
                  await reject({echoCancellation: {exact: "remote-only"}}, "echoCancellation");
                  await track.applyConstraints({
                    echoCancellation: {ideal: "remote-only"},
                    advanced: [{sampleSize: 24, autoGainControl: true}, {noiseSuppression: false}]
                  });
                  check(track.getConstraints().echoCancellation.ideal === "remote-only" &&
                    !track.getSettings().noiseSuppression && !track.getSettings().echoCancellation, "advanced");
                  track.stop();
                  document.title = "complete";
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = TestCaptureProvider()
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "complete")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func videoConstraintsSelectACompatibleModeAndApplyAtomically() async throws {
        let provider = TestCaptureProvider()
        let page = Page(
            html: """
                <script>
                (async () => {
                  let reads = 0;
                  const stream = await navigator.mediaDevices.getUserMedia({
                    get video() {
                      reads++;
                      return { width: {min: 800}, height: 720, frameRate: {ideal: 50} };
                    }
                  });
                  const track = stream.getVideoTracks()[0];
                  const settings = track.getSettings();
                  const capabilities = track.getCapabilities();
                  function check(ok, rule) { if (!ok) throw new Error(rule); }
                  async function reject(request, name) {
                    try { await track.applyConstraints(request); }
                    catch (e) {
                      check(e.name === "OverconstrainedError" && e.constraint === name, name);
                      return;
                    }
                    throw new Error("accepted impossible " + name);
                  }
                  check(reads === 1 && settings.deviceId === "second", "input selection");
                  check(settings.width === 1280 && settings.height === 720 &&
                        settings.frameRate === 50, "initial capture");
                  check(capabilities.width.min === 640 && capabilities.frameRate.max === 60, "capabilities");
                  await track.applyConstraints({width: {exact: 640}, frameRate: {min: 25, max: 28}});
                  const snapshot = track.getConstraints();
                  snapshot.width.exact = 100;
                  const clone = track.clone();
                  await reject({height: {min: 2000}}, "height");
                  await reject({width: {exact: 1280}}, "width");
                  const otherGroup = "different".repeat(100);
                  await reject({groupId: {exact: otherGroup}}, "groupId");
                  await reject({facingMode: {exact: "user"}}, "facingMode");
                  await reject({resizeMode: {exact: "unknown"}}, "resizeMode");
                  check(track.getSettings().width === 640 && track.getSettings().frameRate === 28, "atomic rejection");
                  check(clone.getConstraints().width.exact === 640 &&
                        track.getConstraints().width.exact === 640, "independent snapshots");
                  clone.stop();
                  await track.applyConstraints({
                    deviceId: {exact: ["second"]},
                    groupId: {ideal: otherGroup},
                    facingMode: {exact: ["environment", "left"]},
                    advanced: [{width: 640, height: 720}, {aspectRatio: 16 / 9, frameRate: 55}]
                  });
                  check(track.getSettings().groupId === settings.groupId &&
                        track.getConstraints().groupId.ideal === otherGroup, "unmatched group preference");
                  check(Array.isArray(track.getConstraints().deviceId.exact), "singleton list");
                  check(track.getSettings().width === 1280 && track.getSettings().frameRate === 55, "advanced set");
                  await track.applyConstraints({frameRate: {exact: 30}});
                  check(track.getSettings().width === 1280, "preserve size when changing rate");
                  const ended = clone.getSettings();
                  check(ended.deviceId === "second" && ended.facingMode === "environment" &&
                        capabilities.facingMode.join() === "environment" && !("width" in ended) &&
                        clone.clone().readyState === "ended", "ended track");
                  track.stop();
                  document.title = "complete";
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "complete")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func disabledTracksProduceSilentFramesWithoutStoppingDelivery() async throws {
        let page = Page(
            html: "<script>document.title = 'ready'</script>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        let track = ScriptMediaTrack(kind: .audio, events: bridge.events)
        final class Consumer {}
        let consumer = Consumer()
        var received: [RTCPCMFrame] = []
        track.addIncomingFrameHandler(for: consumer) { frame in
            if case .audio(let pcm, _) = frame { received.append(pcm) }
        }
        let sink = track.makeIncomingFrameSink()
        let source = try RTCPCMFrame(samples: [100, -100], sampleRate: 48_000, channelCount: 1)

        sink.deliver(.audio(source, timestamp: 10))
        track.setEnabled(false)
        sink.deliver(.audio(source, timestamp: 20))
        track.setEnabled(true)
        sink.deliver(.audio(source, timestamp: 30))

        #expect(received.map(\.samples) == [[100, -100], [0, 0], [100, -100]])
        #expect(!track.ended)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func disabledVideoTracksProduceOpaqueBlackFramesWithoutStoppingDelivery() async throws {
        let page = Page(
            html: "<script>document.title = 'ready'</script>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        let track = ScriptMediaTrack(kind: .video, events: bridge.events)
        final class Consumer {}
        let consumer = Consumer()
        var received: [RTCVideoFrame] = []
        track.addIncomingFrameHandler(for: consumer) { frame in
            if case .video(let video) = frame { received.append(video) }
        }
        var createdPixelBuffer: CVPixelBuffer?
        #expect(
            CVPixelBufferCreate(nil, 1, 1, kCVPixelFormatType_32BGRA, nil, &createdPixelBuffer)
                == kCVReturnSuccess
        )
        let pixelBuffer = try #require(createdPixelBuffer)
        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        let sourceBytes = try #require(
            CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self)
        )
        sourceBytes[0] = 5
        sourceBytes[1] = 6
        sourceBytes[2] = 7
        sourceBytes[3] = 8
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        let timestamp = try RTCMediaTime(value: 900, timescale: 90_000)
        let source = RTCVideoFrame(pixelBuffer: pixelBuffer, timestamp: timestamp)
        let sink = track.makeIncomingFrameSink()

        sink.deliver(.video(source))
        track.setEnabled(false)
        sink.deliver(.video(source))
        track.setEnabled(true)
        sink.deliver(.video(source))

        func bytes(_ frame: RTCVideoFrame) -> [UInt8] {
            guard CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly) == kCVReturnSuccess,
                let base = CVPixelBufferGetBaseAddress(frame.pixelBuffer)?.assumingMemoryBound(to: UInt8.self)
            else { return [] }
            defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
            return Array(UnsafeBufferPointer(start: base, count: 4))
        }
        #expect(received.map(\.timestamp) == [timestamp, timestamp, timestamp])
        #expect(received.map(bytes) == [[5, 6, 7, 8], [0, 0, 0, 255], [5, 6, 7, 8]])
        #expect(page.diagnostics.isEmpty)
    }
}
