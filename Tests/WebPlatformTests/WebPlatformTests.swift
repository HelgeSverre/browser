import CoreGraphics
import Foundation
import Networking
import PixelTest
import Rendering
import Testing
import Web

@Suite("Web Platform Tests", .serialized)
struct WebPlatformTests {
    private let viewport = CGSize(width: 800, height: 600)

    @Test("Pinned upstream cases", arguments: try Manifest.loaded.get().tests)
    func run(_ test: Manifest.Test) async throws {
        let session = OfflineTransport.session()
        let page = try await load(test.path, session: session)
        var completed: Report?
        defer { finish(page, report: completed) }
        if let reference = test.reference {
            let expected = try await load(reference, session: session)
            defer { finish(expected) }
            let actual = try render(page)
            let target = try render(expected)
            let difference = try PixelDifference(actual, target)
            #expect(difference.count == 0, "\(test.path) vs \(reference)")
            print("\(test.path) — \(difference.count) differing pixels")
        } else {
            let report = try await completion(of: page, session: session)
            completed = report
            #expect(report.status == 0, Comment(rawValue: report.message ?? "Harness error"))
            try #require(!report.tests.isEmpty, "No subtests were reported")
            let failures = report.tests.filter { $0.status != 0 }
            print("\(test.path) — \(report.tests.count - failures.count)/\(report.tests.count) passed")
            for failure in failures {
                Issue.record(
                    Comment(rawValue: "\(failure.name) [\(failure.status)] \(failure.message ?? "")")
                )
            }
        }
    }

    @Test(
        "Pinned ArrayBuffer and MessagePort transfers",
        arguments: ["structuredClone", "postMessage", "postMessage options"]
    )
    func transfers(_ operation: String) async throws {
        let session = OfflineTransport.session()
        let names = [
            "ArrayBuffer",
            "MessagePort",
            "A detached ArrayBuffer cannot be transferred",
            "A detached platform object cannot be transferred",
            "An object whose interface is deleted from the global object must still be received",
        ]
        let selection = String(decoding: try JSONEncoder().encode(names), as: UTF8.self)
        let path = "/html/webappapis/structured-clone/structured-clone-battery-of-tests"
        let page = Page(
            html: """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>var structuredCloneBatteryOfTests = [];</script>
                <script src="\(path)-with-transferables.js"></script>
                <script src="\(path)-harness.js"></script>
                <script>
                  structuredCloneBatteryOfTests = structuredCloneBatteryOfTests.filter(
                    entry => \(selection).includes(entry.description));
                  runStructuredCloneBatteryOfTests({
                    async structuredClone(data, transfer) {
                      if ("\(operation)" === "structuredClone")
                        return window.structuredClone(data, {transfer});
                      return new Promise(resolve => {
                        window.onmessage = event => resolve(event.data);
                        if ("\(operation)" === "postMessage options")
                          window.postMessage(data, {targetOrigin: "/", transfer});
                        else
                          window.postMessage(data, "/", transfer);
                      });
                    }
                  });
                </script>
                """,
            url: OfflineTransport.origin
        )
        defer { finish(page) }
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let report = try await completion(of: page, session: session)
        #expect(report.status == 0, Comment(rawValue: report.message ?? "Harness error"))
        #expect(report.tests.map(\.name) == names)
        for test in report.tests {
            #expect(test.status == 0, Comment(rawValue: "\(test.name) \(test.message ?? "")"))
        }
    }

    @Test("The reporter preserves failed assertions and waits for asynchronous tests")
    func reporting() async throws {
        let session = OfflineTransport.session()
        let page = Page(
            html: """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>
                  setup({allow_uncaught_exception: true});
                  test(() => assert_equals(2, 3), "failing assertion");
                  async_test(t => { setTimeout(t.step_func_done(() => assert_true(true)), 0); }, "timer");
                </script>
                """,
            url: OfflineTransport.origin
        )
        defer { finish(page) }
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let report = try await completion(of: page, session: session)
        #expect(report.status == 0)
        #expect(report.tests.map(\.status) == [1, 0])
        #expect(report.allowsUncaught)
        #expect(report.unexpected([.scriptRuntimeFailure], hostFailure: false) == [.scriptRuntimeFailure])
    }

