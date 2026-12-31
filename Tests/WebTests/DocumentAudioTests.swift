import DOM
import Foundation
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct DocumentAudioTests {
    @Test func playRequiresUserActivation() async throws {
        let page = Page(
            html: """
                <audio autoplay src="sample.wav"></audio>
                <script>
                let sound = document.querySelector("audio");
                sound.play().catch(error => document.title = error.name + "/" + sound.paused);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: makeSession())
        #expect(page.title == "NotAllowedError/true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func replacingTheSourceAbortsAPendingPlayRequest() async throws {
        let page = Page(
            html: """
                <audio src="/first.wav"></audio>
                <script>
                let sound = document.querySelector("audio");
                document.addEventListener("keydown", () => {
                  sound.play().catch(error => document.title = error.name + "/" + sound.paused);
                  sound.src = "/second.wav";
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.audio.makeOutput = { _, _ in
            Issue.record("An aborted load reached the device")
            return TestOutput()
        }
        let session = makeSession()
        try await page.prepare(session: session)
        try await pressKey(page, session)
        #expect(page.title == "AbortError/true")
        #expect(!page.isPlayingAudio)
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["pause", "replace", "fail"])
    func pendingAudioStartKeepsInputResponsive(_ action: String) async throws {
        let page = Page(
            html: """
                <title>ready/</title><audio src="/clip.wav"></audio>
                <script>
                const sound = document.querySelector("audio");
                sound.onplaying = () => document.title += "playing/";
                sound.onerror = () => document.title += "error/";
                document.addEventListener("keydown", () => {
                  if (sound.paused) {
                    sound.play().then(() => document.title += "started/",
                                      e => document.title += e.name + "/");
                  } else {
                    document.title += "input/";
                    if ("\(action)" === "replace") sound.src = "/other.wav";
                    else if ("\(action)" === "pause") sound.pause();
                  }
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = makeSession()
        let output = TestOutput()
        output.delayStart = true
        page.audio.makeOutput = { _, finished in
            output.finished = finished
            return output
        }
        try await page.prepare(session: session)
        try await pressKey(page, session)
        try await drainAudioTasks(page, session, until: { !output.pending.isEmpty })
        #expect(!page.isPlayingAudio)
        #expect(page.title == "ready/")
        try await pressKey(page, session)
        let first = try #require(output.pending.first)
        let finishFirst = try #require(output.finished)
        if action == "fail" {
            #expect(page.title == "ready/input/")
            first(false)
            try await drainAudioTasks(page, session)
            #expect(page.title == "ready/input/error/NotSupportedError/")
            #expect(!page.isPlayingAudio && !output.playing)
            return
        }
        #expect(page.title == "ready/input/AbortError/")
        #expect(!output.playing)
        try await pressKey(page, session)
        try await drainAudioTasks(page, session, until: { output.pending.count == 2 })
        first(true)
        finishFirst(true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "ready/input/AbortError/")
        #expect(!page.isPlayingAudio)
        let second = try #require(output.pending.dropFirst().first)
        second(true)
        try await drainAudioTasks(page, session)
        #expect(page.title == "ready/input/AbortError/playing/started/")
        #expect(page.isPlayingAudio && output.playing)
    }

    @Test func playbackTracksThePlayerAndReleasesItOnClose() async throws {
        let page = Page(
            html: """
                <audio><source src="/clip.wav"></audio>
                <script>
                let sound = document.querySelector("audio");
                sound.onplaying = () => document.title += "playing/";
                sound.onpause = () => document.title += "pause/";
                sound.onended = () => document.title += sound.ended;
                document.addEventListener("keydown", () => {
                  if (sound.paused) {
                    const requests = Array.from({length: 40}, () => sound.play());
                    Promise.all(requests).then(() => document.title += "started/");
                  }
                  else sound.pause();
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = makeSession()
        let output = TestOutput()
        page.audio.makeOutput = { data, finished in
            #expect(data == wave)
            output.finished = finished
            return output
        }
        try await page.prepare(session: session)
        let states = Mutex<[String]>([])
        page.observeAudio { playing, muted in
            states.withLock { $0.append("\(playing)/\(muted)") }
        }
        let audioNode = try #require(page.document.descendants.first { $0.tag == "audio" })
        #expect(audioNode.effectiveMediaPlaybackState == [.paused])
        try await pressKey(page, session)
        #expect(!page.isPlayingAudio)
        #expect(audioNode.effectiveMediaPlaybackState == [.playing, .buffering])
        try await drainAudioTasks(page, session)
        #expect(page.title == "playing/started/")
        #expect(page.isAudible && output.playing)
        #expect(audioNode.effectiveMediaPlaybackState == [.playing])
        page.toggleAudioMute()
        #expect(page.isPlayingAudio && page.isAudioMuted && !page.isAudible)
        #expect(output.playing && output.muted)
        #expect(audioNode.effectiveMediaPlaybackState == [.playing])
        try await pressKey(page, session)
        #expect(!output.playing && !page.isPlayingAudio)
        #expect(audioNode.effectiveMediaPlaybackState == [.paused])
        try await drainAudioTasks(page, session)
        try await pressKey(page, session)
        try await drainAudioTasks(page, session)
        #expect(output.playing && output.muted)
        page.toggleAudioMute()
        #expect(page.isAudible && !output.muted)
        output.finished?(true)
        try await drainAudioTasks(page, session)
        #expect(audioNode.effectiveMediaPlaybackState == [.paused])
        #expect(page.title == "playing/started/pause/playing/started/pause/true")
        #expect(!page.isPlayingAudio && !output.playing)
        #expect(
            states.withLock { $0 } == [
                "false/false", "true/false", "true/true", "false/true", "true/true", "true/false",
                "false/false",
            ]
        )
        try await pressKey(page, session)
        try await drainAudioTasks(page, session)
        #expect(output.playing)
        page.close()
        #expect(!output.playing && !page.isPlayingAudio)
        output.finished?(true)
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func attachedFrameAudioUpdatesTheTabAndSharesItsMuteState() async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<audio src='clip.wav'></audio><script>
                const sound = document.querySelector('audio');
                document.addEventListener('keydown', () => sound.play());
                </script>"></iframe>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = makeSession()
        try await page.prepare(session: session)
        let frame = try #require(page.inlineFrames.values.first)
        let output = TestOutput()
        frame.page.audio.makeOutput = { data, _ in
            #expect(data == wave)
            return output
        }
        let states = Mutex<[String]>([])
        page.observeAudio { playing, muted in
            states.withLock { $0.append("\(playing)/\(muted)") }
        }

        try await pressKey(page, session, in: frame.page)
        try await drainAudioTasks(page, session)
        #expect(output.playing)
        #expect(page.isPlayingAudio && page.isAudible)

        page.toggleAudioMute()
        #expect(page.isPlayingAudio && page.isAudioMuted && !page.isAudible)
        #expect(output.muted)
        page.toggleAudioMute()
        #expect(!page.isAudioMuted && page.isAudible)
        #expect(!output.muted)

        frame.close()
        #expect(!output.playing)
        #expect(!page.isPlayingAudio && !page.isAudible)
        #expect(
            states.withLock { $0 } == ["false/false", "true/false", "true/true", "true/false", "false/false"]
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["blocked", "redirect", "default", "mime", "missing", "corp"])
    func rejectedAudioNeverReachesTheDevice(_ path: String) async throws {
        let page = Page(
            html: """
                <audio src="/\(path)"></audio>
                <script>
                let sound = document.querySelector("audio");
                sound.onerror = () => document.title = "error/";
                document.addEventListener("keydown", () => {
                  sound.play().catch(error => document.title += error.name + "/" + sound.paused);
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let policy =
            switch path {
            case "blocked": "media-src 'none'"
            case "default": "default-src 'none'; script-src 'unsafe-inline'"
            case "redirect": "media-src 'self'"
            default: "media-src *"
            }
        let session = makeSession()
        page.audio.makeOutput = { _, _ in
            Issue.record("Blocked audio reached the player")
            return TestOutput()
        }
        try await page.prepare(session: session, policyHeaders: [policy])
        try await pressKey(page, session)
        try await drainAudioTasks(page, session)
        #expect(page.title == "error/NotSupportedError/true")
        #expect(!page.isPlayingAudio)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func localDataCanBeOpenedWithoutStartingPlayback() async throws {
        let url = URL(string: "https://example.test/")!
        let resources = Resources(base: url, session: makeSession())
        let policy = ScriptPolicy(documentURL: url, headerValues: ["media-src data:"])
        let data = try await resources.audio(
            "data:audio/wav;base64," + wave.base64EncodedString(),
            policy: policy.audioPolicy
        )
        #expect(data == wave)
        let wildcard = ScriptPolicy(documentURL: url, headerValues: ["media-src *"])
        #expect(!wildcard.audioPolicy.allows(URL(string: "data:audio/wav,")!))
        let output = try SystemAudioOutput(data: data) { _ in }
        #expect(abs(output.duration - 0.01) < 0.0001 && output.currentTime == 0)
        let (seeked, done) = AsyncStream<Void>.makeStream()
        output.seek(to: 0.005) { done.finish() }
        #expect(abs(output.currentTime - 0.005) < 0.0001)
        for await _ in seeked {}
        #expect(abs(output.currentTime - 0.005) < 0.0001)
        #expect(throws: (any Error).self) { try SystemAudioOutput(data: Data([1, 2])) { _ in } }
    }

    @Test func clickStartsLocalAudioAndElementMuteSurvivesPageMute() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try wave.write(to: directory.appending(path: "tone.wav"))
        let page = Page(
            html: """
                <button>Start</button><audio src="tone.wav"></audio>
                <script>
                let sound = document.querySelector("audio");
                document.querySelector("button").addEventListener("click", () => sound.play());
                document.addEventListener("keydown", () => sound.muted = !sound.muted);
                </script>
                """,
            url: directory.appending(path: "index.html")
        )
        let session = makeSession()
        let output = TestOutput()
        page.audio.makeOutput = { data, _ in
            #expect(data == wave)
            return output
        }
        try await page.prepare(session: session, policyHeaders: ["media-src 'self'"])
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    phase,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
        try await drainAudioTasks(page, session)
        #expect(page.isAudible && output.playing)
        try await pressKey(page, session)
        page.toggleAudioMute()
        page.toggleAudioMute()
        #expect(output.muted && !page.isAudible)
        let audioNode = try #require(page.document.descendants.first { $0.tag == "audio" })
        #expect(audioNode.effectiveMediaPlaybackState == [.playing, .muted])
        try await pressKey(page, session)
        #expect(!output.muted && page.isAudible)
        #expect(audioNode.effectiveMediaPlaybackState == [.playing])
        #expect(page.diagnostics.isEmpty)
    }

    @Test func playbackReportsItsTimelineAndAppliesSeeksVolumeAndRate() async throws {
        let page = Page(
            html: """
                <audio src="/clip.wav"></audio>
                <script>
                const sound = document.querySelector("audio");
                const log = text => document.title += text + "/";
                let step = 0, watching = false;
                for (const type of ["durationchange", "loadedmetadata", "playing", "seeking",
                                    "volumechange", "ratechange"]) {
                  sound.addEventListener(type, () => log(type));
                }
                sound.onseeked = () => log("seeked:" + sound.seeking + ":" + sound.currentTime);
                sound.onended = () => log("ended:" + sound.currentTime);
                sound.ontimeupdate = () => {
                  if (!watching) return;
                  watching = false;
                  log("timeupdate:" + sound.currentTime);
                };
                document.addEventListener("keydown", () => {
                  document.title = "";
                  switch (++step) {
                  case 1:
                    log([isNaN(sound.duration), sound.currentTime, sound.volume, sound.playbackRate,
                         sound.seeking, sound.buffered.length].join(":"));
                    sound.play();
                    break;
                  case 2:
                    log([sound.duration, sound.buffered.start(0), sound.buffered.end(0)].join(":"));
                    watching = true;
                    break;
                  case 3:
                    watching = true;
                    sound.currentTime = 3;
                    log(sound.seeking + ":" + sound.currentTime);
                    break;
                  case 4:
                    sound.volume = 0.25;
                    sound.playbackRate = 1.5;
                    try { sound.volume = 2; } catch (error) { log(error.name); }
                    log(sound.volume + ":" + sound.playbackRate);
                    break;
                  case 5:
                    log(sound.volume + ":" + sound.muted);
                    break;
                  }
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = makeSession()
        let output = TestOutput()
        output.duration = 4
        page.audio.makeOutput = { _, finished in
            output.finished = finished
            return output
        }
        try await page.prepare(session: session)

        try await pressKey(page, session)
        try await drainAudioTasks(page, session)
        #expect(page.title == "true:0:1:1:false:0/durationchange/loadedmetadata/playing/")

        output.currentTime = 1.5
        try await pressKey(page, session)
        try await drainAudioTasks(page, session, until: { page.title.contains("timeupdate") })
        #expect(page.title == "4:0:4/timeupdate:1.5/")

        try await pressKey(page, session)
        try await drainAudioTasks(page, session, until: { page.title.contains("seeked") })
        #expect(page.title == "true:3/seeking/timeupdate:3/seeked:false:3/")
        #expect(output.currentTime == 3)

        try await pressKey(page, session)
        try await drainAudioTasks(page, session, until: { page.title.contains("ratechange") })
        #expect(page.title == "IndexSizeError/0.25:1.5/volumechange/ratechange/")
        #expect(output.volume == 0.25 && output.rate == 1.5 && !output.muted)

        page.toggleAudioMute()
        try await pressKey(page, session)
        #expect(page.title == "0.25:false/")
        #expect(output.muted && output.volume == 0.25)

        output.finished?(true)
        try await drainAudioTasks(page, session, until: { page.title.contains("ended") })
        #expect(page.title == "0.25:false/ended:4/")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nativeControlBarPlaysSeeksAndSetsTheVolumeOfAnAudioElement() async throws {
        let page = Page(
            html: """
                <audio controls src="/clip.wav"></audio><audio src="/clip.wav"></audio>
                <audio controls preload="none" src="/clip.wav"></audio>
                <script>
                const sound = document.querySelector("audio");
                for (const type of ["durationchange", "loadedmetadata", "play", "playing"]) {
                  sound.addEventListener(type, () => document.title += type + "/");
                }
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = makeSession()
        let output = TestOutput()
        output.duration = 4
        page.audio.makeOutput = { _, finished in
            output.finished = finished
            return output
        }
        try await page.prepare(session: session)
        let bridge = try #require(page.scripts)
        let nodes = page.document.descendants.filter { $0.tag == "audio" }
        let node = try #require(nodes.first)
        let element = bridge.audio.element(for: node)
        let rect = CGRect(x: 0, y: 0, width: 300, height: 44)
        func geometry() throws -> VideoControlsGeometry {
            let state = try #require(bridge.audio.controlsState(for: node, in: bridge))
            return try #require(VideoControlsGeometry(content: rect, state: state))
        }
        // Only an element with the attribute has a bar, and the video owner does not answer for it.
        #expect(bridge.audio.controlsState(for: nodes[1], in: bridge) == nil)
        #expect(bridge.video.controlsState(for: node, in: bridge) == nil)
        // The bar asks for the file when it first shows, so the length and a scrubber are there
        // before anything plays.
        var bar = try geometry()
        #expect(bar.state.audio && bar.state.paused && bar.track == nil && bar.fullscreenButton == nil)
        try await drainAudioTasks(page, session, until: { page.title.hasSuffix("loadedmetadata/") })
        bar = try geometry()
        #expect(bar.state.paused && bar.state.duration == 4 && bar.track != nil && !output.playing)
        #expect(page.title == "durationchange/loadedmetadata/")
        // An element that asks for no preloading keeps its file unfetched.
        let unfetched = bridge.audio.element(for: nodes[2])
        _ = bridge.audio.controlsState(for: nodes[2], in: bridge)
        try await drainAudioTasks(page, session)
        #expect(unfetched.duration.isNaN)

        // A press on the bar is user input, which is what lets an audio element start.
        page.audio.activated = true
        #expect(try bridge.audio.performControl(.togglePlayback, for: node, in: bridge))
        page.audio.activated = false
        try await drainAudioTasks(page, session, until: { page.title.hasSuffix("playing/") })
        #expect(page.title == "durationchange/loadedmetadata/play/playing/")
        bar = try geometry()
        #expect(!bar.state.paused && bar.state.duration == 4 && output.playing)
        let track = try #require(bar.track)

        // A press on the scrubber seeks, as on a video.
        let press = CGPoint(x: track.minX + track.width * 0.75, y: rect.midY)
        #expect(try bridge.audio.controlPointer(.down, at: press, for: node, in: rect, bridge: bridge))
        #expect(try bridge.audio.controlPointer(.up, at: press, for: node, in: rect, bridge: bridge))
        try await drainAudioTasks(page, session)
        #expect(output.currentTime == 3)

        var key = KeyboardEventDetails(key: "ArrowDown", code: "ArrowDown")
        #expect(try bridge.audio.controlKey(key, for: node, in: rect, bridge: bridge))
        #expect(element.volume == 0.95 && output.volume == 0.95)
        key = KeyboardEventDetails(key: "m", code: "KeyM")
        #expect(
            try bridge.audio.controlKey(key, for: node, in: rect, bridge: bridge) && element.muted
                && output.muted
        )

        // The bar is the element, so it never hides, and it asks for its own clock repaints.
        element.controls.lastActivity = bridge.timers.now() - .seconds(10)
        _ = try bridge.audio.controlPointer(.leave, at: .zero, for: node, in: rect, bridge: bridge)
        let idle = try geometry().state
        #expect(idle.barVisible && idle.barOpacity == 1)
        #expect(!bridge.audio.hidesCursor(over: node))
        let wake = try #require(element.controls.wake)
        #expect(wake <= bridge.timers.now() + .milliseconds(250))
        #expect(page.audio.nextDeadline.map { $0 <= wake } == true)
        bridge.needsPaint = false
        element.controls.wake = bridge.timers.now() - .milliseconds(1)
        try await drainAudioTasks(page, session)
        #expect(bridge.needsPaint)

        #expect(try bridge.audio.performControl(.togglePlayback, for: node, in: bridge))
        #expect(element.paused)
        #expect(page.diagnostics.isEmpty)
    }

    private func makeSession() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaProtocol.self]
        return BrowserSession(configuration: configuration)
    }

    private func pressKey(_ page: Page, _ session: BrowserSession, in target: Page? = nil) async throws {
        let target = target ?? page
        let input = DocumentInput(
            documentID: ObjectIdentifier(target.document),
            action: .key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true)
        )
        _ = try await page.runDueTask(session: session, input: input)
    }

    /// Without a condition this stops once nothing is due, which a playing
    /// element reaches between two of its periodic time updates.
    private func drainAudioTasks(_ page: Page, _ session: BrowserSession, until ready: (() -> Bool)? = nil)
        async throws
    {
        let (signals, wake) = AsyncStream<Void>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: eventWaitLimit)
            wake.finish()
        }
        defer {
            timeout.cancel()
            wake.finish()
        }
        var iterator = signals.makeAsyncIterator()
        while ready?() != true {
            let (deadline, pending) = page.observeTasks(wake)
            guard let deadline else {
                guard pending && !page.isPlayingAudio else { break }
                _ = try #require(await iterator.next())
                continue
            }
            if deadline > .now {
                guard ready != nil else { break }
                try await Task.sleep(until: deadline)
                continue
            }
            _ = try #require(try await page.runDueTask(session: session))
        }
    }
}

private final class TestOutput: AudioOutput {
    var muted = false
    var volume = 1.0
    var rate = 1.0
    var duration = Double.nan
    var currentTime = 0.0
    var playing = false
    var finished: (@Sendable (Bool) -> Void)?
    func setOutputDevice(_ routingID: String?) throws {}
    var delayStart = false
    var pending: [@Sendable (Bool) -> Void] = []
    func play(started: @escaping @Sendable (Bool) -> Void) {
        playing = true
        if delayStart {
            pending.append(started)
        } else {
            started(true)
        }
    }
    func setMuted(_ muted: Bool) { self.muted = muted }
    func setVolume(_ volume: Double) { self.volume = volume }
    func setPlaybackRate(_ rate: Double) { self.rate = rate }
    func seek(to time: Double, completed: @escaping @Sendable () -> Void) {
        currentTime = time
        completed()
    }
    func pause() { playing = false }
    func stop() { playing = false }
}

/// 10 ms of 8-bit mono PCM at 8 kHz, alternating above and below the midpoint.
private let wave =
    Data("RIFF".utf8) + Data([116, 0, 0, 0]) + Data("WAVEfmt ".utf8)
    + Data([16, 0, 0, 0, 1, 0, 1, 0, 64, 31, 0, 0, 64, 31, 0, 0, 1, 0, 8, 0])
    + Data("data".utf8) + Data([80, 0, 0, 0]) + Data((0..<80).map { $0.isMultiple(of: 2) ? 123 : 133 })

private final class MediaProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let redirect = url.host == "example.test" && ["/redirect", "/corp"].contains(url.path)
        var fields = ["Content-Type": url.path == "/mime" ? "text/html" : "audio/wav"]
        if redirect { fields["Location"] = "https://other.test" + url.path }
        if url.path == "/corp" { fields["Cross-Origin-Resource-Policy"] = "same-origin" }
        let response = HTTPURLResponse(
            url: url,
            statusCode: redirect ? 302 : url.path == "/missing" ? 404 : 200,
            httpVersion: nil,
            headerFields: fields
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: wave)
        client?.urlProtocolDidFinishLoading(self)
    }
}
