import Foundation
import JavaScript
import Networking

/// Per-realm module identities are request URLs. Resolve each module's
/// dependencies and import metadata against its final response URL.
final class ModuleMap {
    struct Referrer {
        let base: URL
        let credentials: ScriptCredentials
        let policy: ReferrerPolicy
    }

    let context: JSContext
    private(set) var records: [String: JSModuleRecord] = [:]
    private(set) var referrers: [String: Referrer] = [:]

    init(context: JSContext) {
        self.context = context
    }

    func register(
        _ source: String,
        identity: String,
        base: URL,
        credentials: ScriptCredentials,
        policy: ReferrerPolicy
    ) throws {
        records[identity] = try context.parseModule(
            source,
            sourceName: identity,
            importMeta: context.moduleMetadata(base: base)
        )
        referrers[identity] = Referrer(base: base, credentials: credentials, policy: policy)
    }

    func loadDependencies(of identity: String, fetch: (URL, Referrer) throws -> Response) throws {
        var pending = [(identity, 0)]
        while let (current, index) = pending.popLast() {
            guard let record = records[current], let parent = referrers[current] else {
                throw JSError.reference("Module record is unavailable")
            }
            guard index < record.requestedSpecifiers.count else { continue }
            pending.append((current, index + 1))
            let specifier = record.requestedSpecifiers[index]
            let url = try resolveModuleSpecifier(specifier, relativeTo: parent.base)
            let key = url.absoluteString
            guard records[key] == nil else { continue }
            let response = try fetch(url, parent)
            let policy = response.referrerPolicy ?? parent.policy
            try register(
                String(decoding: response.data, as: UTF8.self),
                identity: key,
                base: response.url,
                credentials: parent.credentials,
                policy: policy
            )
            pending.append((key, 0))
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
