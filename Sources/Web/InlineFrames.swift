import DOM
import Foundation
import Graphics
import Layout
import Networking

/// Limits are shared by a top-level document and every inline descendant.
final class InlineFrameBudget {
    static let maximumDepth = 8
    static let maximumDocuments = 32
    static let maximumSourceBytes = 1_048_576

    private var documents = 0
    private var sourceBytes = 0

    func reserve(bytes: Int) -> Bool {
        guard documents < Self.maximumDocuments, bytes <= Self.maximumSourceBytes - sourceBytes else {
            return false
        }
        documents += 1
        sourceBytes += bytes
        return true
    }

    func release(bytes: Int) {
        documents = max(0, documents - 1)
        sourceBytes = max(0, sourceBytes - bytes)
    }

    func reserveAdditional(bytes: Int) -> Bool {
        guard bytes <= Self.maximumSourceBytes - sourceBytes else { return false }
        sourceBytes += bytes
        return true
    }

    func releaseAdditional(bytes: Int) { sourceBytes = max(0, sourceBytes - bytes) }
}

struct InlineFrameContext {
    let budget: InlineFrameBudget
    let depth: Int
    let ancestorURLs: [URL]

    static var root: Self { Self(budget: InlineFrameBudget(), depth: 0, ancestorURLs: []) }

    func descendant(embeddedBy url: URL) -> Self? {
        guard depth < InlineFrameBudget.maximumDepth else { return nil }
        return Self(budget: budget, depth: depth + 1, ancestorURLs: [url] + ancestorURLs)
    }
}

enum InlineFrameSource: Equatable {
    case blank(sandbox: String?)
    case srcdoc(String, sandbox: String?)
    case external(String, sandbox: String?)
}

final class InlineFrameDocument {
    var source: InlineFrameSource
    private var sourceBytes: Int
    var page: Page
    private let budget: InlineFrameBudget
    private var layout: LayoutEngine?
    private var closed = false

    private var loadedExternalSource: String?

    init?(source: InlineFrameSource, parent: Page, context: InlineFrameContext) {
        guard let childContext = context.descendant(embeddedBy: parent.url) else { return nil }
        let markup: String
        switch source {
        case .srcdoc(let value, _): markup = value
        case .blank, .external: markup = ""
        }
        let sourceBytes = markup.utf8.count
        guard childContext.budget.reserve(bytes: sourceBytes) else { return nil }
        self.source = source
        self.sourceBytes = sourceBytes
        budget = childContext.budget
        page = Page(
            html: markup,
            url: parent.url,
            scripting: false,
            navigationContext: parent.navigationContext,
            inlineFrameContext: childContext
        )
        page.prepareInlineFrameDocument()
    }

