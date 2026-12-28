import CSS
import DOM
import Foundation
import Networking

/// HTML's preload map is document scoped. Only anonymous CORS font requests
/// have the mode and credentials required by CSS Fonts. Other links still
/// fetch and fire events, but never make their bytes available to layout.
final class FontPreloads {
    typealias Transfer = Task<Response?, Never>

    private final class Request {
        let transfer: Transfer
        let integrity: String
        var listeners = 0
        var consumed = false

        init(transfer: Transfer, integrity: String) {
            self.transfer = transfer
            self.integrity = integrity
        }
    }

    private struct Entry {
        let node: Node
        let href: String
        let url: URL
        var request: Request?
        var delivery: Task<Void, Never>?
    }

    private let resources: Resources
    private let now: @Sendable () -> ContinuousClock.Instant
    private let inbox = DocumentInbox<(ObjectIdentifier, Bool)>()
    private var links: [ObjectIdentifier: Entry] = [:]
    private var available: [URL: Request] = [:]

    init(resources: Resources, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.resources = resources
        self.now = now
    }

    func close() {
        for entry in links.values {
            entry.delivery?.cancel()
            entry.request?.transfer.cancel()
        }
        links.removeAll()
        available.removeAll()
    }

    private static func eligible(_ node: Node, width: Double, preferences: MediaPreferences) -> Bool {
        if let media = node["media"], !media.isEmpty,
            !MediaQuery(media, preferences: preferences).matches(viewportWidth: width)
        {
            return false
        }
        guard let type = node["type"], !type.isEmpty else { return true }
        let essence = type.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
        switch essence.asciiLowercased {
        case "font/ttf", "font/otf", "font/collection", "font/woff", "font/woff2",
            "application/font-woff", "application/font-sfnt", "application/font-otf", "application/font-ttf":
            return true
        default: return false
        }
    }

    func discover(_ node: Node, base: URL, width: Double, policy: ScriptPolicy) {
        guard node["as"]?.asciiLowercased == "font",
            let link = DocumentStyleSheets.Link(node, relation: .preload),
            Self.eligible(node, width: width, preferences: policy.mediaPreferences),
            let url = URLRecord.resolve(link.href, relativeTo: base)
        else { return }
        let id = ObjectIdentifier(node)
        let request: Request
        if link.credentials == .sameOrigin, let current = available[url], current.integrity == link.integrity
        {
            request = current
        } else {
            let transfer = Task { [resources] in
                try? await resources.font(
                    url,
                    policy: policy,
                    credentials: link.credentials,
                    referrer: (resources.base, link.referrerPolicy ?? policy.referrerPolicy),
                    integrity: link.integrity
                )
            }
            request = Request(transfer: transfer, integrity: link.integrity)
            if link.credentials == .sameOrigin { available[url] = request }
        }
        // Detaching a link cancels its own event, even if another link or CSS
        // still needs the transfer.
        request.listeners += 1
        let delivery = Task { [transfer = request.transfer, inbox, now] in
            let success = await transfer.value != nil
            inbox.post((id, success), at: now())
        }
        links[id] = Entry(node: node, href: link.href, url: url, request: request, delivery: delivery)
    }

    func reconcile(_ nodes: [Node], base: URL, width: Double, policy: ScriptPolicy) {
        guard !nodes.isEmpty || !links.isEmpty else { return }
        var previous = links
        for node in nodes {
            let id = ObjectIdentifier(node)
            if let old = previous[id],
                DocumentStyleSheets.Link(node, relation: .preload)?.href == old.href,
                Self.eligible(node, width: width, preferences: policy.mediaPreferences)
            {
                previous.removeValue(forKey: id)
            }
        }
        for (id, entry) in previous {
            links[id] = nil
            entry.delivery?.cancel()
            if let request = entry.request {
                request.listeners -= 1
                if request.listeners == 0 && !request.consumed {
                    if available[entry.url] === request { available[entry.url] = nil }
                    request.transfer.cancel()
                }
            }
            inbox.removeAll { $0.0 == id }
        }
        for node in nodes where links[ObjectIdentifier(node)] == nil {
            discover(node, base: base, width: width, policy: policy)
        }
    }

    /// A failed preload is still consumed. Retrying it as a plain CSS request
    /// could bypass an integrity check imposed by the link.
    func consume(_ paths: Set<String>) -> [URL: Transfer] {
        var result: [URL: Transfer] = [:]
        for path in paths {
            guard let url = URL(string: path), let request = available.removeValue(forKey: url) else {
                continue
            }
            request.consumed = true
            result[url] = request.transfer
        }
        return result
    }

    /// A matching preload has already discovered this font, even though CSS
    /// has not consumed its bytes yet.
    func hasAvailableTransfer(for paths: Set<String>) -> Bool {
        paths.contains { path in
            guard let url = URL(string: path) else { return false }
            return available[url] != nil
        }
    }

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }
    var isLoading: Bool { links.values.contains { $0.delivery != nil } }

    func observe(_ wake: AsyncStream<Void>.Continuation?) {
        inbox.observe { wake?.yield() }
    }

    func take() -> (node: Node, success: Bool)? {
        guard let (id, success) = inbox.take(before: nil)?.message, let entry = links[id] else { return nil }
        links[id]?.request?.listeners -= 1
        links[id]?.request = nil
        links[id]?.delivery = nil
        return (entry.node, success)
    }
}
