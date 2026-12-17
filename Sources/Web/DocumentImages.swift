import DOM
import Foundation
import JavaScript
import Layout

/// Track the selected source independently of the decoded bitmap. Several
/// elements can share one request while using different image densities.
final class DocumentImages {
    final class Selection {
        let node: Node
        let source: String
        let responsive: ResponsiveImage?
        let candidate: ResponsiveImage.Candidate?
        var loading = false

        init?(_ node: Node, viewport: LayoutViewport?) {
            self.node = node
            responsive = ResponsiveImage(node)
            candidate = responsive?.select(for: viewport)
            guard let source = candidate?.url ?? node.imageSource else { return nil }
            self.source = source
        }

        func matches(_ node: Node) -> Bool {
            guard node === self.node else { return false }
            if let responsive { return responsive == ResponsiveImage(node) }
            return node["srcset"] == nil && source == node.imageSource
        }
    }

    private var current: [ObjectIdentifier: Selection] = [:]
    private var pending: [URL: [Selection]] = [:]
    private var events: [(Selection, String)] = []
    private var revision: UInt64?

    var hasEvents: Bool { !events.isEmpty }

    func begin(in document: Node, elements: [Node], viewport: LayoutViewport?) -> [String] {
        revision = document.selectorRevision
        return elements.compactMap { node in
            guard node.tag == "img", node.namespace == .html else { return node.imageSource }
            let selection = Selection(node, viewport: viewport)
            current[ObjectIdentifier(node)] = selection
            return selection?.source
        }
    }

    func forEachSelection(_ apply: (Selection) -> Void) {
        for selection in current.values { apply(selection) }
    }

    func update(
        in bridge: ScriptBridge,
        viewport: LayoutViewport?,
        cached: (String) -> Bool
    ) -> Bool {
        guard revision != bridge.document.selectorRevision else { return false }
        revision = bridge.document.selectorRevision
        let base = bridge.documentBaseURL
        var next: [ObjectIdentifier: Selection] = [:]
        var groups: [URL: [Selection]] = [:]
        var order: [URL] = []
        var changed = false
        for node in bridge.document.descendants where node.tag == "img" && node.namespace == .html {
            let id = ObjectIdentifier(node)
            let selection: Selection
            if let previous = current[id], previous.matches(node) {
                next[id] = previous
                guard previous.loading else { continue }
                selection = previous
            } else {
                guard let fresh = Selection(node, viewport: viewport) else { continue }
                changed = true
                next[id] = fresh
                if cached(fresh.source) {
                    queue(fresh, success: true)
                    continue
                }
                selection = fresh
            }
            guard let address = URLRecord.parse(selection.source, base: base)?.href,
                let url = URL(string: address)
            else {
                queue(selection, success: false)
                continue
            }
            selection.loading = true
            if groups[url] == nil { order.append(url) }
            groups[url, default: []].append(selection)
        }
        changed = changed || current.count != next.count
        current = next

        // Cancel stale owners before reusing their identity for a new URL.
        for (url, group) in pending where group.first?.node !== groups[url]?.first?.node {
            if let owner = group.first { bridge.scriptLoader.cancelResource(ObjectIdentifier(owner.node)) }
        }
        for url in order {
            guard let owner = groups[url]?.first, pending[url]?.first?.node !== owner.node else { continue }
            bridge.scriptLoader.enqueueResource(owner.node) { [policy = bridge.policy] resources in
                try await resources.image(url, policy: policy)
            }
        }
        pending = groups
        return changed
    }

    func finish(_ owner: Node, apply: (Selection) -> Bool) {
        guard let url = pending.first(where: { $0.value.first?.node === owner })?.key,
            let group = pending.removeValue(forKey: url)
        else { return }
        for selection in group { queue(selection, success: apply(selection)) }
    }

    private func queue(_ selection: Selection, success: Bool) {
        selection.loading = false
        if events.count < 4096 { events.append((selection, success ? "load" : "error")) }
    }

    func deliver() throws {
        let (selection, type) = events.removeFirst()
        let node = selection.node
        guard current[ObjectIdentifier(node)] === selection else { return }
        try node.dispatchEvent(DOMEvent(type: type))
    }
}

extension ScriptBridge {
    private func imageElement(_ receiver: JSValue) throws -> Node {
        let node = try wrappedElement(from: receiver)
        guard node.htmlInterface == .webHTMLImageElement else {
            throw JSError.type("Expected an HTMLImageElement")
        }
        return node
    }

    func installImagePrototype(_ prototype: JSHostInterface) {
        for name in ["src", "srcset", "sizes"] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try imageElement(receiver)
                    if name == "src" { return reflectedURL(node[name], of: node) }
                    return .string(node[name] ?? "")
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try imageElement(receiver)
                    node.setAttribute(name, value: try context.string(value))
                    attributeDidChange(name, on: node)
                }
            )
        }
    }
}
