import CSS
import Foundation
import Layout
import Networking

/// Each resolved font URL gets one attempt per document, shared by all
/// matching rules and subsequent layouts. Only document tasks install files.
final class DocumentFonts {
    private let resources: Resources
    let preloads: FontPreloads
    var referrers: [String: (url: URL, policy: ReferrerPolicy?)] = [:]
    // Script style reads can happen before the parser has applied all meta policies.
    var policy: ScriptPolicy?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var files: [String: FontFile] = [:]
    private var dynamicFaces: [String: [FontFile]] = [:]
    private var failed = Set<String>()
    private var pending = Set<String>()
    private var active = Set<String>()
    private let inbox = DocumentInbox<[String: Response]>()
    private var task: Task<Void, Never>?

    init(resources: Resources, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.resources = resources
        preloads = FontPreloads(resources: resources, now: now)
        self.now = now
    }

    deinit { close() }

    func close() {
        preloads.close()
        task?.cancel()
        task = nil
    }

    private func key(_ source: String) -> String {
        Resources.resolve(source, relativeTo: resources.base)?.absoluteString ?? source
    }

    func sources(for rules: [FontFaceRule]) -> [FontSource] {
        rules.compactMap { rule in
            let id = key(rule.source)
            guard !failed.contains(id) else { return nil }
            return FontSource(rule: rule, file: files[id])
        }
    }

    func loaded(for rules: [FontFaceRule]) -> [String: [Data]] {
        var result: [String: [Data]] = [:]
        for rule in rules {
            if let file = files[key(rule.source)] {
                result[rule.family, default: []].append(file.data)
            }
        }
        for (family, dynamicFiles) in dynamicFaces {
            for file in dynamicFiles {
                result[family, default: []].append(file.data)
            }
        }
        return result
    }

    /// Register a dynamically loaded `FontFace` binary payload for this document.
    /// Returns `false` if the data does not contain any valid font descriptors.
    @discardableResult
    func registerDynamicFace(_ data: Data, for family: String, key sourceKey: String? = nil) -> Bool {
        let file = FontFile(data)
        let normalized = family.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !data.isEmpty else { return false }
        dynamicFaces[normalized, default: []].append(file)
        if let sourceKey {
            let id = key(sourceKey)
            files[id] = file
            failed.remove(id)
        }
        return true
    }

    func hasLoaded(_ source: String) -> Bool {
        files[key(source)] != nil
    }

    func hasFailed(_ source: String) -> Bool {
        failed.contains(key(source))
    }

    func loadedData(for source: String) -> Data? {
        files[key(source)]?.data
    }

    private func batch(_ paths: Set<String>, policy: ScriptPolicy)
        -> @Sendable () async throws -> [String: Response]
    {
        let transfers = preloads.consume(paths)
        let boundary = policy.fontRequestPolicy(cors: true)
        return { [resources, referrers] in
            try await resources.fetch(paths) { url in
                if let transfer = transfers[url] {
                    let response = await withTaskCancellationHandler {
                        await transfer.value
                    } onCancel: {
                        transfer.cancel()
                    }
                    guard let response, boundary.allows(url), boundary.allows(response.url) else {
                        throw BrowserSessionError.policyRejected
                    }
                    return response
                }
                let sheet = referrers[url.absoluteString]
                return try await resources.font(
                    url,
                    policy: policy,
                    credentials: .sameOrigin,
                    referrer: (sheet?.url ?? resources.base, sheet?.policy ?? policy.referrerPolicy)
                )
            }
        }
    }

    func load(_ paths: Set<String>) async throws -> Bool {
        guard let policy else { throw CancellationError() }
        let requested = Set(paths.map(key))
        let fetch = batch(requested, policy: policy)
        let replies = try await fetch()
        try Task.checkCancellation()
        return install(replies, for: requested)
    }

    private func install(_ replies: [String: Response], for paths: Set<String>) -> Bool {
        for path in paths {
            if let reply = replies[path] {
                files[path] = FontFile(reply.data)
            } else {
                failed.insert(path)
            }
        }
        return replies.count == paths.count
    }

    func request(_ paths: Set<String>) {
        guard policy != nil else { return }
        for path in paths {
            let id = key(path)
            guard !active.contains(id), !failed.contains(id), files[id] == nil else { continue }
            pending.insert(id)
        }
        startNextBatch()
    }

    private func startNextBatch() {
        guard task == nil, !pending.isEmpty, let policy else { return }
        active = pending
        pending.removeAll()
        let fetch = batch(active, policy: policy)
        task = Task { [inbox, now] in
            let replies = (try? await fetch()) ?? [:]
            inbox.post(replies, at: now())
        }
    }

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }
    var isLoading: Bool { task != nil || preloads.isLoading }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        preloads.observe(wake)
        inbox.observe { wake.yield() }
    }

    func finish() -> Bool {
        guard let replies = inbox.take(before: nil)?.message else { return false }
        let success = install(replies, for: active)
        active.removeAll()
        task = nil
        startNextBatch()
        return success
    }
}
