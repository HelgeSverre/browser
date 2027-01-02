import Foundation
import Layout
import Networking
import Synchronization

struct InlineFrameContext: Sendable {
    let ancestorURLs: [URL]
    var sandboxedOrigin: Bool
    var allowsForms = true
    var allowedNavigation = FrameSandbox.Navigation.unrestricted
    var sessionStorage: LocalStorage?
    var window: WindowIdentity?
    fileprivate weak var delivery: FrameNavigation.Delivery?

    func acceptMessages(in document: WindowDocument) {
        delivery?.state.withLock { $0.parsing = document }
    }

    static let root = Self(ancestorURLs: [], sandboxedOrigin: false)

    func origin(for url: URL, inheriting: Bool, sandboxed: Bool) -> WindowOrigin {
        if inheriting, !sandboxed, let creator = window?.embedder { return creator.origin }
        return WindowOrigin(url, sandboxed: sandboxed)
    }

    /// HTML §13.2.3.2 uses the container's encoding only for same-origin
    /// documents. Check the final response, including its own sandbox.
    func htmlFallback(for response: Response, parentEncoding: WebTextEncoding) -> WebTextEncoding {
        guard parentEncoding != .utf8, parentEncoding != .utf16LE, parentEncoding != .utf16BE,
            !sandboxedOrigin, let origin = window?.embedder?.origin.httpOrigin,
            origin == HTTPOrigin(response.url),
            FrameSandbox.policies(in: response.headerValues(for: "Content-Security-Policy"))
                .allSatisfy(\.preservesOrigin)
        else { return .utf8 }
        return parentEncoding
    }

    func descendant(
        embeddedBy url: URL,
        sandboxedOrigin: Bool,
        allowsForms: Bool,
        allowedNavigation: FrameSandbox.Navigation,
        sessionStorage: LocalStorage
    ) -> Self {
        Self(
            ancestorURLs: [url] + ancestorURLs,
            sandboxedOrigin: sandboxedOrigin,
            allowsForms: allowsForms,
            allowedNavigation: allowedNavigation,
            sessionStorage: sessionStorage
        )
    }
}

/// The fetch and preparation task owns the child until it transfers the
/// finished page to the embedding document's event loop, exactly once.
final class FrameNavigation {
    enum Source: Sendable {
        case network(URL)
        case submittedData(URL, policy: ScriptPolicy?)
        case inline(
            String,
            base: URL,
            policy: ScriptPolicy?,
            navigation: NavigationContext,
            isBlank: Bool = false
        )
    }

    fileprivate final class Delivery: Sendable {
        struct State {
            var wake: AsyncStream<Void>.Continuation?
            var ready: ContinuousClock.Instant?
            var result: Prepared?
            weak var parsing: WindowDocument?
        }
        let state = Mutex(State())

        func takeResult() -> Prepared? {
            state.withLock {
                let result = $0.result
                $0.result = nil
                return result
            }
        }
    }

    final class Prepared: Sendable {
        /// A response that leaves the frame's document in place.
        enum Transfer: Sendable {
            case download(Download)
            case blocked
            /// A filter list blocked the document.
            case filtered
        }

        let image: Response?
        let timing: PerformanceTimeline.ResourceTiming?
        let transfer: Transfer?
        /// Why the page is an error document instead of the one requested.
        let failure: PageDiagnostic?
        private let page: Mutex<Page?>

        fileprivate init(
            _ child: sending Page,
            timing: PerformanceTimeline.ResourceTiming? = nil,
            failure: PageDiagnostic? = nil
        ) {
            self.timing = timing
            self.failure = failure
            image = nil
            transfer = nil
            page = Mutex(child)
        }

        fileprivate init(image: Response? = nil, transfer: Transfer? = nil) {
            self.image = image
            self.transfer = transfer
            timing = nil
            failure = nil
            page = Mutex(nil)
        }

        fileprivate func cancelDownload() {
            if case .download(let download) = transfer { download.cancel() }
        }

        func takePage() -> sending Page? {
            page.withLock {
                let result = $0
                $0 = nil
                return result
            }
        }
    }

