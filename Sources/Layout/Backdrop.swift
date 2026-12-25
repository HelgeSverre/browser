import CSS
import CoreGraphics
import Foundation
import Graphics

/// Filter Effects 2 §2. The element filters what is behind its border box and paints its own
/// background and content over the result.
extension Box {
    /// Nothing is behind the root element.
    var hasBackdropFilter: Bool {
        guard let value = style["backdrop-filter"], value.lowercased() != "none" else { return false }
        return node.parent?.tag != "#document"
    }

    /// Filter Effects 2 §2.1. Whether the element is a Backdrop Root, which the filters of its descendants
    /// do not see past. An animation counts as a hint in `will-change` for as long as it applies.
    var limitsBackdrop: Bool {
        if hasClipPath || hasImageMask || hasBackdropFilter || blendMode != .normal || opacityEffect != nil {
            return true
        }
        if let filter = style["filter"], filter.lowercased() != "none" { return true }
        if let opacity = style["opacity"], (normalizedComponent(opacity) ?? 1) < 1 { return true }
        guard let hints = style["will-change"]?.lowercased() else { return false }
        return splitTopLevel(hints, separator: ",").contains { hint in
            switch hint.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "opacity", "filter", "backdrop-filter", "-webkit-backdrop-filter", "mix-blend-mode",
                "clip-path", "-webkit-clip-path", "mask", "-webkit-mask", "mask-image", "-webkit-mask-image":
                true
            default: false
            }
        }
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
