import ContentBlocking
import Foundation
import Platform
import Synchronization

/// The rule that stopped a request, for the developer panel and the blocked page.
public struct BlockingRule: Equatable, Sendable {
    public let list: String
    public let text: String

    package init(list: String, text: String) {
        self.list = list
        self.text = text
    }
}

/// A rule of a filter list stopped a request.
package struct ContentBlocked: LocalizedError, Equatable, Sendable {
    package let url: URL
    package let rule: BlockingRule
    /// The rule is about the window that a script opened, not about the page in it.
    package let closesWindow: Bool

    package init(url: URL, rule: BlockingRule, closesWindow: Bool = false) {
        self.url = url
        self.rule = rule
        self.closesWindow = closesWindow
    }

    package var errorDescription: String? {
        "The ad blocker stopped “\(url.host(percentEncoded: false) ?? url.absoluteString)”."
    }
}

/// What the lists need to know about the page behind a request. A sandboxed or `about:blank` frame
/// still belongs to its tab.
package struct FilterContext: Sendable {
    /// The document that makes the request, which is not always the file that names it.
    package var document: URL
    package var tab: URL
    package var blocked: BlockedRequests
    /// Set where the request's destination does not tell, as for a beacon.
    package var types: FilterTypes?
    /// The document whose script opened this window.
    private(set) var opener: Opener?

    struct Opener: Sendable {
        let document: URL
        let tab: URL
        let blocked: BlockedRequests
    }

    package init(tab: URL, blocked: BlockedRequests = BlockedRequests()) {
        document = tab
        self.tab = tab
        self.blocked = blocked
    }

    /// A document without a host, such as `about:srcdoc`, follows the rules of the one that made it.
    package func nested(_ document: URL) -> Self {
        var copy = self
        if document.host(percentEncoded: false)?.isEmpty == false { copy.document = document }
        copy.types = nil
        return copy
    }

    /// The first page of a window that a script of `opener` opened.
    package init(tab: URL, openedFrom opener: FilterContext?) {
        self.init(tab: tab)
        self.opener = opener.map { Opener(document: $0.document, tab: $0.tab, blocked: $0.blocked) }
    }

    package func requesting(_ types: FilterTypes) -> Self {
        var copy = self
        copy.types = types
        return copy
    }
}

/// What the blocker stopped on one page, frames included.
package final class BlockedRequests: Sendable {
    private let count = Mutex(0)

    package init() {}

    package var total: Int { count.withLock { $0 } }

    func add() { count.withLock { $0 += 1 } }
}

