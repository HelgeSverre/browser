import Foundation
import Networking
import Synchronization
import Testing
import Web

@Suite("Worker script loading", .serialized)
struct WorkerLoadingTests {
    private let session = WorkerTransport.session()
    private let document = URL(string: "https://scripts.example.test/dir/page#fragment")!

    private func load(_ script: String, policy: [String] = []) async throws -> Page {
        let page = Page(html: "<script>\(script)</script>", url: document)
        try await page.prepare(session: session, policyHeaders: policy)
        return page
    }

    private func drain(_ page: Page, until expected: String) async throws {
        defer { page.close() }
        let deadline = ContinuousClock.now + .seconds(2)
        while page.title != expected, ContinuousClock.now < deadline, page.diagnostics.isEmpty {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == expected)
    }

    @Test func redirectedClassicImportsShareTheWorkerGlobalAndRunInOrder() async throws {
        let page = try await load(
            """
            document.cookie = "color=red; Path=/";
            const worker = new Worker('start.js', {name: 'alpha', credentials: 'omit'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "alpha/one/two/one/lib/classic.js")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(
            requests.map { $0.url?.path } == [
                "/dir/start.js", "/lib/classic.js", "/lib/one.js", "/lib/two.js", "/lib/one.js",
            ]
        )
        #expect(requests.first?.value(forHTTPHeaderField: "Cookie") == "color=red")
        #expect(
            requests.first?.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/dir/page"
        )
        #expect(requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Referer") == nil })
    }

    @Test func moduleMapIsSharedOnlyInsideOneWorker() async throws {
        await session.setDocumentCookie("color=red; Path=/", for: document)
        let page = try await load(
            """
            for (let i = 0; i < 2; ++i) {
              const worker = new Worker('module.js', {type:'module', credentials:'omit'});
              worker.onmessage = e => document.title += e.data;
            }
            """
        )
        let result = "1/TypeError/https://scripts.example.test/lib/value.js"
        try await drain(page, until: result + result)
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.filter { $0.url?.path == "/lib/value.js" }.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(await session.documentCookie(for: document) == "color=red")
    }

    @Test func invalidWorkerArgumentsThrowBeforeAnyRequest() async throws {
        let page = try await load(
            """
            try { new Worker('https://['); } catch (e) {
              if (e instanceof DOMException) document.title = e.name;
            }
            try { new Worker('start.js', { credentials: 'bad' }); } catch (e) {
              document.title += '/' + e.name;
            }
            """
        )
        try await drain(page, until: "SyntaxError/TypeError")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: ["include", "same-origin"])
    func moduleDependenciesUseCORSAndRequestedCredentials(_ mode: String) async throws {
        let page = try await load(
            """
            document.cookie = "color=red; Domain=example.test; Path=/";
            const worker = new Worker('remote.js', {type:'module', credentials:'\(mode)'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "loaded")
        let requests = WorkerTransport.requests.withLock { $0 }
        let remote = try #require(requests.first { $0.url?.path == "/dependency.js" })
        #expect(remote.value(forHTTPHeaderField: "Origin") == "https://scripts.example.test")
        #expect(remote.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/")
        #expect(remote.value(forHTTPHeaderField: "Cookie") == (mode == "include" ? "color=red" : nil))
        #expect(requests.last?.url?.path == "/nested.js")
        #expect(requests.last?.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test func workerEntryRestrictionsApplyAtEveryHop() async throws {
        let page = try await load(
            """
            for (const path of ['blocked.js', 'redirect.js', 'wrong.js', 'https://other.example.test/start.js']) {
              const worker = new Worker(path);
              worker.onerror = () => document.title += 'x';
            }
            """,
            policy: [
                "script-src 'unsafe-inline'; child-src 'none'; worker-src https://scripts.example.test/dir/redirect.js https://scripts.example.test/dir/wrong.js https://other.example.test"
            ]
        )
        try await drain(page, until: "xxxx")
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path }.sorted() } == [
                "/dir/redirect.js", "/dir/wrong.js",
            ]
        )
    }

    @Test func importedThrowsKeepIdentityAndAbortOnlyThatImportList() async throws {
        let page = try await load(
            """
            const worker = new Worker('catch.js');
            worker.onmessage = e => document.title = e.data;
            worker.postMessage(null);
            """
        )
        try await drain(page, until: "same/NetworkError/NetworkError")
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path } } == [
                "/dir/catch.js", "/dir/throw.js", "/dir/wrong.js",
            ]
        )
    }

    @Test(arguments: [
        "child-src 'none'; script-src 'self' 'unsafe-inline'", "script-src 'unsafe-inline'",
        "default-src 'none'; script-src-elem 'unsafe-inline'",
    ])
    func workerPolicyFallback(_ policy: String) async throws {
        let page = try await load(
            """
            new Worker('blocked.js').onerror = () => document.title = 'blocked';
            """,
            policy: [policy]
        )
        try await drain(page, until: "blocked")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: ["pending.js", "wait.js", "wait-module.js"])
    func ownerShutdownCancelsNetworkRequests(_ entry: String) async throws {
        let page = try await load(
            """
            const worker = new Worker('\(entry)', {type:'\(entry == "wait-module.js" ? "module" : "classic")'});
            """
        )
        let deadline = ContinuousClock.now + .seconds(2)
        while WorkerTransport.requests.withLock({ $0.last?.url?.path }) != "/dir/pending.js",
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(1))
        }
        page.close()
        while !WorkerTransport.cancelled.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(WorkerTransport.cancelled.withLock { $0 })
    }
}

