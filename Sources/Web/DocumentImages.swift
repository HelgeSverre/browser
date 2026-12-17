import DOM
import Foundation
import JavaScript
import Layout

/// Track the selected source independently of the decoded bitmap. Several
/// elements can share one request while using different image densities.
final class DocumentImages {
    final class Selection {
        enum State { case loading, available, broken }

        let node: Node
        let source: String
        let url: URL?
        let responsive: ResponsiveImage?
        let candidate: ResponsiveImage.Candidate?
        var state = State.loading
        var naturalSize: CGSize?

        init?(_ node: Node, viewport: LayoutViewport?, base: URLRecord?) {
            self.node = node
            responsive = ResponsiveImage(node)
            candidate = responsive?.select(for: viewport)
            guard node["src"] != nil || responsive != nil else { return nil }
            source = candidate?.url ?? node.imageSource ?? ""
            url =
                source.isEmpty || base == nil
                ? nil : URLRecord.parse(source, base: base).flatMap { URL(string: $0.href) }
        }

        func matches(_ node: Node) -> Bool {
            guard node === self.node else { return false }
            if let responsive { return responsive == ResponsiveImage(node) }
            return node["srcset"] == nil && source == node["src"]
        }
    }

    private var current: [ObjectIdentifier: Selection] = [:]
    private var modified = Set<ObjectIdentifier>()
    private var pending: [URL: [Selection]] = [:]
    private var events: [(Selection, String)] = []
    private var revision: UInt64?

    var hasEvents: Bool { !events.isEmpty }

    func visitPendingNodes(_ visit: (Node) -> Void) {
        for group in pending.values {
            for selection in group { visit(selection.node) }
        }
        for (selection, _) in events { visit(selection.node) }
    }

    func forget(_ node: Node) {
        let id = ObjectIdentifier(node)
        current[id] = nil
        modified.remove(id)
    }

    func close() {
        pending.removeAll()
        events.removeAll()
        current.removeAll()
        modified.removeAll()
    }

    func sourceDidChange(_ node: Node) {
        modified.insert(ObjectIdentifier(node))
    }

    func selection(for node: Node) -> Selection? {
        let id = ObjectIdentifier(node)
        guard !modified.contains(id), let selection = current[id], selection.matches(node) else { return nil }
        return selection
    }

    func begin(in document: Node, elements: [Node], viewport: LayoutViewport?, base: URLRecord?) -> [String] {
        revision = document.selectorRevision
        return elements.compactMap { node in
            guard node.tag == "img", node.namespace == .html else { return node.imageSource }
            let id = ObjectIdentifier(node)
            // Script assignments, including ones made during parsing, use the
            // document loader's policy and share requests with detached images.
            guard !modified.contains(id), let selection = Selection(node, viewport: viewport, base: base)
            else { return nil }
            current[id] = selection
            return selection.source.isEmpty ? nil : selection.source
        }
    }

    func finishInitial(_ elements: [Node], notify: Bool = true) {
        for node in elements {
            guard let selection = current[ObjectIdentifier(node)] else { continue }
            complete(selection, success: selection.naturalSize != nil, notify: notify)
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
        guard !modified.isEmpty || revision != bridge.document.selectorRevision else { return false }
        revision = bridge.document.selectorRevision
        let base = bridge.documentBaseURL
        var next: [ObjectIdentifier: Selection] = [:]
        var groups: [URL: [Selection]] = [:]
        var order: [URL] = []
        var changed = false
        // The realm's wrapper table already owns script-visible detached nodes.
        // No second registry needs to retain discarded subtrees.
        var elements = bridge.document.descendants.filter { $0.tag == "img" }
        elements.append(
            contentsOf: bridge.nodes.values.lazy.filter {
                $0.tag == "img" && $0.ownerDocument === bridge.document
            }
        )
        for node in elements where node.namespace == .html {
            let id = ObjectIdentifier(node)
            guard next[id] == nil else { continue }
            let selection: Selection
            if let previous = self.selection(for: node) {
                next[id] = previous
                guard previous.state == .loading else { continue }
                selection = previous
            } else {
                guard let fresh = Selection(node, viewport: viewport, base: base) else { continue }
                changed = true
                next[id] = fresh
                guard let url = fresh.url else {
                    complete(fresh, success: false)
                    continue
                }
                if cached(fresh.source) {
                    complete(fresh, success: bridge.policy.iconRequestPolicy.allows(url))
                    continue
                }
                selection = fresh
            }
            guard let url = selection.url else { continue }
            if groups[url] == nil { order.append(url) }
            if pending[url]?.first?.node === node {
                groups[url, default: []].insert(selection, at: 0)
            } else {
                groups[url, default: []].append(selection)
            }
        }
        modified.removeAll(keepingCapacity: true)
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
        for selection in group { complete(selection, success: apply(selection)) }
    }

    private func complete(_ selection: Selection, success: Bool, notify: Bool = true) {
        selection.state = success ? .available : .broken
        if notify { events.append((selection, success ? "load" : "error")) }
    }

    func deliver() throws {
        let (selection, type) = events.removeFirst()
        let node = selection.node
        guard self.selection(for: node) === selection else { return }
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
        context.installHostFactory("Image", prototype: prototype.prototype) { [weak self] arguments in
            guard let self else { return .undefined }
            let node = Node(tag: "img")
            for (name, argument) in zip(["width", "height"], arguments) {
                if case .undefined = argument { continue }
                node.setAttribute(name, value: String(UInt32(bitPattern: try context.int32(argument))))
            }
            return wrapNewNode(node)
        }

        prototype.getter("complete") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try imageElement(receiver)
            if node.imageSource == nil && node["srcset"] == nil { return .boolean(true) }
            guard let selection = imageRequests.selection(for: node) else { return .boolean(false) }
            return .boolean(selection.state != .loading)
        }
        prototype.getter("currentSrc") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try imageElement(receiver)
            return .string(imageRequests.selection(for: node)?.url?.absoluteString ?? "")
        }
        for (name, dimension) in [("width", \CGSize.width), ("height", \CGSize.height)] {
            prototype.getter(name == "width" ? "naturalWidth" : "naturalHeight") { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try imageElement(receiver)
                let size = imageRequests.selection(for: node)?.naturalSize ?? .zero
                return .number(size[keyPath: dimension].rounded(.towardZero))
            }
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try imageElement(receiver)
                    let id = ObjectIdentifier(node)
                    if node.root(composed: true) === document,
                        let box = clientGeometry?.resizeBoxes(for: [id])[id]
                    {
                        return .number(box.contentRect.size[keyPath: dimension].rounded())
                    }
                    if let match = node[name]?.prefixMatch(of: /[\x09\x0A\x0C\x0D\x20]*\+?([0-9]+)/),
                        let value = UInt32(match.1)
                    {
                        return .number(Double(value))
                    }
                    let size = imageRequests.selection(for: node)?.naturalSize ?? .zero
                    return .number(size[keyPath: dimension].rounded(.towardZero))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try imageElement(receiver)
                    node.setAttribute(name, value: String(UInt32(bitPattern: try context.int32(value))))
                    attributeDidChange(name, on: node)
                }
            )
        }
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
