import CSS
import CoreGraphics
import DOM
import Foundation

/// SVG 2 §8.12. The dimensions that an `svg` element supplies for its own box or image.
/// Percentages size the viewport but are not natural dimensions.
struct SVGNaturalSize {
    let width: Double?
    let height: Double?
    let ratio: Double?

    init(_ node: Node, lengths: CSSLength) {
        func definite(_ axis: String) -> Double? {
            guard let raw = node[axis], let text = svgPresentationValue(raw, for: axis),
                !text.contains("%"), let value = lengths.resolve(text, basis: 0)
            else { return nil }
            return max(0, value)
        }
        let width = definite("width")
        let height = definite("height")
        let ratio: Double?
        if let width, let height, width > 0, height > 0 {
            ratio = width / height
        } else {
            ratio = SVGViewBox(node["viewBox"]).map { $0.width / $0.height }
        }
        self.ratio = ratio
        self.width = width ?? height.flatMap { height in ratio.map { height * $0 } }
        self.height = height ?? width.flatMap { width in ratio.map { width / $0 } }
    }

    var hasDimensions: Bool { width != nil || height != nil }

    /// CSS 2 §10.3.2. The default object size replaces missing dimensions. A ratio alone fits inside it.
    var size: CGSize {
        let fallback = CGSize(width: 300, height: 150)
        guard !hasDimensions, let ratio else {
            return CGSize(width: width ?? fallback.width, height: height ?? fallback.height)
        }
        let width = min(fallback.width, fallback.height * ratio)
        return CGSize(width: width, height: width / ratio)
    }
}

extension Box {
    /// Flexbox §4.5. Whether an automatic minimum size in a flex container is zero. The user agent
    /// style sheet of SVG 2 hides the overflow of an `svg` element.
    var hasNoAutomaticMinimum: Bool {
        overflow.scrollable
            || (node.tag == "svg" && node.namespace == .svg && style["overflow-x"] == nil
                && node["overflow"] != "visible")
    }

    private var hasOnlyNaturalRatio: Bool {
        guard isReplaced, !autoSizes else { return false }
        if node.tag == "svg" {
            let natural = SVGNaturalSize(node, lengths: lengths)
            return !natural.hasDimensions && natural.ratio != nil
        }
        guard canvasSize == nil, let image else { return false }
        return !image.hasIntrinsicDimensions && image.hasNaturalRatio
    }

    /// CSS 2 §10.3.2. A replaced element with a natural ratio but no natural size fills the
    /// available width. Limits of its height apply through the ratio. Returns a border-box
    /// width, or nil for every other box and for one with a definite height. `height` is that of
    /// the containing block, if it is definite.
    func widthFromRatio(filling available: Double, height: Double?) -> Double? {
        guard hasOnlyNaturalRatio, let ratio = preferredRatio,
            dimension("height", height ?? 0, percentagesAreAuto: height == nil) == nil
        else { return nil }
        let limits = heightLimits(in: height)
        let width = max(available, extras.width, ratio.width(forHeight: limits.lowerBound))
        return limits.upperBound.isFinite ? min(width, ratio.width(forHeight: limits.upperBound)) : width
    }
}
