import Foundation
import Networking
import Testing
import WPTSupport
import Web

/// Set BROWSER_MEDIA_WPT_ROOT to an upstream checkout with mediacapture-streams/
/// and resources/testdriver.js. The repo's pinned harness drives these cases.
/// A small, opt-in probe for upstream media-capture cases that have not yet
/// been promoted to the pinned WPT corpus. The checkout remains outside this
/// repository so the browser does not carry a copy of upstream tests.
@Suite("Media Capture WPT probes", .serialized)
struct MediaCaptureWPTTests {
    private static let enabled = ProcessInfo.processInfo.environment["BROWSER_MEDIA_WPT_ROOT"] != nil
    private static let viewport = CGSize(width: 800, height: 600)

    @Test(
        "Focused upstream media capture cases",
        .enabled(if: enabled),
        arguments: MediaCaptureWPTTransport.paths
    )
    func run(_ path: String) async throws {
        let report = try await OfflineWindows(
            transport: MediaCaptureWPTTransport.self,
            viewport: Self.viewport
        ).run(
            load: { session, context in
                try await Page.load(
                    OfflineTransport.origin.appending(path: path),
                    session: session,
                    environment: Page.HostEnvironment(
                        viewport: .init(size: Self.viewport),
                        mediaCapture: MediaCaptureWPTProvider()
                    ),
                    options: Page.LoadOptions(
                        history: NavigationHistory(),
                        context: context
                    )
                )
            },
            report: Report.decode,
            finish: { page, _ in page.close() }
        )

        let failures = report.tests.filter { $0.status != 0 }
        print("\(path) — \(report.tests.count - failures.count)/\(report.tests.count) passed")
        #expect(report.status == 0, Comment(rawValue: report.message ?? "Harness error"))
        #expect(!report.tests.isEmpty, "No subtests were reported")
        for test in failures {
            #expect(test.status == 0, Comment(rawValue: "\(test.name) \(test.message ?? "")"))
        }
    }

    private struct Report: Decodable {
        static func decode(_ page: Page) -> Self? {
            try? JSONDecoder().decode(Self.self, from: Data(page.title.utf8))
        }

        let status: Int
        let message: String?
        let tests: [Subtest]

        struct Subtest: Decodable {
            let name: String
            let status: Int
            let message: String?
        }
    }
}

private final class MediaCaptureWPTSource: ScriptMediaCaptureSource {
    var videoSettings: ScriptVideoSettings?
    var audioSettings: ScriptAudioSettings?

    func configureAudio(_ settings: ScriptAudioSettings) throws { audioSettings = settings }

    func configureVideo(_ settings: ScriptVideoSettings) throws { videoSettings = settings }
    func stop() {}
}

private final class MediaCaptureWPTProvider: @unchecked Sendable, ScriptMediaCaptureProvider {
    private let camera = ScriptVideoSettings(width: 640, height: 480, frameRate: 30)
    private let microphone = ScriptAudioSettings(
        sampleRate: 48_000,
        sampleSize: 16,
        channelCount: 1,
        latency: 0.01,
        echoCancellation: false,
        autoGainControl: false,
        noiseSuppression: false,
        voiceIsolation: false
    )

    func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
        "granted"
    }

    func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
        -> [ScriptMediaDevice]
    {
        kinds.map { kind in
            ScriptMediaDevice(
                kind: kind,
                deviceID: kind.rawValue + "-input",
                groupID: "test-input-group",
                label: "Test input",
                videoModes: kind == .video
                    ? [.init(width: camera.width, height: camera.height, frameRates: 15...camera.frameRate)]
                    : [],
                facingMode: kind == .video ? .user : nil,
                audioModes: kind == .audio ? [microphone] : []
            )
        }
    }

    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        completion: @escaping (Bool) -> Void
    ) {
        completion(true)
    }

    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )] {
        try kinds.map { kind in
            guard let selected = selections[kind] else { throw ScriptMediaCaptureError.notFound }
            let source = MediaCaptureWPTSource()
            if kind == .video { source.videoSettings = selected.video ?? camera }
            if kind == .audio { source.audioSettings = selected.audio ?? microphone }
            return (kind, selected.deviceID, "Test input", source)
        }
    }
}

private final class MediaCaptureWPTTransport: OfflineTransport, @unchecked Sendable {
    static let paths = [
        "/mediacapture-streams/GUM-impossible-constraint.https.html",
        "/mediacapture-streams/GUM-optional-constraint.https.html",
        "/mediacapture-streams/MediaDevices-getSupportedConstraints.https.html",
        "/mediacapture-streams/MediaStreamTrack-applyConstraints.https.html",
        "/mediacapture-streams/MediaStreamTrack-getSettings-ended.https.html",
    ]

    private static let root = ProcessInfo.processInfo.environment["BROWSER_MEDIA_WPT_ROOT"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }

    private static let driverVendor = Data(
        """
        window.test_driver_internal.set_permission = async ({descriptor, state}) => {
          if ((descriptor.name !== "camera" && descriptor.name !== "microphone") || state !== "granted")
            throw new Error("unimplemented");
        };
        """.utf8
    )

    override class func responseBody(path: String) throws -> Data? {
        if path == "/resources/testdriver-vendor.js" { return driverVendor }
        if paths.contains(path) || path == "/mediacapture-streams/permission-helper.js"
            || path == "/resources/testdriver.js"
        {
            guard let root else { throw CocoaError(.fileNoSuchFile) }
            return try Data(contentsOf: root.appending(path: String(path.dropFirst())))
        }
        return try super.responseBody(path: path)
    }

}