    func loadExternal(
        _ reference: String,
        frame: Node,
        parent: Page,
        session: BrowserSession
    ) async throws {
        guard loadedExternalSource != reference,
            let target = URL(string: reference, relativeTo: parent.url)?.absoluteURL
        else { return }
        let policy = FramePolicy(
            embedderURL: parent.url,
            ancestorURLs: parent.inlineFrameContext.ancestorURLs,
            policyHeaders: parent.framePolicyHeaders,
            sandbox: frame["sandbox"]
        )
        var reservedBytes = 0
        do {
            let response = try await policy.load(target, using: session)
            try Task.checkCancellation()
            guard !closed,
                source == .external(reference, sandbox: frame["sandbox"]),
                parent.inlineFrames[ObjectIdentifier(frame)] === self,
                parent.document.descendants.contains(where: { $0 === frame }),
                frame["srcdoc"] == nil, frame["src"] == reference,
                budget.reserveAdditional(bytes: response.data.count)
            else { return }
            reservedBytes = response.data.count
            let sandbox = policy.sandbox
            let childScripting =
                parent.permitsScripting && (sandbox?.allowsScripts == true)
                && (sandbox?.preservesOrigin == true)
            let replacement = Page(
                html: String(decoding: response.data, as: UTF8.self),
                url: response.url,
                scripting: childScripting,
                navigationContext: response.navigationContext,
                inlineFrameContext: parent.inlineFrameContext.descendant(embeddedBy: parent.url)!
            )
            replacement.viewportWidth = page.viewportWidth
            try await replacement.prepare(
                session: session,
                scripting: childScripting,
                policyHeaders: response.headerValues(for: "Content-Security-Policy"),
                embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first
            )
            guard !closed,
                parent.inlineFrames[ObjectIdentifier(frame)] === self,
                parent.document.descendants.contains(where: { $0 === frame }),
                source == .external(reference, sandbox: frame["sandbox"]),
                frame["srcdoc"] == nil, frame["src"] == reference
            else {
                replacement.close()
                budget.releaseAdditional(bytes: reservedBytes)
                return
            }
            page.close()
            page = replacement
            sourceBytes += response.data.count
            reservedBytes = 0
            loadedExternalSource = reference
            layout = nil
            try frame.dispatchEvent(DOMEvent(type: "load"))
        } catch is CancellationError {
            if reservedBytes > 0 { budget.releaseAdditional(bytes: reservedBytes) }
            throw CancellationError()
        } catch {
            // Keep the initial empty document when frame policy or loading rejects a navigation.
            if reservedBytes > 0 { budget.releaseAdditional(bytes: reservedBytes) }
        }
    }

    func displayList(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> DisplayList {
        if let layout {
            _ = page.viewportDidResize(to: viewport.width)
            layout.resize(to: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        } else {
            layout = page.makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        }
        return layout?.paint(scroll: 0).displayList ?? DisplayList(size: viewport)
    }

    func close() {
        guard !closed else { return }
        closed = true
        page.close()
        layout = nil
        budget.release(bytes: sourceBytes)
    }

    deinit { close() }
}

extension Page {
    package var inlineFrameCount: Int { inlineFrames.count }

    /// Inline documents deliberately activate only local style elements. They
    /// never fetch resources or run scripts before embedding policies exist.
    func prepareInlineFrameDocument() {
        let elements = document.descendants
        authorSheets.begin(elements)
        for element in elements where element.tag == "style" {
            authorSheets.activate(element)
        }
    }

    func closeInlineFrames() {
        for child in inlineFrames.values { child.close() }
        inlineFrames.removeAll()
    }

    func synchronizeInlineFrames() {
        let frames = document.descendants.filter { $0.tag == "iframe" }
        let active = Set(frames.map(ObjectIdentifier.init))
        let stale = inlineFrames.keys.filter { !active.contains($0) }
        for id in stale {
            inlineFrames.removeValue(forKey: id)?.close()
        }
        for frame in frames {
            let id = ObjectIdentifier(frame)
            let source: InlineFrameSource
            if let srcdoc = frame["srcdoc"] {
                source = .srcdoc(srcdoc, sandbox: frame["sandbox"])
            } else if let src = frame["src"], !src.isEmpty {
                source = .external(src, sandbox: frame["sandbox"])
            } else {
                source = .blank(sandbox: frame["sandbox"])
            }
            guard inlineFrames[id]?.source != source else { continue }
            inlineFrames.removeValue(forKey: id)?.close()
            if let child = InlineFrameDocument(source: source, parent: self, context: inlineFrameContext) {
                inlineFrames[id] = child
            }
        }
    }

    func loadExternalFrames(using session: BrowserSession) async throws {
        synchronizeInlineFrames()
        let frames = document.descendants.filter { $0.tag == "iframe" }
        for frame in frames {
            try Task.checkCancellation()
            let id = ObjectIdentifier(frame)
            guard case .external(let source, _) = inlineFrames[id]?.source,
                let child = inlineFrames[id]
            else { continue }
            try await child.loadExternal(source, frame: frame, parent: self, session: session)
        }
    }
}
