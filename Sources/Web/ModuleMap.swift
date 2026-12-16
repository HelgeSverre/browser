import Foundation
import JavaScript
import Networking

/// Per-realm module identities are request URLs. Resolve each module's
/// dependencies and import metadata against its final response URL.
final class ModuleMap {
    struct Referrer: Sendable {
        let base: URL
        let credentials: ScriptCredentials
        let policy: ReferrerPolicy
    }

    struct Request: Sendable {
        let url: URL
        let referrer: Referrer
    }

    /// Keep traversal state across suspensions without sharing realm objects with the transport.
    final class Graph {
        let entry: String
        fileprivate var pending: [(identity: String, parent: Referrer)]
        fileprivate var visited: Set<String> = []

        init(_ entry: String, from parent: Referrer) {
            self.entry = entry
            pending = [(entry, parent)]
        }
    }

    let context: JSContext
    private var failures: [String: Error] = [:]
    private var records: [String: JSModuleRecord] = [:]
    private var referrers: [String: Referrer] = [:]

    init(context: JSContext) {
        self.context = context
    }

    func register(
        _ source: String,
        identity: String,
        base: URL,
        sourceStart: JSSourcePosition? = nil,
        credentials: ScriptCredentials,
        policy: ReferrerPolicy
    ) throws {
        records[identity] = try context.parseModule(
            source,
            sourceName: identity,
            sourceStart: sourceStart,
            importMeta: context.moduleMetadata(base: base)
        )
        referrers[identity] = Referrer(base: base, credentials: credentials, policy: policy)
    }

    func register(_ result: Result<Response, Error>, for request: Request) throws {
        let key = request.url.absoluteString
        do {
            let response = try result.get()
            try register(
                String(decoding: response.data, as: UTF8.self),
                identity: key,
                base: response.url,
                credentials: request.referrer.credentials,
                policy: response.referrerPolicy ?? request.referrer.policy
            )
        } catch {
            failures[key] = error
            throw error
        }
    }

    func graph(for request: JSDynamicImportRequest, policy: ReferrerPolicy) throws -> Graph {
        let parent: Referrer
        switch request.referrer {
        case .script(let name):
            guard let name, let base = URL(string: name) else {
                throw JSError.type("Dynamic import has no source URL")
            }
            parent = Referrer(base: base, credentials: .sameOrigin, policy: policy)
        case .module(let identity):
            guard let identity, let source = referrers[identity] else {
                throw JSError.type("Dynamic import has no referring module")
            }
            parent = source
        }
        let url = try resolveModuleSpecifier(request.specifier, relativeTo: parent.base)
        return Graph(url.absoluteString, from: parent)
    }

    func pendingFetch(in graph: Graph) -> Request? {
        guard let (key, parent) = graph.pending.last, records[key] == nil,
            failures[key] == nil, let url = URL(string: key)
        else { return nil }
        return Request(url: url, referrer: parent)
    }

    func nextRequest(in graph: Graph) throws -> Request? {
        while let (identity, _) = graph.pending.last {
            if let failure = failures[identity] { throw failure }
            if let request = pendingFetch(in: graph) { return request }
            guard let record = records[identity], let parent = referrers[identity] else {
                throw JSError.reference("Module record is unavailable")
            }
            graph.pending.removeLast()
            guard graph.visited.insert(identity).inserted else { continue }
            for specifier in record.requestedSpecifiers.reversed() {
                let url = try resolveModuleSpecifier(specifier, relativeTo: parent.base)
                graph.pending.append((url.absoluteString, parent))
            }
        }
        return nil
    }

    func loadDependencies(of identity: String, fetch: (URL, Referrer) throws -> Response) throws {
        guard let source = referrers[identity] else {
            throw JSError.reference("Module record is unavailable")
        }
        try load(Graph(identity, from: source), fetch: fetch)
    }

    func load(_ graph: Graph, fetch: (URL, Referrer) throws -> Response) throws {
        while let request = try nextRequest(in: graph) {
            try register(Result { try fetch(request.url, request.referrer) }, for: request)
        }
    }

    func moduleGraph() throws -> JSModuleGraph {
        try context.makeModuleGraph(records: records) { [referrers] identity, specifier in
            guard let source = referrers[identity] else {
                throw JSError.reference("Module record is unavailable")
            }
            return try resolveModuleSpecifier(specifier, relativeTo: source.base).absoluteString
        }
    }
}
