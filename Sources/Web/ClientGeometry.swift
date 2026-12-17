import DOM
import Foundation
import Layout

/// Keep the viewport, but don't prolong the lifetime of a paint tree. A document
/// that never reads geometry never indexes boxes or triggers a reflow here.
final class ClientGeometry {
    private weak var layout: LayoutEngine?
    private(set) var viewport: LayoutViewport?
    private var boxes: [ObjectIdentifier: ClientBox]?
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
        boxes = nil
    }

    func invalidate() {
        layout = nil
        boxes = nil
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        guard let viewport else { return [:] }
        return (layout ?? rebuild(viewport))?.embeddedViewports() ?? [:]
    }

    func measureText<Result>(_ measure: (LayoutEngine, Double) -> Result?) -> Result? {
        guard let viewport, let current = layout ?? rebuild(viewport) else { return nil }
        return measure(current, viewport.scroll)
    }

    func box(for node: Node) -> ClientBox? {
        guard let viewport else { return nil }
        if boxes == nil {
            boxes = (layout ?? rebuild(viewport))?.clientBoxes(scroll: viewport.scroll)
        }
        return boxes?[ObjectIdentifier(node)]
    }
}
