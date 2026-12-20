import Foundation
import Networking
import Testing

@testable import Web

@Suite("Media Capture and Streams")
struct MediaStreamTests {
    private final class TestCaptureSource: ScriptMediaCaptureSource {
        private(set) var stopped = false
        func stop() { stopped = true }
    }

    private final class TestCaptureProvider: @unchecked Sendable, ScriptMediaCaptureProvider {
        private var granted = false
        private(set) var permissionRequests = 0
        let source = TestCaptureSource()

        func permissionState(for kind: ScriptMediaCaptureKind, origin: String) -> String {
            granted ? "granted" : "prompt"
        }

        func devices(for kinds: Set<ScriptMediaCaptureKind>) throws -> [ScriptMediaDevice] { [] }

        func requestPermission(
            for kinds: Set<ScriptMediaCaptureKind>,
            origin: String,
            completion: @escaping (Bool) -> Void
        ) {
            permissionRequests += 1
            granted = true
            completion(true)
        }

        func startCapture(
            for kinds: Set<ScriptMediaCaptureKind>,
            origin: String
        ) throws -> [(kind: ScriptMediaCaptureKind, label: String, source: (any ScriptMediaCaptureSource)?)] {
            kinds.map { ($0, "Test input", source) }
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
        try await page.prepare(session: BrowserSession())

        #expect(provider.permissionRequests == 1)
        #expect(page.title == "audio,live")
        #expect(provider.source.stopped)
        #expect(page.diagnostics.isEmpty)
    }
}
