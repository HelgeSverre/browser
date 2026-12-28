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
    private var localFiles: [String: FontFile?] = [:]
    private var failed = Set<String>()
    /// Layout can discover faces before preparation has supplied a policy.
    /// Keep that fact separate from network work until the final used set is known.
    private var earlyDemand = Set<String>()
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

    /// CSS Fonts 4 §4.3. A face uses its first source that loads. The next one is only requested once it
    /// is known that the ones before cannot be used.
    func sources(for rules: [FontFaceRule]) -> [FontSource] {
        rules.compactMap { rule in
            for source in rule.sources {
                switch source {
                case .local(let name):
                    if let file = localFile(name) { return FontSource(rule: rule, file: file) }
                case .url(let url):
                    let id = key(url)
                    if failed.contains(id) { continue }
                    guard let file = files[id] else { return FontSource(rule: rule, pending: url) }
                    if file.isValid { return FontSource(rule: rule, file: file) }
                }
            }
            return nil
        }
    }

    private func localFile(_ name: String) -> FontFile? {
        if let known = localFiles[name] { return known }
        let file = FontFile(localName: name)
        localFiles[name] = .some(file)
        return file
    }

    func loaded(for rules: [FontFaceRule]) -> [String: [Data]] {
        var result: [String: [Data]] = [:]
        for rule in rules {
            let loaded = rule.sources.compactMap { source -> FontFile? in
                guard case .url(let url) = source else { return nil }
                return files[key(url)]
            }
            if let file = loaded.first(where: \.isValid) ?? loaded.first {
                result[rule.family, default: []].append(file.data)
            }
        }
        return result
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
        // A synchronous initial load supersedes a demand recorded by a layout
        // read before the page had a policy with which to start it.
        earlyDemand.subtract(requested)
        pending.subtract(requested)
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
        let requested = Set(paths.map(key))
        guard policy != nil else {
            earlyDemand.formUnion(requested)
            return
        }
        for id in requested {
            guard !active.contains(id), !failed.contains(id), files[id] == nil else { continue }
            pending.insert(id)
        }
        startNextBatch()
    }

    /// Whether a matching face was demanded before a later preparation pass.
    /// A request made by a synchronous layout can precede the final policy;
    /// keep that discovery rather than treating it as a new asynchronous load.
    func hasOutstandingRequest(for paths: Set<String>) -> Bool {
        let requested = Set(paths.map(key))
        return !requested.isDisjoint(with: earlyDemand)
            || !requested.isDisjoint(with: pending)
            || !requested.isDisjoint(with: active)
            || preloads.hasAvailableTransfer(for: requested)
    }

    func hasOutstandingRequest(for path: String) -> Bool {
        hasOutstandingRequest(for: [path])
    }

    /// A pre-policy layout can be invalidated before final asset preparation.
    /// Do not retain its demand merely because the old layout happened first.
    func retainEarlyDemand(for paths: Set<String>) {
        earlyDemand.formIntersection(Set(paths.map(key)))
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

    func observe(_ wake: AsyncStream<Void>.Continuation?) {
        preloads.observe(wake)
        inbox.observe { wake?.yield() }
    }

    func finish() -> Bool {
        finishAvailable() ?? false
    }

    /// Delivers a completed transfer without waiting for one. Initial
    /// preparation uses this to retain an already-available complete layout
    /// while slow external fonts continue after the load event.
    func finishAvailable() -> Bool? {
        guard let replies = inbox.take(before: nil)?.message else { return nil }
        let success = install(replies, for: active)
        active.removeAll()
        task = nil
        startNextBatch()
        return success
    }
}
