import Foundation
import JavaScript
import Networking

/// The document-owned host for static JavaScript module graphs.
///
/// Request URLs identify external modules. A response's final URL instead
/// provides the base for its import specifiers and `import.meta.url`.
final class DocumentModuleLoader {
    let context: JSContext
    private var failures: [String: Error] = [:]
    private var records: [String: JSModuleRecord] = [:]
    private var bases: [String: URL] = [:]
    private var nextInlineIdentity = 0

    init(context: JSContext) {
        self.context = context
    }

    func prepareInline(_ source: String, at base: URL, policy: ScriptPolicy) throws -> String {
        guard policy.allowsInlineScript else { throw BrowserSessionError.policyRejected }
        defer { nextInlineIdentity += 1 }
        let identity = "inline-module:\(nextInlineIdentity)"
        try register(source, identity: identity, base: base)
        return identity
    }

    func prepareExternal(
        _ source: String,
        relativeTo base: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws -> String {
        guard !source.isEmpty, let url = URL(string: source, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        return try await load(url, credentials: credentials, policy: policy, resources: &resources)
    }

    func prepareDependencies(
        of identity: String,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        guard let record = records[identity], let base = bases[identity] else {
            throw JSError.reference("module record is unavailable")
        }
        for specifier in record.requestedSpecifiers {
            let url = try resolveModuleSpecifier(specifier, relativeTo: base)
            _ = try await load(url, credentials: credentials, policy: policy, resources: &resources)
        }
    }

    func evaluate(_ entry: String) throws {
        let graph = try context.makeModuleGraph(records: records) { [bases] identity, specifier in
            guard let base = bases[identity] else { throw JSError.reference("module record is unavailable") }
            return try resolveModuleSpecifier(specifier, relativeTo: base).absoluteString
        }
        _ = try graph.evaluate(entry)
    }

    private func load(
        _ url: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws -> String {
        let identity = url.absoluteString
        if let failure = failures[identity] { throw failure }
        if records[identity] != nil { return identity }
        do {
            let response = try await resources.module(url, credentials: credentials, policy: policy)
            try register(
                String(decoding: response.data, as: UTF8.self),
                identity: identity,
                base: response.url
            )
            try await prepareDependencies(
                of: identity,
                credentials: credentials,
                policy: policy,
                resources: &resources
            )
            return identity
        } catch {
            failures[identity] = error
            throw error
        }
    }

    private func register(_ source: String, identity: String, base: URL) throws {
        records[identity] = try context.parseModule(
            source,
            sourceName: base.absoluteString,
            importMeta: moduleMetadata(base: base)
        )
        bases[identity] = base
    }
}
