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
                    ? nil
                    : URLRecord.parse(address, base: base).flatMap {
                        $0.href.hasPrefix("data:")
                            ? Resources.resolve($0.href, relativeTo: resources.base)
                            : URL(string: $0.href)
                    }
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

    private struct PendingDecode {
        let node: Node
        var selection: Selection?
        var promises: [JSHostPromise]
    }

    private enum Delivery {
        case event(Selection, String)
        case decode([JSHostPromise], success: Bool)
    }

    private var current: [ObjectIdentifier: Selection] = [:]
    private var modified = Set<ObjectIdentifier>()
    private var pending: [ImageResource<URL>: [Selection]] = [:]
    private var deliveries: [Delivery] = []
    private var pendingDecodes: [ObjectIdentifier: PendingDecode] = [:]
    private var revision: UInt64?
    private var environment: Environment?

    var hasEvents: Bool { !deliveries.isEmpty }
    var hasResponsiveImages: Bool { current.values.contains { $0.responsive != nil } }
    private var hasUnstartedDecodes: Bool { pendingDecodes.values.contains { $0.selection == nil } }

    func visitPendingNodes(_ visit: (Node) -> Void) {
        for group in pending.values {
            for selection in group { visit(selection.node) }
        }
        for delivery in deliveries {
            if case .event(let selection, _) = delivery { visit(selection.node) }
        }
        for pending in pendingDecodes.values { visit(pending.node) }
    }

    func forget(_ node: Node) {
        let id = ObjectIdentifier(node)
        current[id] = nil
        modified.remove(id)
        pendingDecodes[id] = nil
    }

    func close() {
        pending.removeAll()
        deliveries.removeAll()
        pendingDecodes.removeAll()
        current.removeAll()
        revision = nil
        environment = nil
        modified.removeAll()
    }

    func sourceDidChange(_ node: Node) {
        let id = ObjectIdentifier(node)
        modified.insert(id)
        if let pending = pendingDecodes.removeValue(forKey: id) {
            deliveries.append(.decode(pending.promises, success: false))
        }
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
    ) -> [(source: ImageResource<String>, initiator: String)] {
        environment = Environment(viewport, policy)
        revision = document.selectorRevision
        let measured = autoWidths(elements, using: geometry)
        return elements.compactMap { node in
            guard node.tag == "img", node.namespace == .html else {
                return node.imageSource.map { (ImageResource($0), node.tag) }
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
            if pendingDecodes[id]?.selection == nil {
                pendingDecodes[id]?.selection = selection
            }
            return selection.source.address.isEmpty ? nil : (selection.source, node.tag)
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
        let mutated = !modified.isEmpty || revision != document.selectorRevision || hasUnstartedDecodes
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
            elements = document.matchingElementDescendants { $0.tag == "img" }
            if let bridge {
                for node in bridge.wrappedImageNodes where node.isOwnedBy(document) {
                    elements.append(node)
                }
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
                                url.hasScheme(.blob)
                                    ? policy.blobURLs.resolve(url.absoluteString) != nil
                                        && policy.allowsResolvedBlobImage(url)
                                    : policy.iconRequestPolicy.allows(url)
                            } else {
                                false
                            }
                        if !allowed, let url = fresh.url, let rejection = policy.imageRejection(url) {
                            bridge?.reportResourceViolation(rejection)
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
        if !pendingDecodes.isEmpty {
            var remaining: [ObjectIdentifier: PendingDecode] = [:]
            for (id, var pending) in pendingDecodes {
                guard let active = next[id] else {
                    deliveries.append(.decode(pending.promises, success: false))
                    continue
                }
                if let expected = pending.selection {
                    if active !== expected {
                        deliveries.append(.decode(pending.promises, success: false))
                    } else if active.state != .loading {
                        deliveries.append(.decode(pending.promises, success: active.state == .available))
                    } else {
                        remaining[id] = pending
                    }
                } else if active.state == .loading {
                    pending.selection = active
                    remaining[id] = pending
                } else {
                    deliveries.append(.decode(pending.promises, success: active.state == .available))
                }
            }
            pendingDecodes = remaining
        }

        // Cancel stale owners before reusing their identity for a new URL.
        for (request, group) in pending where group.first?.node !== groups[request]?.first?.node {
            if let owner = group.first { loader.cancelResource(ObjectIdentifier(owner.node)) }
        }
        for request in order {
            guard let owner = groups[request]?.first, pending[request]?.first?.node !== owner.node else {
                continue
            }
            let blob =
                request.address.hasScheme(.blob)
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
        let id = ObjectIdentifier(selection.node)
        if !success, let displayed = selection.displayed {
            settlePendingDecodes(for: id, matching: selection, success: false)
            return displayed
        }
        selection.displayed = nil
        selection.state = success ? .available : .broken
        if success { selection.node.hidingReasons.remove(.blockedContent) }
        if notify { deliveries.append(.event(selection, success ? "load" : "error")) }
        settlePendingDecodes(for: id, matching: selection, success: success)
        return selection
    }

    private func settlePendingDecodes(for id: ObjectIdentifier, matching selection: Selection, success: Bool)
    {
        guard let pending = pendingDecodes.removeValue(forKey: id) else { return }
        let matched = pending.selection == nil || pending.selection === selection
        deliveries.append(.decode(pending.promises, success: matched && success))
    }

    /// HTML §4.8.4.3.14 `HTMLImageElement.prototype.decode()`.
    func decode(_ node: Node, promise: JSHostPromise, in bridge: ScriptBridge) throws {
        guard node.nodeDocument === bridge.document else {
            try bridge.context.reject(
                promise,
                because: JSHostException("EncodingError", "The image document is not active.")
            )
            return
        }
        if let selection = selection(for: node) {
            switch selection.state {
            case .available:
                if selection.image != nil {
                    try bridge.context.resolve(promise, with: .undefined)
                } else {
                    try bridge.context.reject(
                        promise,
                        because: JSHostException("EncodingError", "The image cannot be decoded.")
                    )
                }
                return
            case .broken:
                try bridge.context.reject(
                    promise,
                    because: JSHostException("EncodingError", "The image cannot be decoded.")
                )
                return
            case .loading:
                enqueueDecode(promise, for: node, selection: selection)
                return
            }
        }
        guard node.imageSource != nil || ResponsiveImage(node) != nil else {
            try bridge.context.reject(
                promise,
                because: JSHostException("EncodingError", "The image has no source.")
            )
            return
        }
        enqueueDecode(promise, for: node, selection: nil)
    }

    private func enqueueDecode(_ promise: JSHostPromise, for node: Node, selection: Selection?) {
        let id = ObjectIdentifier(node)
        if var existing = pendingDecodes[id], existing.selection === selection {
            existing.promises.append(promise)
            pendingDecodes[id] = existing
            return
        }
        if let stale = pendingDecodes.removeValue(forKey: id) {
            deliveries.append(.decode(stale.promises, success: false))
        }
        pendingDecodes[id] = PendingDecode(node: node, selection: selection, promises: [promise])
    }

    func deliver(in context: JSContext) throws {
        switch deliveries.removeFirst() {
        case .event(let selection, let type):
            let node = selection.node
            guard self.selection(for: node) === selection else { return }
            try node.dispatchEvent(DOMEvent(type: type))
        case .decode(let promises, let success):
            for promise in promises {
                if success {
                    try context.resolve(promise, with: .undefined)
                } else {
                    try context.reject(
                        promise,
                        because: JSHostException("EncodingError", "The image cannot be decoded.")
                    )
                }
            }
        }
    }
}

extension ScriptBridge {
    private func imageElement(_ receiver: JSValue) throws -> Node {
        try wrappedElement(receiver, as: .webHTMLImageElement)
    }

    private func imageSelection(for node: Node) -> DocumentImages.Selection? {
        if node.nodeDocument !== document, let requests = frames?.owner(of: node)?.scripts?.imageRequests {
            return requests.selection(for: node)
        }
        return imageRequests.selection(for: node)
    }

    func installImageFactory(for prototype: JSObject) {
        context.installHostFactory("Image", prototype: prototype) { [weak self] arguments in
            guard let self else { return .undefined }
            let node = Node(tag: "img")
            for (name, argument) in zip(["width", "height"], arguments) {
                if case .undefined = argument { continue }
                node.setAttribute(name, value: String(UInt32(bitPattern: try context.int32(argument))))
            }
            return wrapNewNode(node)
        }
    }

    func installImagePrototype(_ prototype: JSHostInterface, installFactory: Bool = true) {
        if installFactory { installImageFactory(for: prototype.prototype) }

        prototype.getter("complete") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try imageElement(receiver)
            if node.imageSource == nil && ResponsiveImage(node) == nil { return .boolean(true) }
            guard let selection = imageSelection(for: node) else { return .boolean(false) }
            return .boolean(selection.state != .loading)
        }
        prototype.getter("currentSrc") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try imageElement(receiver)
            return .string(imageSelection(for: node)?.url?.absoluteString ?? "")
        }
        for (name, dimension) in [("width", \CGSize.width), ("height", \CGSize.height)] {
            prototype.getter(name == "width" ? "naturalWidth" : "naturalHeight") { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try imageElement(receiver)
                let size = imageSelection(for: node)?.naturalSize ?? .zero
                return .number(size[keyPath: dimension].rounded(.towardZero))
            }
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try imageElement(receiver)
                    let id = ObjectIdentifier(node)
                    let root = node.root(composed: true)
                    // A same-origin frame's image is laid out by the frame's page.
                    let geometry =
                        root === document
                        ? clientGeometry
                        : frames?.owner(of: node).flatMap { root === $0.document ? $0.clientGeometry : nil }
                    if let box = geometry?.resizeBoxes(for: [id])[id] {
                        return .number(box.contentRect.size[keyPath: dimension].rounded())
                    }
                    if let match = node[name]?.prefixMatch(of: /[\x09\x0A\x0C\x0D\x20]*\+?([0-9]+)/),
                        let value = UInt32(match.1)
                    {
                        return .number(Double(value))
                    }
                    let size = imageSelection(for: node)?.naturalSize ?? .zero
                    return .number(size[keyPath: dimension].rounded(.towardZero))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try imageElement(receiver)
                    node.setAttribute(name, value: String(max(0, try context.int32(value))))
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
        prototype.method("decode", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let promise = try context.makePromise()
            do {
                let node = try imageElement(receiver)
                try imageRequests.decode(node, promise: promise, in: self)
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }
}
