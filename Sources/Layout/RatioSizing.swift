import CSS
import CoreGraphics
import DOM

extension Node {
    /// HTML §15.4.3. The dimension attributes of an image, a video or a canvas give it a ratio before
    /// its content arrives. `source` holds the attributes of a selected picture source.
    package func dimensionRatio(
        source: (width: String?, height: String?)? = nil
    ) -> (width: Double, height: Double)? {
        guard tag == "img" || tag == "video" || tag == "canvas" else { return nil }
        let dimensions = source ?? (self["width"], self["height"])
        guard case .length(let width)? = dimensions.width.flatMap(DimensionHint.init(html:)),
            case .length(let height)? = dimensions.height.flatMap(DimensionHint.init(html:)),
            width > 0, height > 0
        else { return nil }
        return (width, height)
    }

    /// Whether the style or the attributes set both dimensions.
    func setsSize(in style: ComputedStyle) -> Bool {
        ["width", "height"].allSatisfy { axis in
            if let value = style[axis] { return !value.isEmpty && value != "auto" }
            return self[axis].flatMap(DimensionHint.init(html:)) != nil
        }
    }
}

/// Intrinsic sizing keywords accepted across width/height and min/max properties.
enum IntrinsicSizeKeyword: Equatable {
    case minContent
    case maxContent
    case fitContent
    case fitContentLimit(String)
    case stretch

    init?(_ dim: CSSDimension) {
        switch dim {
        case .minContent: self = .minContent
        case .maxContent: self = .maxContent
        case .fitContent: self = .fitContent
        case .stretch: self = .stretch
        default: return nil
        }
    }

    init?(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch value {
        case "min-content", "-webkit-min-content", "-moz-min-content":
            self = .minContent
        case "max-content", "-webkit-max-content", "-moz-max-content":
            self = .maxContent
        case "fit-content", "-webkit-fit-content", "-moz-fit-content":
            self = .fitContent
        case "stretch", "-webkit-fill-available", "-moz-available":
            self = .stretch
        default:
            guard value.hasPrefix("fit-content("), value.hasSuffix(")") else { return nil }
            let inner = String(value.dropFirst(12).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return nil }
            self = .fitContentLimit(inner)
        }
    }
}

extension Box {
    /// Whether neither the style nor an attribute sets the size of the box along an axis.
    func isAutomatic(_ axis: String) -> Bool {
        (self[axis].isEmpty || self[axis] == "auto") && dimension(axis, 0) == nil
    }

    /// CSS Sizing 4 §5.2. A box that takes its width from its height is still at least as wide as its
    /// content, unless it scrolls or has its own minimum.
    var hasAutomaticContentWidth: Bool {
        hasAutomaticContentWidth(overrides: nil)
    }

    func hasAutomaticContentWidth(overrides: AnchorLayoutOverride?) -> Bool {
        let minWidth = overrides?.string(for: "min-width", in: style) ?? self["min-width"]
        return !isReplaced && !hasNoAutomaticMinimum && (minWidth.isEmpty || minWidth == "auto")
    }

    /// CSS Sizing 4 §5.1. The height limits as border-box widths.
    private func transferredLimits(
        _ ratio: PreferredRatio,
        height: Double?,
        overrides: AnchorLayoutOverride? = nil
    ) -> (lower: Double, upper: Double) {
        let limits = heightLimits(in: height, overrides: overrides)
        return (ratio.width(forHeight: limits.lowerBound), ratio.width(forHeight: limits.upperBound))
    }

    /// Clamps an automatic border-box width by its own limits and by those of the height, which a
    /// ratio transfers. The limits of the width win. This gives the sizes in the table of CSS 2 §10.4.
    /// `height` is that of the containing block, if it is definite.
    func clampWidth(
        _ value: Double,
        through ratio: PreferredRatio?,
        in width: Double,
        height: Double?,
        defaultMax: Double = .infinity,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double {
        let limits = widthLimits(
            in: width,
            defaultMax: defaultMax,
            percentagesAreAuto: percentagesAreAuto,
            overrides: overrides
        )
        guard let ratio else { return max(limits.lowerBound, min(value, limits.upperBound)) }
        let transferred = transferredLimits(ratio, height: height, overrides: overrides)
        let lower = max(limits.lowerBound, min(transferred.lower, limits.upperBound))
        let upper = min(limits.upperBound, max(transferred.upper, lower))
        return max(lower, min(value, upper))
    }

    private var hasOnlyRatio: Bool {
        guard isReplaced, !autoSizes else { return false }
        if node.tag == "svg" {
            let natural = SVGNaturalSize(node, lengths: lengths)
            return !natural.hasDimensions && natural.ratio != nil
        }
        if node.tag == "video", image == nil { return preferredRatio != nil }
        guard canvasSize == nil, let image else { return false }
        return !image.hasIntrinsicDimensions && image.hasNaturalRatio
    }

    /// CSS 2 §10.3.2. A replaced element with a ratio but no natural size fills the available width.
    /// Limits of its height apply through the ratio. Returns a border-box width, or nil for every
    /// other box and for one with a definite height. `height` is that of the containing block, if it
    /// is definite.
    func widthFromRatio(
        filling available: Double,
        height: Double?,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        guard hasOnlyRatio, let ratio = preferredRatio,
            dimension("height", height ?? 0, percentagesAreAuto: height == nil, overrides: overrides) == nil
        else { return nil }
        let limits = transferredLimits(ratio, height: height, overrides: overrides)
        return min(max(available, extras.width, limits.lower), limits.upper)
    }
}

extension Engine {
    /// The border-box width that a ratio gives a box with a definite height.
    func width(
        of box: Box,
        through ratio: Box.PreferredRatio,
        height: Double,
        in width: Double,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double {
        let transferred = ratio.width(forHeight: height)
        guard box.hasAutomaticContentWidth(overrides: overrides) else { return transferred }
        return max(transferred, minimumContentWidth(of: box, width: width))
    }
}
