import Foundation
import Layout
import Networking
import Synchronization

struct InlineFrameContext: Sendable {
    let ancestorURLs: [URL]
    let sandboxedOrigin: Bool
    var allowsForms = true
    var name = ""
    var sessionStorage: LocalStorage?

    static let root = Self(ancestorURLs: [], sandboxedOrigin: false)

    func descendant(
        embeddedBy url: URL,
        sandboxedOrigin: Bool,
        allowsForms: Bool,
        name: String,
        sessionStorage: LocalStorage
    ) -> Self {
        Self(
            ancestorURLs: [url] + ancestorURLs,
            sandboxedOrigin: sandboxedOrigin,
            allowsForms: allowsForms,
            name: name,
            sessionStorage: sessionStorage
        )
    }
}

/// The fetch and preparation task owns the child until it transfers the
/// finished page to the embedding document's event loop, exactly once.
final class FrameNavigation {
    private final class Delivery: Sendable {
        struct State {
            var wake: AsyncStream<Void>.Continuation?
            var ready: ContinuousClock.Instant?
            var result: Prepared?
        }
        let state = Mutex(State())
    }

    final class Prepared: Sendable {
        private let page: Mutex<Page?>

        fileprivate init(_ child: sending Page) {
            page = Mutex(child)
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
        url: URL,
        policy: FramePolicy,
        context: InlineFrameContext,
        session: BrowserSession,
        scripting: Bool,
        viewport: LayoutViewport?,
        screen: ScreenMetrics,
        visibility: Page.Visibility,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        let timeOrigin = now()
        task = Task { [delivery] in
            let prepared: Prepared?
            do {
                let response = try await policy.load(url, using: session)
                try Task.checkCancellation()
                guard
                    policy.submission != nil
                        || !context.ancestorURLs.contains(where: { $0.hasSameDocumentURL(as: response.url) })
                else { throw URLError(.cannotLoadFromNetwork) }
                let allowScripts =
                    scripting && policy.sandbox?.allowsScripts == true
                    && policy.sandbox?.preservesOrigin == true
                let child = Page(
                    html: String(decoding: response.data, as: UTF8.self),
                    url: response.url,
                    scripting: allowScripts,
                    navigationContext: response.navigationContext,
                    inlineFrameContext: context,
                    visibility: visibility
                )
                try await child.prepare(
                    response: response,
                    session: session,
                    viewport: viewport,
                    screen: screen,
                    network: DocumentNetwork(navigation: policy.network?.navigation),
                    timeOrigin: timeOrigin,
                    now: now
                )
                prepared = Prepared(child)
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

    func takeResult() -> Prepared? {
        delivery.state.withLock {
            let result = $0.result
            $0.result = nil
            return result
        }
    }
}
