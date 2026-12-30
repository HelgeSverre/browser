import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite("Audio output selection")
struct AudioOutputTests {
    private let url = URL(string: "https://media.example.test/")!

    private final class TestProvider: @unchecked Sendable, ScriptMediaCaptureProvider,
        ScriptAudioOutputProvider
    {
        let selected = ScriptAudioOutputDevice(
            deviceID: "opaque-output",
            groupID: "opaque-group",
            label: "Test output",
            routingID: "native-route"
        )
        private(set) var selectionRequests = 0
        private(set) var routedDeviceIDs: [String] = []

        func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
            "prompt"
        }

        func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
            -> [ScriptMediaDevice]
        {
            []
        }

        func requestPermission(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            completion: @escaping (Bool) -> Void
        ) {
            completion(false)
        }

        func startCapture(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
        ) throws -> [(
            kind: ScriptMediaCaptureKind, deviceID: String, label: String,
            source: (any ScriptMediaCaptureSource)?
        )] {
            []
        }

        func audioOutputs(for requester: ScriptMediaRequester) -> [ScriptAudioOutputDevice] { [selected] }

        func requestAudioOutput(
            for requester: ScriptMediaRequester,
            requestedDeviceID: String?,
            completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
        ) {
            selectionRequests += 1
            completion(.success(selected))
        }

        func routeAudioOutput(deviceID: String, requester: ScriptMediaRequester) throws -> String {
            guard deviceID == selected.deviceID else { throw ScriptAudioOutputError.notFound }
            routedDeviceIDs.append(deviceID)
            return selected.routingID
        }

        func revokeAudioOutputs(for requester: ScriptMediaRequester) {}
    }

    @Test(arguments: [
        ("http://example.test/", false), ("https://example.test/", true), ("http://127.0.0.1/", true),
    ])
    func outputSelectionRequiresASecureContext(address: String, secure: Bool) async throws {
        let provider = TestProvider()
        let page = Page(
            html: """
                <script>
                  const check = obj => ['sinkId', 'setSinkId'].every(key => (key in obj) === isSecureContext);
                  const before = [HTMLMediaElement.prototype, AudioContext.prototype].every(check);
                  const media = document.createElement('audio'), audio = new AudioContext();
                  const after = [media, audio].every(check);
                  const controls = typeof media.play === 'function' && audio.destination instanceof AudioDestinationNode;
                  audio.close();
                  let selected;
                  try {
                    const device = new AudioContext({sinkId: 'opaque-output'});
                    selected = device.sinkId;
                    device.close();
                  } catch (e) { selected = e.name; }
                  document.title = [before, after, controls, selected].join('|');
                </script>
                """,
            url: try #require(URL(string: address))
        )
        defer { page.close() }
        page.mediaCapture = provider
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true|true|true|" + (secure ? "opaque-output" : "NotAllowedError"))
        #expect(provider.routedDeviceIDs == (secure ? ["opaque-output"] : []))
        #expect(provider.selectionRequests == 0)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func selectingAnOutputRequiresActivationAndExposesOnlyOpaqueIdentity() async throws {
        let provider = TestProvider()
        let page = Page(
            html: """
                <button>Select output</button>
                <script>
                navigator.mediaDevices.selectAudioOutput().catch(error => document.title = error.name);
                document.querySelector('button').onclick = async () => {
                  const output = await navigator.mediaDevices.selectAudioOutput({deviceId: 'opaque-output'});
                  document.title = [output.kind, output.deviceId, output.groupId, output.label, typeof output.routingID].join('|');
                };
                </script>
                """,
            url: url
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })

        #expect(page.title == "InvalidStateError")
        #expect(provider.selectionRequests == 0)

        try await clickButton(in: page, session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }

        #expect(page.title == "audiooutput|opaque-output|opaque-group|Test output|undefined")
        #expect(provider.selectionRequests == 1)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func mediaSinkRoutesOnlyPermittedOpaqueDeviceAndResetsToDefault() async throws {
        let provider = TestProvider()
        let page = Page(
            html: """
                <audio></audio>
                <script>
                (async () => {
                  const audio = document.querySelector('audio');
                  await audio.setSinkId('opaque-output');
                  const chosen = audio.sinkId;
                  let missing;
                  try { await audio.setSinkId('unknown'); } catch (error) { missing = error.name; }
                  await audio.setSinkId('');
                  document.title = [chosen, missing, audio.sinkId].join('|');
                })().catch(error => document.title = String(error));
                </script>
                """,
            url: url
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }

        let bridge = try #require(page.scripts)
        let node = try #require(page.document.descendants.first { $0.tag == "audio" })
        #expect(page.title == "opaque-output|NotFoundError|")
        #expect(provider.routedDeviceIDs == ["opaque-output"])
        #expect(bridge.audio.element(for: node).outputRoutingID == nil)
        #expect(page.diagnostics.isEmpty)
    }

    private func clickButton(in page: Page, session: BrowserSession) async throws {
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        let target = ObjectIdentifier(button)
        let mouse = MouseEventDetails()
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: target, focus: nil, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
    }
}
