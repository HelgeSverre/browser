import CSS
import Foundation
import Layout
import Networking

/// Each resolved font URL gets one attempt per document, shared by all
/// matching rules and subsequent layouts. Only document tasks install files.
final class DocumentFonts {
    private let resources: Resources
    private let policy: ScriptPolicy
    private let now: @Sendable () -> ContinuousClock.Instant
    private var files: [String: FontFile] = [:]
    private var failed = Set<String>()
    private var pending = Set<String>()
    private var active = Set<String>()
    private let inbox = DocumentInbox<[String: Response]>()
    private var task: Task<Void, Never>?

    init(resources: Resources, policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.resources = resources
        self.policy = policy
        self.now = now
    }

    deinit { task?.cancel() }

    func close() {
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
        return result
    }

    private static func fetch(_ paths: Set<String>, using resources: Resources, policy: ScriptPolicy)
        async throws -> [String: Response]
    {
        try await resources.fetch(
            paths,
            policy: policy.fontRequestPolicy,
            credentials: .sameOrigin,
            referrerPolicy: policy.referrerPolicy
        ) { _ in .font }
    }

    func load(_ paths: Set<String>) async throws -> Bool {
        let requested = Set(paths.map(key))
        let replies = try await Self.fetch(requested, using: resources, policy: policy)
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
        for path in paths {
            let id = key(path)
            guard !active.contains(id), !failed.contains(id), files[id] == nil else { continue }
            pending.insert(id)
        }
        startNextBatch()
    }

    private func startNextBatch() {
        guard task == nil, !pending.isEmpty else { return }
        active = pending
        pending.removeAll()
        task = Task { [active, resources, policy, inbox, now] in
            let replies = (try? await Self.fetch(active, using: resources, policy: policy)) ?? [:]
            inbox.post(replies, at: now())
        }
    }

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }
    var isLoading: Bool { task != nil }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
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