    @Test("Only an opted-in passing harness can expect a callback exception", arguments: [true, false])
    func callbackErrors(allow: Bool) async throws {
        let session = OfflineTransport.session()
        let page = Page(
            html: """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>
                  setup({allow_uncaught_exception: true});
                  if (!\(allow)) setup(() => {}, {allow_uncaught_exception: false});
                  setup({explicit_done: true});
                  async_test(t => {
                    addEventListener("error", t.step_func_done(e => {
                      assert_equals(e.error, 7);
                      done();
                    }));
                    setTimeout(() => { throw 7; }, 0);
                  }, "callback");
                </script>
                """,
            url: OfflineTransport.origin
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let report = try await completion(of: page, session: session)
        #expect(report.allowsUncaught == allow)
        #expect((report.status == 0) == allow)
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(!page.hasHostRuntimeFailure)
        #expect(
            report.unexpected(page.diagnostics, hostFailure: page.hasHostRuntimeFailure)
                == (allow ? [] : [.scriptRuntimeFailure])
        )
        #expect(report.unexpected(page.diagnostics, hostFailure: true) == [.scriptRuntimeFailure])
        #expect(
            report.unexpected([.scriptResourceLimit, .resourceLoadFailure], hostFailure: false) == [
                .scriptResourceLimit, .resourceLoadFailure,
            ]
        )
    }

    @Test("A missing fixture cannot satisfy a rejection assertion")
    func missingFixture() async throws {
        let session = OfflineTransport.session()
        let page = Page(
            html: """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>
                  promise_test(t => promise_rejects_js(t, TypeError, fetch('/absent.bin')));
                </script>
                """,
            url: OfflineTransport.origin
        )
        defer { finish(page) }
        try await page.prepare(session: session, viewport: .init(size: viewport))
        await #expect(throws: OfflineTransport.MissingResources(paths: ["/absent.bin"])) {
            try await completion(of: page, session: session)
        }
    }

    private func load(_ path: String, session: BrowserSession) async throws -> sending Page {
        let url = OfflineTransport.origin.appending(path: path)
        let page = try await Page.load(url, session: session, viewport: .init(size: viewport))
        try #require(page.url == url)
        return page
    }

    /// Check diagnostics and outstanding resource failures even when no report arrived.
    private func finish(_ page: Page, report: Report? = nil) {
        let unexpected =
            report?.unexpected(page.diagnostics, hostFailure: page.hasHostRuntimeFailure) ?? page.diagnostics
        #expect(unexpected.isEmpty, "\(page.url) \(unexpected)")
        page.close()
        #expect(throws: Never.self) { try OfflineTransport.checkResources() }
    }

    private func render(_ page: Page) throws -> CGImage {
        let image = try SoftwareRenderer.render(page.layout(viewport: viewport).displayList)
        let bytes = try #require(image.dataProvider?.data as Data?)
        try #require(image.bitsPerPixel == 32 && image.bytesPerRow == image.width * 4)
        let hasContent = bytes.enumerated().contains { offset, byte in byte != bytes[offset % 4] }
        try #require(hasContent, "Unexpected solid image for \(page.url)")
        return image
    }

    private func completion(of page: Page, session: BrowserSession) async throws -> Report {
        let deadline = ContinuousClock.now + .seconds(4)
        let (stream, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        var signals = stream.makeAsyncIterator()
        repeat {
            if let report = try? JSONDecoder().decode(Report.self, from: Data(page.title.utf8)) {
                try OfflineTransport.checkResources()
                return report
            }
            let (next, fetching) = page.observeTasks(wake)
            if fetching {
                let until = min(next ?? deadline, deadline)
                if until > .now {
                    let alarm = Task {
                        try await Task.sleep(until: until, clock: .continuous)
                        wake.yield()
                    }
                    defer { alarm.cancel() }
                    guard await signals.next() != nil else { break }
                }
            } else {
                guard let next, next <= deadline else { break }
                try await Task.sleep(until: next, clock: .continuous)
            }
            _ = try await page.runDueTask(session: session)
        } while ContinuousClock.now < deadline
        throw NoCompletion(url: page.url)
    }

    private struct NoCompletion: Error {
        let url: URL
    }

    private struct Report: Decodable {
        let status: Int
        let message: String?
        let allowsUncaught: Bool
        let tests: [Subtest]

        func unexpected(_ diagnostics: [PageDiagnostic], hostFailure: Bool) -> [PageDiagnostic] {
            guard !hostFailure, allowsUncaught, status == 0, !tests.isEmpty,
                tests.allSatisfy({ $0.status == 0 })
            else { return diagnostics }
            return diagnostics.filter { $0 != .scriptRuntimeFailure }
        }

        struct Subtest: Decodable {
            let name: String
            let status: Int
            let message: String?
        }
    }
}
