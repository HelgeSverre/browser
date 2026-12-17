import DOM
import Foundation
import Layout

/// Keep the viewport, but don't prolong the lifetime of a paint tree. A document
/// that never reads geometry never indexes boxes or triggers a reflow here.
final class ClientGeometry {
    private weak var layout: LayoutEngine?
    private(set) var viewport: LayoutViewport?
    private var boxes: [ObjectIdentifier: ClientBox]?
    weak var resizeObservers: ResizeObservers?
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
        resizeObservers?.presented(layout)
    }

    func invalidate() {
        layout = nil
        boxes = nil
        resizeObservers?.invalidated = true
    }

    func resizeBoxes(for targets: Set<ObjectIdentifier>) -> [ObjectIdentifier: ResizeBox] {
        guard let viewport else { return [:] }
        return (layout ?? rebuild(viewport))?.resizeBoxes(for: targets) ?? [:]
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        guard let viewport else { return [:] }
        return (layout ?? rebuild(viewport))?.embeddedViewports() ?? [:]
    }

    func box(for node: Node) -> ClientBox? {
        guard let viewport else { return nil }
        if boxes == nil {
            boxes = (layout ?? rebuild(viewport))?.clientBoxes(scroll: viewport.scroll)
        }
        return boxes?[ObjectIdentifier(node)]
    }
}
