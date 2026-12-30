import Foundation
import JavaScript
import Networking

/// Per-realm module identities pair the requested URL and module type. Resolve each module's
/// dependencies and import metadata against its final response URL.
final class ModuleMap {
    struct Referrer: Sendable {
        let base: URL
        let credentials: ScriptCredentials
        let policy: ReferrerPolicy
        let options: ScriptFetchOptions
    }

    struct Request: Sendable {
        let url: URL
        let referrer: Referrer
        var type: JSModuleType = .javaScript
        var integrity = ""
        var key: JSModuleKey { JSModuleKey(url.absoluteString, type: type) }
    }

    struct Reply: Sendable {
        let request: Request
        let response: Result<Response, Error>
    }

    struct DynamicImport {
        let graph: Graph
        fileprivate let promise: JSHostPromise

        var value: JSValue { promise.value }
    }

    /// Keep traversal state across suspensions without sharing realm objects with the transport.
    final class Graph {
        let entry: JSModuleKey
        fileprivate var pending: [(identity: JSModuleKey, parent: Referrer)]
        fileprivate var visited: Set<JSModuleKey> = []

        init(_ entry: String, type: JSModuleType = .javaScript, from parent: Referrer) {
            self.entry = JSModuleKey(entry, type: type)
            pending = [(self.entry, parent)]
        }
    }

    let context: JSContext
    let resolver: ModuleResolver
    /// Receives each request that a policy stopped, with the address it stopped at.
    var didReject: ((Request, URL) -> Void)?
    private struct PreparsedModule {
        let base: URL
        let data: Data
        let record: JSModuleRecord
    }

    private var failures: [JSModuleKey: Error] = [:]
    private var records: [JSModuleKey: JSModuleRecord] = [:]
    private var preparsed: [String: PreparsedModule] = [:]
    private var referrers: [String: Referrer] = [:]
    private var dependencies: [String: [JSModuleRequest: JSModuleKey]] = [:]
    /// The distinct fetch options of classic scripts, indexed by [[HostDefined]].
    private var classicOptions: [ScriptFetchOptions] = []

    init(context: JSContext, resolver: ModuleResolver = ModuleResolver()) {
        self.context = context
        self.resolver = resolver
    }

    /// Speculatively parse a preloaded JavaScript module while blocking
    /// stylesheets are still downloading. Static import specifiers are not
    /// resolved until `register` runs, so later import maps still apply.
    func preparse(_ response: Response, identity: String) {
        let key = JSModuleKey(identity)
        guard records[key] == nil, preparsed[identity] == nil, JSModuleType.javaScript.accepts(response)
        else { return }
        let source = ScriptBodyInit.decodeText(response.data)
        let metadata = context.moduleMetadata(base: response.url, resolver: resolver)
        if response.url.scheme == "blob" { metadata["url"] = .string(identity) }
        guard
            let record = try? context.parseModule(
                source,
                sourceName: identity,
                sourceStart: nil,
                importMeta: metadata
            )
        else { return }
        preparsed[identity] = PreparsedModule(base: response.url, data: response.data, record: record)
    }

    func clearPreparsed() {
        preparsed.removeAll(keepingCapacity: false)
    }

    func register(
        _ source: String,
        identity: String,
        base: URL,
        sourceStart: JSSourcePosition? = nil,
        credentials: ScriptCredentials,
        policy: ReferrerPolicy,
        options: ScriptFetchOptions
    ) throws {
        let metadata = context.moduleMetadata(base: base, resolver: resolver)
        if base.scheme == "blob" { metadata["url"] = .string(identity) }
        let record = try context.parseModule(
            source,
            sourceName: identity,
            sourceStart: sourceStart,
            importMeta: metadata
        )
        try register(
            record: record,
            identity: identity,
            base: base,
            credentials: credentials,
            policy: policy,
            options: options
        )
    }

    private func register(
        record: JSModuleRecord,
        identity: String,
        base: URL,
        credentials: ScriptCredentials,
        policy: ReferrerPolicy,
        options: ScriptFetchOptions
    ) throws {
        // Static imports resolve when the script is prepared. Linking and
        // graph traversal must use those same identities after later maps.
        var resolved: [JSModuleRequest: JSModuleKey] = [:]
        for request in record.requestedModules {
            let type = try request.moduleType()
            let url = try resolver.resolve(request.specifier.text, relativeTo: base)
            resolved[request] = JSModuleKey(url.absoluteString, type: type)
        }
        dependencies[identity] = resolved
        records[JSModuleKey(identity)] = record
        referrers[identity] = Referrer(
            base: base,
            credentials: credentials,
            policy: policy,
            options: options
        )
    }

    /// Import requests from a classic script return this value to select its fetch options.
    func hostDefined(for options: ScriptFetchOptions) -> Int {
        let options = options.descendant()
        if let index = classicOptions.firstIndex(of: options) { return index }
        classicOptions.append(options)
        return classicOptions.count - 1
    }

