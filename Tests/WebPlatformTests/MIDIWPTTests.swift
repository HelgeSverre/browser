import Foundation
import Networking
import Synchronization
import Testing
import WPTSupport
import Web

/// Use agent/qa/wpt/midi to extract the exact upstream inputs into ignored storage.
@Suite(.serialized)
struct MIDIWPTTests {
    @Test(.enabled(if: MIDITransport.root != nil), arguments: ["permission", "empty", "ports"])
    func upstream(_ configuration: String) async throws {
        let devices = Devices(ports: configuration == "ports")
        MIDITransport.granted.withLock { $0 = false }
        defer { MIDITransport.granted.withLock { $0 = false } }
        let path =
            configuration == "permission"
            ? "/permissions/midi-permission.html" : "/webmidi/idlharness.https.window.html"
        let viewport = CGSize(width: 800, height: 600)
        let report = try await OfflineWindows(
            session: MIDITransport.session(),
            viewport: viewport,
            timeout: .seconds(60),
            checkResources: OfflineTransport.checkResources,
            checkRetired: { _ in }
        ).run(
            load: { session, context in
                try await Page.load(
                    OfflineTransport.origin.appending(path: path),
                    session: session,
                    environment: Page.HostEnvironment(
                        viewport: .init(size: viewport),
                        permissions: devices,
                        midiDevices: devices
                    ),
                    options: Page.LoadOptions(history: NavigationHistory(), context: context)
                )
            },
            report: { page in try? JSONDecoder().decode(Report.self, from: Data(page.title.utf8)) },
            finish: { page, _ in
                #expect(page.diagnostics.isEmpty, "\(page.diagnostics)")
                page.close()
            }
        )
        let failures = report.tests.filter { $0.status != 0 }
        print(
            "Web MIDI \(configuration) — \(report.tests.count-failures.count)/\(report.tests.count) passed, harness \(report.status)"
        )
        #expect(report.status == 0, Comment(rawValue: report.message ?? "Harness error"))
        #expect(!report.tests.isEmpty)
        for failure in failures {
            Issue.record(Comment(rawValue: "\(failure.name) [\(failure.status)] \(failure.message ?? "")"))
        }
        if configuration != "permission" {
            #expect(MIDITransport.granted.withLock { $0 })
            for name in ["MIDIInput interface: input", "MIDIOutput interface: output"] {
                #expect(report.tests.contains { $0.name.hasPrefix(name) } == devices.ports)
            }
        }
    }

    private struct Report: Decodable {
        let status: Int
        let message: String?
        let tests: [Subtest]
        struct Subtest: Decodable {
            let name: String
            let status: Int
            let message: String?
        }
    }

    private final class Devices: ScriptPermissionProvider, MIDIDeviceProvider, MIDIDeviceSession {
        let ports: Bool
        init(ports: Bool) { self.ports = ports }
        var now: ContinuousClock.Instant { .now }
        func permissionState(for name: String, site: String) -> ScriptPermissionState? { nil }
        func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState? {
            guard key.name == "midi", key.origin == OfflineTransport.origin.absoluteString else { return nil }
            return key.sysex && MIDITransport.granted.withLock({ $0 }) ? .granted : .prompt
        }
        func requestPermission(
            _ request: ScriptPermissionRequest,
            completion: @escaping @Sendable (ScriptPermissionState) -> Void
        ) { completion(.denied) }
        func connect(_ receive: @escaping MIDIDeviceEvent.Receiver) -> any MIDIDeviceSession {
            receive(
                .endpoints(
                    ports
                        ? [
                            MIDIEndpoint(id: "i", direction: .input),
                            MIDIEndpoint(id: "o", direction: .output),
                        ] : []
                ),
                now
            )
            return self
        }
        func open(_ id: String) {}
        func close(_ id: String) {}
        func clear(_ id: String) {}
        func send(_ bytes: [UInt8], to id: String, at deadline: ContinuousClock.Instant) {}
        func disconnect() {}
    }
}

private final class MIDITransport: OfflineTransport, @unchecked Sendable {
    static let root = ProcessInfo.processInfo.environment["BROWSER_MIDI_WPT_ROOT"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }
    static let granted = Mutex(false)
    override class func responseBody(path: String) throws -> Data? {
        switch path {
        case "/webmidi/idlharness.https.window.html":
            let scripts = [
                "testharness", "testharnessreport", "WebIDLParser", "idlharness", "testdriver",
                "testdriver-vendor",
            ]
            let tags = scripts.map { "<script src=/resources/\($0).js></script>" }.joined()
            return Data(
                "<!doctype html><meta charset=utf-8>\(tags)<script src=idlharness.https.window.js></script>"
                    .utf8
            )
        case "/resources/testdriver-vendor.js":
            return Data(
                """
                test_driver_internal.set_permission = async ({descriptor, state}) => {
                  if (descriptor.name !== "midi" || descriptor.sysex !== true || state !== "granted")
                    throw new Error("Unexpected permission descriptor");
                  if (!(await fetch("/automation/grant-midi-sysex")).ok) throw new Error("Permission failed");
                };
                """.utf8
            )
        case "/automation/grant-midi-sysex":
            granted.withLock { $0 = true }
            return Data("ok".utf8)
        case "/resources/testharnessreport.js": return try super.responseBody(path: path)
        default:
            let file =
                path == "/resources/WebIDLParser.js"
                ? "resources/webidl2/lib/webidl2.js" : String(path.dropFirst())
            guard let root, !file.contains(".."), !file.hasSuffix(".headers") else { return nil }
            return try Data(contentsOf: root.appending(path: file))
        }
    }
}
