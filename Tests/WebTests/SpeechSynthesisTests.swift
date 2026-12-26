import AVFoundation
import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

private final class MockSpeechBackend: SpeechSynthesisBackend {
    var voices: [SpeechSynthesisVoiceDescriptor] = [
        SpeechSynthesisVoiceDescriptor(
            voiceURI: "voice.en",
            name: "Neutral EN",
            lang: "en-US",
            localService: true,
            isDefault: true
        ),
        SpeechSynthesisVoiceDescriptor(
            voiceURI: "voice.nb",
            name: "Neutral NB",
            lang: "nb-NO",
            localService: true,
            isDefault: false
        ),
    ]
    var requests: [SpeechSynthesisRequest] = []
    var activeCallback: ((SpeechSynthesisBackendEvent) -> Void)?
    var pauseCount = 0
    var resumeCount = 0
    var cancelCount = 0

    func availableVoices() -> [SpeechSynthesisVoiceDescriptor] { voices }

    func speak(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping (SpeechSynthesisBackendEvent) -> Void
    ) {
        requests.append(request)
        activeCallback = onEvent
    }

    func emit(_ event: SpeechSynthesisBackendEvent) {
        activeCallback?(event)
    }

    func pause() { pauseCount += 1 }
    func resume() { resumeCount += 1 }
    func cancel() {
        cancelCount += 1
        activeCallback = nil
    }
}

