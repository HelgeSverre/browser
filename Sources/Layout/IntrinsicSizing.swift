import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Platform

extension Engine {
    enum WidthConstraint {
        case available, minContent, maxContent
    }

    func intrinsic(
        _ box: Box,
        width: Double,
        percentagesAreAuto: Bool = false,
        maxContent: Bool = false
    ) -> Double {
        guard NativeStackLimit().hasSpace else { return 0 }
        prepare(box, width: width)
        if let size = box.dimension("width", width, percentagesAreAuto: percentagesAreAuto) {
            return box.isTable ? max(size, minimumTableWidth(of: box, width: width)) : size
        }
        return intrinsicContentWidth(
            of: box,
            width: width,
            percentagesAreAuto: percentagesAreAuto,
            maxContent: maxContent
        )
    }

    /// Measure a prepared box whose width wasn't specified.
    func intrinsicContentWidth(
        of box: Box,
        width: Double,
        percentagesAreAuto: Bool,
        maxContent: Bool = false
    ) -> Double {
        box.measuredIntrinsicWidth = true
        // The unwrapped advance of a text node has no containing-block dependencies.
        let isText = box.node.tag == "#text"
        let id = ObjectIdentifier(box)
        var key = IntrinsicWidthKey(
            box: id,
            width: isText ? 0 : width,
            percentagesAreAuto: isText || percentagesAreAuto,
            maxContent: !isText && maxContent,
            height: definiteHeight.key(for: id)
        )
        if let cached = intrinsicWidths[key] { return cached }
        if isText {
            let result = preferredInlineWidth(of: box, width: width, percentagesAreAuto: percentagesAreAuto)
            intrinsicWidths[key] = result
            return result
        }
        let (result, usesHeight) = measuring(box) { height in
            measureContentWidth(
                of: box,
                width: width,
                height: height,
                percentagesAreAuto: percentagesAreAuto,
                maxContent: maxContent
            )
        }
        if usesHeight { key.height = definiteHeight.value }
        intrinsicWidths[key] = result
        return result
    }

    private func measureContentWidth(
        of box: Box,
        width: Double,
        height: Double?,
        percentagesAreAuto: Bool,
        maxContent: Bool,
        clampOwnLimits: Bool = true
    ) -> Double {
        if box.isPercentageColumnBarrier { percentageColumnBarriers += 1 }
        defer { if box.isPercentageColumnBarrier { percentageColumnBarriers -= 1 } }
        let avail = max(0, width - box.extras.width)
        var preferred = 0.0
        let ratio = box.preferredRatio
        if ratio != nil, box.usesPercentageHeight { definiteHeight.isUsed = true }
        if let ratio, let own = box.dimension("height", height ?? 0, percentagesAreAuto: height == nil) {
            preferred = max(0, ratio.width(forHeight: own) - box.extras.width)
            if box.hasAutomaticContentWidth {
                preferred = max(preferred, minimumContent(of: box, width: width, height: height))
            }
        } else if box.containment != .none {
            preferred = emptyWidth(of: box)
        } else if let control = box.select {
            preferred = box.usesContentFieldSizing ? control.selectedLabelWidth : control.widestLabel
        } else if box.usesTextControl {
            preferred = box.usesContentFieldSizing ? box.textControlContentWidth() : box.textControlWidth
        } else if let size = box.nativeControlSize {
            preferred = size.width
        } else if let width = box.widthFromRatio(filling: 0, height: height) {
            preferred = width - box.extras.width
        } else if let size = box.naturalDimensions?.size {
            preferred = size.width
        } else if let embeddedViewportSize = box.embeddedViewportSize {
            preferred = embeddedViewportSize.width
        } else if box.isTable {
            preferred = measureTable(box, basis: avail).maximum(
                allowsPercentages: percentageColumnBarriers == 0
                    && IntrinsicSizeKeyword(box["width"]) != .maxContent
            )
        } else if box.isMultiColumn {
            preferred = measureMultiColumnWidth(of: box, width: avail, maxContent: true)
        } else if box.isGrid {
            preferred = preferredGridWidth(of: box, width: width, height: height, constraint: .maxContent)
        } else if box.isFlex {
            preferred = preferredFlexWidth(
                of: box,
                width: avail,
                percentagesAreAuto: percentagesAreAuto,
                constraint: maxContent ? .maxContent : .available
            )
        } else {
            preferred = preferredInlineWidth(
                of: box,
                width: avail,
                percentagesAreAuto: percentagesAreAuto,
                constraint: maxContent ? .maxContent : .available
            )
        }
        let outer = preferred + box.extras.width
        guard clampOwnLimits else { return outer }
        return box.clampWidth(
            outer,
            through: ratio,
            in: width,
            height: height,
            defaultMax: maxContent ? .infinity : width,
            percentagesAreAuto: percentagesAreAuto
        )
    }

