import Foundation
import Networking
import Synchronization
import Testing
import Web

@Suite("Subresource loading", .serialized)
struct ResourceLoadingTests {
    @Test func completedRequestsOpenSlotsWithoutWaitingForTheSlowestRequest() async throws {
        ResourceWindowProtocol.reset()

        let loading = Task {
            let page = resourcePage(with: 7)
            try await page.prepare(session: BrowserSession(configuration: resourceConfiguration()))
        }

        let result = try await windowResult()
        #expect(result.startedBeforeFirstCompleted)
        #expect(result.maximumActive <= 6)

        try await loading.value
        #expect(ResourceWindowProtocol.snapshot.started == 7)
    }

    @Test func cancellationWhileTheLastWindowIsActiveDoesNotSucceed() async throws {
        ResourceWindowProtocol.reset()
        let loading = Task {
            let page = resourcePage(with: 7)
            try await page.prepare(session: BrowserSession(configuration: resourceConfiguration()))
        }
        let result = try await windowResult()
        #expect(result.startedBeforeFirstCompleted)
        #expect(result.started == 7)

        loading.cancel()
        switch await loading.result {
        case .success:
            Issue.record("canceled resource loading completed successfully")
        case .failure:
            break
        }
    }
}

private func windowResult() async throws -> ResourceWindowProtocol.Snapshot {
    for _ in 0..<1_000 {
        let result = ResourceWindowProtocol.snapshot
        if result.startedBeforeFirstCompleted || result.firstCompleted { return result }
        try await Task.sleep(for: .milliseconds(5))
    }
    return ResourceWindowProtocol.snapshot
}

private func resourcePage(with styles: Int) -> Page {
    let links = (0..<styles).map { "<link rel=stylesheet href='/style-\($0).css'>" }.joined()
    return Page(html: links, url: URL(string: "https://resources.example.test/document")!)
}

private func resourceConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ResourceWindowProtocol.self]
    return configuration
}

private final class ResourceWindowProtocol: URLProtocol, @unchecked Sendable {
    struct Snapshot: Sendable {
        let started: Int
        let maximumActive: Int
        let firstCompleted: Bool
        let startedBeforeFirstCompleted: Bool
    }

    private struct State: Sendable {
        var started = 0
        var active = 0
        var maximumActive = 0
        var firstCompleted = false
        var startedBeforeFirstCompleted = false
    }

    private static let state = Mutex(State())

    static func reset() {
        state.withLock { $0 = State() }
    }

    static var snapshot: Snapshot {
        state.withLock {
            Snapshot(
                started: $0.started,
                maximumActive: $0.maximumActive,
                firstCompleted: $0.firstCompleted,
                startedBeforeFirstCompleted: $0.startedBeforeFirstCompleted
            )
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let order = Self.state.withLock { state in
            state.started += 1
            state.active += 1
            state.maximumActive = max(state.maximumActive, state.active)
            if state.started == 7 { state.startedBeforeFirstCompleted = !state.firstCompleted }
            return state.started
        }
        if order == 1 {
            waitForInitialWindow()
        } else {
            finishLoading(order: order, after: .milliseconds(5))
        }
    }

    override func stopLoading() {}

    private func waitForInitialWindow() {
        let ready = Self.state.withLock { $0.started >= 6 }
        guard ready else {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
                self?.waitForInitialWindow()
            }
            return
        }
        finishLoading(order: 1, after: .milliseconds(300))
    }

    private func finishLoading(order: Int, after delay: DispatchTimeInterval) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            Self.state.withLock { state in
                state.active -= 1
                if order == 1 { state.firstCompleted = true }
            }
            guard let self, let url = self.request.url else { return }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/css"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data("body {}".utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
}
