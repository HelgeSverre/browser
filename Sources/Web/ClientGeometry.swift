import DOM
import Foundation
import Layout

/// Keep the viewport, but don't prolong the lifetime of a paint tree. A document
/// that never reads geometry never indexes fragments or triggers a reflow here.
final class ClientGeometry {
    private weak var layout: LayoutEngine?
    private(set) var viewport: LayoutViewport?
    private var fragments: [ObjectIdentifier: [CGRect]]?
    private let rebuild: (LayoutViewport) -> LayoutEngine?

    init(viewport: LayoutViewport?, rebuild: @escaping (LayoutViewport) -> LayoutEngine?) {
        self.viewport = viewport
        self.rebuild = rebuild
    }

    /// Media-query listeners may synchronously measure before the next paint.
    func resize(to size: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) {
        let next = LayoutViewport(
            size: size,
            scroll: viewport?.scroll ?? 0,
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
        guard viewport != next else { return }
        viewport = next
        invalidate()
    }

    func didPresent(_ layout: LayoutEngine, viewport: LayoutViewport) {
        self.layout = layout
        self.viewport = viewport
        fragments = nil
    }

    func invalidate() {
        layout = nil
        fragments = nil
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        guard let viewport else { return [:] }
        return (layout ?? rebuild(viewport))?.embeddedViewports() ?? [:]
    }

    func rects(for node: Node) -> [CGRect] {
        guard let viewport else { return [] }
        if fragments == nil {
            fragments = (layout ?? rebuild(viewport))?.clientRects(scroll: viewport.scroll)
        }
        return fragments?[ObjectIdentifier(node)] ?? []
    }
}