    /// Fit a prepared box to its content. A fit-content maximum must measure
    /// the content independently of the preferred width it will constrain.
    func shrinkToFit(
        _ box: Box,
        width: Double,
        available: Double,
        percentagesAreAuto: Bool = false
    ) -> Double {
        if let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) { return filled }
        let maximum = intrinsicContentWidth(
            of: box,
            width: width,
            percentagesAreAuto: percentagesAreAuto,
            maxContent: true
        )
        guard available < maximum else { return maximum }
        return min(max(minimumContentWidth(of: box, width: width), available), maximum)
    }

    func minimumIntrinsicWidth(of box: Box, width: Double) -> Double {
        guard NativeStackLimit().hasSpace else { return 0 }
        prepare(box, width: width)
        if let specified = box.dimension("width", width, percentagesAreAuto: true) {
            if (box.isReplaced || box.node.tag == "img") && box["max-width"].contains("%") {
                return box.clampWidth(specified, in: 0)
            }
            return box.isTable ? max(specified, minimumTableWidth(of: box, width: width)) : specified
        }
        return minimumContentWidth(of: box, width: width)
    }

    /// Measure a prepared box's content before any specified width caps its automatic minimum.
    func minimumContentWidth(of box: Box, width: Double) -> Double {
        box.measuredIntrinsicWidth = true
        let isText = box.node.tag == "#text"
        let id = ObjectIdentifier(box)
        var key = MinimumWidthKey(box: id, width: isText ? 0 : width, height: definiteHeight.key(for: id))
        if let cached = minimumWidths[key] { return cached }
        if isText {
            var start = TextIndent.LineStart.first
            let result = minimumTextWidth(box, indent: TextIndent(box, basis: 0), start: &start)
            minimumWidths[key] = result
            return result
        }
        let isField = box.usesTextControl || box.usesNativeRange || box.select != nil
        if box.isReplaced || isField || box.nativeControlSize != nil {
            let natural = intrinsicContentWidth(
                of: box,
                width: width,
                percentagesAreAuto: true,
                maxContent: true
            )
            // CSS Sizing 3 §5.2.2: a compressible replaced element resolves a
            // percentage width or max-width against zero for its min-content
            // contribution, so `max-width: 100%` lets its container shrink. The
            // width of a field compresses too. Its `max-width` does not in other
            // engines (CSSWG issue 6348), and buttons never compress.
            if isField, box["width"].contains("%") {
                return box.clampWidth(box.dimension("width", 0) ?? natural, in: 0, defaultMax: .infinity)
            }
            if box.isReplaced, box["width"].contains("%") || box["max-width"].contains("%") {
                let compressed = box["width"].contains("%") ? box.dimension("width", 0) ?? natural : natural
                return box.clampWidth(compressed, in: 0)
            }
            return natural
        }
        let (result, usesHeight) = measuring(box) { height in
            measureMinimumContentWidth(of: box, width: width, height: height)
        }
        if usesHeight { key.height = definiteHeight.value }
        minimumWidths[key] = result
        return result
    }

    private func measureMinimumContentWidth(
        of box: Box,
        width: Double,
        height: Double?,
        clampOwnLimits: Bool = true
    ) -> Double {
        let ratio = box.preferredRatio
        if ratio != nil, box.usesPercentageHeight { definiteHeight.isUsed = true }
        var content = 0.0
        if let ratio, let own = box.dimension("height", height ?? 0, percentagesAreAuto: height == nil) {
            content = max(0, ratio.width(forHeight: own) - box.extras.width)
            if box.hasAutomaticContentWidth {
                content = max(content, minimumContent(of: box, width: width, height: height))
            }
        } else {
            content = minimumContent(of: box, width: width, height: height)
        }
        let outer = content + box.extras.width
        guard clampOwnLimits else { return outer }
        return box.clampWidth(
            outer,
            through: ratio,
            in: width,
            height: height,
            percentagesAreAuto: true
        )
    }

    /// The narrowest content box that fits the contents of a box that is not replaced.
    /// `width` and `height` are those of the containing block.
    private func minimumContent(of box: Box, width: Double, height: Double?) -> Double {
        guard box.containment == .none else { return emptyWidth(of: box) }
        let available = max(0, width - box.extras.width)
        var content = 0.0
        if box.isTable {
            content = measureTable(box, basis: available).minimum
        } else if box.isMultiColumn {
            content = measureMultiColumnWidth(of: box, width: available, maxContent: false)
        } else if box.isGrid {
            content = preferredGridWidth(of: box, width: width, height: height, constraint: .minContent)
        } else if box.isFlex {
            content = preferredFlexWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                constraint: .minContent
            )
        } else if box.textWrapModeKind == .nowrap {
            content = preferredInlineWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                constraint: .minContent
            )
        } else if let indent = TextIndent(box, basis: 0) {
            var start = TextIndent.LineStart.first
            content = minimumIndentedWidth(of: box, width: available, indent: indent, start: &start)
        } else {
            for child in box.children where !child.outOfFlow {
                let childWidth = minimumIntrinsicWidth(of: child, width: available)
                content = max(content, childWidth + child.margin.horizontal)
            }
        }
        return content
    }

    func intrinsicKeywordWidth(
        of box: Box,
        width: Double,
        available: Double,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        let rawWidth = overrides?.string(for: "width", in: box.style) ?? box["width"]
        guard let keyword = IntrinsicSizeKeyword(rawWidth) else { return nil }
        return resolveWidthKeyword(keyword, of: box, width: width, available: available, forLimit: false)
    }

    func resolveWidthKeyword(
        _ keyword: IntrinsicSizeKeyword,
        of box: Box,
        width: Double,
        available: Double,
        fittedWidth: Double? = nil,
        forLimit: Bool
    ) -> Double? {
        func unclampedMaxContent(percentagesAreAuto: Bool) -> Double {
            measuring(box) { height in
                measureContentWidth(
                    of: box,
                    width: width,
                    height: height,
                    percentagesAreAuto: percentagesAreAuto,
                    maxContent: true,
                    clampOwnLimits: false
                )
            }.width
        }
        func unclampedMinContent() -> Double {
            measuring(box) { height in
                measureMinimumContentWidth(of: box, width: width, height: height, clampOwnLimits: false)
            }.width
        }
        switch keyword {
        case .maxContent:
            if !forLimit, let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) {
                return filled
            }
            return forLimit
                ? unclampedMaxContent(percentagesAreAuto: false)
                : intrinsicContentWidth(of: box, width: width, percentagesAreAuto: false, maxContent: true)
        case .minContent:
            if !forLimit, let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) {
                return filled
            }
            return forLimit ? unclampedMinContent() : minimumContentWidth(of: box, width: width)
        case .fitContent:
            return fittedWidth
                ?? shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
        case .fitContentLimit(let argument):
            let maxWidth = unclampedMaxContent(percentagesAreAuto: true)
            let minWidth = unclampedMinContent()
            guard let raw = box.length(argument, width) else {
                return fittedWidth
                    ?? shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
            }
            let limit = box.borderBoxLength(max(0, raw), extra: box.extras.width)
            return min(maxWidth, max(minWidth, limit))
        case .stretch:
            return available
        }
    }
}
