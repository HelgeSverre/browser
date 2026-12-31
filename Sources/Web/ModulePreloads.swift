import DOM
import Foundation
import JavaScript
import Networking
import Synchronization

/// A document can discover a module link before the script realm exists. Share only
/// matching transfers with the parser, inserted scripts and dynamic imports. The
/// module map still owns dependency resolution, linking and evaluation.
final class ModulePreloads {
    private struct Key: Hashable, Sendable {
        let module: JSModuleKey
        let credentials: ScriptCredentials
        let referrerPolicy: ReferrerPolicy
        let options: ScriptFetchOptions
        let policies: [String]

        init(_ request: ModuleMap.Request, policy: ScriptPolicy) {
            module = request.key
            credentials = request.referrer.credentials
            referrerPolicy = request.referrer.policy
            policies = policy.scriptPolicies.map(\.policy)
            let parent = request.referrer.options
            options = ScriptFetchOptions(
                nonce: parent.nonce,
                integrity: request.integrity,
                parserInserted: parent.parserInserted
                    && policy.scriptPolicies.contains {
                        $0.elements?.strictDynamic == true
                    }
            )
        }
    }

    /// Keep speculative requests within the session's fetch window, including
    /// links inserted by script while the initial batch is in flight.
    private actor Queue {
        private var available: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) { available = limit }

        func fetch(_ request: ModuleMap.Request, policy: ScriptPolicy, resources: Resources) async throws
            -> Response
        {
            if available > 0 {
                available -= 1
            } else {
                await withCheckedContinuation { waiting.append($0) }
            }
            defer {
                if waiting.isEmpty { available += 1 } else { waiting.removeFirst().resume() }
            }
            try Task.checkCancellation()
            return try await resources.fetchModule(request, policy: policy)
        }
    }

    final class Transfers: Sendable {
        typealias Transfer = Task<Response, Error>
        private let tasks = Mutex<[Key: Transfer]>([:])
        private let queue: Queue

        init(limit: Int) { queue = Queue(limit: limit) }

        func start(_ request: ModuleMap.Request, policy: ScriptPolicy, resources: Resources) -> Transfer {
            let key = Key(request, policy: policy)
            return tasks.withLock { entries in
                if let transfer = entries[key] { return transfer }
                let transfer = Task { [queue] in
                    try await queue.fetch(request, policy: policy, resources: resources)
                }
                entries[key] = transfer
                return transfer
            }
        }

        func take(_ request: ModuleMap.Request, policy: ScriptPolicy) -> Transfer? {
            tasks.withLock { entries in
                guard !entries.isEmpty else { return nil }
                return entries.removeValue(forKey: Key(request, policy: policy))
            }
        }

        func close() {
            let pending = tasks.withLock { entries in
                defer { entries.removeAll() }
                return entries.values
            }
            for transfer in pending { transfer.cancel() }
        }
    }

    private struct Entry {
        let node: Node
        let href: String
        let url: URL
        var delivery: Task<Void, Never>?
    }

    let transfers: Transfers
    private let resources: Resources
    private let now: @Sendable () -> ContinuousClock.Instant
    private let inbox = DocumentInbox<(ObjectIdentifier, Response?)>()
    private var links: [ObjectIdentifier: Entry] = [:]

    init(resources: Resources, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        transfers = Transfers(limit: resources.session.requestConcurrency)
        self.resources = resources
        self.now = now
    }

    func close() {
        for entry in links.values { entry.delivery?.cancel() }
        links.removeAll()
        transfers.close()
        inbox.removeAll { _ in true }
    }

    func discover(_ node: Node, link: DocumentStyleSheets.Link, base: URL, policy: ScriptPolicy) {
        guard let url = Resources.resolve(link.href, relativeTo: base) else { return }
        let id = ObjectIdentifier(node)
        let type: JSModuleType
        switch node["as"]?.asciiLowercased ?? "" {
        case "", "script", "worker", "sharedworker", "serviceworker", "audioworklet", "paintworklet":
            type = .javaScript
        case "json":
            type = .json
        default:
            links[id] = Entry(node: node, href: link.href, url: url)
            inbox.post((id, nil), at: now())
            return
        }
        let referrer = ModuleMap.Referrer(
            base: resources.base,
            credentials: link.credentials ?? .sameOrigin,
            policy: link.referrerPolicy ?? policy.referrerPolicy,
            options: ScriptFetchOptions(nonce: node.policyNonce, parserInserted: false)
        )
        let request = ModuleMap.Request(url: url, referrer: referrer, type: type, integrity: link.integrity)
        let transfer = transfers.start(request, policy: policy, resources: resources)
        let delivery = Task { [inbox, now] in
            let response = try? await transfer.value
            inbox.post((id, response), at: now())
        }
        links[id] = Entry(node: node, href: link.href, url: url, delivery: delivery)
    }

    func reconcile(_ nodes: [(Node, DocumentStyleSheets.Link)], base: URL, policy: ScriptPolicy) {
        guard !nodes.isEmpty || !links.isEmpty else { return }
        var stale = links
        for (node, link) in nodes {
            let id = ObjectIdentifier(node)
            if stale[id]?.href == link.href { stale.removeValue(forKey: id) }
        }
        for (id, entry) in stale {
            entry.delivery?.cancel()
            links[id] = nil
        }
        if !stale.isEmpty { inbox.removeAll { stale[$0.0] != nil } }
        for (node, link) in nodes where links[ObjectIdentifier(node)] == nil {
            discover(node, link: link, base: base, policy: policy)
        }
    }

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }
    var isLoading: Bool { nextDeadline != nil || links.values.contains { $0.delivery != nil } }

    func observe(_ wake: AsyncStream<Void>.Continuation) { inbox.observe { wake.yield() } }

    func take(using modules: DocumentModules?) -> (node: Node, success: Bool)? {
        guard let (id, response) = inbox.take(before: nil)?.message, let entry = links[id] else { return nil }
        links[id]?.delivery = nil
        if let response { modules?.preparse(response, identity: entry.url.absoluteString) }
        return (entry.node, response != nil)
    }
}
