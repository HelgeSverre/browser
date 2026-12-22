import Foundation
import Layout
import Networking
import Synchronization

struct InlineFrameContext: Sendable {
    let ancestorURLs: [URL]
    let sandboxedOrigin: Bool
    var allowsForms = true
    var allowedNavigation = FrameSandbox.Navigation.unrestricted
    var name = ""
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

    func descendant(
        embeddedBy url: URL,
        sandboxedOrigin: Bool,
        allowsForms: Bool,
        allowedNavigation: FrameSandbox.Navigation,
        name: String,
        sessionStorage: LocalStorage
    ) -> Self {
        Self(
            ancestorURLs: [url] + ancestorURLs,
            sandboxedOrigin: sandboxedOrigin,
            allowsForms: allowsForms,
            allowedNavigation: allowedNavigation,
            name: name,
            sessionStorage: sessionStorage
        )
    }
}

/// The fetch and preparation task owns the child until it transfers the
/// finished page to the embedding document's event loop, exactly once.
final class FrameNavigation {
    enum Source: Sendable {
        case network(URL)
        case inline(String, base: URL, policy: ScriptPolicy, navigation: NavigationContext)
    }

    fileprivate final class Delivery: Sendable {
        struct State {
            var wake: AsyncStream<Void>.Continuation?
            var ready: ContinuousClock.Instant?
            var result: Prepared?
            weak var parsing: WindowDocument?
        }
        let state = Mutex(State())
    }

    final class Prepared: Sendable {
        let image: Response?
        let timing: PerformanceTimeline.ResourceTiming?
        private let page: Mutex<Page?>

        fileprivate init(_ child: sending Page, timing: PerformanceTimeline.ResourceTiming?) {
            self.timing = timing
            image = nil
            page = Mutex(child)
        }

        fileprivate init(image: Response) {
            self.image = image
            timing = nil
            page = Mutex(nil)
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
        timingClock: PerformanceClock?,
        isObject: Bool = false,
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
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        let timeOrigin = now()
        task = Task { [delivery] in
            let prepared: Prepared?
            func load() async throws -> Prepared {
                let response: Response
                let inheritedPolicy: ScriptPolicy?
                let baseURL: URL?
                switch source {
                case .network(let url):
                    response = try await policy.load(url, using: session)
                    guard
                        policy.submission != nil
                            || !context.ancestorURLs.contains(where: {
                                $0.hasSameDocumentURL(as: response.url)
                            })
                    else { throw URLError(.cannotLoadFromNetwork) }
                    inheritedPolicy = nil
                    baseURL = nil
                case .inline(let html, let base, let parentPolicy, let navigation):
                    response = Response(
                        data: Data(html.utf8),
                        url: policy.embedderURL,
                        status: 200,
                        mimeType: "text/html",
                        navigationContext: navigation
                    )
                    inheritedPolicy = parentPolicy.inheritedByFrame(ancestors: context.ancestorURLs)
                    baseURL = base
                }
                try Task.checkCancellation()
                if isObject {
                    guard (200..<300).contains(response.status), ![204, 205].contains(response.status)
                    else { throw URLError(.badServerResponse) }
                    if let type = response.mimeType?.lowercased(), type.hasPrefix("image/"),
                        type != "image/svg+xml"
                    {
                        return Prepared(image: response)
                    }
                }
                let allowScripts = scripting && policy.sandbox.allowsScripts

                let content: NavigatedDocument.Content
                if case .inline(let html, _, _, _) = source {
                    // srcdoc is already a string. A meta declaration cannot reinterpret its code points.
                    content = .init(html: html, document: nil, charset: nil)
                } else {
                    content = NavigatedDocument.content(for: response)
                }
                if isObject, content.document == nil, let type = response.mimeType,
                    type.lowercased() != "text/html"
                {
                    throw URLError(.cannotDecodeContentData)
                }
                var childContext = context
                childContext.delivery = delivery
                let child = Page(
                    html: content.html,
                    url: response.url,
                    scripting: allowScripts,
                    navigationContext: response.navigationContext,
                    inlineFrameContext: childContext,
                    visibility: visibility,
                    inheritedBaseURL: baseURL,
                    document: content.document
                )
                child.mediaCapture = mediaCapture
                child.setWindowMetrics(windowMetrics, fromHost: windowMetricsFromHost)
                if let charset = content.charset { child.document.documentCharset = charset }
                let hints = policy.network?.clientHints ?? .navigation
                let hintContainer = hints.policy?.container(
                    allow: allow,
                    src: declaredSource,
                    sandboxed: context.sandboxedOrigin
                )
                try await child.prepare(
                    response: response,
                    inheritedPolicy: inheritedPolicy,
                    hintContainer: hintContainer,
                    session: session,
                    viewport: viewport,
                    screen: screen,
                    network: DocumentNetwork(navigation: policy.network?.navigation, hints: hints),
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
                return Prepared(child, timing: timing)
            }
            do {
                prepared = try await load()
            } catch {
                prepared = nil
            }
            guard !Task.isCancelled else { return }
            let ready = now()
            let wake = delivery.state.withLock {
                $0.result = prepared
                $0.ready = ready
                return $0.wake
            }
            wake?.yield()
        }
    }

    deinit { task.cancel() }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        delivery.state.withLock { $0.wake = wake }
    }

    var ready: ContinuousClock.Instant? { delivery.state.withLock { $0.ready } }
    var messageDestination: WindowDocument? { delivery.state.withLock { $0.parsing } }

    func takeResult() -> Prepared? {
        delivery.state.withLock {
            let result = $0.result
            $0.result = nil
            return result
        }
    }
}