private final class WorkerTransport: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URLRequest]>([])
    static let cancelled = Mutex(false)
    static func session() -> BrowserSession {
        requests.withLock { $0.removeAll() }
        cancelled.withLock { $0 = false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkerTransport.self]
        return BrowserSession(configuration: configuration)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if request.url?.path == "/dir/pending.js" { Self.cancelled.withLock { $0 = true } }
    }

    override func startLoading() {
        let url = request.url!
        Self.requests.withLock { $0.append(request) }
        var status = 200
        var headers = ["Content-Type": "text/javascript"]
        var body = ""
        switch url.path {
        case "/dir/remote.js":
            body = "import 'https://other.example.test/dependency.js'; postMessage('loaded')"
        case "/dependency.js", "/nested.js":
            headers["Access-Control-Allow-Origin"] = "https://scripts.example.test"
            headers["Access-Control-Allow-Credentials"] = "true"
            headers["Referrer-Policy"] = "no-referrer"
            if url.path == "/dependency.js" { body = "import './nested.js'" }
        case "/dir/catch.js":
            headers["Content-Security-Policy"] = "script-src 'self'"
            body = """
                const token = {};
                onmessage = () => {
                  let result = '';
                  try { importScripts('throw.js', 'unused.js'); } catch(e) { if (e === token) result = 'same'; }
                  try { importScripts('wrong.js'); } catch(e) { result += '/' + e.name; }
                  try { importScripts('https://other.example.test/import.js'); } catch(e) { result += '/' + e.name; }
                  postMessage(result);
                }
                """
        case "/dir/throw.js": body = "throw token"
        case "/dir/pending.js": return
        case "/dir/wait.js": body = "importScripts('pending.js')"
        case "/dir/wait-module.js": body = "import './pending.js'"
        case "/dir/start.js", "/dir/module.js":
            status = 302
            headers["Location"] = url.path == "/dir/start.js" ? "/lib/classic.js" : "/lib/main.js"
            headers["Referrer-Policy"] = "no-referrer"
        case "/lib/classic.js":
            headers["Referrer-Policy"] = "no-referrer"
            body =
                "let value = name; importScripts('one.js', 'two.js', 'one.js'); postMessage(value + self.location.pathname)"
        case "/lib/one.js": body = "value += '/one'"
        case "/lib/two.js": body = "value += '/two'"
        case "/lib/main.js":
            headers["Set-Cookie"] = "color=green; Path=/"
            body = """
                import './indirect.js'; import {url} from './value.js';
                try { importScripts(); } catch(e) { postMessage(self.count + '/' + e.name + '/' + url) }
                """
        case "/lib/indirect.js": body = "import './value.js'"
        case "/lib/value.js": body = "self.count = (self.count || 0) + 1; export const url = import.meta.url"
        case "/dir/redirect.js":
            status = 302
            headers["Location"] = "https://other.example.test/start.js"
        case "/dir/wrong.js": headers["Content-Type"] = "text/plain"
        default: status = 404
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
