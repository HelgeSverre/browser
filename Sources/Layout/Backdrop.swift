import CSS
import CoreGraphics
import Graphics

/// Filter Effects 2 §2. The element filters what is behind its border box and paints its own
/// background and content over the result.
extension Box {
    /// Nothing is behind the root element.
    var hasBackdropFilter: Bool {
        guard let value = style["backdrop-filter"], value.lowercased() != "none" else { return false }
        return node.parent?.tag != "#document"
    }

    /// The filters for the pixels behind the box, whose border box has the given bounds on the page.
    func backdropFilter(at bounds: CGRect, in frame: CGRect, space: PaintSpace) -> BackdropFilter? {
        guard hasBackdropFilter else { return nil }
        var area = bounds
        if isInlineContainer {
            // The fragments of an inline box share one rectangle.
            let fragments = (inlineFragments ?? []).reduce(CGRect.null) { $0.union($1) }
            area =
                fragments.isNull ? .null : space.snapped(fragments.offsetBy(dx: frame.minX, dy: frame.minY))
        }
        guard !area.isEmpty, let filters = operations(ofFilter: "backdrop-filter"), !filters.isEmpty
        else { return nil }
        let radii = isInlineContainer ? .zero : cornerRadii(in: area.size)
        return BackdropFilter(area: area, radii: radii, filters: filters)
    }

    /// Returns nil without a filter. A blur without a radius changes nothing.
    func operations(ofFilter property: String) -> [FilterOperation]? {
        let filter = self[property]
        guard !filter.isEmpty, filter != "none" else { return nil }
        return filterOperations(filter, lengths: lengths, currentColor: color)?.filter { operation in
            if case .blur(let radius) = operation, radius <= 0 { return false }
            return true
        }
    }
}
