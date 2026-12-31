import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite("Screen Capture")
struct DisplayCaptureTests {
    private let url = URL(string: "https://display.example.test/")!

    @Test func displayCaptureRequiresTrustedActivationAndAChoiceForEveryRequest() async throws {
        let provider = TestDisplayProvider()
        let page = Page(
            html: """
                <button>Share</button>
                <script>
                navigator.mediaDevices.getDisplayMedia().catch(error => document.title = error.name);
                document.querySelector('button').onclick = async () => {
                  const stream = await navigator.mediaDevices.getDisplayMedia({video: {width: {ideal: 320}}, audio: true});
                  const track = stream.getVideoTracks()[0];
                  window.displayTrack = track;
                  track.onended = () => document.title = 'ended|' + track.readyState;
                  document.title = [stream.getAudioTracks().length, track.label, track.readyState].join('|');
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
        #expect(provider.requests == 0)

        try await clickShare(in: page, session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "0|Screen A|live")
        #expect(provider.requests == 1)

        try await clickShare(in: page, session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(provider.requests == 2)

        provider.endAllSources()
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "ended|ended")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [
        ("{video: true}", ScriptDisplayCaptureOptions(), true, "1|0"),
        ("{audio: true}", ScriptDisplayCaptureOptions(audio: true), false, "1|0"),
        ("{audio: true}", ScriptDisplayCaptureOptions(audio: true), true, "1|1|audio|System Audio|live"),
        ("{audio: true, systemAudio: 'exclude'}", ScriptDisplayCaptureOptions(), true, "1|0"),
        (
            "{audio: {restrictOwnAudio: true}}",
            ScriptDisplayCaptureOptions(audio: true, excludesOwnAudio: true), true,
            "1|1|audio|System Audio|live"
        ),
    ])
    func theComputersSoundGoesAlongOnlyWhenThePageAsksAndThePersonAgrees(
        options: String,
        asked: ScriptDisplayCaptureOptions,
        agrees: Bool,
        title: String
    ) async throws {
        let provider = TestDisplayProvider()
        provider.sharesAudio = agrees
        let page = Page(
            html: """
                <button>Share</button>
                <script>
                document.querySelector('button').onclick = async () => {
                  const stream = await navigator.mediaDevices.getDisplayMedia(\(options));
                  const sound = stream.getAudioTracks();
                  document.title = [stream.getVideoTracks().length, sound.length]
                    .concat(sound.flatMap(track => [track.kind, track.label, track.readyState])).join('|');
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
        try await clickShare(in: page, session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(provider.asked == asked)
        #expect(page.title == title)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func screenConstraintsRejectBeforeOpeningThePicker() async throws {
        let provider = TestDisplayProvider()
        let page = Page(
            html: """
                <button>Share</button>
                <script>
                document.querySelector('button').onclick = async () => {
                  const cases = [
                    {video: false},
                    {video: 'not a constraint set'},
                    {selfBrowserSurface: 'not-an-enum'},
                    {video: {advanced: [{}]}},
                    {video: {width: {min: 1}}},
                    {audio: {restrictOwnAudio: {exact: true}}},
                    {video: {displaySurface: {exact: 'monitor'}}}
                  ];
                  const names = [];
                  for (const options of cases) {
                    try { await navigator.mediaDevices.getDisplayMedia(options); }
                    catch (error) { names.push(error.name); }
                  }
                  document.title = names.join('|');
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

        try await clickShare(in: page, session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError")
        #expect(provider.requests == 0)
        #expect(page.diagnostics.isEmpty)
    }

    private func clickShare(in page: Page, session: BrowserSession) async throws {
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

private final class TestDisplaySource: ScriptMediaCaptureSource {
    var videoSettings: ScriptVideoSettings? = .init(width: 640, height: 480, frameRate: 30)
    private var endHandlers: [UUID: @Sendable () -> Void] = [:]
    private(set) var stopped = false

    func stop() { stopped = true }

    func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let identifier = UUID()
        endHandlers[identifier] = handler
        return identifier
    }

    func removeEndHandler(_ identifier: UUID) { endHandlers.removeValue(forKey: identifier) }

    func end() {
        let handlers = Array(endHandlers.values)
        endHandlers.removeAll()
        handlers.forEach { $0() }
    }
}

private final class TestDisplayProvider: @unchecked Sendable, ScriptMediaCaptureProvider,
    ScriptDisplayCaptureProvider
{
    private(set) var requests = 0
    private var sources: [TestDisplaySource] = []

    func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
        "denied"
    }

    func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
        -> [ScriptMediaDevice]
    { [] }

    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        completion: @escaping (Bool) -> Void
    ) { completion(false) }

    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )] {
        throw ScriptMediaCaptureError.notAllowed
    }

    /// What the last request asked for beyond the picture.
    var asked = ScriptDisplayCaptureOptions()
    /// Whether the person lets the computer's sound go along when a page asks for it.
    var sharesAudio = false

    func requestDisplayCapture(
        site: String,
        options: ScriptDisplayCaptureOptions,
        completion: @escaping @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void
    ) {
        requests += 1
        asked = options
        let source = TestDisplaySource()
        sources.append(source)
        var audio: TestDisplaySource?
        if options.audio, sharesAudio {
            audio = TestDisplaySource()
            sources.append(audio!)
        }
        completion(.success(.init(label: "Screen A", source: source, audio: audio)))
    }

    func endAllSources() { sources.forEach { $0.end() } }
}