/// Decides which requests leave. The sessions of a profile share one, and its rules can change while
/// pages are open.
package final class ContentBlocker: Sendable {
    enum Verdict: Sendable {
        case load
        case block(BlockingRule)
        case closeWindow(BlockingRule)
        case replace(StandIn)
        /// The same address without its tracking parameters.
        case redirect(URL)
    }

    private struct State {
        var engine: FilterEngine?
        var isEnabled = false
        var excludedSites: Set<String> = []
        /// Sites that the user continued to from a blocked page. Forgotten on quit.
        var continuedSites: Set<String> = []
        var waiting: [CheckedContinuation<Void, Never>]?
    }

    private let state = Mutex(State())

    package init() {}

    package var engine: FilterEngine? { state.withLock { $0.engine } }

    package var isEnabled: Bool {
        get { state.withLock { $0.isEnabled } }
        set { state.withLock { $0.isEnabled = newValue } }
    }

    /// Registrable domains whose tabs are left alone.
    package var excludedSites: Set<String> {
        get { state.withLock { $0.excludedSites } }
        set { state.withLock { $0.excludedSites = newValue } }
    }

    package static func site(of url: URL) -> String? {
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return PublicSuffixRules.registrableDomain(for: host) ?? host
    }

    package func continueTo(_ url: URL) {
        guard let site = Self.site(of: url) else { return }
        state.withLock { _ = $0.continuedSites.insert(site) }
    }

    /// The rules for a tab, or nil where nothing is blocked.
    package func engine(for tab: URL) -> FilterEngine? {
        let site = Self.site(of: tab)
        return state.withLock { state in
            guard state.isEnabled else { return nil }
            if let site, state.excludedSites.contains(site) || state.continuedSites.contains(site) {
                return nil
            }
            return state.engine
        }
    }

    // MARK: Loading

    /// Holds requests until the rules arrive, so that the pages of a restored window are filtered.
    /// A slow disk must not stop browsing, so the wait ends after `limit`.
    package func expectRules(within limit: Duration = .seconds(2)) {
        state.withLock { if $0.waiting == nil { $0.waiting = [] } }
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            self?.release()
        }
    }

    package func install(_ engine: FilterEngine?) {
        state.withLock { $0.engine = engine }
        release()
    }

    private func release() {
        let waiting = state.withLock { state in
            defer { state.waiting = nil }
            return state.waiting ?? []
        }
        for request in waiting { request.resume() }
    }

    private func rulesArrive() async {
        guard state.withLock({ $0.isEnabled && $0.waiting != nil }) else { return }
        await withCheckedContinuation { continuation in
            let isWaiting = state.withLock { state in
                guard state.waiting != nil else { return false }
                state.waiting?.append(continuation)
                return true
            }
            if !isWaiting { continuation.resume() }
        }
    }

    // MARK: Requests

    func verdict(
        for url: URL,
        _ context: FilterContext,
        destination: RequestDestination,
        method: String
    ) async -> Verdict {
        await rulesArrive()
        let types = context.types ?? destination.filterTypes
        // The user goes to a page, so the page itself decides whether its site is excluded.
        let isPage = types == .document
        if isPage, let opener = context.opener, let rule = ruleClosingWindow(for: url, from: opener) {
            return .closeWindow(rule)
        }
        guard let engine = engine(for: isPage ? url : context.tab),
            let request = FilterRequest(
                url: url,
                source: context.document,
                top: context.tab,
                types: types,
                method: method
            )
        else { return .load }
        switch engine.decision(for: request) {
        case .block(_, let standIn?) where !isPage:
            context.blocked.add()
            return .replace(standIn)
        case .block(let reference, _):
            context.blocked.add()
            let (list, rule) = engine.describe(reference)
            return .block(BlockingRule(list: list, text: rule))
        case .allow, .allowedByException:
            return engine.removingParameters(from: request).map(Verdict.redirect) ?? .load
        }
    }

    private func ruleClosingWindow(for url: URL, from opener: FilterContext.Opener) -> BlockingRule? {
        // Either page's site can be excluded.
        guard engine(for: url) != nil, let engine = engine(for: opener.tab),
            let request = FilterRequest(url: url, source: opener.document, top: opener.tab, types: .popup),
            case .block(let reference, _) = engine.decision(for: request)
        else { return nil }
        opener.blocked.add()
        let (list, rule) = engine.describe(reference)
        return BlockingRule(list: list, text: rule)
    }

    /// Response fields that the lists add to a page or frame. They can only restrict it further.
    func addedFields(
        for url: URL,
        _ context: FilterContext,
        destination: RequestDestination
    ) -> [(name: String, value: String)] {
        let types = context.types ?? destination.filterTypes
        guard !types.isDisjoint(with: [.document, .subdocument]),
            let engine = engine(for: types == .document ? url : context.tab),
            let request = FilterRequest(url: url, source: context.document, top: context.tab, types: types)
        else { return [] }
        return engine.addedFields(for: request)
    }
}

extension RequestDestination {
    var filterTypes: FilterTypes {
        switch self {
        case .empty: .xmlhttprequest
        case .document: .document
        case .iframe: .subdocument
        case .object: .object
        case .script, .worker: .script
        case .style: .stylesheet
        case .image: .image
        case .font: .font
        case .audio, .video: .media
        }
    }
}

/// Answers a blocked request with a harmless file. As a URL protocol it shares CORS checks, streaming
/// and the network log with a real response.
final class StandInProtocol: URLProtocol, @unchecked Sendable {
    private static let key = "stand-in"

    static func answer(_ request: inout URLRequest, with standIn: StandIn) {
        let copy = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        setProperty(standIn.name, forKey: key, in: copy)
        // Nothing leaves this computer, and a file from the lists must not stay in the cache.
        copy.cachePolicy = .reloadIgnoringLocalCacheData
        request = copy as URLRequest
    }

    override class func canInit(with request: URLRequest) -> Bool {
        property(forKey: key, in: request) != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let standIn = (Self.property(forKey: Self.key, in: request) as? String).flatMap(StandIn.init),
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": standIn.mimeType,
                    "Content-Length": String(standIn.data.count),
                    "Access-Control-Allow-Origin": request.value(forHTTPHeaderField: "Origin") ?? "*",
                    "Access-Control-Allow-Credentials": "true",
                    "Cross-Origin-Resource-Policy": "cross-origin",
                ]
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: standIn.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
