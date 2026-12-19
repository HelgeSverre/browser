import CSS
import DOM
import Foundation
import Graphics
import JavaScript
import Layout

/// Track the selected source independently of the decoded bitmap. Several
/// elements can share one request while using different image densities.
final class DocumentImages {
    private struct Environment: Equatable {
        let size: CGSize
        let scale: Double
        let preferences: MediaPreferences

        init(_ viewport: LayoutViewport?, _ policy: ScriptPolicy) {
            size = viewport?.size ?? .zero
            scale = viewport?.scale ?? 1
            preferences = policy.mediaPreferences
        }
    }

    final class Selection {
        enum State { case loading, available, broken }

        let node: Node
        let source: ImageResource<String>
        let url: URL?
        let responsive: ResponsiveImage?
        let candidate: ResponsiveImage.Candidate?
        var autoWidth: Double?
        // During an environment update the current request stays visible
        // until its replacement has been decoded (HTML §4.8.4.3.13).
        var displayed: Selection?
        var currentRequest: Selection { displayed ?? self }

        func selectsSameImage(as other: Selection) -> Bool {
            source == other.source && url == other.url && candidate?.density == other.candidate?.density
        }

        var state = State.loading
        var image: DecodedImage?
        var naturalSize: CGSize? { image?.naturalSize }

        init?(
            _ node: Node,
            autoWidth: Double?,
            viewport: LayoutViewport?,
            base: URLRecord?,
            resources: Resources,
            policy: ScriptPolicy
        ) {
            self.node = node
            self.autoWidth = autoWidth
            responsive = ResponsiveImage(node)
            candidate = responsive?.select(
                for: viewport,
                preferences: policy.mediaPreferences,
                autoWidth: autoWidth
            )
            guard node["src"] != nil || responsive != nil else { return nil }
            let address = candidate?.url ?? node.imageSource ?? ""
            let proposedWidth = candidate?.imageWidth
            if let base {
                url =
                    address.isEmpty
                    ? nil : URLRecord.parse(address, base: base).flatMap { URL(string: $0.href) }
            } else {
                url = address.isEmpty ? nil : Resources.resolve(address, relativeTo: resources.base)
            }
            let width = url.flatMap { resources.negotiatedImageWidth(proposedWidth, for: $0) }
            source = ImageResource(address, width: width)
        }

        func matches(_ node: Node) -> Bool {
            guard node === self.node else { return false }
            return responsive == ResponsiveImage(node) && (responsive != nil || source.address == node["src"])
        }
    }

    private var current: [ObjectIdentifier: Selection] = [:]
    private var modified = Set<ObjectIdentifier>()
    private var pending: [ImageResource<URL>: [Selection]] = [:]
    private var events: [(Selection, String)] = []
    private var revision: UInt64?
    private var environment: Environment?

