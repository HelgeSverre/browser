import Foundation
import Graphics
import Layout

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
}

struct InlineFrameContext {
    let budget: InlineFrameBudget
    let depth: Int

    static var root: Self { Self(budget: InlineFrameBudget(), depth: 0) }

    func descendant() -> Self? {
        guard depth < InlineFrameBudget.maximumDepth else { return nil }
        return Self(budget: budget, depth: depth + 1)
    }
}

final class InlineFrameDocument {
    let source: String
    let sourceBytes: Int
    let page: Page
    private let budget: InlineFrameBudget
    private var layout: LayoutEngine?
    private var closed = false

    init?(source: String, parent: Page, context: InlineFrameContext) {
        guard let childContext = context.descendant() else { return nil }
        let sourceBytes = source.lengthOfBytes(using: .utf8)
        guard childContext.budget.reserve(bytes: sourceBytes) else { return nil }
        self.source = source
        self.sourceBytes = sourceBytes
        budget = childContext.budget
        page = Page(
            html: source,
            url: parent.url,
            scripting: false,
            navigationContext: parent.navigationContext,
            inlineFrameContext: childContext
        )
        page.prepareInlineFrameDocument()
    }

    func displayList(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> DisplayList {
        if let layout {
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

    func embeddedDisplayList(
        for id: ObjectIdentifier,
        viewport: CGSize,
        scale: Double,
        scrollbarStyle: ScrollbarStyle
    ) -> DisplayList? {
        synchronizeInlineFrames()
        return inlineFrames[id]?.displayList(
            viewport: viewport,
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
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
            // Until iframe navigation policies are implemented, srcdoc wins and
            // every other source exposes the initial empty document.
            let source = frame["srcdoc"] ?? ""
            guard inlineFrames[id]?.source != source else { continue }
            inlineFrames.removeValue(forKey: id)?.close()
            if let child = InlineFrameDocument(source: source, parent: self, context: inlineFrameContext) {
                inlineFrames[id] = child
            }
        }
    }
}
