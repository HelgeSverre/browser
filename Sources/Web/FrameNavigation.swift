import Foundation
import Layout
import Networking
import Synchronization

/// Descendants prepare on independent tasks. Charge each live document and
/// its source against the same page-wide limits, even during replacement.
final class InlineFrameBudget: Sendable {
    static let maximumDepth = 8
    static let maximumDocuments = 32
    static let maximumSourceBytes = 1_048_576
    static let maximumNavigations = 96

    private struct Usage {
        var navigations = 0
        var documents = 0
        var bytes = 0
    }
    private let usage = Mutex(Usage())

    final class Reservation: Sendable {
        private let owner: InlineFrameBudget
        private let documents: Int
        private let bytes: Int

        fileprivate init(owner: InlineFrameBudget, documents: Int, bytes: Int) {
            self.owner = owner
            self.documents = documents
            self.bytes = bytes
        }

        deinit {
            owner.usage.withLock {
                $0.documents -= documents
                $0.bytes -= bytes
            }
        }
    }

    /// A load handler can continually replace a single child without ever
    /// increasing the number of live frames.
    func beginNavigation() -> Bool {
        usage.withLock {
            guard $0.navigations < Self.maximumNavigations else { return false }
            $0.navigations += 1
            return true
        }
    }

    func reserve(documents: Int, bytes: Int) -> Reservation? {
        usage.withLock {
            guard documents <= Self.maximumDocuments - $0.documents,
                bytes <= Self.maximumSourceBytes - $0.bytes
            else { return nil }
            $0.documents += documents
            $0.bytes += bytes
            return Reservation(owner: self, documents: documents, bytes: bytes)
        }
    }
}

struct InlineFrameContext: Sendable {
    let budget: InlineFrameBudget
    let ancestorURLs: [URL]
    let sandboxedOrigin: Bool

    static var root: Self { Self(budget: InlineFrameBudget(), ancestorURLs: [], sandboxedOrigin: false) }

    func descendant(embeddedBy url: URL, sandboxedOrigin: Bool) -> Self? {
        guard ancestorURLs.count < InlineFrameBudget.maximumDepth else { return nil }
        return Self(budget: budget, ancestorURLs: [url] + ancestorURLs, sandboxedOrigin: sandboxedOrigin)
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
        let reservation: InlineFrameBudget.Reservation
        private let page: Mutex<Page?>

        fileprivate init(_ child: sending Page, reservation: InlineFrameBudget.Reservation) {
            self.reservation = reservation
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
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        let timeOrigin = now()
        task = Task { [delivery] in
            let prepared: Prepared?
            do {
                let response = try await policy.load(url, using: session)
                try Task.checkCancellation()
                guard !context.ancestorURLs.contains(where: { $0.hasSameDocumentURL(as: response.url) }),
                    let reservation = context.budget.reserve(documents: 0, bytes: response.data.count)
                else { throw URLError(.cannotLoadFromNetwork) }
                let allowScripts =
                    scripting && policy.sandbox?.allowsScripts == true
                    && policy.sandbox?.preservesOrigin == true
                let child = Page(
                    html: String(decoding: response.data, as: UTF8.self),
                    url: response.url,
                    scripting: allowScripts,
                    navigationContext: response.navigationContext,
                    inlineFrameContext: context
                )
                try await child.prepare(
                    session: session,
                    scripting: allowScripts,
                    viewport: viewport,
                    policyHeaders: response.headerValues(for: "Content-Security-Policy"),
                    referrerHeaders: response.headerValues(for: "Referrer-Policy"),
                    embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first,
                    network: DocumentNetwork(navigation: policy.network?.navigation),
                    timeOrigin: timeOrigin,
                    now: now
                )
                prepared = Prepared(child, reservation: reservation)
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
