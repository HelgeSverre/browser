import CoreGraphics
import DOM

/// The definite height around a box while its width is measured. Percentage heights resolve
/// against it, and a ratio transfers them to the width before the box has a layout.
struct DefiniteHeight {
    /// The content height of the containing block, or nil when it depends on its contents.
    var value: Double?
    /// Whether the current measurement would change with the height.
    var isUsed = false
    /// Boxes with such measurements. The caches of all other boxes ignore the height.
    var dependents = Set<ObjectIdentifier>()

    /// The part of a cache key that stands for the height.
    mutating func key(for box: ObjectIdentifier) -> Double? {
        guard dependents.contains(box) else { return nil }
        isUsed = true
        return value
    }
}

extension Engine {
    /// Runs a measurement of a box, with its own height for the contents. The measurement gets
    /// the height around the box and returns whether the result depends on it.
    func measuring(_ box: Box, _ measure: (Double?) -> Double) -> (width: Double, usesHeight: Bool) {
        let (outer, wasUsed) = (definiteHeight.value, definiteHeight.isUsed)
        definiteHeight.isUsed = false
        definiteHeight.value = contentHeight(of: box, in: outer)
        let width = measure(outer)
        let usesHeight = definiteHeight.isUsed
        if usesHeight { definiteHeight.dependents.insert(ObjectIdentifier(box)) }
        definiteHeight.value = outer
        definiteHeight.isUsed = usesHeight || wasUsed
        return (width, usesHeight)
    }

    /// CSS 2 §10.5. What percentage heights inside a box refer to.
    private func contentHeight(of box: Box, in height: Double?) -> Double? {
        if box.isInlineContainer || box.node.tag == "#document" { return height }
        // Percentages inside refer to a row, which has no size yet.
        guard !box.isGrid, !box.isTable else { return nil }
        guard
            let outer = box.stretchedHeight
                ?? box.dimension("height", height ?? 0, percentagesAreAuto: height == nil)
                ?? (IntrinsicSizeKeyword(box["height"]) == .stretch
                    ? height.map { max(box.extras.height, $0 - box.margin.vertical) } : nil)
        else { return nil }
        let limits = box.heightLimits(in: height)
        return max(limits.lowerBound, min(outer, limits.upperBound)) - box.extras.height
    }

    /// Flexbox §9.8. An item that stretches in a single-line row takes the definite height of the
    /// container. Records it for the contents of the item, and returns the width that the ratio
    /// of the item transfers it to.
    func widthFromStretch(
        of item: Box,
        stretches: @autoclosure () -> Bool,
        height: Double?,
        width: Double,
        percentagesAreAuto: Bool = false
    ) -> Double? {
        item.stretchedHeight = nil
        let ratio = item.preferredRatio
        guard height != nil || ratio != nil, stretches(), item.isAutomatic("height") else { return nil }
        if ratio != nil { definiteHeight.isUsed = true }
        guard let height else { return nil }
        let limits = item.heightLimits(in: height)
        let stretched = max(
            limits.lowerBound,
            min(max(0, height - item.margin.vertical), limits.upperBound)
        )
        item.stretchedHeight = stretched
        guard let ratio, item.dimension("width", width, percentagesAreAuto: percentagesAreAuto) == nil else {
            return nil
        }
        return self.width(of: item, through: ratio, height: stretched, in: width)
    }
}