    private let delivery = Delivery()
    private let task: Task<Void, Never>

    init(
        source: Source,
        declaredSource: URL,
        parentEncoding: WebTextEncoding,
        timingClock: PerformanceClock?,
        loadsObjectData: Bool = false,
        allow: String? = nil,
        policy: FramePolicy,
        context: InlineFrameContext,
        session: BrowserSession,
        scripting: Bool,
        viewport: LayoutViewport?,
        screen: ScreenMetrics,
        windowMetrics: WindowMetrics,
        windowMetricsFromHost: Bool,
        visibility: Page.Visibility,
        mediaCapture: (any ScriptMediaCaptureProvider)?,
        permissions: (any ScriptPermissionProvider)?,
        midiDevices: (any MIDIDeviceProvider)?,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        let timeOrigin = now()
        task = Task { [delivery] in
            let prepared: Prepared?
            func prepare(
                _ response: Response,
                content: sending NavigatedDocument.Content,
                context: InlineFrameContext,
                scripting: Bool,
                inheriting inheritedPolicy: ScriptPolicy? = nil,
                baseURL: URL? = nil,
                failure: PageDiagnostic? = nil
            ) async throws -> Prepared {
                let isSrcdoc: Bool
                let isBlank: Bool
                switch source {
                case .network, .submittedData:
                    isSrcdoc = false
                    isBlank = false
                case .inline(_, _, _, _, let blank):
                    isSrcdoc = !blank
                    isBlank = blank
                }
                var childContext = context
                childContext.delivery = delivery
                let child = Page(
                    html: content.html,
                    url: response.url,
                    scripting: scripting,
                    navigationContext: response.navigationContext,
                    inlineFrameContext: childContext,
                    visibility: visibility,
                    inheritedBaseURL: baseURL,
                    initialBlank: isBlank,
                    isSrcdoc: isSrcdoc,
                    document: content.document
                )
                child.mediaCapture = mediaCapture
                child.permissions = permissions
                child.midiDevices = midiDevices
                child.setWindowMetrics(windowMetrics, fromHost: windowMetricsFromHost)
                if let charset = content.charset { child.document.documentCharset = charset }
                child.document.documentLastModified = response.lastModified?.timeIntervalSince1970
                let hints = policy.network?.clientHints ?? .navigation
                let hintContainer = hints.policy?.container(
                    allow: allow,
                    src: declaredSource,
                    sandboxed: context.sandboxedOrigin
                )
                var network = DocumentNetwork(
                    navigation: policy.network?.navigation,
                    hints: hints,
                    parentConsole: policy.network?.console
                )
                network.filter = policy.network?.filter?.nested(response.url)
                try await child.prepare(
                    response: response,
                    inheritedPolicy: inheritedPolicy,
                    hintContainer: hintContainer,
                    session: session,
                    viewport: viewport,
                    screen: screen,
                    network: network,
                    timeOrigin: timeOrigin,
                    now: now
                )
                let timing = timingClock.flatMap {
                    PerformanceTimeline.ResourceTiming(
                        element: "iframe",
                        response: response,
                        client: policy.embedderURL,
                        clock: $0,
                        opaqueClient: policy.opaqueEmbedder
                    )
                }
                return Prepared(child, timing: timing, failure: failure)
            }
            /// HTML §7.4.5 replaces the document with one that reports the error. Its opaque
            /// origin keeps the embedding page from reading it.
            func errorDocument(for error: any Error) async throws -> Prepared {
                var context = context
                context.sandboxedOrigin = true
                let rejected = if case BrowserSessionError.policyRejected = error { true } else { false }
                let html = "<title>Error</title><p>This page could not be loaded.</p>"
                return try await prepare(
                    Response(
                        data: Data(html.utf8),
                        url: URL(string: "about:error")!,
                        status: 200,
                        mimeType: "text/html"
                    ),
                    content: .init(html: html, document: nil, charset: nil),
                    context: context,
                    scripting: false,
                    failure: rejected ? .navigationPolicyRejected : .resourceLoadFailure
                )
            }
            func load() async throws -> Prepared {
                var context = context
                let response: Response
                let inheritedPolicy: ScriptPolicy?
                let baseURL: URL?
                switch source {
                case .network(let url):
                    response = try await policy.load(url, using: session)
                    if let download = response.download {
                        // HTML §7.4.5: both the link's document and the frame must allow it.
                        guard policy.allowsDownloads, context.allowedNavigation.contains(.downloads) else {
                            download.cancel()
                            return Prepared(transfer: .blocked)
                        }
                        return Prepared(transfer: .download(download))
                    }
                    guard
                        policy.submission != nil || policy.followsLink || policy.isReload
                            || !context.ancestorURLs.contains(where: {
                                $0.hasSameDocumentURL(as: response.url)
                            })
                    else { throw URLError(.cannotLoadFromNetwork) }
                    inheritedPolicy = nil
                    baseURL = nil
                case .submittedData(let url, let parentPolicy):
                    let checks = policy.requestPolicy
                    guard checks.allows(url) else { throw BrowserSessionError.policyRejected }
                    response = try dataURLResponse(url)
                    guard checks.allows(response) else { throw BrowserSessionError.policyRejected }
                    context.sandboxedOrigin = true
                    inheritedPolicy = parentPolicy?.inheritedByFrame(ancestors: context.ancestorURLs, at: url)
                    baseURL = nil
                case .inline(let html, let base, let parentPolicy, let navigation, _):
                    response = Response(
                        data: Data(html.utf8),
                        url: policy.embedderURL,
                        status: 200,
                        mimeType: "text/html",
                        navigationContext: navigation
                    )
                    inheritedPolicy = parentPolicy?.inheritedByFrame(ancestors: context.ancestorURLs)
                    baseURL = base
                }
                try Task.checkCancellation()
                if loadsObjectData {
                    guard (200..<300).contains(response.status), ![204, 205].contains(response.status)
                    else { throw URLError(.badServerResponse) }
                    if let type = response.mimeType?.lowercased(), type.hasPrefix("image/"),
                        type != "image/svg+xml"
                    {
                        return Prepared(image: response)
                    }
                }
                let content: NavigatedDocument.Content
                if case .inline(let html, _, _, _, _) = source {
                    // srcdoc is already a string. A meta declaration cannot reinterpret its code points.
                    content = .init(html: html, document: nil, charset: nil)
                } else {
                    content = NavigatedDocument.content(
                        for: response,
                        htmlFallback: context.htmlFallback(for: response, parentEncoding: parentEncoding)
                    )
                }
                if loadsObjectData, content.document == nil, let type = response.mimeType,
                    type.lowercased() != "text/html"
                {
                    throw URLError(.cannotDecodeContentData)
                }
                return try await prepare(
                    response,
                    content: content,
                    context: context,
                    scripting: scripting && policy.sandbox.allowsScripts,
                    inheriting: inheritedPolicy,
                    baseURL: baseURL
                )
            }
            do {
                prepared = try await load()
            } catch is ContentBlocked where !policy.followsLink {
                prepared = Prepared(transfer: .filtered)
            } catch {
                prepared =
                    policy.followsLink && !Task.isCancelled ? try? await errorDocument(for: error) : nil
            }
            let ready = now()
            let wake = delivery.state.withLock {
                $0.result = prepared
                $0.ready = ready
                return $0.wake
            }
            // Check after storing the result, so that either this task or deinit cancels its download.
            guard !Task.isCancelled else {
                delivery.takeResult()?.cancelDownload()
                return
            }
            wake?.yield()
        }
    }

    deinit {
        task.cancel()
        delivery.takeResult()?.cancelDownload()
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        delivery.state.withLock { $0.wake = wake }
    }

    var ready: ContinuousClock.Instant? { delivery.state.withLock { $0.ready } }
    var messageDestination: WindowDocument? { delivery.state.withLock { $0.parsing } }

    func takeResult() -> Prepared? { delivery.takeResult() }
}