    var hasEvents: Bool { !events.isEmpty }
    var hasResponsiveImages: Bool { current.values.contains { $0.responsive != nil } }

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
        revision = nil
        environment = nil
        modified.removeAll()
    }

    func sourceDidChange(_ node: Node) {
        modified.insert(ObjectIdentifier(node))
    }

    func selection(for node: Node) -> Selection? {
        let id = ObjectIdentifier(node)
        guard !modified.contains(id), let selection = current[id], selection.matches(node) else { return nil }
        return selection.currentRequest
    }

    private func autoWidths(_ elements: [Node], using geometry: ClientGeometry?) -> [ObjectIdentifier: Double]
    {
        guard let geometry else { return [:] }
        let targets = Set(elements.lazy.filter(\.allowsAutoSizes).map(ObjectIdentifier.init))
        guard !targets.isEmpty else { return [:] }
        return geometry.resizeBoxes(for: targets).mapValues { Double($0.contentRect.width) }
    }

    func begin(
        in document: Node,
        elements: [Node],
        geometry: ClientGeometry?,
        viewport: LayoutViewport?,
        base: URLRecord?,
        resources: Resources,
        policy: ScriptPolicy
    ) -> [ImageResource<String>] {
        environment = Environment(viewport, policy)
        revision = document.selectorRevision
        let measured = autoWidths(elements, using: geometry)
        return elements.compactMap { node in
            guard node.tag == "img", node.namespace == .html else {
                return node.imageSource.map { ImageResource($0) }
            }
            let id = ObjectIdentifier(node)
            // Script assignments, including ones made during parsing, use the
            // document loader's policy and share requests with detached images.
            guard !modified.contains(id),
                let selection = Selection(
                    node,
                    autoWidth: measured[id],
                    viewport: viewport,
                    base: base,
                    resources: resources,
                    policy: policy
                )
            else { return nil }
            current[id] = selection
            return selection.source.address.isEmpty ? nil : selection.source
        }
    }

    func finishInitial(_ elements: [Node], notify: Bool = true) {
        for node in elements {
            guard let selection = current[ObjectIdentifier(node)] else { continue }
            _ = complete(selection, success: selection.naturalSize != nil, notify: notify)
        }
    }

    func forEachSelection(_ apply: (Selection) -> Void) {
        for selection in current.values { apply(selection.currentRequest) }
    }

    func update(
        in document: Node,
        bridge: ScriptBridge?,
        loader: DocumentLoader,
        geometry: ClientGeometry?,
        resources: Resources,
        policy: ScriptPolicy,
        cached: (ImageResource<String>) -> Bool
    ) -> Bool {
        let viewport = geometry?.viewport
        let nextEnvironment = Environment(viewport, policy)
        let resized = environment != nextEnvironment
        let mutated = !modified.isEmpty || revision != document.selectorRevision
        guard mutated || (resized && hasResponsiveImages) else { return false }
        revision = document.selectorRevision
        environment = nextEnvironment
        let base = bridge?.documentBaseURL
        var next: [ObjectIdentifier: Selection] = [:]
        var groups: [ImageResource<URL>: [Selection]] = [:]
        var order: [ImageResource<URL>] = []
        var changed = false
        // Only mutations can change the set of images. A resize need not walk
        // every element in a long document.
        var elements: [Node]
        if mutated {
            elements = document.descendants.filter { $0.tag == "img" }
            if let bridge {
                elements.append(
                    contentsOf: bridge.nodes.values.lazy.filter {
                        $0.tag == "img" && $0.ownerDocument === document
                    }
                )
            }
        } else {
            elements = current.values.map(\.node)
        }
        let measured = autoWidths(elements, using: geometry)
        for node in elements where node.namespace == .html {
            let id = ObjectIdentifier(node)
            guard next[id] == nil else { continue }
            var autoWidth = measured[id]
            if autoWidth == nil, node.allowsAutoSizes, node.root(composed: true) === document {
                autoWidth = current[id]?.autoWidth
            }
            let previous = current[id].flatMap {
                !modified.contains(id) && (!mutated || $0.matches(node)) ? $0 : nil
            }
            let selection: Selection
            if let previous, previous.autoWidth == autoWidth, !resized || previous.responsive == nil {
                selection = previous
            } else {
                guard
                    let fresh = Selection(
                        node,
                        autoWidth: autoWidth,
                        viewport: viewport,
                        base: base,
                        resources: resources,
                        policy: policy
                    )
                else { continue }
                if let previous, fresh.selectsSameImage(as: previous) {
                    previous.autoWidth = autoWidth
                    selection = previous
                } else if let displayed = previous?.displayed, fresh.selectsSameImage(as: displayed) {
                    // A second resize can return to the visible image before
                    // the intervening request has finished.
                    displayed.autoWidth = autoWidth
                    selection = displayed
                } else if let previous, fresh.url == nil {
                    selection = previous
                } else {
                    if let previous, previous.currentRequest.state == .available {
                        fresh.displayed = previous.currentRequest
                    }
                    if fresh.url == nil || cached(fresh.source) {
                        let allowed: Bool =
                            if let url = fresh.url {
                                url.scheme?.lowercased() == "blob"
                                    ? policy.blobURLs.resolve(url.absoluteString) != nil
                                        && policy.allowsResolvedBlobImage(url)
                                    : policy.iconRequestPolicy.allows(url)
                            } else {
                                false
                            }
                        selection = complete(
                            fresh,
                            success: allowed,
                            notify: bridge != nil
                        )
                    } else {
                        selection = fresh
                    }
                    if selection.currentRequest !== previous?.currentRequest { changed = true }
                }
            }
            next[id] = selection
            guard selection.state == .loading else { continue }
            guard let url = selection.url else { continue }
            let request = selection.source.resolved(to: url)
            if groups[request] == nil { order.append(request) }
            if pending[request]?.first?.node === node {
                groups[request, default: []].insert(selection, at: 0)
            } else {
                groups[request, default: []].append(selection)
            }
        }
        modified.removeAll(keepingCapacity: true)
        changed = changed || current.count != next.count
        current = next

        // Cancel stale owners before reusing their identity for a new URL.
        for (request, group) in pending where group.first?.node !== groups[request]?.first?.node {
            if let owner = group.first { loader.cancelResource(ObjectIdentifier(owner.node)) }
        }
        for request in order {
            guard let owner = groups[request]?.first, pending[request]?.first?.node !== owner.node else {
                continue
            }
            let blob =
                request.address.scheme?.lowercased() == "blob"
                ? policy.blobURLs.resolve(request.address.absoluteString) : nil
            loader.enqueueResource(owner.node) { resources in
                try await resources.image(
                    request.address,
                    policy: policy,
                    blob: blob,
                    imageWidth: request.width
                )
            }
        }
        pending = groups
        return changed
    }

    func requestedWidth(for node: Node) -> Int? {
        current[ObjectIdentifier(node)]?.source.width
    }

    func finish(_ owner: Node, notify: Bool, apply: (Selection) -> Bool) {
        guard let request = pending.first(where: { $0.value.first?.node === owner })?.key,
            let group = pending.removeValue(forKey: request)
        else { return }
        for selection in group {
            current[ObjectIdentifier(selection.node)] = complete(
                selection,
                success: apply(selection),
                notify: notify
            )
        }
    }

    private func complete(_ selection: Selection, success: Bool, notify: Bool) -> Selection {
        if !success, let displayed = selection.displayed { return displayed }
        selection.displayed = nil
        selection.state = success ? .available : .broken
        if notify { events.append((selection, success ? "load" : "error")) }
        return selection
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
        try wrappedElement(receiver, as: .webHTMLImageElement)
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
            if node.imageSource == nil && ResponsiveImage(node) == nil { return .boolean(true) }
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
        reflectURL("src", on: prototype, kind: .webHTMLImageElement)
        reflectString("srcset", on: prototype, kind: .webHTMLImageElement)
        reflectString("sizes", on: prototype, kind: .webHTMLImageElement)
        prototype.accessor(
            "loading",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let image = try imageElement(receiver)
                return .string(image["loading"]?.asciiLowercased == "lazy" ? "lazy" : "eager")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let image = try imageElement(receiver)
                image.updateAttribute(QualifiedName("loading"), value: try context.domString(value))
                attributeDidChange("loading", on: image)
            }
        )
    }
}
