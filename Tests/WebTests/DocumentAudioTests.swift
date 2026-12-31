import DOM
import Foundation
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
        _ = try SystemAudioOutput(data: data) { _ in }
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

    private func drainAudioTasks(_ page: Page, _ session: BrowserSession, until ready: () -> Bool = { false })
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
        while !ready() {
            let (deadline, pending) = page.observeTasks(wake)
            if deadline == nil {
                guard pending && !page.isPlayingAudio else { break }
                _ = try #require(await iterator.next())
                continue
            }
            _ = try #require(try await page.runDueTask(session: session))
        }
    }
}

private final class TestOutput: AudioOutput {
    var muted = false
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
