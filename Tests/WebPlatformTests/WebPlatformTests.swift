import CoreGraphics
import Foundation
import Networking
import PixelTest
import Rendering
import Testing
import WPTSupport
import Web

@Suite("Web Platform Tests", .serialized)
struct WebPlatformTests {
    private let viewport = CGSize(width: 800, height: 600)

    @Test("Pinned upstream cases", arguments: try Manifest.loaded.get().tests)
    func run(_ test: Manifest.Test) async throws {
        if let skipReason = test.skipReason {
            print("\(test.path) — skipped: \(skipReason)")
            return
        }
        if let reference = test.reference {
            let session = OfflineTransport.session()
            let page = try await load(test.path, session: session)
            defer { finish(page) }
            let expected = try await load(reference, session: session)
            defer { finish(expected) }
            let actual = try render(page)
            let target = try render(expected)
            let difference = try PixelDifference(actual, target)
            #expect(difference.count == 0, "\(test.path) vs \(reference)")
            print("\(test.path) — \(difference.count) differing pixels")
        } else {
            let report = try await harness(test.path)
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
        let report = try await completion(of: page)
        #expect(report.status == 0, Comment(rawValue: report.message ?? "Harness error"))
        #expect(report.tests.map(\.name) == names)
        for test in report.tests {
            #expect(test.status == 0, Comment(rawValue: "\(test.name) \(test.message ?? "")"))
        }
    }

    @Test("Driver input requires a live target and dispatches trusted events")
    func driverInput() async throws {
        let script = sourceFileURL().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "agent/qa/wpt/driver.js")
        let driver = try String(contentsOf: script, encoding: .utf8)
        let page = Page(
            html: """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>window.test_driver_internal = {};</script>
                <script>\(driver)</script>
                <style>button,div {position:absolute; inset:10px auto auto 10px; width:80px; height:40px}</style>
                <button>go</button>
                <script>
                promise_test(async t => {
                  const button = document.querySelector("button");
                  const events = [];
                  for (const type of ["mousedown", "mouseup", "click"]) {
                    document.addEventListener(type, t.step_func(e => {
                      assert_equals(e.target, button);
                      assert_true(e.isTrusted);
                      assert_true(navigator.userActivation.isActive);
                      events.push(type);
                    }));
                  }
                  const click = () => test_driver_internal.click(button, {x: 50, y: 30});
                  const removed = click();
                  button.remove();
                  await promise_rejects_js(t, Error, removed);
                  document.body.appendChild(button);
                  const covered = click();
                  const cover = document.createElement("div");
                  document.body.appendChild(cover);
                  await promise_rejects_js(t, Error, covered);
                  assert_array_equals(events, []);
                  assert_false(navigator.userActivation.isActive);
                  cover.remove();
                  await click();
                  assert_array_equals(events, ["mousedown", "mouseup", "click"]);
                }, "click");
                promise_test(async t => {
                  const field = document.body.appendChild(document.createElement("input"));
                  const type = keys => test_driver_internal.send_keys(field, keys);
                  const events = [];
                  for (const name of ["keydown", "input", "keyup"]) {
                    field.addEventListener(name, t.step_func(e => {
                      assert_true(e.isTrusted);
                      assert_equals(document.activeElement, field);
                      events.push(e.type);
                    }));
                  }
                  const stale = type("x");
                  field.remove();
                  await promise_rejects_js(t, Error, stale);
                  document.body.appendChild(field);
                  field.readOnly = true;
                  await promise_rejects_js(t, Error, type("x"));
                  field.readOnly = false;
                  await promise_rejects_js(t, Error, type("x\\uE015"));
                  assert_array_equals(events, []);
                  await Promise.all([type("a"), type("b")]);
                  assert_equals(field.value, "ab");
                  assert_array_equals(events, ["keydown","input","keyup","keydown","input","keyup"]);
                  field.onkeydown = e => e.preventDefault();
                  await type("c");
                  assert_equals(field.value, "ab");
                  field.onkeydown = null;
                  const other = document.body.appendChild(document.createElement("textarea"));
                  field.oninput = () => other.focus();
                  await promise_rejects_js(t, Error, type("de"));
                  assert_equals(field.value, "abd");
                  assert_equals(other.value, "");
                  await test_driver_internal.send_keys(other, "fg");
                  assert_equals(other.value, "fg");
                }, "keys");
                promise_test(async t => {
                  const list = document.createElement("select");
                  list.size = 2;
                  list.innerHTML = "<option selected>A</option><option>B</option>";
                  document.body.appendChild(list);
                  const down = () => test_driver_internal.send_keys(list, "\\uE015");
                  const events = [];
                  for (const name of ["keydown", "keyup"]) {
                    list.addEventListener(name, t.step_func(e => {
                      assert_true(e.isTrusted);
                      assert_equals(document.activeElement, list);
                      assert_equals(e.key, "ArrowDown");
                      assert_equals(e.code, "ArrowDown");
                      events.push(e.type);
                    }));
                  }
                  list.disabled = true;
                  await promise_rejects_js(t, Error, down());
                  list.disabled = false;
                  list.addEventListener("keydown", e => e.preventDefault(), {once:true});
                  await down();
                  assert_equals(list.selectedIndex, 0);
                  await down();
                  assert_equals(list.selectedIndex, 1);
                  assert_array_equals(events, ["keydown","keyup","keydown","keyup"]);
                }, "select arrow");
                </script>
                """,
            url: OfflineTransport.origin
        )
        defer { finish(page) }
        let report = try await completion(of: page, testDriver: true)
        #expect(report.status == 0)
        #expect(
            report.tests.map(\.status) == [0, 0, 0],
            Comment(rawValue: report.tests.compactMap(\.message).joined(separator: "\n"))
        )
    }

    @Test("The reporter preserves failed assertions and waits for asynchronous tests")
    func reporting() async throws {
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
        let report = try await completion(of: page)
        #expect(report.status == 0)
        #expect(report.tests.map(\.status) == [1, 0])
        #expect(report.allowsUncaught)
        #expect(report.unexpected([.scriptRuntimeFailure], hostFailure: false) == [.scriptRuntimeFailure])
    }

    @Test("Only an opted-in passing harness can expect a callback exception", arguments: [true, false])
    func callbackErrors(allow: Bool) async throws {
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
        let report = try await completion(of: page)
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
        let url = OfflineTransport.origin.appending(path: "absent.bin")
        await #expect(throws: OfflineTransport.MissingResources(urls: [url.absoluteString])) {
            try await completion(of: page)
        }
    }

    @Test("Auxiliary windows run their own tasks and share the offline fixture checks")
    func auxiliaryWindows() async throws {
        let report = try await harness("/opener", transport: PopupFixtures.self)
        #expect(report.status == 0)
        #expect(
            report.tests.map(\.status) == [0],
            Comment(rawValue: report.tests.first?.message ?? "Missing result")
        )
    }

    @Test("A child cannot hide an unexpected request by handling the rejection")
    func auxiliaryMissingFixture() async throws {
        let url = OfflineTransport.origin.appending(path: "absent.headers")
        await #expect(throws: OfflineTransport.MissingResources(urls: [url.absoluteString])) {
            try await harness("/missing", transport: PopupFixtures.self)
        }
    }

    private func harness(_ path: String, transport: OfflineTransport.Type = OfflineTransport.self)
        async throws -> Report
    {
        try await OfflineWindows(transport: transport, viewport: viewport).run(
            load: { session, context in try await load(path, session: session, context: context) },
            report: Report.decode,
            finish: retire
        )
    }

    private func load(_ path: String, session: BrowserSession, context: AuxiliaryContext? = nil) async throws
        -> sending Page
    {
        let url = OfflineTransport.origin.appending(path: path)
        let page = try await Page.load(
            url,
            session: session,
            environment: Page.HostEnvironment(viewport: .init(size: viewport)),
            options: Page.LoadOptions(
                history: NavigationHistory(),
                context: context
            )
        )
        if page.url != url {
            retire(page, report: nil)
            try #require(page.url == url)
        }
        return page
    }

    /// Check diagnostics and outstanding resource failures even when no report arrived.
    private func finish(_ page: Page) {
        retire(page, report: nil)
        #expect(throws: Never.self) { try OfflineTransport.checkResources() }
    }

    private func retire(_ page: Page, report: Report?) {
        let unexpected =
            report?.unexpected(page.diagnostics, hostFailure: page.hasHostRuntimeFailure) ?? page.diagnostics
        #expect(unexpected.isEmpty, "\(page.url) \(unexpected)")
        page.close()
    }

    private func render(_ page: Page) throws -> CGImage {
        let image = try SoftwareRenderer.render(page.layout(viewport: viewport).displayList)
        let bytes = try #require(image.dataProvider?.data as Data?)
        try #require(image.bitsPerPixel == 32 && image.bytesPerRow == image.width * 4)
        let hasContent = bytes.enumerated().contains { offset, byte in byte != bytes[offset % 4] }
        try #require(hasContent, "Unexpected solid image for \(page.url)")
        return image
    }

    private func completion(of page: Page, testDriver: Bool = false) async throws -> Report {
        try await OfflineWindows(viewport: viewport).run(
            testDriver: testDriver,
            load: { session, _ in
                try await page.prepare(session: session, viewport: .init(size: viewport))
                return page
            },
            report: Report.decode,
            finish: { _, _ in }
        )
    }

    private struct Report: Decodable {
        static func decode(_ page: Page) -> Report? {
            try? JSONDecoder().decode(Report.self, from: Data(page.title.utf8))
        }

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

private final class PopupFixtures: OfflineTransport, @unchecked Sendable {
    override class func responseBody(path: String) throws -> Data? {
        let body: String
        switch path {
        case "/opener", "/missing":
            body = """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                <script>
                  async_test(t => {
                    const child = window.open("/superseded");
                    assert_not_equals(child, null);
                    child.location = "\(path == "/opener" ? "/intermediate" : "/reject")";
                    window.onmessage = t.step_func_done(e => {
                      assert_equals(e.data, "\(path == "/opener" ? "hello" : "rejected")");
                      assert_equals(e.source, child);
                      child.close();
                      assert_true(child.closed);
                    });
                  }, "message from child");
                </script>
                """
        case "/intermediate":
            body = "<script>setTimeout(() => location.replace('/child'), 0)</script>"
        case "/child", "/reject":
            body = """
                <script>
                  setTimeout(() => fetch("\(path == "/child" ? "/message.txt" : "/absent.headers")")
                    .then(r => r.text(), () => "rejected")
                    .then(text => opener.postMessage(text, "/")), 0);
                </script>
                """
        case "/message.txt": body = "hello"
        default: return try super.responseBody(path: path)
        }
        return Data(body.utf8)
    }
}

extension OfflineWindows {
    convenience init(transport: OfflineTransport.Type = OfflineTransport.self, viewport: CGSize) {
        self.init(
            session: transport.session(),
            viewport: viewport,
            timeout: .seconds(4),
            checkResources: OfflineTransport.checkResources
        ) { page in
            #expect(page.diagnostics.isEmpty, "\(page.url) \(page.diagnostics)")
        }
    }
}
