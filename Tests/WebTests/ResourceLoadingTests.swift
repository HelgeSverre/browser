import Foundation
import Networking
import Synchronization
import Testing
import Web

@Suite("Subresource loading", .serialized)
struct ResourceLoadingTests {
    @Test("Module entries share a document map across aliases, redirects, and cycles")
    func moduleGraphLoadsEachRequestOnce() async throws {
        ModuleLoadingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModuleLoadingProtocol.self]
        let page = Page(
            html:
                "<script type=module src='/entry.js'></script><script type=module src='/entry.js'></script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.title == "child/shared")
        #expect(page.diagnostics.isEmpty)
        #expect(
            ModuleLoadingProtocol.requests.withLock { $0 }
                == ["/entry.js", "/rewritten/main.js", "/rewritten/child.js", "/shared.js"]
        )
    }

    @Test("Inline module entries do not share an identity")
    func inlineModuleEntriesRemainDistinct() async throws {
        let page = Page(
            html:
                "<script type=module>document.title += 'first'</script><script type=module>document.title += '/second'</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "first/second")
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Dynamic imports load through the document module map")
    func dynamicImportsUseDocumentModuleMap() async throws {
        ModuleLoadingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModuleLoadingProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: "<script>import('/shared.js').then(module => document.title = module.shared)</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)

        #expect(page.title == "shared")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.requests.withLock { $0 } == ["/shared.js"])
    }

    @Test("A module dependency failure prevents its importer from running")
    func missingModuleDependencyStopsImporter() async throws {
        ModuleLoadingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModuleLoadingProtocol.self]
        let page = Page(
            html:
                "<script type=module src='/fails.js'></script><script type=module src='/fails.js'></script><script>document.title = 'later'</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.title == "later")
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(ModuleLoadingProtocol.requests.withLock { $0 } == ["/fails.js", "/missing.js"])
    }

    @Test("Cancelling a module graph cancels its pending request")
    func cancellingModuleLoadCancelsRequest() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceWindowProtocol.self]
        let task = Task {
            let page = Page(
                html: "<script type=module src='/pending.js'></script>",
                url: URL(string: "https://resources.example.test/")!
            )
            try await page.prepare(session: BrowserSession(configuration: configuration))
        }
        defer { task.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("A selected CSS image still records a failed request")
    func missingSelectedCSSImageRecordsFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = Page(
            html: "<style>div { background-image: url(missing.png) }</style><div></div>",
            url: directory.appending(path: "index.html")
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test("Only CSS images with a potential consumer are fetched")
    func unusedCSSImagesAreNotFetched() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                :root { --selected-image: url(custom.png) }
                .visible { background-image: url(visible.png) }
                .variable { background-image: var(--selected-image) }
                .absent { background-image: url(absent.png) }
                button:hover { background-image: url(hover.png) }
                aside::before { background-image: url(generated.png) }
                @media (min-width: 1000px) { .responsive { background-image: url(responsive.png) } }
                .scripted { background-image: url(scripted.png) }
                </style>
                <div class="visible variable"></div><button></button><aside></aside><div class="responsive"></div><i></i>
                <script>document.querySelector('i').className = 'scripted'</script>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(page.diagnostics.isEmpty)
        let requested = Set(ResourceSelectionProtocol.requested.withLock { $0 })
        #expect(
            requested == [
                "custom.png", "visible.png", "hover.png", "generated.png", "responsive.png", "scripted.png",
            ]
        )
    }

    @Test("Only font faces referenced by author declarations are fetched")
    func unusedFontFacesAreNotFetched() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                @font-face { font-family: Retained; src: url(retained.woff2) }
                @font-face { font-family: Unused; src: url(unused.woff2) }
                @font-face { font-family: Shorthand; src: url(shorthand.woff2) }
                @media (min-width: 1000px) {
                    .card:hover::before { font-f\\61mily: Retained }
                }
                .caption { font: italic 12px Shorthand }
                </style>
                <p>text</p>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(page.diagnostics.isEmpty)
        let requested = Set(ResourceSelectionProtocol.requested.withLock { $0 })
        #expect(requested == ["retained.woff2", "shorthand.woff2"])
    }

    @Test("Each free slot admits a request even while earlier ones are pending", arguments: [false, true])
    func rollingRequests(cancel: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceWindowProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let links = (0..<7).map { "<link rel=stylesheet href='/style-\($0).css'>" }.joined()
            let page = Page(html: links, url: URL(string: "https://resources.example.test/")!)
            try await page.prepare(session: session)
            return page.diagnostics
        }
        defer { task.cancel() }

        // Hold every request. Releasing one of the six must admit the seventh.
        try await ResourceWindowProtocol.waitForRequests(6)
        try #require(ResourceWindowProtocol.pending.withLock { $0.popLast() }).finish()
        try await ResourceWindowProtocol.waitForRequests(6)
        if cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        } else {
            for request in ResourceWindowProtocol.pending.withLock({ $0 }) { request.finish() }
            let diagnostics = try await task.value
            #expect(diagnostics.isEmpty)
        }
    }
}

private final class ResourceSelectionProtocol: URLProtocol, @unchecked Sendable {
    static let requested = Mutex<[String]>([])

    static func reset() { requested.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requested.withLock { $0.append(request.url?.lastPathComponent ?? "") }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "font/woff2"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([0, 1, 2, 3]))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ModuleLoadingProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])

    static func reset() { requests.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { $0.append(url.path) }
        let result: (status: Int, headers: [String: String], source: String) =
            switch url.path {
            case "/entry.js": (302, ["Location": "/rewritten/main.js"], "")
            case "/rewritten/main.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import './child.js'; import { child } from './child.js'; import { shared } from '../shared.js'; document.title += child + '/' + shared"
                )
            case "/rewritten/child.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import '../entry.js'; export const child = 'child'"
                )
            case "/shared.js": (200, ["Content-Type": "text/javascript"], "export const shared = 'shared'")
            case "/fails.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import './missing.js'; document.title = 'unreachable'"
                )
            default: (404, [:], "")
            }
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.status,
            httpVersion: nil,
            headerFields: result.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.source.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ResourceWindowProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let id: ObjectIdentifier
        let finish: @Sendable () -> Void
    }
    static let pending = Mutex<[Request]>([])

    static func reset() { pending.withLock { $0.removeAll() } }

    static func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while pending.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(pending.withLock { $0.count } == count)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = Request(id: ObjectIdentifier(self)) { [weak self] in self?.finish() }
        Self.pending.withLock { $0.append(request) }
    }

    override func stopLoading() {
        let id = ObjectIdentifier(self)
        Self.pending.withLock { $0.removeAll { $0.id == id } }
    }

    func finish() {
        stopLoading()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/css"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("body {}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