@Suite struct SpeechSynthesisTests {
    private func makeRealm(
        backend: MockSpeechBackend = MockSpeechBackend(),
        isWindow: Bool = true
    ) -> (JSContext, ScriptTimers, MockSpeechBackend) {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { .now })
        ScriptSpeechSynthesis.install(
            in: context,
            events: events,
            timers: timers,
            isWindow: isWindow,
            backend: backend
        )
        return (context, timers, backend)
    }

    private func drain(_ timers: ScriptTimers, in context: JSContext) throws {
        while timers.isDue {
            try timers.runNext(in: context)
        }
    }

    @Test func windowOnlyAndNonConstructibleInterfaces() throws {
        let (workerContext, _, _) = makeRealm(isWindow: false)
        let workerMissing = try workerContext.evaluate(
            "typeof speechSynthesis === 'undefined' && typeof SpeechSynthesisUtterance === 'undefined'"
        )
        #expect(workerMissing.isTruthy)

        let (context, _, _) = makeRealm(isWindow: true)
        let checks = try context.evaluate(
            """
            const errors = [];
            try { new SpeechSynthesis(); errors.push("synth-ok"); } catch (e) { errors.push(e.name); }
            try { new SpeechSynthesisVoice(); errors.push("voice-ok"); } catch (e) { errors.push(e.name); }
            try { new SpeechSynthesisEvent("start", {}); errors.push("event-ok"); } catch (e) { errors.push(e.name); }
            try {
              const u = new SpeechSynthesisUtterance("hi");
              new SpeechSynthesisErrorEvent("error", { utterance: u, error: "bogus" });
              errors.push("err-ok");
            } catch (e) { errors.push(e.name); }
            JSON.stringify({
              same: globalThis.speechSynthesis === speechSynthesis,
              isSynth: speechSynthesis instanceof SpeechSynthesis,
              isTarget: speechSynthesis instanceof EventTarget,
              errors,
            });
            """
        )
        let data = try #require(try context.string(checks).data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["isSynth"] as? Bool == true)
        #expect(json["isTarget"] as? Bool == true)
        #expect(json["errors"] as? [String] == ["TypeError", "TypeError", "TypeError", "TypeError"])
    }

    @Test func voicesUtterancePropertiesAndQueueLifecycle() throws {
        let (context, timers, backend) = makeRealm()
        _ = try context.evaluate(
            """
            const log = [];
            const voices = speechSynthesis.getVoices();
            const u1 = new SpeechSynthesisUtterance("hello world");
            u1.lang = "en-US";
            u1.voice = voices[0];
            u1.volume = 0.7;
            u1.rate = 1.5;
            u1.pitch = 1.2;
            const u2 = new SpeechSynthesisUtterance("second");
            for (const u of [u1, u2]) {
              for (const name of ["start", "boundary", "pause", "resume", "end", "error"]) {
                u.addEventListener(name, e => {
                  const tag = u === u1 ? "u1" : "u2";
                  const extra = e instanceof SpeechSynthesisErrorEvent
                    ? ":" + e.error
                    : (name === "boundary" ? ":" + e.charIndex + ":" + e.charLength + ":" + e.name : "");
                  log.push(tag + ":" + name + ":" + (e.utterance === u) + extra);
                });
              }
            }
            const defaults = [u2.text, u2.volume, u2.rate, u2.pitch, u2.voice === null];
            const voiceInfo = [voices.length, voices[0].voiceURI, voices[0].name, voices[0].lang, voices[0].default, voices[0].localService];
            speechSynthesis.speak(u1);
            speechSynthesis.speak(u2);
            const queued = [speechSynthesis.speaking, speechSynthesis.pending, speechSynthesis.paused];
            """
        )
        #expect(backend.requests.count == 1)
        #expect(backend.requests[0].text == "hello world")
        #expect(backend.requests[0].voiceURI == "voice.en")
        #expect(abs(backend.requests[0].volume - 0.7) < 0.001)
        #expect(abs(backend.requests[0].rate - 1.5) < 0.001)
        #expect(abs(backend.requests[0].pitch - 1.2) < 0.001)

        backend.emit(.start)
        backend.emit(.boundary(charIndex: 6, charLength: 5, name: "word"))
        try drain(timers, in: context)

        _ = try context.evaluate("speechSynthesis.pause()")
        #expect(backend.pauseCount == 1)
        #expect(try context.evaluate("speechSynthesis.paused").isTruthy)
        backend.emit(.pause)
        try drain(timers, in: context)

        _ = try context.evaluate("speechSynthesis.resume()")
        #expect(backend.resumeCount == 1)
        #expect(!(try context.evaluate("speechSynthesis.paused").isTruthy))
        backend.emit(.resume)
        backend.emit(.end)
        try drain(timers, in: context)

        // Second queued utterance automatically started after u1 finished.
        #expect(backend.requests.count == 2)
        #expect(backend.requests[1].text == "second")
        backend.emit(.start)
        backend.emit(.end)
        try drain(timers, in: context)

        let summary = try context.evaluate(
            "JSON.stringify({ defaults, voiceInfo, queued, log, idle: [!speechSynthesis.speaking, !speechSynthesis.pending, !speechSynthesis.paused] })"
        )
        let data = try #require(try context.string(summary).data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["queued"] as? [Bool] == [true, true, false])
        #expect(json["idle"] as? [Bool] == [true, true, true])
        #expect(
            json["log"] as? [String] == [
                "u1:start:true",
                "u1:boundary:true:6:5:word",
                "u1:pause:true",
                "u1:resume:true",
                "u1:end:true",
                "u2:start:true",
                "u2:end:true",
            ]
        )
        let defaults = try #require(json["defaults"] as? [Any])
        #expect(defaults[0] as? String == "second")
        #expect(defaults[1] as? Int == 1)
        #expect(defaults[2] as? Int == 1)
        #expect(defaults[3] as? Int == 1)
        #expect(defaults[4] as? Bool == true)
        let voiceInfo = try #require(json["voiceInfo"] as? [Any])
        #expect(voiceInfo[0] as? Int == 2)
        #expect(voiceInfo[1] as? String == "voice.en")
        #expect(voiceInfo[2] as? String == "Neutral EN")
        #expect(voiceInfo[3] as? String == "en-US")
        #expect(voiceInfo[4] as? Bool == true)
        #expect(voiceInfo[5] as? Bool == true)
    }

    @Test func cancelClearsQueueEmitsErrorsAndTeardownStopsBackend() throws {
        let (context, timers, backend) = makeRealm()
        _ = try context.evaluate(
            """
            const errs = [];
            const u1 = new SpeechSynthesisUtterance("one");
            const u2 = new SpeechSynthesisUtterance("two");
            u1.onerror = e => errs.push("u1:" + e.error);
            u2.onerror = e => errs.push("u2:" + e.error);
            speechSynthesis.speak(u1);
            speechSynthesis.speak(u2);
            speechSynthesis.cancel();
            """
        )
        #expect(backend.cancelCount == 1)
        try drain(timers, in: context)
        let errs = try context.string(try context.evaluate("errs.join('|')"))
        #expect(errs == "u1:interrupted|u2:canceled")
        #expect(!(try context.evaluate("speechSynthesis.speaking").isTruthy))
        #expect(!(try context.evaluate("speechSynthesis.pending").isTruthy))

        // Teardown cancels active synthesis cleanly without crashing or dispatching stale events.
        _ = try context.evaluate("speechSynthesis.speak(new SpeechSynthesisUtterance('three'))")
        let cancelsBefore = backend.cancelCount
        let stale = backend.activeCallback
        timers.cancelAll()
        #expect(backend.cancelCount == cancelsBefore + 1)
        stale?(.end)
        try drain(timers, in: context)
    }

    @Test func pageExposesSpeechSynthesisWithoutAudioHardwareInitialization() async throws {
        let page = Page(
            html: """
                <script>
                  document.title = [
                    typeof speechSynthesis,
                    speechSynthesis instanceof SpeechSynthesis,
                    typeof SpeechSynthesisUtterance,
                    typeof SpeechSynthesisVoice,
                    typeof SpeechSynthesisEvent,
                    typeof SpeechSynthesisErrorEvent,
                    Array.isArray(speechSynthesis.getVoices()),
                    speechSynthesis.speaking,
                    speechSynthesis.pending,
                    speechSynthesis.paused,
                  ].join("|");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "object|true|function|function|function|function|true|false|false|false")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func boundaryClampsLargeIndicesAndBackendIgnoresStaleUtterances() throws {
        let (context, timers, backend) = makeRealm()
        _ = try context.evaluate(
            """
            const bounds = [];
            const u = new SpeechSynthesisUtterance("hello");
            u.onboundary = e => bounds.push(e.charIndex + ":" + e.charLength);
            speechSynthesis.speak(u);
            """
        )
        backend.emit(.boundary(charIndex: Int.max, charLength: Int.max, name: "word"))
        try drain(timers, in: context)
        let bounds = try context.string(try context.evaluate("bounds.join('|')"))
        #expect(bounds == "\(UInt32.max):\(UInt32.max)")

        // Stale AVSpeechUtterance delegate callbacks are ignored without active match.
        let avBackend = AVSpeechSynthesisBackend()
        let synth = AVSpeechSynthesizer()
        let stale = AVSpeechUtterance(string: "old")
        avBackend.speechSynthesizer(synth, didCancel: stale)
        avBackend.speechSynthesizer(
            synth,
            willSpeakRangeOfSpeechString: NSRange(location: NSNotFound, length: 0),
            utterance: stale
        )
        #expect(avBackend.drainEvents().isEmpty)
    }
}