    func register(_ result: Result<Response, Error>, for request: Request) throws {
        let key = request.key
        // The parser and an inserted script can fetch one module at the same time. The first reply counts.
        guard records[key] == nil else { return }
        if let failure = failures[key] { throw failure }
        do {
            let response = try result.get()
            guard key.type.accepts(response) else { throw JSError.type("module MIME type mismatch") }
            if key.type == .javaScript,
                let cached = preparsed.removeValue(forKey: key.identity),
                cached.base == response.url,
                cached.data == response.data
            {
                try register(
                    record: cached.record,
                    identity: key.identity,
                    base: response.url,
                    credentials: request.referrer.credentials,
                    policy: response.referrerPolicy ?? request.referrer.policy,
                    options: request.referrer.options
                )
                return
            }
            let source = ScriptBodyInit.decodeText(response.data)
            if key.type == .json {
                records[key] = try context.parseJSONModule(source)
                return
            }
            try register(
                source,
                identity: key.identity,
                base: response.url,
                credentials: request.referrer.credentials,
                policy: response.referrerPolicy ?? request.referrer.policy,
                options: request.referrer.options
            )
        } catch {
            if let rejection = error as? ScriptRequestRejection { didReject?(request, rejection.url) }
            failures[key] = error
            throw error
        }
    }

    /// `clientBase` is the API base URL, which HTML's HostLoadImportedModule uses when no script is
    /// active, as in an event handler attribute.
    func beginImport(
        _ request: JSDynamicImportRequest,
        clientBase: URL?,
        policy: ReferrerPolicy
    ) throws -> DynamicImport {
        let parent: Referrer
        switch request.referrer {
        case .script(let name, let hostDefined):
            let base: URL? = name.map { URL(string: $0) } ?? clientBase
            guard let base else {
                throw JSError.type("Dynamic import has no source URL")
            }
            parent = Referrer(
                base: base,
                credentials: .sameOrigin,
                policy: policy,
                options: hostDefined.map { classicOptions[$0] } ?? .default
            )
        case .module(let identity):
            guard let identity, let source = referrers[identity] else {
                throw JSError.type("Dynamic import has no referring module")
            }
            parent = source
        }
        let url = try resolver.resolve(request.specifier, relativeTo: parent.base)
        return DynamicImport(
            graph: Graph(url.absoluteString, type: try request.request.moduleType(), from: parent),
            promise: try context.makePromise()
        )
    }

    /// The host schedules each step in its own event loop. Once the graph is complete
    /// or fails, settle the original promise and stop requesting dependencies.
    func advance(_ pending: DynamicImport, with reply: Reply?) throws -> Request? {
        do {
            if let request = try advance(pending.graph, with: reply) { return request }
            try moduleGraph().evaluate(pending.graph.entry, resolving: pending.promise)
        } catch {
            let reason: JSError
            switch error {
            case let diagnostic as JSSyntaxDiagnostic: reason = .syntax(diagnostic.message)
            case let failure as JSError: reason = failure
            default: reason = .type("Failed to fetch module")
            }
            try context.reject(pending.promise, because: reason)
        }
        return nil
    }

    /// Returns the request to make next, or nil once the graph is complete.
    func advance(_ graph: Graph, with reply: Reply?) throws -> Request? {
        if let reply { try register(reply.response, for: reply.request) }
        return try nextRequest(in: graph)
    }

    func pendingFetch(in graph: Graph) -> Request? {
        guard let (key, parent) = graph.pending.last, records[key] == nil,
            failures[key] == nil, let url = URL(string: key.identity)
        else { return nil }
        return Request(url: url, referrer: parent, type: key.type)
    }

    /// Serial loaders leave an unresolved identity on the stack until the reply arrives.
    private func nextRequest(in graph: Graph) throws -> Request? {
        while let (identity, _) = graph.pending.last {
            if let failure = failures[identity] { throw failure }
            if let request = pendingFetch(in: graph) { return request }
            graph.pending.removeLast()
            guard graph.visited.insert(identity).inserted else { continue }
            try appendDependencies(of: identity, to: graph)
        }
        return nil
    }

    /// Reserve each identity before starting its transfer, so another path to an
    /// in-flight module can be skipped without waiting for the response.
    func takeRequest(in graph: Graph) throws -> Request? {
        while let request = try nextRequest(in: graph) {
            let (identity, _) = graph.pending.removeLast()
            if graph.visited.insert(identity).inserted { return request }
        }
        return nil
    }

    func register(_ reply: Reply, in graph: Graph) throws {
        try register(reply.response, for: reply.request)
        try appendDependencies(of: reply.request.key, to: graph)
    }

    private func appendDependencies(of key: JSModuleKey, to graph: Graph) throws {
        // JSON modules have neither imports nor referring script metadata.
        guard key.type == .javaScript else { return }
        let identity = key.identity
        guard let record = records[key], let parent = referrers[identity] else {
            throw JSError.reference("Module record is unavailable")
        }
        for request in record.requestedModules.reversed() {
            guard let key = dependencies[identity]?[request] else {
                throw JSError.reference("Module dependency is unavailable")
            }
            graph.pending.append((key, parent))
        }
    }

    func loadDependencies(of identity: String, fetch: (Request) throws -> Response) throws {
        guard let source = referrers[identity] else {
            throw JSError.reference("Module record is unavailable")
        }
        let graph = Graph(identity, from: source)
        while let request = try nextRequest(in: graph) {
            try register(Result { try fetch(request) }, for: request)
        }
    }

    func moduleGraph() throws -> JSModuleGraph {
        try context.makeModuleGraph(records: records) { [dependencies] identity, request in
            guard let key = dependencies[identity]?[request] else {
                throw JSError.reference("Module dependency is unavailable")
            }
            return key
        }
    }
}
