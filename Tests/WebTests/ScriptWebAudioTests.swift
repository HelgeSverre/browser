import Foundation
import Networking
import Testing
import WebRTC

@testable import Web

@Suite("Web Audio destination streams")
struct ScriptWebAudioTests {
    @Test func destinationStreamLivesUntilItsTracksStop() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const context = new AudioContext();
                  const destination = context.createMediaStreamDestination();
                  const oscillator = context.createOscillator();
                  oscillator.frequency.value = 220;
                  const output = oscillator.connect(destination);
                  oscillator.start();
                  let repeated;
                  try { oscillator.start(); } catch (error) { repeated = error.name; }
                  const stream = destination.stream;
                  const track = stream.getAudioTracks()[0];
                  await context.close();
                  const afterClose = [output === destination, stream === destination.stream,
                                      track.readyState, context.state, oscillator.frequency.value, repeated];
                  track.stop();
                  document.title = [...afterClose, stream.active].join('|');
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true|true|live|closed|220|InvalidStateError|false")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func oscillatorProducesPCMForConnectedDestination() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let oscillator = ScriptWebAudioOscillator(context: context)
        oscillator.connect(to: destination)

        let frames = FrameStore()
        let subscription = destination.addRawFrameHandler { frames.append($0) }
        try oscillator.start()
        context.render()
        destination.removeRawFrameHandler(subscription)

        let audio = frames.frames.compactMap { frame -> RTCPCMFrame? in
            guard case .audio(let pcm, _) = frame else { return nil }
            return pcm
        }
        #expect(!audio.isEmpty)
        #expect(audio.allSatisfy { $0.sampleRate == ScriptWebAudioContext.sampleRate })
        #expect(audio.allSatisfy { $0.channelCount == 1 })
        #expect(audio.contains { $0.samples.contains(where: { $0 != 0 }) })
        #expect(!destination.hasHandlers)
        context.close()
    }

    @Test func sourceReportsPCMFormatAndStopsHandlers() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let settings = try #require(destination.audioSettings)
        #expect(settings.sampleRate == Double(ScriptWebAudioContext.sampleRate))
        #expect(settings.sampleSize == 16)
        #expect(settings.channelCount == 1)
        #expect(settings.latency == 0.01)

        _ = destination.addRawFrameHandler { _ in }
        #expect(destination.hasHandlers)
        destination.stop()
        #expect(!destination.hasHandlers)
        context.close()
    }

    @Test func closingContextSuppressesDestinationOutput() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let oscillator = ScriptWebAudioOscillator(context: context)
        oscillator.connect(to: destination)
        let frames = FrameStore()
        let subscription = destination.addRawFrameHandler { frames.append($0) }
        try oscillator.start()
        context.render()
        let beforeClose = frames.frames.count

        context.close()
        context.render()

        #expect(context.currentState == "closed")
        #expect(frames.frames.count == beforeClose)
        #expect(!destination.hasHandlers)
        destination.removeRawFrameHandler(subscription)
    }
}

private final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RTCTrackRawFrame] = []

    var frames: [RTCTrackRawFrame] { lock.withLock { values } }
    func append(_ frame: RTCTrackRawFrame) { lock.withLock { values.append(frame) } }
}
