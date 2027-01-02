import CSS
import CoreText
import DOM
import Foundation
import Graphics
import Platform

extension Node {
    /// HTML requires the literal prefix on the img itself, even when a
    /// preceding picture source supplies the selected sizes list.
    package var allowsAutoSizes: Bool {
        guard tag == "img", namespace == .html, self["loading"]?.asciiLowercased == "lazy",
            let sizes = self["sizes"]
        else { return false }
        let prefix = String(sizes.prefix(5)).asciiLowercased
        return prefix == "auto" || prefix == "auto,"
    }
}

// Preserve fractional values until a CSS length becomes a layout distance.
extension Double {
    func layoutUnit(
        _ rounding: FloatingPointRoundingRule = .towardZero,
        scale: Double = 1,
        from start: Double = 0
    ) -> Double {
        let units = 64 * scale
        func position(_ value: Double) -> Double {
            let scaled = value * units
            // At fractional scales a grid position converted to CSS pixels can
            // multiply back to just above the same unit. Keep that position.
            if rounding == .up {
                let lower = scaled.rounded(.down)
                if lower / units == value { return lower }
            }
            return scaled.rounded(rounding)
        }
        // Subtract whole units before converting the distance to CSS pixels.
        let distance = position(self) - position(start)
        return distance.isFinite ? distance / units : self - start
    }
}

struct FieldsetLegendLayout {
    /// Distance the fieldset's painted border and background top edge shifts down
    /// so the rendered legend straddles the top border midline.
    let borderTopInset: Double
    /// Horizontal span of the rendered legend border box relative to the fieldset border box.
    let notchMinX: Double
    let notchMaxX: Double
    let borderTopWidth: Double
}

extension Box {
    var used: CSSUsedBox {
        var used = CSSUsedBox()
        used.size = boxSizingKind.isBorderBox ? frame.size : contentBox(in: frame).size
        used.borderSize = frame.size
        used.margin = (margin.top, margin.right, margin.bottom, margin.left)
        used.padding = (padding.top, padding.right, padding.bottom, padding.left)
        used.gridTemplateColumns = resolvedGridColumns
        used.gridTemplateRows = resolvedGridRows
        return used
    }
}

struct Edges: Equatable {
    var top = 0.0, right = 0.0, bottom = 0.0, left = 0.0
    var horizontal: Double { left + right }
    var vertical: Double { top + bottom }
}

/// The contents a query container had at the other sizes it was measured at.
///
/// One layout can measure a container at several sizes, and each has its own styles. Keeping them lets
/// the next layout of the same document reuse the boxes instead of running the cascade again.
private struct OtherContainerContents {
    struct Size: Hashable {
        let width: Double
        let height: Double?
    }

    struct Contents {
        let children: [Box]
        let childrenBeforeFlattening: [Box]?
        let hiddenChildren: [Node]
        /// The last layout that measured the container at this size.
        let layout: UInt64
    }

    private var contents: [Size: Contents] = [:]
    private var cascade: UInt64 = 0
    private var layout: UInt64 = 0

    /// Drop contents styled by an earlier cascade, or for a size that the previous layout did not use.
    mutating func begin(layout: UInt64, cascade: UInt64) {
        guard layout != self.layout || cascade != self.cascade else { return }
        if cascade != self.cascade {
            contents.removeAll()
        } else {
            contents = contents.filter { $0.value.layout == self.layout }
        }
        self.layout = layout
        self.cascade = cascade
    }

    mutating func exchange(_ current: Contents, at size: Size, for next: Size) -> Contents? {
        contents[size] = current
        return contents.removeValue(forKey: next)
    }
}

enum UsedUserSelect {
    case none, text, all
}

final class BoxShadowCache {
    let generation: UInt64
    let value: String
    let color: Color
    let rect: CGRect
    let radii: CornerRadii
    let border: Edges
    let lengths: CSSLength
    let shadows: [BoxShadow]

    init(
        generation: UInt64,
        value: String,
        color: Color,
        rect: CGRect,
        radii: CornerRadii,
        border: Edges,
        lengths: CSSLength,
        shadows: [BoxShadow]
    ) {
        self.generation = generation
        self.value = value
        self.color = color
        self.rect = rect
        self.radii = radii
        self.border = border
        self.lengths = lengths
        self.shadows = shadows
    }
}

/// Decoration commands belong to one box and are independent from its contents.
/// Keep the cache deliberately narrow. Image, text-mask, table and native-control
/// decorations have inputs outside the box's own computed style or geometry.
private final class DecorationCacheBudget {
    private let capacity: Int
    private var reserved = 0

    init(capacity: Int) {
        self.capacity = capacity
    }

    func canReserve(_ count: Int) -> Bool {
        count >= 0 && reserved + count <= capacity
    }

    func reserve(_ count: Int) -> Bool {
        guard count >= 0, reserved + count <= capacity else { return false }
        reserved += count
        return true
    }

    func release(_ count: Int) {
        reserved = max(0, reserved - count)
    }
}

final class BoxDecorationCache {
    let generation: UInt64
    let color: Color
    let local: CGRect
    let bounds: CGRect
    let radii: CornerRadii
    let viewport: CGRect
    let scale: Double
    let lengths: CSSLength
    let border: Edges
    let padding: Edges
    let commands: [DrawCommand]
    private weak var budget: DecorationCacheBudget?
    private(set) var reservationCount = 0

    init(
        generation: UInt64,
        color: Color,
        local: CGRect,
        bounds: CGRect,
        radii: CornerRadii,
        viewport: CGRect,
        scale: Double,
        lengths: CSSLength,
        border: Edges,
        padding: Edges,
        commands: [DrawCommand]
    ) {
        self.generation = generation
        self.color = color
        self.local = local
        self.bounds = bounds
        self.radii = radii
        self.viewport = viewport
        self.scale = scale
        self.lengths = lengths
        self.border = border
        self.padding = padding
        self.commands = commands
    }

    fileprivate func reserve(in budget: DecorationCacheBudget) -> Bool {
        guard reservationCount == 0, budget.reserve(commands.count) else { return false }
        self.budget = budget
        reservationCount = commands.count
        return true
    }

    func releaseReservation() {
        budget?.release(reservationCount)
        budget = nil
        reservationCount = 0
    }

    deinit { releaseReservation() }
}

final class Box {
    let node: Node
    let isGenerated: Bool

    // A change to these properties requires rebuilding the box. Float blockification
    // can change the outer display type but preserves the inner layout mode.
    enum Positioning { case `static`, relative, absolute, fixed, sticky }
    let positioning: Positioning
    var isTopLayer: Bool {
        !isGenerated && (node.isInTopLayer || (node.isHTMLDialog && style["overlay"] == "auto"))
    }
    var backdrop: Box?
    var isFlex: Bool { displayKind.isFlex }
    var isGrid: Bool { displayKind.isGrid }
    var resolvedGridColumns: String?
    var resolvedGridRows: String?
    var gridGeometry: Engine.GridGeometry?
    private(set) lazy var hasLayoutContainment = style.hasLayoutContainment
    /// Whether a hint or containment makes this box a containing block for fixed descendants.
    private(set) lazy var fixedContainingBlockHint = style.fixedContainingBlockHint
    private(set) lazy var isLegacyFlexbox = isFlex && LegacyFlexbox(style) != nil
    var hasBorderRadius: Bool { style.hasBorderRadius }

    let pseudoElement: String?
    /// The box whose text decorations also cross this one.
    private(set) unowned var decorationParent: Box?
    var opacityEffect: (sample: OpacityEffect, release: ContinuousClock.Instant?)?
    var transformEffect:
        (
            sample: @Sendable (ContinuousClock.Instant, CGSize) -> TransformFrame,
            release: ContinuousClock.Instant?
        )?
    var cascadedStyle: ComputedStyle
    var style: ComputedStyle
    /// Original `style` values displaced by active main-thread animations, so
    /// `cascadedStyle` stays unanimated and finished animations restore cleanly.
    var animatedBaseStyle: [String: String?] = [:]
    /// Original `style` values displaced by an ancestor's active inherited
    /// main-thread animation, kept separate from this box's own `animatedBaseStyle`.
    var inheritedAnimatedBaseStyle: [String: String?] = [:]
    var unanimatedStyle: ComputedStyle {
        guard !animatedBaseStyle.isEmpty || !inheritedAnimatedBaseStyle.isEmpty else { return style }
        var base = style
        for (key, value) in inheritedAnimatedBaseStyle {
            base[key] = value
        }
        for (key, value) in animatedBaseStyle {
            base[key] = value
        }
        return base
    }
    /// The font size that the cascade gives descendants while an animation changes this one.
    var unanimatedFontSize: Double {
        guard animatedBaseStyle["font-size"] != nil || inheritedAnimatedBaseStyle["font-size"] != nil
        else { return fontSize }
        return resolvedFontSize(cascadedStyle["font-size"] ?? "", parent: nil) ?? 16
    }
    let usedUserSelect: UsedUserSelect
    var children: [Box] = []
    // Keep the inheritance path through display:contents for paint-only
    // recascades. Formatting and painting use the flattened children.
    var childrenBeforeFlattening: [Box]?
    var styleChildren: [Box] { childrenBeforeFlattening ?? children }
    var hiddenChildren: [Node] = []
    var display: String {
        didSet { _displayKind = Display(display) }
    }
    private var _displayKind: Display
    var displayKind: Display {
        get { _displayKind }
        set { display = newValue.rawKeyword }
    }
    var isListItem: Bool
    var generatedContent: [GeneratedContent.Item] = []
    var counterChanges: CounterChanges?
    /// The counters around a query container, for contents that change during layout.
    var outerCounters: CounterScopes?
    /// Set on the box of a `::marker`.
    var markerContent: MarkerContent?
    var markerImage: (image: CGImage, color: Color, shape: MarkerShape, pixels: Int, isRTL: Bool)?
    /// The box of a `::marker` or its text.
    var isMarkerPart = false
    var isOutsideMarker = false
    /// Baselines of in-flow lines below the content edge, including lines with no glyphs.
    var lineBaselines: (first: Double, last: Double)?
    var font: CTFont { fontCascade.primary }
    private(set) var fontCascade: FontCascade
    let scale: Double
    var fontMetrics: FontMetrics { fontCascade.metrics(scale: scale) }
    let rootFontSize: Double
    fileprivate let isHTMLRoot: Bool
    fileprivate weak var rootBox: Box?
    var zeroAdvance: Double { fontCascade.zeroAdvance }
    var capHeight: Double { fontCascade.capHeight }
    var xHeight: Double { fontCascade.xHeight }
    var icAdvance: Double { fontCascade.icAdvance }
    private(set) var fontSize: Double
    private var specifiedLineHeight: Double?
    var lineHeight: Double { specifiedLineHeight ?? fontMetrics.normalHeight }
    var usesNormalLineHeight: Bool { specifiedLineHeight == nil }
    private(set) var spacing: TextSpacing
    var styleGeneration: UInt64 = 0
    var inlineTextCache: InlineTextCache?
    var inlineLayoutCache: InlineLayoutCache?
    var cachedBoxShadows: BoxShadowCache?
    var cachedDecorations: BoxDecorationCache?
    var cachedFixedContainingBlock:
        (
            generation: UInt64, inline: Bool, hasTransformEffect: Bool, value: Bool
        )?
    let contentLanguage: String?
    private let cjkLanguage: String?
    /// Whether the text before this one ends inside a word.
    var continuesWord = false
    var color: Color
    private(set) var visitedInk: Color?
    var image: DecodedImage?
    /// CSS gradient string when generated `content` replaces this box with a gradient.
    var generatedGradient: String?
    /// Whether the bitmap of an `svg` element shows other images, which can still arrive.
    var dependsOnSVGImages = false
    /// Whether the bitmap of an `svg` element has lengths in units of the viewport.
    var dependsOnViewport = false
    /// Whether that bitmap shows elements of another `svg` element.
    var dependsOnOtherSVG = false
    /// The border-box height that a flex container with a definite height stretches the item to.
    var stretchedHeight: Double?
    // A flex automatic minimum can depend on image content even when
    // both of the element's dimensions are definite.
    var measuredIntrinsicWidth = false
    var select: SelectControl?
    private(set) var canvasSize: CGSize?
    let autoSizes: Bool
    var isFrameset: Bool {
        node.namespace == .html && node.tag == "frameset"
    }
    var embedsDocument: Bool {
        node.tag == "iframe" || node.tag == "frame" || node.objectRepresentation == .document
    }
    var isReplaced: Bool {
        image != nil || generatedGradient != nil || canvasSize != nil || autoSizes || node.tag == "svg"
            || node.tag == "video" || hasAudioControls || embedsDocument || reservesImage
    }
    /// An audio element is a box only for its control bar.
    var hasAudioControls: Bool { node.namespace == .html && node.tag == "audio" && node["controls"] != nil }
    /// Whether an `img` element has a size to keep free for its image. Generated content takes the
    /// place of an image that is missing.
    var reservesImage: Bool { hasImageSize && children.isEmpty && image == nil }
    private let hasImageSize: Bool
    var embeddedViewportSize: CGSize? {
        embedsDocument ? CGSize(width: 300, height: 150) : nil
    }
    private let aspectRatio: CSSAspectRatio
    var naturalDimensions: (size: CGSize, ratio: Double?)? {
        // HTML's size containment breaks the cycle between selecting the
        // resource and measuring the replaced element before it arrives.
        if autoSizes { return (CGSize(width: 300, height: 150), nil) }
        // A video is replaced even before metadata and its first frame arrive.
        // Its fallback object size reserves a stable surface for the player.
        if node.tag == "video", image == nil { return (CGSize(width: 300, height: 150), nil) }
        if hasAudioControls { return (CGSize(width: 300, height: VideoControlsGeometry.barHeight), nil) }
        if generatedGradient != nil { return (CGSize(width: 300, height: 150), nil) }
        if node.tag == "svg" {
            let natural = SVGNaturalSize(node, lengths: lengths)
            return (natural.size, natural.ratio)
        }
        guard let size = canvasSize ?? image?.naturalSize else { return reservesImage ? (.zero, nil) : nil }
        let hasRatio =
            size.width > 0 && size.height > 0 && (canvasSize != nil || image?.hasNaturalRatio == true)
        let ratio: Double? = hasRatio ? size.width / size.height : nil
        return (size, ratio)
    }

    /// Only a standalone author ratio can use the border box. Natural ratios
    /// and fallback ratios specified alongside auto use the content box.
    var preferredRatio: PreferredRatio? {
        switch aspectRatio {
        case .auto(let fallback):
            let natural = containment == .both ? nil : naturalDimensions?.ratio
            return (natural ?? fallback).map { PreferredRatio(value: $0, insets: extras) }
        case .ratio(let value):
            return PreferredRatio(value: value, insets: boxSizingKind.isBorderBox ? .zero : extras)
        }
    }

    struct PreferredRatio {
        let value: Double
        let insets: CGSize

        func width(forHeight height: Double) -> Double {
            min(Double.greatestFiniteMagnitude, max(0, height - insets.height) * value + insets.width)
        }
        func height(forWidth width: Double) -> Double {
            min(Double.greatestFiniteMagnitude, max(0, width - insets.width) / value + insets.height)
        }
    }
    var frame = CGRect.zero
    /// Nil until line layout has recorded this box's place in normal flow.
    var staticPosition: StaticPosition?
    /// CSS Position 3 §2.1. An ancestor can contain a fixed box in place of the viewport.
    var isCapturedFixed = false
    /// The scroll containers between this box and its containing block, which do not scroll it.
    var bypassedScrollers: [ScrollerReference] = []
    /// The border boxes of an inline box on its lines, without relative offsets. Only a containing
    /// block, a mask or a clip shape needs them.
    var inlineFragments: [CGRect]?
    /// The relative offset of a box that its container's lines flatten.
    var inlineOffset = CGPoint.zero
    /// The distance that a sticky box moved for the scroll positions of the last paint or measurement.
    var stickyOffset = CGPoint.zero
    /// The unshifted baselines of the first and last text, when relative offsets move any of it.
    var unshiftedBaselines: (first: Double, last: Double)?
    var tableBackgrounds: [TableBackground] = []
    var tableState: TableState?
    /// Set when every row or every column covered by a table cell has `visibility: collapse`.
    var isInCollapsedTrack = false
    /// Set when a visible spanning cell intersects a collapsed row or column and must clip.
    var clipsCollapsedSpan = false
    /// This table's or cell's share of the borders of a collapsed table.
    var collapsedBorder: Edges?
    /// Set while a table measures the row around a scroll container that fits its cell.
    var ignoresContentHeight = false
    var flowOffsetY = 0.0
    let overflow: Overflow
    var scrollbarState: ScrollbarState?
    let baseContainment: SizeContainment
    let contentVisibility: ContentVisibility
    var isAutoSkipped = false
    var overflowExtent = CGSize.zero
    /// How far lines that start at the right edge continue past the left one.
    var startOverflow = 0.0
    var scrollOffset = CGPoint.zero
    var propagatesOverflowToViewport = false
    /// Retain subpixel wheel input between events without shifting painted content.
    var wheelOffset = CGPoint.zero
    var textGeometry: TextControlGeometry?
    /// First and last baselines exported by flex and grid formatting contexts.
    var firstFlexBaseline: Double?
    var lastFlexBaseline: Double?
    var firstGridBaseline: Double?
    var lastGridBaseline: Double?
    var margin = Edges(), padding = Edges(), border = Edges()
    /// The margin edges that the parent's `margin-trim` removes from this box.
    var trimmedMargins: TrimmedEdges = []
    /// Whether this box's `margin-trim` last set `trimmedMargins` on its children.
    var trimsChildMargins = false
    var preparedState: (width: Double, scale: Double, generation: UInt64)?
    var lines: [DrawCommand] = []
    var columnRules: [ColumnRuleSegment] = []
    var framesetRules: [FramesetRuleSegment] = []
    var legendLayout: FieldsetLegendLayout?
    var columnFragments: [ColumnFragmentSlice]?
    var ellipsized: EllipsizedContent?
    /// Opaque underlines and strikethroughs, which `lines` holds among other fills.
    var textStrokes: [DrawCommand] = []
    /// Emphasis marks kept separate from `lines` so `.text` commands stay 1-to-1 with `textSources`.
    var emphasisMarks: [DrawCommand] = []
    var textSources: [TextSource] = []
    /// The visible shapes of a hidden `svg` element at a content size.
    var visibleShapes: (size: CGSize, shapes: [(node: Node, path: CGPath)])?
    var interactionFragments: [(CGRect, Node)] = []
    var decoratedInlines = Set<ObjectIdentifier>()
    /// The elements of the inline stacking contexts with a part in `lines`.
    var inlineLayers = Set<ObjectIdentifier>()
    /// Offset from the top border edge to the first baseline of this formatting context.
    var firstBaseline: Double? {
        if let firstFlexBaseline { return firstFlexBaseline }
        if let firstGridBaseline { return firstGridBaseline }
        if let textControlBaseline { return textControlBaseline }
        let top = border.top + padding.top + flowOffsetY
        if let baseline = textBaseline() { return top + baseline }
        for child in children where !child.outOfFlow {
            if let baseline = child.firstBaseline { return top + child.frame.minY + baseline }
        }
        return nil
    }
    /// Offset from the top border edge to the last baseline of this formatting context.
    var lastBaseline: Double? {
        if let lastFlexBaseline { return lastFlexBaseline }
        if let lastGridBaseline { return lastGridBaseline }
        if let textControlBaseline { return textControlBaseline }
        let top = border.top + padding.top + flowOffsetY
        if let baseline = textBaseline(last: true) { return top + baseline }
        for child in children.reversed() where !child.outOfFlow {
            if let baseline = child.lastBaseline { return top + child.frame.minY + baseline }
        }
        return nil
    }
    var viewport: CGSize
    var ancestorContainers: [ContainerSnapshot] = []
    var ancestorContainerWidth: Double?
    var ancestorContainerHeight: Double?
    var resolvedContainerSize: (width: Double, height: Double?)?
    fileprivate var otherContents = OtherContainerContents()
    var isQueryContainer: Bool {
        !isGenerated && displayKind != .none && displayKind != .contents
            && style.containerTypeKind.isQueryContainer
    }
    var isSizeContainer: Bool {
        !isGenerated && displayKind != .none && displayKind != .contents
            && style.containerTypeKind.isSizeContainer
    }
    var containerNames: [String] {
        guard let raw = style["container-name"], !raw.isEmpty, raw.asciiLowercased != "none" else {
            return []
        }
        return splitWhitespace(raw)
    }
    var childContainers: [ContainerSnapshot] {
        if isQueryContainer, let size = resolvedContainerSize {
            let snapshot = ContainerSnapshot(
                names: containerNames,
                width: size.width,
                height: size.height,
                fontSize: fontSize,
                customProperties: style.customProperties
            )
            return [snapshot] + ancestorContainers
        }
        guard !isGenerated, displayKind != .none else {
            return ancestorContainers
        }
        let names = displayKind == .contents ? [] : containerNames
        // Skip redundant unnamed snapshots when custom properties match the nearest ancestor snapshot.
        if names.isEmpty, let top = ancestorContainers.first,
            top.customProperties == style.customProperties
        {
            return ancestorContainers
        }
        let snapshot = ContainerSnapshot(
            names: names,
            width: nil,
            height: nil,
            fontSize: fontSize,
            customProperties: style.customProperties
        )
        return [snapshot] + ancestorContainers
    }
    var hasViewportTypography = false
    var outOfFlow: Bool { positioning == .absolute || positioning == .fixed || isOutsideMarker }
    var order: Int { style.orderIntValue }
    var flow: [Box] {
        children.filter {
            !$0.outOfFlow && !$0.isCollapsibleWhitespace
        }
    }
    var extras: CGSize {
        CGSize(width: padding.horizontal + border.horizontal, height: padding.vertical + border.vertical)
    }

    subscript(_ key: String) -> String { style[key] ?? "" }

    static func isVisibilityHidden(_ visibility: String?) -> Bool {
        Visibility(visibility ?? "").isHidden
    }

    var isHidden: Bool { style.visibilityKind.isHidden }

    func resolvedColor(_ property: String, fallback: Color? = nil) -> Color? {
        style.resolvedColorProperty(property, currentColor: color) ?? fallback
    }
    var lengths: CSSLength {
        let root = isHTMLRoot ? self : rootBox
        return CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance,
            capHeight: capHeight,
            xHeight: xHeight,
            icAdvance: icAdvance,
            lineHeight: lineHeight,
            rootZeroAdvance: root?.zeroAdvance,
            rootCapHeight: root?.capHeight,
            rootXHeight: root?.xHeight,
            rootIcAdvance: root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
    }

    func length(_ value: String, _ basis: Double) -> Double? {
        guard !value.isEmpty else { return nil }
        return lengths.resolve(value, basis: basis)?.layoutUnit()
    }
    func value(_ key: String, _ basis: Double, overrides: AnchorLayoutOverride? = nil) -> Double? {
        if let overrides {
            guard let raw = overrides.value(for: key, in: style), !raw.isEmpty else { return nil }
            return length(raw, basis)
        }
        return style.resolveDimension(key, using: lengths, basis: basis)?.layoutUnit()
    }

    @inline(__always)
    func value(_ prop: CSSBoxLength, _ basis: Double, overrides: AnchorLayoutOverride? = nil) -> Double? {
        if let overrides {
            guard let raw = overrides.value(for: prop.cssName, in: style), !raw.isEmpty else { return nil }
            return length(raw, basis)
        }
        return style.resolve(prop, basis: basis, lengths: { lengths })?.layoutUnit()
    }

    @inline(__always)
    func intrinsicKeyword(_ prop: CSSBoxLength, overrides: AnchorLayoutOverride? = nil)
        -> IntrinsicSizeKeyword?
    {
        if let overrides {
            return IntrinsicSizeKeyword(overrides.string(for: prop.cssName, in: style))
        }
        if let dim = style.boxDimension(prop) {
            return IntrinsicSizeKeyword(dim)
        }
        if let extra = style.boxLengthExtra(prop) {
            return IntrinsicSizeKeyword(extra)
        }
        return nil
    }

    /// Border-box limits. An indefinite containing block gives a percentage
    /// maximum no upper bound, whereas a definite zero resolves it to zero.
    func heightLimits(in height: Double?, overrides: AnchorLayoutOverride? = nil) -> ClosedRange<Double> {
        let minIsStretch: Bool
        let maxIsStretch: Bool
        if let overrides {
            minIsStretch = IntrinsicSizeKeyword(overrides.string(for: "min-height", in: style)) == .stretch
            maxIsStretch = IntrinsicSizeKeyword(overrides.string(for: "max-height", in: style)) == .stretch
        } else {
            minIsStretch =
                style.boxDimension(.minHeight) == .stretch
                || (style.boxLengthExtra(.minHeight).map { IntrinsicSizeKeyword($0) == .stretch } ?? false)
            maxIsStretch =
                style.boxDimension(.maxHeight) == .stretch
                || (style.boxLengthExtra(.maxHeight).map { IntrinsicSizeKeyword($0) == .stretch } ?? false)
        }
        let minimum =
            dimension(.minHeight, height ?? 0, percentagesAreAuto: height == nil, overrides: overrides)
            ?? (minIsStretch ? height.map { max(extras.height, $0 - margin.vertical) } : nil)
            ?? extras.height
        let maximum =
            dimension(.maxHeight, height ?? 0, percentagesAreAuto: height == nil, overrides: overrides)
            ?? (maxIsStretch ? height.map { max(extras.height, $0 - margin.vertical) } : nil)
            ?? .infinity
        return minimum...max(minimum, maximum)
    }

    /// Border-box width limits. `defaultMax` applies when `max-width` is unset
    /// or does not resolve to a definite length.
    func widthLimits(
        in width: Double,
        defaultMax: Double = .infinity,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> ClosedRange<Double> {
        let minimum = dimension(.minWidth, width, overrides: overrides) ?? 0
        let maximum =
            dimension(.maxWidth, width, percentagesAreAuto: percentagesAreAuto, overrides: overrides)
            ?? defaultMax
        return minimum...max(minimum, maximum)
    }

    func clampWidth(
        _ value: Double,
        in width: Double,
        defaultMax: Double = .infinity,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double {
        let limits = widthLimits(in: width, defaultMax: defaultMax, overrides: overrides)
        return max(limits.lowerBound, min(value, limits.upperBound))
    }

    func gap(vertical: Bool, basis: Double) -> Double {
        let prop: CSSBoxLength = vertical ? .rowGap : .columnGap
        if let dim = style.boxDimension(prop) {
            if dim == .normal { return 0 }
            if let fast = dim.resolveFast(basis: basis) { return max(0, fast.layoutUnit()) }
            return max(0, lengths.resolve(dim, basis: basis)?.layoutUnit() ?? 0)
        }
        guard style.hasNonInheritedExtras else { return 0 }
        let property = prop.cssName
        let raw = self[property].isEmpty ? self["gap"] : self[property]
        guard !raw.isEmpty, raw != "normal" else { return 0 }
        let parts = splitWhitespace(raw)
        let token = vertical ? (parts.first ?? raw) : (parts.dropFirst().first ?? parts.first ?? raw)
        return max(0, length(token, basis) ?? 0)
    }

    func borderBoxLength(_ size: Double, extra: Double) -> Double {
        max(extra, size + (boxSizingKind.isBorderBox ? 0 : extra))
    }

    func dimension(
        _ prop: CSSBoxLength,
        _ basis: Double,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        let isWidth = prop == .width || prop == .minWidth || prop == .maxWidth
        let extra = isWidth ? extras.width : extras.height
        if overrides == nil {
            if let dim = style.boxDimension(prop) {
                if percentagesAreAuto && dim.isPercentage { return nil }
                if dim.isKeywordOnly { return nil }
                let resolved = dim.resolveFast(basis: basis) ?? lengths.resolve(dim, basis: basis)
                guard let size = resolved?.layoutUnit() else { return nil }
                return borderBoxLength(size, extra: extra)
            }
            if let raw = style.boxLengthExtra(prop), !raw.isEmpty {
                if percentagesAreAuto && raw.contains("%") { return nil }
                guard let size = length(raw, basis) else { return nil }
                return borderBoxLength(size, extra: extra)
            }
            guard prop == .width || prop == .height else { return nil }
            let axis = prop.cssName
            guard let hint = node[axis],
                ["img", "table", "td", "th", "iframe", "object", "video"].contains(node.tag)
            else { return nil }
            guard
                let size = DimensionHint(html: hint)?.resolved(
                    against: basis,
                    percentagesAreAuto: percentagesAreAuto
                )
            else { return nil }
            return node.tag == "video" ? size : borderBoxLength(size, extra: extra)
        }
        return dimension(
            prop.cssName,
            basis,
            percentagesAreAuto: percentagesAreAuto,
            overrides: overrides
        )
    }

    func dimension(
        _ axis: String,
        _ basis: Double,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        if overrides == nil {
            switch axis {
            case "width": return dimension(.width, basis, percentagesAreAuto: percentagesAreAuto)
            case "height": return dimension(.height, basis, percentagesAreAuto: percentagesAreAuto)
            case "min-width": return dimension(.minWidth, basis, percentagesAreAuto: percentagesAreAuto)
            case "min-height": return dimension(.minHeight, basis, percentagesAreAuto: percentagesAreAuto)
            case "max-width": return dimension(.maxWidth, basis, percentagesAreAuto: percentagesAreAuto)
            case "max-height": return dimension(.maxHeight, basis, percentagesAreAuto: percentagesAreAuto)
            default: break
            }
        }
        let raw = overrides?.string(for: axis, in: style) ?? self[axis]
        if percentagesAreAuto && raw.contains("%") { return nil }
        let extra = axis.hasSuffix("width") ? extras.width : extras.height
        if let size = value(axis, basis, overrides: overrides) {
            return borderBoxLength(size, extra: extra)
        }
        guard raw.isEmpty, ["width", "height"].contains(axis),
            let hint = node[axis],
            ["img", "table", "td", "th", "iframe", "object", "video"].contains(node.tag)
        else { return nil }
        guard
            let size = DimensionHint(html: hint)?.resolved(
                against: basis,
                percentagesAreAuto: percentagesAreAuto
            )
        else { return nil }
        return node.tag == "video" ? size : borderBoxLength(size, extra: extra)
    }

    init(
        node: Node,
        style: ComputedStyle,
        parent: Box?,
        engine: Engine,
        isGenerated: Bool = false,
        pseudoElement: String? = nil
    ) {
        self.node = node
        self.isGenerated = isGenerated
        if isGenerated {
            usedUserSelect = .none
        } else {
            switch style.userSelectValue {
            case .some(.none): usedUserSelect = .none
            case .some(.all): usedUserSelect = .all
            case .some(.text): usedUserSelect = .text
            default: usedUserSelect = parent?.usedUserSelect ?? .text
            }
        }
        self.pseudoElement = pseudoElement
        cascadedStyle = style
        viewport = engine.viewport
        let containers = parent?.childContainers ?? []
        ancestorContainers = containers
        ancestorContainerWidth = containers.first(where: { $0.width != nil })?.width
        ancestorContainerHeight = containers.first(where: { $0.height != nil })?.height
        let (resolvedDisplay, resolvedListItem) = Self.usedDisplay(LegacyFlexbox.usedDisplay(style))
        display = resolvedDisplay
        _displayKind = Display(resolvedDisplay)
        if _displayKind == .ruby || _displayKind == .rubyText { engine.hasRuby = true }
        isListItem = resolvedListItem
        let resolvedPositioning: Positioning
        switch style.positionValue {
        case .relative: resolvedPositioning = .relative
        case .absolute:
            resolvedPositioning = .absolute
            engine.hasAbsoluteBoxes = true
        case .fixed:
            resolvedPositioning = .fixed
            engine.hasFixedBoxes = true
        case .sticky:
            resolvedPositioning = .sticky
            engine.hasStickyBoxes = true
        case .static: resolvedPositioning = .static
        }
        // CSS Position 4 §Top Layer: top-layer elements and their ::backdrop
        // pseudo-elements are out of flow against the initial containing block.
        if (!isGenerated && (node.isModalDialog || node.isPopoverOpen)) || pseudoElement == "backdrop" {
            if resolvedPositioning == .fixed || resolvedPositioning == .absolute {
                positioning = resolvedPositioning
            } else {
                positioning = .fixed
            }
            engine.hasFixedBoxes = true
            engine.hasPositionedBoxes = true
        } else {
            positioning = resolvedPositioning
            if !engine.hasPositionedBoxes, node.tag != "#text", positioning != .static || style.mayStack {
                engine.hasPositionedBoxes = true
            }
        }
        decorationParent = Self.decorationParent(
            parent,
            display: display,
            style: style,
            outOfFlow: positioning == .absolute || positioning == .fixed
        )
        if node.tag == "#text", style.textTransformKind.isCapitalize { engine.capitalizesText = true }
        let parentSize = parent?.fontSize ?? 16
        let isRoot = node.tag == "html"
        isHTMLRoot = isRoot
        let inheritedRoot = parent?.isHTMLRoot == true ? parent : parent?.rootBox
        let size: Double
        if let px = style.fontSizeDimension?.pixelValue {
            size = px
        } else {
            size =
                style.resolveFontSize(
                    using: CSSLength(
                        fontSize: parentSize,
                        viewport: engine.viewport,
                        rootFontSize: parent?.rootFontSize ?? 16,
                        zeroAdvance: parent?.zeroAdvance,
                        capHeight: parent?.capHeight,
                        xHeight: parent?.xHeight,
                        icAdvance: parent?.icAdvance,
                        lineHeight: parent?.lineHeight,
                        rootZeroAdvance: inheritedRoot?.zeroAdvance,
                        rootCapHeight: inheritedRoot?.capHeight,
                        rootXHeight: inheritedRoot?.xHeight,
                        rootIcAdvance: inheritedRoot?.icAdvance,
                        rootLineHeight: inheritedRoot?.lineHeight,
                        containerWidth: ancestorContainerWidth,
                        containerHeight: ancestorContainerHeight
                    ),
                    basis: parentSize
                ) ?? parentSize
        }
        fontSize = max(size, 0)
        rootFontSize = isRoot ? fontSize : parent?.rootFontSize ?? 16
        rootBox = isRoot ? nil : inheritedRoot
        scale = engine.scale
        let resolvedLanguage = Self.resolveContentLanguage(of: node, parent: parent)
        contentLanguage = resolvedLanguage
        let resolvedCJKLanguage = FontRequest.cjkLanguageBucket(resolvedLanguage)
        cjkLanguage = resolvedCJKLanguage
        if let parent,
            parent.animatedBaseStyle.isEmpty,
            parent.inheritedAnimatedBaseStyle.isEmpty,
            fontSize == parent.fontSize,
            resolvedCJKLanguage == parent.cjkLanguage,
            style.sharesInheritedStorage(with: parent.cascadedStyle)
        {
            fontCascade = parent.fontCascade
        } else {
            fontCascade = engine.fontCascade(
                for: style,
                size: fontSize,
                language: resolvedLanguage,
                cjkLanguage: resolvedCJKLanguage
            )
        }
        // CSS Values 4 §6.1.1: `lh` in `line-height` resolves against the parent's line-height,
        // and `rlh` on the root element uses the initial fallback rather than itself.
        let root = node.tag == "html" ? nil : rootBox
        let lineLengths = CSSLength(
            fontSize: fontSize,
            viewport: engine.viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        var computed = style
        switch style.evaluateLineHeight(using: lineLengths, basis: fontSize) {
        case .number(let factor) where factor >= 0 && (factor * fontSize).isFinite:
            // A unitless multiplier is inherited and applied to each element's own font.
            // The line box consumes the font size as a layout distance, independent of
            // CoreText's fractional point size used for shaping.
            let layoutFontSize = fontSize.layoutUnit(.toNearestOrAwayFromZero)
            // Resolve the multiplier as a single-precision percentage before
            // truncating to layout units. A repeating ratio can otherwise lose
            // one unit and move the baseline by a whole device pixel.
            let scaled = Float(factor * 100) * Float(layoutFontSize)
            let height = scaled.isFinite ? Double(scaled) / 100 : factor * layoutFontSize
            specifiedLineHeight = height.layoutUnit(scale: engine.scale)
        case .length(let pixels) where pixels >= 0:
            let height = pixels.layoutUnit(.toNearestOrAwayFromZero, scale: engine.scale)
            specifiedLineHeight = height
            computed.setLineHeightPixels(height)
        default:
            specifiedLineHeight = nil
        }
        let ownLineHeight = specifiedLineHeight ?? fontCascade.metrics(scale: scale).normalHeight
        let lengths = CSSLength(
            fontSize: fontSize,
            viewport: engine.viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: ownLineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: node.tag == "html" ? ownLineHeight : root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        // A descendant with a different font inherits the computed length.
        let letterPx: Double
        if let px = style.letterSpacingDimension?.pixelValue {
            letterPx = px
        } else if let pixels = style.resolveDimension("letter-spacing", using: lengths, basis: size) {
            computed.setLetterSpacingPixels(pixels)
            letterPx = pixels
        } else {
            letterPx = 0
        }
        let wordPx: Double
        if let px = style.wordSpacingDimension?.pixelValue {
            wordPx = px
        } else if let pixels = style.resolveDimension("word-spacing", using: lengths, basis: size) {
            computed.setWordSpacingPixels(pixels)
            wordPx = pixels
        } else {
            wordPx = 0
        }
        LegacyFlexbox(style)?.apply(to: &computed)
        if parent?.isLegacyFlexbox == true { LegacyFlexbox.applyItem(to: &computed) }
        if let indent = style["text-indent"] {
            // A descendant with a different font inherits the length it has here.
            computed["text-indent"] = lengths.computedTextIndent(indent)
        }
        if let spacing = style["border-spacing"], spacing != parent?.style["border-spacing"] {
            computed["border-spacing"] = lengths.computedLengths(spacing)
        }
        spacing = TextSpacing(letter: letterPx, word: wordPx)
        let source =
            node.tag == "img" || node.tag == "video" || node.objectRepresentation == .image
            ? engine.imageProvider?(node, engine.viewport) : nil
        // A selected source with either dimension replaces both img hints.
        // Author declarations still win independently on each axis.
        if let dimensions = source?.dimensions {
            for (axis, value) in [("width", dimensions.width), ("height", dimensions.height)]
            where computed[axis] == nil {
                switch value.flatMap(DimensionHint.init(html:)) {
                case .length(let points): computed[axis] = "\(points)px"
                case .percentage(let percent): computed[axis] = "\(percent)%"
                case nil: computed[axis] = "auto"
                }
            }
        }
        let ratioHint = node.dimensionRatio(source: source?.dimensions).map { $0.width / $0.height }
        aspectRatio =
            style["aspect-ratio"].map { CSSAspectRatio($0) ?? .auto() } ?? .auto(fallback: ratioHint)
        hasImageSize = node.tag == "img" && (aspectRatio.value != nil || node.setsSize(in: computed))
        if !computed.sharesInheritedStorage(with: style) || !computed.sharesNonInheritedStorage(with: style) {
            computed.intern(in: engine.stylePool)
        }
        self.style = computed
        overflow = Overflow(style: computed, node: node)
        baseContainment = SizeContainment(style: computed, display: display, isGenerated: isGenerated)
        contentVisibility = computed.contentVisibilityValue
        if ContentVisibility.applies(display: _displayKind, isGenerated: isGenerated)
            && contentVisibility == .auto
        {
            isAutoSkipped = engine.initialAutoSkipped(for: node)
            engine.hasAutoContentVisibility = true
        }
        color = style.colorRGBA ?? parent?.color ?? Color(0, 0, 0, 1)
        let linkHref =
            node.namespace == .svg ? node.svgReference : (node.namespace == .html ? node["href"] : nil)
        if node.tag == "a", let href = linkHref, engine.visitedLink?(href) == true,
            let value = engine.sheet.visitedTextColor(
                for: node,
                inheriting: parent?.style ?? [:],
                containers: parent?.childContainers ?? []
            ),
            var ink = parseColor(value), ink.w > 0
        {
            // History cannot change alpha, visibility, or geometric properties.
            ink.w = color.w
            visitedInk = ink
        } else if let parent, let ink = parent.visitedInk, color == parent.color {
            visitedInk = ink
        }
        autoSizes = node.allowsAutoSizes
        image = (source?.image ?? node.imageSource.flatMap { engine.images[$0] })?
            .oriented(ignoringEXIF: imageOrientationKind == .none)
        if node.tag == "canvas", node.namespace == .html, let canvas = engine.canvasProvider?(node) {
            canvasSize = canvas.size
        }
    }

    private static let xmlLangAttribute = QualifiedName(
        "lang",
        namespace: QualifiedName.xml,
        prefix: "xml"
    )

    static func resolveContentLanguage(of node: Node, parent: Box?) -> String? {
        if !node.tag.hasPrefix("#") {
            if !node.attributeList.entries.isEmpty {
                if let value = node.attributeList[xmlLangAttribute] {
                    return value.lowercased()
                }
                if node.namespace == .html, let value = node.attributeList["lang"] {
                    return value.lowercased()
                }
            }
            if let parent, node.parent === parent.node, node.flatTreeParent == nil {
                return parent.contentLanguage
            }
            let next = node.flatTreeParent ?? node.parent
            return next.flatMap(CSS.contentLanguage(of:))
        }
        if let parent, node.parent === parent.node {
            return parent.contentLanguage
        }
        var current = node.parent
        while let candidate = current, candidate.tag.hasPrefix("#") {
            current = candidate.parent
        }
        return current.flatMap(CSS.contentLanguage(of:))
    }

    static func cascade(
        style: ComputedStyle,
        size fontSize: Double,
        fonts: FontBook,
        language: String? = nil
    ) -> FontCascade {
        fonts.cascade(for: FontRequest(style: style, size: fontSize, language: language))
    }

    func refreshFonts(using fonts: FontBook, replacements: inout [ObjectIdentifier: FontCascade]) {
        let previous = ObjectIdentifier(fontCascade)
        if let replacement = replacements[previous] {
            fontCascade = replacement
        } else {
            fontCascade = Self.cascade(
                style: style,
                size: fontSize,
                fonts: fonts,
                language: contentLanguage
            )
            replacements[previous] = fontCascade
        }
        styleGeneration &+= 1
    }

    private static let typographyProperties = Set([
        "font-family", "font-size", "font-weight", "font-width", "font-style",
        "line-height", "letter-spacing", "word-spacing",
    ]).union(CSSFontProperties.details)

    static func isInheritedAnimatedProperty(_ key: String) -> Bool {
        key == "color" || key == "visibility" || key == "cursor" || key == "pointer-events"
            || typographyProperties.contains(key)
            || key.hasPrefix("text-") && !key.hasPrefix("text-decoration")
    }

    func inheritsAnimatedProperty(_ key: String, from parent: Box, sheet: StyleSheet?) -> Bool {
        if node.tag == "#text" || key == "color" && cascadedStyle.hasDependentColor { return true }
        if key == "font-size" { return cascadedStyle.followsParentFontSize }
        guard cascadedStyle[key] == parent.cascadedStyle[key] else { return false }
        guard let sheet, cascadedStyle[key] != nil else { return true }
        let source = (isGenerated || (isAnonymousBox && pseudoElement != nil)) ? (node.parent ?? node) : node
        let rules = sheet.match(source, pseudoElement: pseudoElement)
        let own = sheet.style(for: rules, inheriting: [:])
        if key == "font-weight" {
            let alt = sheet.style(for: rules, inheriting: ["font-weight": "700"])
            return own[key] != alt[key]
        }
        if key == "font-width" {
            let alt = sheet.style(for: rules, inheriting: ["font-width": "75%"])
            return own[key] != alt[key]
        }
        return own[key] == nil
    }

    /// The value of a property that `inheritsAnimatedProperty` allows.
    func inheritedValue(of key: String, from parent: Box) -> String? {
        switch key {
        case "color": return cascadedStyle.color(inheriting: parent.style[key])
        case "font-size":
            guard let size = cascadedStyle.declaredFontSize else { return parent.style[key] }
            return resolvedFontSize(size, parent: parent).map { "\(max(0, $0))px" }
                ?? cascadedStyle[key]
        default: return parent.style[key]
        }
    }

    /// Apply main-thread animated style overrides without mutating `cascadedStyle`.
    func applyAnimatedStyle(
        _ overrides: [String: String],
        parent: Box?,
        fonts: FontBook?,
        sheet: StyleSheet? = nil
    ) -> (changed: Bool, needsLayout: Bool, needsRebuild: Bool) {
        guard !overrides.isEmpty || !animatedBaseStyle.isEmpty else {
            return (false, false, false)
        }
        let wasFixedContainingBlock = establishesFixedContainingBlock
        var changedKeys = Set<String>()
        var propagateKeys = Set<String>()

        // Restore keys no longer animated by this box.
        for (key, original) in animatedBaseStyle where overrides[key] == nil {
            animatedBaseStyle.removeValue(forKey: key)
            if let parent, Self.isInheritedAnimatedProperty(key),
                parent.animatedBaseStyle[key] != nil || parent.inheritedAnimatedBaseStyle[key] != nil,
                inheritsAnimatedProperty(key, from: parent, sheet: sheet)
            {
                inheritedAnimatedBaseStyle.updateValue(original, forKey: key)
                let value = inheritedValue(of: key, from: parent)
                if style[key] != value {
                    style[key] = value
                    changedKeys.insert(key)
                }
                propagateKeys.insert(key)
            } else {
                if style[key] != original {
                    style[key] = original
                    changedKeys.insert(key)
                }
                if Self.isInheritedAnimatedProperty(key) {
                    propagateKeys.insert(key)
                }
            }
        }

        // Apply active overrides, capturing original values once.
        for (key, value) in overrides {
            let isNew = animatedBaseStyle[key] == nil
            if isNew {
                if let inheritedOriginal = inheritedAnimatedBaseStyle.removeValue(forKey: key) {
                    animatedBaseStyle.updateValue(inheritedOriginal, forKey: key)
                } else {
                    animatedBaseStyle.updateValue(style[key], forKey: key)
                }
            }
            if style[key] != value {
                style[key] = value
                changedKeys.insert(key)
            }
            if isNew || changedKeys.contains(key), Self.isInheritedAnimatedProperty(key) {
                propagateKeys.insert(key)
            }
        }

        if changedKeys.contains("display") || changedKeys.contains("position")
            || changedKeys.contains("overlay")
        {
            (display, isListItem) = Self.usedDisplay(LegacyFlexbox.usedDisplay(style))
            return (true, true, true)
        }

        let typographyChanged = !changedKeys.isDisjoint(with: Self.typographyProperties)
        if typographyChanged {
            refreshTypography(parent: parent, fonts: fonts)
        }
        if changedKeys.contains("color") {
            color = style.colorRGBA ?? parent?.color ?? Color(0, 0, 0, 1)
        }

        let descendant = propagateInheritedAnimatedStyle(
            keys: propagateKeys,
            fonts: fonts,
            sheet: sheet
        )

        let changed = !changedKeys.isEmpty || descendant.changed
        guard changed else { return (false, false, false) }
        if !changedKeys.isEmpty { styleGeneration &+= 1 }

        let fixedContainingBlockChanged =
            wasFixedContainingBlock != establishesFixedContainingBlock
            && (!children.isEmpty || !styleChildren.isEmpty)
        let needsLayout =
            isInlineContainer || typographyChanged || descendant.needsLayout || fixedContainingBlockChanged
            || changedKeys.contains { !DocumentTimeline.mainThreadPaintOnlyProperties.contains($0) }
        return (true, needsLayout, false)
    }

    /// Give contents that were built or reused during layout the values that ancestors animate.
    func propagateAnimatedStyleToContents(fonts: FontBook?, sheet: StyleSheet?) {
        var keys = Set(animatedBaseStyle.keys).union(inheritedAnimatedBaseStyle.keys)
            .filter(Self.isInheritedAnimatedProperty)
        for child in styleChildren { keys.formUnion(child.inheritedAnimatedBaseStyle.keys) }
        _ = propagateInheritedAnimatedStyle(keys: keys, fonts: fonts, sheet: sheet)
    }

    private func propagateInheritedAnimatedStyle(
        keys: Set<String>,
        fonts: FontBook?,
        sheet: StyleSheet?
    ) -> (changed: Bool, needsLayout: Bool) {
        guard !keys.isEmpty else { return (false, false) }
        var anyChanged = false
        var anyNeedsLayout = false
        for child in styleChildren {
            var childPropagate = Set<String>()
            var childChanged = Set<String>()
            for key in keys {
                guard child.animatedBaseStyle[key] == nil else { continue }
                let parentIsAnimating =
                    animatedBaseStyle[key] != nil || inheritedAnimatedBaseStyle[key] != nil
                if parentIsAnimating {
                    guard child.inheritsAnimatedProperty(key, from: self, sheet: sheet) else { continue }
                    let isNew = child.inheritedAnimatedBaseStyle[key] == nil
                    if isNew {
                        child.inheritedAnimatedBaseStyle.updateValue(child.style[key], forKey: key)
                    }
                    let value = child.inheritedValue(of: key, from: self)
                    if child.style[key] != value {
                        child.style[key] = value
                        childChanged.insert(key)
                    }
                    if isNew || childChanged.contains(key) {
                        childPropagate.insert(key)
                    }
                } else {
                    if let original = child.inheritedAnimatedBaseStyle.removeValue(forKey: key) {
                        if child.style[key] != original {
                            child.style[key] = original
                            childChanged.insert(key)
                        }
                        childPropagate.insert(key)
                    } else if child.node.tag == "#text", child.style[key] != style[key] {
                        child.style[key] = style[key]
                        childChanged.insert(key)
                    }
                }
            }
            if !childChanged.isEmpty {
                anyChanged = true
                child.styleGeneration &+= 1
                let childTypography = !childChanged.isDisjoint(with: Self.typographyProperties)
                if childTypography {
                    child.refreshTypography(parent: self, fonts: fonts)
                    anyNeedsLayout = true
                }
                if childChanged.contains("color") {
                    child.color = child.style.colorRGBA ?? color
                }
                if child.isInlineContainer || child.node.tag == "#text"
                    || childChanged.contains(where: {
                        !DocumentTimeline.mainThreadPaintOnlyProperties.contains($0)
                    })
                {
                    anyNeedsLayout = true
                }
            }
            if !childPropagate.isEmpty {
                let nested = child.propagateInheritedAnimatedStyle(
                    keys: childPropagate,
                    fonts: fonts,
                    sheet: sheet
                )
                if nested.changed { anyChanged = true }
                if nested.needsLayout { anyNeedsLayout = true }
            }
        }
        return (anyChanged, anyNeedsLayout)
    }

    private func resolvedFontSize(_ value: String, parent: Box?) -> Double? {
        let parentSize = parent?.fontSize ?? 16
        let root = parent?.node.tag == "html" ? parent : parent?.rootBox
        return CSSLength(
            fontSize: parentSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: parent?.zeroAdvance,
            capHeight: parent?.capHeight,
            xHeight: parent?.xHeight,
            icAdvance: parent?.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: root?.zeroAdvance,
            rootCapHeight: root?.capHeight,
            rootXHeight: root?.xHeight,
            rootIcAdvance: root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        .resolve(value, basis: parentSize)
    }

    private func refreshTypography(parent: Box?, fonts: FontBook?) {
        let parentSize = parent?.fontSize ?? 16
        fontSize = max(resolvedFontSize(style["font-size"] ?? "", parent: parent) ?? parentSize, 0)
        if let fonts {
            fontCascade = Self.cascade(
                style: style,
                size: fontSize,
                fonts: fonts,
                language: contentLanguage
            )
        }
        let root = node.tag == "html" ? nil : rootBox
        let lineLengths = CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        switch style.evaluateLineHeight(using: lineLengths, basis: fontSize) {
        case .number(let factor) where factor >= 0 && (factor * fontSize).isFinite:
            let layoutFontSize = fontSize.layoutUnit(.toNearestOrAwayFromZero)
            specifiedLineHeight = (factor * layoutFontSize).layoutUnit(scale: scale)
        case .length(let pixels) where pixels >= 0:
            specifiedLineHeight = pixels.layoutUnit(.toNearestOrAwayFromZero, scale: scale)
        default:
            specifiedLineHeight = nil
        }
        let lengths = self.lengths
        let letter = style.resolveDimension("letter-spacing", using: lengths, basis: fontSize) ?? 0
        let word = style.resolveDimension("word-spacing", using: lengths, basis: fontSize) ?? 0
        spacing = TextSpacing(letter: letter, word: word)
        styleGeneration &+= 1
    }
}

extension Array where Element == DrawCommand {
    func textBaseline(last: Bool = false) -> Double? {
        for index in indices {
            switch self[last ? count - index - 1 : index] {
            case .text(_, _, _, let point, _), .strokedText(_, _, _, let point, _, _): return point.y
            case .group(_, let effects, let children) where !effects.paintsOnlyShadows:
                if let baseline = children.textBaseline(last: last) { return baseline }
            default: continue
            }
        }
        return nil
    }
}

enum FontMetricsBacking {
    case system
    case fontFile(FontFile, FontFile.VariantKey)
    case localOnly
}

struct FontTextMetricsSnapshot: @unchecked Sendable {
    /// Resident-memory caps per font. Evicted or uncached entries remain valid
    /// and are re-measured from CoreText on demand.
    static let maxPlainWidths = 4096
    static let maxSpacedWidths = 1024
    static let maxKerningPairs = 1024
    static let maxPlainFallbackFonts = 1024
    static let maxSpacedFallbackFonts = 512

    var coversASCII: Bool?
    var hasSimpleASCII: Bool?
    var asciiAdvances: [Double]?
    var asciiSingleWidths: [Double]?
    var plainWidths: [String: Double] = [:]
    var spacedWidths: [Engine.SpacedTextKey: Double] = [:]
    var kerningPairs: [String: Double] = [:]
    var plainFallbackFonts: [String: [CTFont]] = [:]
    var spacedFallbackFonts: [Engine.SpacedTextKey: [CTFont]] = [:]

    mutating func merge(from incoming: Self) {
        if coversASCII == nil { coversASCII = incoming.coversASCII }
        if hasSimpleASCII == nil, let value = incoming.hasSimpleASCII {
            hasSimpleASCII = value
            asciiAdvances = incoming.asciiAdvances
        }
        if let incomingSingle = incoming.asciiSingleWidths {
            if asciiSingleWidths == nil {
                asciiSingleWidths = incomingSingle
            } else {
                for index in 32...126 where asciiSingleWidths![index].isNaN && !incomingSingle[index].isNaN {
                    asciiSingleWidths![index] = incomingSingle[index]
                }
            }
        }
        Self.mergeDictionary(&plainWidths, from: incoming.plainWidths, limit: Self.maxPlainWidths)
        Self.mergeDictionary(&spacedWidths, from: incoming.spacedWidths, limit: Self.maxSpacedWidths)
        Self.mergeDictionary(&kerningPairs, from: incoming.kerningPairs, limit: Self.maxKerningPairs)
        Self.mergeDictionary(
            &plainFallbackFonts,
            from: incoming.plainFallbackFonts,
            limit: Self.maxPlainFallbackFonts
        )
        Self.mergeDictionary(
            &spacedFallbackFonts,
            from: incoming.spacedFallbackFonts,
            limit: Self.maxSpacedFallbackFonts
        )
    }

    private static func mergeDictionary<Key: Hashable, Value>(
        _ target: inout [Key: Value],
        from source: [Key: Value],
        limit: Int
    ) {
        guard target.count < limit, !source.isEmpty else { return }
        for (key, value) in source where target[key] == nil {
            target[key] = value
            if target.count >= limit { break }
        }
    }
}

/// Thread-safe bounded LRU store for immutable CoreText font metric snapshots.
/// Entries keyed by `ObjectIdentifier(CTFont)` retain the font strongly so the
/// pointer identity cannot alias while cached.
final class FontTextMetricsLRU<Key: Hashable>: @unchecked Sendable {
    private struct Entry {
        var snapshot: FontTextMetricsSnapshot
        /// Kept strongly alive for system-font `ObjectIdentifier` keys.
        var font: CTFont?
        var stamp: UInt64
    }

    private let lock = NSLock()
    private let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var nextStamp: UInt64 = 1

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func snapshot(for key: Key) -> FontTextMetricsSnapshot? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            entry.stamp = nextStamp
            nextStamp &+= 1
            entries[key] = entry
            return entry.snapshot
        }
    }

    func merge(_ incoming: FontTextMetricsSnapshot, for key: Key, font: CTFont?) {
        lock.withLock {
            let stamp = nextStamp
            nextStamp &+= 1
            if var existing = entries[key] {
                existing.snapshot.merge(from: incoming)
                existing.stamp = stamp
                entries[key] = existing
                return
            }
            if entries.count >= capacity,
                let oldest = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key
            {
                entries.removeValue(forKey: oldest)
            }
            var bounded = FontTextMetricsSnapshot()
            bounded.merge(from: incoming)
            entries[key] = Entry(snapshot: bounded, font: font, stamp: stamp)
        }
    }

    var count: Int { lock.withLock { entries.count } }

    func removeAll() {
        lock.withLock { entries.removeAll() }
    }
}

enum FontTextMetricsStore {
    /// Resident-memory bound on distinct system fonts kept in the shared cache.
    static let maxCachedSystemFonts = 128
    static let shared = FontTextMetricsLRU<ObjectIdentifier>(capacity: maxCachedSystemFonts)
}

final class Engine {
    struct SpacedTextKey: Hashable, Sendable {
        let text: String
        let spacing: TextSpacing
    }

    final class FontTextMetrics {
        private static let shapingTableTags: Set<UInt32> = [
            0x4753_5542,  // GSUB
            0x4750_4F53,  // GPOS
            0x6B65_726E,  // kern
            0x6B65_7278,  // kerx
            0x6D6F_7278,  // morx
            0x6D6F_7274,  // mort
            0x7472_616B,  // trak
            0x6F70_6264,  // opbd
        ]

        /// Keeps the font alive for the lifetime of this cache so its
        /// `ObjectIdentifier` cannot be reused.
        let font: CTFont
        let backing: FontMetricsBacking
        let isCapitalized: Bool
        let isUnkerned: Bool
        let plainAttributes: CFDictionary?
        private var lastTrackedAttributes: (letter: Double, attributes: CFDictionary)?
        private var coversASCIICached: Bool?
        private var hasSimpleASCIICached: Bool?
        private var asciiAdvances: [Double]?
        private var asciiSingleWidths: [Double]?
        var hasUnsavedChanges = false
        var plainWidths: [String: Double] = [:]
        var spacedWidths: [SpacedTextKey: Double] = [:]
        var kerningPairs: [String: Double] = [:]
        var plainFallbackFonts: [String: [CTFont]] = [:]
        var spacedFallbackFonts: [SpacedTextKey: [CTFont]] = [:]

        init(
            font: CTFont,
            snapshot: FontTextMetricsSnapshot? = nil,
            backing: FontMetricsBacking = .localOnly
        ) {
            self.font = font
            self.backing = backing
            let synthesis = fontSynthesis(of: font)
            isCapitalized = synthesis?.capitalScale != nil
            isUnkerned = synthesis?.disablesKerning == true
            if let synthesis {
                let changesGlyphs =
                    synthesis.boldness != 0 || synthesis.slant != 0 || synthesis.fallbackSlant != 0
                    || synthesis.baselineOffset != 0
                if !changesGlyphs, synthesis.capitalScale == nil {
                    plainAttributes =
                        synthesis.disablesKerning
                        ? NSDictionary(
                            objects: [font, 0 as NSNumber],
                            forKeys: [kCTFontAttributeName as NSString, kCTKernAttributeName as NSString]
                        )
                        : NSDictionary(object: font, forKey: kCTFontAttributeName as NSString)
                } else {
                    plainAttributes = nil
                }
            } else {
                plainAttributes = NSDictionary(object: font, forKey: kCTFontAttributeName as NSString)
            }
            if let snapshot {
                coversASCIICached = snapshot.coversASCII
                hasSimpleASCIICached = snapshot.hasSimpleASCII
                asciiAdvances = snapshot.asciiAdvances
                asciiSingleWidths = snapshot.asciiSingleWidths
                plainWidths = snapshot.plainWidths
                spacedWidths = snapshot.spacedWidths
                kerningPairs = snapshot.kerningPairs
                plainFallbackFonts = snapshot.plainFallbackFonts
                spacedFallbackFonts = snapshot.spacedFallbackFonts
            }
        }

        func snapshot() -> FontTextMetricsSnapshot {
            FontTextMetricsSnapshot(
                coversASCII: coversASCIICached,
                hasSimpleASCII: hasSimpleASCIICached,
                asciiAdvances: asciiAdvances,
                asciiSingleWidths: asciiSingleWidths,
                plainWidths: plainWidths,
                spacedWidths: spacedWidths,
                kerningPairs: kerningPairs,
                plainFallbackFonts: plainFallbackFonts,
                spacedFallbackFonts: spacedFallbackFonts
            )
        }

        var coversASCII: Bool {
            if let cached = coversASCIICached { return cached }
            var chars = (32...126).map { UniChar($0) }
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            let covered = CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count)
            coversASCIICached = covered
            hasUnsavedChanges = true
            return covered
        }

        func coversASCIIByte(_ byte: UInt8) -> Bool {
            if let cached = coversASCIICached { return cached }
            var char = UniChar(byte)
            var glyph: CGGlyph = 0
            return CTFontGetGlyphsForCharacters(font, &char, &glyph, 1) && glyph != 0
        }

        /// True when printable ASCII can be measured by summing per-character
        /// glyph advances without shaping, kerning, or fallback fonts.
        var hasSimpleASCII: Bool {
            if let cached = hasSimpleASCIICached { return cached }
            guard !isCapitalized, plainAttributes != nil else {
                hasSimpleASCIICached = false
                hasUnsavedChanges = true
                return false
            }
            if let tables = CTFontCopyAvailableTables(font, []) {
                let count = CFArrayGetCount(tables)
                for index in 0..<count {
                    let raw = UInt(bitPattern: CFArrayGetValueAtIndex(tables, index))
                    let tag = UInt32(truncatingIfNeeded: raw)
                    if Self.shapingTableTags.contains(tag) {
                        hasSimpleASCIICached = false
                        hasUnsavedChanges = true
                        return false
                    }
                }
            }
            guard coversASCII else {
                hasSimpleASCIICached = false
                hasUnsavedChanges = true
                return false
            }
            var chars = (32...126).map { UniChar($0) }
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            var advances = [CGSize](repeating: .zero, count: chars.count)
            CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count)
            _ = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, chars.count)
            var table = [Double](repeating: 0, count: 128)
            for (index, code) in (32...126).enumerated() {
                table[code] = Double(advances[index].width)
            }
            asciiAdvances = table
            hasSimpleASCIICached = true
            hasUnsavedChanges = true
            return true
        }

        func simpleASCIIWidth(_ text: String) -> Double? {
            guard hasSimpleASCII, let table = asciiAdvances else { return nil }
            var total = 0.0
            for byte in text.utf8 {
                guard byte >= 32, byte <= 126 else { return nil }
                total += table[Int(byte)]
            }
            return total
        }

        func singleASCIIWidth(at byte: Int) -> Double? {
            guard let table = asciiSingleWidths else { return nil }
            let value = table[byte]
            return value.isNaN ? nil : value
        }

        func setSingleASCIIWidth(_ width: Double, at byte: Int) {
            if asciiSingleWidths == nil {
                asciiSingleWidths = [Double](repeating: .nan, count: 128)
            }
            asciiSingleWidths![byte] = width
            hasUnsavedChanges = true
        }

        func plainLine(_ text: String) -> CTLine {
            if let plainAttributes,
                let attributed = CFAttributedStringCreate(nil, text as CFString, plainAttributes)
            {
                return CTLineCreateWithAttributedString(attributed)
            }
            return CTLineCreateWithAttributedString(
                attributedText(text, font: font, spacing: TextSpacing())
            )
        }

        func trackedLine(_ text: String, letter: Double) -> CTLine {
            guard plainAttributes != nil else {
                return CTLineCreateWithAttributedString(
                    attributedText(text, font: font, spacing: TextSpacing(letter: letter))
                )
            }
            let attributes: CFDictionary
            if let cached = lastTrackedAttributes, cached.letter == letter {
                attributes = cached.attributes
            } else {
                let created: NSDictionary =
                    isUnkerned
                    ? NSDictionary(
                        objects: [font, 0 as NSNumber, letter as NSNumber],
                        forKeys: [
                            kCTFontAttributeName as NSString,
                            kCTKernAttributeName as NSString,
                            kCTTrackingAttributeName as NSString,
                        ]
                    )
                    : NSDictionary(
                        objects: [font, letter as NSNumber],
                        forKeys: [kCTFontAttributeName as NSString, kCTTrackingAttributeName as NSString]
                    )
                attributes = created
                lastTrackedAttributes = (letter, created)
            }
            if let attributed = CFAttributedStringCreate(nil, text as CFString, attributes) {
                return CTLineCreateWithAttributedString(attributed)
            }
            return CTLineCreateWithAttributedString(
                attributedText(text, font: font, spacing: TextSpacing(letter: letter))
            )
        }
    }

    var viewport: CGSize
    var scale: Double
    var scrollbarStyle: ScrollbarStyle = .overlay
    var sheet: StyleSheet
    var timeline: DocumentTimeline?
    var images: [String: DecodedImage]
    var visitedLink: ((String) -> Bool)?
    var imageProvider: LayoutEngine.ImageProvider?
    var canvasProvider: LayoutEngine.CanvasProvider?
    var videoControlsProvider: LayoutEngine.VideoControlsProvider?
    let scrollOffsets: ElementScrollOffsets
    private(set) var hasScrollContainers = false
    var hasQueryContainers = false
    var capitalizesText = false
    var hasFixedBoxes = false
    var hasAbsoluteBoxes = false
    var hasStickyBoxes = false
    var hasRuby = false
    var hasAutoContentVisibility = false
    var lastRememberedSizes: [ObjectIdentifier: CGSize] = [:]
    var autoSkippedNodes: [ObjectIdentifier: Bool] = [:]
    var lastContentVisibilityScroll = 0.0
    private(set) var sticky: StickyLayout?
    /// Set for any style that can take a box out of the normal paint order.
    var hasPositionedBoxes = false
    var hasStackingLevels: Bool { hasPositionedBoxes || timeline?.changesStacking == true }
    var positionedOrder: PositionedOrder?
    var scrollGeometry: ScrollGeometry?
    /// Bound retained paint commands across a document. Cached decoration slices have no
    /// nested command arrays, and each cache returns its reservation when replaced or released.
    private static let maximumDecorationCacheCommands = 4_096
    private static let maximumCommandsPerDecoration = 32
    private let decorationCacheBudget = DecorationCacheBudget(capacity: maximumDecorationCacheCommands)

    func cacheDecorations(
        for box: Box,
        commandCount: Int,
        make: () -> BoxDecorationCache
    ) {
        guard commandCount <= Self.maximumCommandsPerDecoration,
            decorationCacheBudget.canReserve(commandCount)
        else { return }
        let cache = make()
        guard cache.reserve(in: decorationCacheBudget) else { return }
        box.cachedDecorations = cache
    }

    func expireEffects(in root: Box) -> Bool {
        guard let timeline else { return false }
        switch timeline.expireEffects(in: root, fonts: fonts, sheet: sheet) {
        case .unchanged: return false
        case .rebuild:
            // Inline groups and layout-affecting animated styles require relayout.
            relayoutForAnimation(root)
            return true
        case .paint: break
        }
        scrollGeometry = nil
        if hasStackingLevels { positionedOrder = PositionedOrder(root: root) }
        return true
    }
    struct IntrinsicWidthKey: Hashable {
        let box: ObjectIdentifier
        let width: Double
        let percentagesAreAuto: Bool
        let maxContent: Bool
        var height: Double?
    }

    struct MinimumWidthKey: Hashable {
        let box: ObjectIdentifier
        let width: Double
        var height: Double?
    }

    var fonts: FontBook
    var requestFonts: ((Set<String>) -> Void)?
    var matched: [ObjectIdentifier: StyleSheet.MatchedRules] = [:]
    fileprivate var stylePool = StylePool()
    var fontTextMetrics: [ObjectIdentifier: FontTextMetrics] = [:]
    private var lastFontMetricsID: ObjectIdentifier?
    private var lastFontMetrics: FontTextMetrics?

    func metrics(for font: CTFont) -> FontTextMetrics {
        let id = ObjectIdentifier(font)
        if lastFontMetricsID == id, let lastFontMetrics {
            return lastFontMetrics
        }
        if let cached = fontTextMetrics[id] {
            lastFontMetricsID = id
            lastFontMetrics = cached
            return cached
        }
        let backing = fonts.metricsBacking(for: font)
        let snapshot: FontTextMetricsSnapshot?
        switch backing {
        case .system:
            snapshot = FontTextMetricsStore.shared.snapshot(for: id)
        case .fontFile(let file, let key):
            snapshot = file.cachedMetrics(for: key)
        case .localOnly:
            snapshot = nil
        }
        let created = FontTextMetrics(font: font, snapshot: snapshot, backing: backing)
        fontTextMetrics[id] = created
        lastFontMetricsID = id
        lastFontMetrics = created
        return created
    }

    func flushTextMetrics() {
        for (id, entry) in fontTextMetrics where entry.hasUnsavedChanges {
            entry.hasUnsavedChanges = false
            switch entry.backing {
            case .system:
                FontTextMetricsStore.shared.merge(entry.snapshot(), for: id, font: entry.font)
            case .fontFile(let file, let key):
                file.mergeMetrics(entry.snapshot(), for: key)
            case .localOnly:
                break
            }
        }
    }

    deinit {
        flushTextMetrics()
    }
    var lineBreakCache: [LineBreakCacheKey: (breaks: [Int], autoHyphens: [Int])] = [:]
    private var recentFontCascades:
        [(style: ComputedStyle, fontSize: Double, cjkLanguage: String?, cascade: FontCascade)] = []

    func fontCascade(
        for style: ComputedStyle,
        size fontSize: Double,
        language: String?,
        cjkLanguage: String?
    ) -> FontCascade {
        for index in recentFontCascades.indices {
            let entry = recentFontCascades[index]
            if entry.fontSize == fontSize,
                entry.cjkLanguage == cjkLanguage,
                style.sharesInheritedStorage(with: entry.style)
            {
                if index != 0 {
                    recentFontCascades.remove(at: index)
                    recentFontCascades.insert(entry, at: 0)
                }
                return entry.cascade
            }
        }
        let resolved = Box.cascade(style: style, size: fontSize, fonts: fonts, language: language)
        if recentFontCascades.count >= 16 { recentFontCascades.removeLast() }
        recentFontCascades.insert((style, fontSize, cjkLanguage, resolved), at: 0)
        return resolved
    }

    func clearTextMeasurements() {
        fontTextMetrics.removeAll(keepingCapacity: true)
        lastFontMetricsID = nil
        lastFontMetrics = nil
    }
    var columnMinimums: [ObjectIdentifier: (width: Double, height: Double)] = [:]
    var intrinsicWidths: [IntrinsicWidthKey: Double] = [:]
    var minimumWidths: [MinimumWidthKey: Double] = [:]
    private(set) var prepareGeneration: UInt64 = 0
    /// Counts the cells, flex and grid containers around the box in progress. See `TableMeasure.maximum`.
    var percentageColumnBarriers = 0
    var besideFloatsSizes: [BesideFloatsKey: CGSize] = [:]
    var definiteHeight = DefiniteHeight()
    /// Whether any `svg` box has shown elements of another one.
    var sharesSVGElements = false
    /// Counts the changes that can leave the unused contents of a query container out of date.
    private var cascadeGeneration: UInt64 = 0
    private(set) var inlineOutlines = Set<ObjectIdentifier>()
    var generatedAttributes = Set<String>()
    /// Whether a box that was built since the last full build shows a counter.
    var usesCounters = false
    weak var counterRoot: Box?
    var propagatedFirstLine: FirstLineStyle?
    private(set) var topLayerBoxes: [ObjectIdentifier: Box] = [:]

    func discardOtherContainerContents() { cascadeGeneration &+= 1 }

    func clearMatches() {
        matched.removeAll(keepingCapacity: true)
        scrollGeometry = nil
    }

    func evictMatches(for ids: Set<ObjectIdentifier>) {
        for id in ids {
            matched.removeValue(forKey: id)
        }
    }

    func originatingStyle(for node: Node, inheriting parent: ComputedStyle) -> ComputedStyle {
        let rules = matched[ObjectIdentifier(node)] ?? sheet.match(node)
        return sheet.style(for: rules, inheriting: parent)
    }

    init(
        viewport: CGSize,
        sheet: StyleSheet,
        images: [String: DecodedImage],
        fonts: FontBook,
        scale: Double = 1,
        scrollOffsets: ElementScrollOffsets = ElementScrollOffsets()
    ) {
        self.viewport = viewport
        self.scale = Self.validScale(scale)
        self.sheet = sheet
        self.images = images
        self.fonts = fonts
        self.scrollOffsets = scrollOffsets
    }

    static func validScale(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 1
    }

    func reflow(_ box: Box, parent: Box? = nil, rebuilding elements: Set<ObjectIdentifier> = []) -> Box {
        let flattened = box.childrenBeforeFlattening != nil
        if !box.isAnonymousBox,
            elements.contains(ObjectIdentifier(box.node))
                || (elements.isEmpty && (box.hasViewportTypography || flattened))
        {
            return build(box.node, parent: parent)
        }
        if parent == nil { topLayerBoxes.removeAll(keepingCapacity: true) }
        if box.dependsOnViewport, box.viewport != viewport { box.image = nil }
        box.viewport = viewport
        box.frame = .zero
        box.ellipsized = nil
        box.columnRules.removeAll(keepingCapacity: true)
        box.framesetRules.removeAll(keepingCapacity: true)
        box.columnFragments = nil
        box.legendLayout = nil
        box.lines.removeAll(keepingCapacity: true)
        box.textStrokes.removeAll(keepingCapacity: true)
        box.emphasisMarks.removeAll(keepingCapacity: true)
        box.textSources.removeAll(keepingCapacity: true)
        box.interactionFragments.removeAll(keepingCapacity: true)
        box.decoratedInlines.removeAll(keepingCapacity: true)
        box.inlineLayers.removeAll(keepingCapacity: true)
        box.unshiftedBaselines = nil
        box.lineBaselines = nil
        if box.isTopLayer && box.displayKind != .none {
            topLayerBoxes[ObjectIdentifier(box.node)] = box
            if let backdrop = box.backdrop {
                if elements.isEmpty && backdrop.hasViewportTypography {
                    box.backdrop = buildBackdrop(for: box.node, parent: box)
                } else {
                    backdrop.viewport = viewport
                    backdrop.frame = .zero
                    backdrop.preparedState = nil
                }
            }
        }
        // Text-only reflow keeps the viewport and cascade. Visit the original
        // children so even a boxless target is found with its inherited style.
        if let original = box.childrenBeforeFlattening {
            box.children = original
            box.childrenBeforeFlattening = nil
        }
        for index in box.children.indices {
            box.children[index] = reflow(
                box.children[index],
                parent: box.isAnonymousBox && box.pseudoElement == nil ? parent : box,
                rebuilding: elements
            )
        }
        if flattened {
            prepareFormattingChildren(of: box)
        } else {
            blockifyItems(of: box)
        }
        if parent == nil { resolveCounters(in: box) }
        return box
    }

    final class SiblingStyles {
        private var entries: [(rules: StyleSheet.MatchedRules, values: ComputedStyle)] = []
        private var nextOverwrite = 0

        func lookup(_ rules: StyleSheet.MatchedRules) -> ComputedStyle? {
            for entry in entries where rules.matchesSameRules(as: entry.rules) {
                return entry.values
            }
            return nil
        }

        func store(_ rules: StyleSheet.MatchedRules, values: ComputedStyle) {
            if entries.count < 4 {
                entries.append((rules, values))
            } else {
                entries[nextOverwrite] = (rules, values)
                nextOverwrite = (nextOverwrite + 1) & 3
            }
        }
    }

    func build(_ node: Node, parent: Box? = nil, siblings: SiblingStyles? = nil) -> Box {
        if parent == nil {
            inlineOutlines.removeAll(keepingCapacity: true)
            generatedAttributes.removeAll(keepingCapacity: true)
            topLayerBoxes.removeAll(keepingCapacity: true)
            hasQueryContainers = false
            usesCounters = false
            hasFixedBoxes = false
            hasAbsoluteBoxes = false
            hasStickyBoxes = false
            hasRuby = false
            hasAutoContentVisibility = false
            hasPositionedBoxes = false
        }
        defer {
            if parent == nil {
                stylePool.clear()
                recentFontCascades.removeAll(keepingCapacity: true)
            }
        }
        let cascaded = cascadedStyle(for: node, parent: parent, siblings: siblings)
        let responsiveFont = hasViewportTypography(cascaded)
        let style = resolvedFontSize(in: cascaded, parent: parent)
        let box: Box
        if style.displayKind == .none,
            let active = timeline?.displayExitStyle(
                for: node,
                base: style,
                sheet: sheet,
                parentStyle: parent?.cascadedStyle,
                viewport: viewport
            )
        {
            // Build the subtree with the visible display type and positioning.
            // Keep the actual cascade so the timeline can restore it on completion.
            box = Box(node: node, style: active, parent: parent, engine: self)
            box.cascadedStyle = style
            for name in active.changedNames(from: style) {
                box.animatedBaseStyle.updateValue(style[name], forKey: name)
            }
        } else {
            box = Box(node: node, style: style, parent: parent, engine: self)
        }
        guard NativeStackLimit().hasSpace else { return box }
        if box.isTopLayer && box.displayKind != .none {
            topLayerBoxes[ObjectIdentifier(node)] = box
            box.backdrop = buildBackdrop(for: node, parent: box)
        }
        if box.displayKind == .inline {
            let outlineStyle = box["outline-style"].lowercased()
            if !outlineStyle.isEmpty, outlineStyle != "none", outlineStyle != "hidden" {
                inlineOutlines.insert(ObjectIdentifier(node))
            }
        }
        box.hasViewportTypography = responsiveFont
        box.counterChanges = CounterChanges(style: style, isListItem: box.isListItem)
        if box.isQueryContainer {
            hasQueryContainers = true
            let est = estimateContainerSize(for: box, parent: parent)
            box.resolvedContainerSize = (
                width: est.width,
                height: box.isSizeContainer ? (est.height ?? 0) : nil
            )
        }
        buildChildren(of: box)
        if parent == nil { resolveCounters(in: box) }
        return box
    }

    static let skippedTags: Set<String> = [
        "#comment", "head", "meta", "link", "style", "script", "template", "title", "base",
    ]

    private func buildChildren(of box: Box) {
        let node = box.node
        if node.tag == "select" {
            if node.isListBox { box.children = buildRows(in: box) }
            let control = SelectControl(box, engine: self)
            box.select = control
            if !control.label.isEmpty {
                box.children = [build(Node(tag: "#text", data: control.label), parent: box)]
            }
        } else if node.isButtonInput {
            let label = node.buttonInputLabel
            if !label.isEmpty {
                box.children = [build(Node(tag: "#text", data: label), parent: box)]
            }
        } else if box.displayKind != .none, !box.isReplaced || box.reservesImage, !box.usesTextControl,
            !box.hidesElementChildren
        {
            if !box.isGenerated, !node.tag.hasPrefix("#"), !box.isReplaced,
                applyElementReplacedContent(to: box)
            {
                prepareFormattingChildren(of: box)
                return
            }
            if box.isListItem, !box.isReplaced, let marker = buildMarker(for: box) {
                box.children.append(marker)
                box.hasViewportTypography = box.hasViewportTypography || marker.hasViewportTypography
            }
            if let generated = buildGenerated("before", for: node, parent: box) {
                box.children.append(generated)
                box.hasViewportTypography = box.hasViewportTypography || generated.hasViewportTypography
            }
            if node.isHTMLDetails {
                let summary = node.disclosureSummary
                if let summary {
                    let item = build(summary, parent: box)
                    if item.displayKind == .none {
                        box.hiddenChildren.append(summary)
                    } else {
                        box.children.append(item)
                    }
                }
                if node["open"] != nil {
                    let bodyNodes = node.flatTreeChildren.filter {
                        $0 !== summary && !Self.skippedTags.contains($0.tag)
                    }
                    if let wrapper = buildDetailsContent(for: node, parent: box, children: bodyNodes) {
                        box.children.append(wrapper)
                        box.hasViewportTypography =
                            box.hasViewportTypography || wrapper.hasViewportTypography
                    }
                }
            } else {
                let contentChildren = node.flatTreeChildren
                // Siblings share the same inherited values, containers and root font.
                // Keep reuse local to this parent and this pass through its children.
                let siblings = contentChildren.count > 1 ? SiblingStyles() : nil
                for child in contentChildren where !Self.skippedTags.contains(child.tag) {
                    let item = build(child, parent: box, siblings: siblings)
                    if item.displayKind == .none {
                        box.hiddenChildren.append(child)
                    } else {
                        box.children.append(item)
                    }
                }
            }
            if let generated = buildGenerated("after", for: node, parent: box) {
                box.children.append(generated)
                box.hasViewportTypography = box.hasViewportTypography || generated.hasViewportTypography
            }
        }
        prepareFormattingChildren(of: box)
    }

    private func rebuildChildren(of box: Box) {
        box.children.removeAll(keepingCapacity: true)
        box.hiddenChildren.removeAll(keepingCapacity: true)
        box.childrenBeforeFlattening = nil
        buildChildren(of: box)
        if capitalizesText { markWordStarts(in: box) }
    }

    private func resizeContainer(_ box: Box, to size: (width: Double, height: Double?)) {
        box.otherContents.begin(layout: prepareGeneration, cascade: cascadeGeneration)
        let previous = box.resolvedContainerSize
        guard previous?.width != size.width || previous?.height != size.height else { return }
        box.resolvedContainerSize = size
        let reused = previous.flatMap {
            box.otherContents.exchange(
                .init(
                    children: box.children,
                    childrenBeforeFlattening: box.childrenBeforeFlattening,
                    hiddenChildren: box.hiddenChildren,
                    layout: prepareGeneration
                ),
                at: .init(width: $0.width, height: $0.height),
                for: .init(width: size.width, height: size.height)
            )
        }
        if let reused {
            box.children = reused.children
            box.childrenBeforeFlattening = reused.childrenBeforeFlattening
            box.hiddenChildren = reused.hiddenChildren
            if !topLayerBoxes.isEmpty {
                box.visitStyleTree { [self] in
                    if $0.isTopLayer { topLayerBoxes[ObjectIdentifier($0.node)] = $0 }
                }
            }
        } else {
            rebuildChildren(of: box)
            resolveCounters(inContainer: box)
        }
        timeline?.applyEffects(toContentsOf: box, fonts: fonts, sheet: sheet)
    }

    private func estimateContainerSize(for box: Box, parent: Box?) -> (width: Double, height: Double?) {
        let basisWidth =
            box.positioning == .fixed
            ? viewport.width
            : (parent?.ancestorContainerWidth ?? parent?.resolvedContainerSize?.width ?? viewport.width)
        let basisHeight: Double? =
            box.positioning == .fixed
            ? viewport.height
            : (parent?.resolvedContainerSize?.height ?? parent?.ancestorContainerHeight ?? viewport.height)
        prepare(box, width: basisWidth)
        let extra = box.extras
        let outerWidth: Double
        if let specified = box.dimension("width", basisWidth) {
            outerWidth = box.clampWidth(specified, in: basisWidth, defaultMax: specified)
        } else if box.positioning == .fixed || box.positioning == .absolute,
            let left = box.value("left", basisWidth), let right = box.value("right", basisWidth)
        {
            let insetWidth = max(0, basisWidth - left - right - box.margin.horizontal)
            outerWidth = box.clampWidth(insetWidth, in: basisWidth, defaultMax: insetWidth)
        } else {
            let avail = max(0, basisWidth - box.margin.horizontal)
            outerWidth = box.clampWidth(avail, in: basisWidth, defaultMax: avail)
        }
        let contentWidth = max(0, outerWidth - extra.width)
        let contentHeight: Double?
        let heightBasis = basisHeight ?? viewport.height
        if let specified = box.dimension("height", heightBasis, percentagesAreAuto: basisHeight == nil) {
            let limits = box.heightLimits(in: basisHeight)
            let clamped = max(limits.lowerBound, min(specified, limits.upperBound))
            contentHeight = max(0, clamped - extra.height)
        } else if box.positioning == .fixed || box.positioning == .absolute,
            let top = box.value("top", heightBasis), let bottom = box.value("bottom", heightBasis)
        {
            contentHeight = max(0, heightBasis - top - bottom - box.margin.vertical - extra.height)
        } else {
            contentHeight = nil
        }
        return (width: contentWidth, height: contentHeight)
    }

    // CSS Display §2.5. Generate children (including pseudo-elements)
    // with their own inherited style before removing boxless wrappers.
    private func prepareFormattingChildren(of box: Box) {
        if box.children.contains(where: { $0.displayKind == .contents }) {
            box.childrenBeforeFlattening = box.children
            box.children = box.children.flatMap { $0.displayKind == .contents ? $0.children : [$0] }
        }
        if box.displayKind != .contents { fixupTableChildren(of: box) }
        if box.isLegacyFlexbox { wrapInlineChildren(of: box) }
        if box.displayKind == .ruby, box.outOfFlow || box.floatSideKind != .none || box.isHTMLRoot {
            box.blockifyDisplay()
        }
        if hasRuby { wrapStandaloneAnnotations(of: box) }
        if box.displayKind == .blockRuby { wrapRubyContents(of: box) }
        blockifyItems(of: box)
    }

    /// CSS Display 3 §2.7. The items of a flex or grid container are block-level. The other
    /// inline-level values only differ from their block-level counterparts on a line.
    func blockifyItems(of box: Box) {
        guard box.isFlex || box.isGrid else { return }
        for item in box.children where !item.outOfFlow {
            if item.displayKind == .inline, item.node.tag != "#text", item.node.tag != "br" {
                item.displayKind = .block
            } else if item.displayKind == .ruby {
                item.blockifyDisplay()
                wrapRubyContents(of: item)
            }
        }
    }

    /// CSS Ruby 1 §2.2 wraps consecutive misparented annotations, including
    /// intervening white space. Leave the surrounding base text in normal flow.
    private func wrapStandaloneAnnotations(of box: Box) {
        func isAnnotation(_ child: Box) -> Bool {
            child.displayKind == .rubyText && !child.outOfFlow && child.floatSideKind == .none
        }
        guard !box.displayKind.isRuby, box.displayKind != .contents, box.node.tag != "rtc",
            let first = box.children.firstIndex(where: isAnnotation)
        else { return }
        var children = Array(box.children[..<first])
        var index = first
        while index < box.children.count {
            let child = box.children[index]
            guard isAnnotation(child) else {
                children.append(child)
                index += 1
                continue
            }
            var end = index + 1
            var next = end
            while next < box.children.count {
                let sibling = box.children[next]
                if isAnnotation(sibling) {
                    end = next + 1
                } else if !sibling.isWhitespaceOnlyText {
                    break
                }
                next += 1
            }
            children.append(anonymousRuby(in: box, children: Array(box.children[index..<end])))
            index = end
        }
        box.children = children
    }

    /// CSS Display 3 §2. The element keeps the outer block box and its
    /// decoration. Its contents form one anonymous inline ruby container.
    private func wrapRubyContents(of box: Box) {
        guard !box.children.isEmpty else { return }
        box.children = [anonymousRuby(in: box, children: box.children)]
    }

    private func anonymousRuby(in box: Box, children: [Box]) -> Box {
        var style = box.style.inherited
        style["display"] = "ruby"
        let node = Node(tag: "#anonymous-box")
        node.parent = box.node
        let ruby = Box(node: node, style: style, parent: box, engine: self)
        ruby.children = children
        return ruby
    }

    /// Whether a new viewport changes values that a box keeps. The cascade also computes the numbers.
    func hasViewportTypography(_ cascaded: ComputedStyle) -> Bool {
        cascaded.hasViewportTypography
    }

    private func buildDetailsContent(for node: Node, parent: Box, children: [Node]) -> Box? {
        let rules = sheet.match(node, pseudoElement: "details-content")
        let cascaded = cascadedStyle(for: node, parent: parent, rules: rules)
        let style = resolvedFontSize(in: cascaded, parent: parent)
        guard style.displayKind != .none else {
            parent.hiddenChildren.append(contentsOf: children)
            return nil
        }
        let wrapperNode = Node(tag: "#anonymous-box")
        wrapperNode.parent = node
        let wrapper = Box(
            node: wrapperNode,
            style: style,
            parent: parent,
            engine: self,
            pseudoElement: "details-content"
        )
        wrapper.hasViewportTypography = hasViewportTypography(cascaded)
        let siblings = children.count > 1 ? SiblingStyles() : nil
        for child in children {
            let item = build(child, parent: wrapper, siblings: siblings)
            if item.displayKind == .none {
                wrapper.hiddenChildren.append(child)
            } else {
                wrapper.children.append(item)
            }
        }
        prepareFormattingChildren(of: wrapper)
        return wrapper
    }

    private func buildBackdrop(for node: Node, parent: Box) -> Box? {
        let cascaded = cascadedStyle(for: node, parent: parent, pseudoElement: "backdrop")
        let style = resolvedFontSize(in: cascaded, parent: parent)
        guard style.displayKind != .none else { return nil }
        let generated = Node(tag: "#generated")
        generated.parent = node
        let box = Box(
            node: generated,
            style: style,
            parent: parent,
            engine: self,
            isGenerated: true,
            pseudoElement: "backdrop"
        )
        box.hasViewportTypography = hasViewportTypography(cascaded)
        return box
    }

    private func buildGenerated(_ pseudoElement: String, for node: Node, parent: Box) -> Box? {
        guard let rules = sheet.matchGeneratedContent(node, pseudoElement: pseudoElement) else { return nil }
        let cascaded = cascadedStyle(for: node, parent: parent, rules: rules)
        guard let content = generatedContentParsed(cascaded["content"], on: node) else {
            return nil
        }
        let style = resolvedFontSize(in: cascaded, parent: parent)
        let generated = Node(tag: "#generated")
        // The pseudo box is never inserted into `node.children`. Its private
        // parent link lets existing inline interaction lookup reach the
        // originating element without exposing generated content to DOM APIs.
        generated.parent = node
        let box = Box(
            node: generated,
            style: style,
            parent: parent,
            engine: self,
            isGenerated: true,
            pseudoElement: pseudoElement
        )
        box.hasViewportTypography = hasViewportTypography(cascaded)
        box.counterChanges = CounterChanges(style: style, isListItem: box.isListItem)
        populateGenerated(content, on: box)
        if box.isListItem, !box.isReplaced, let marker = buildMarker(for: box) {
            box.children.insert(marker, at: 0)
        }
        return box.displayKind == .none ? nil : box
    }

    func cascadedStyle(
        for node: Node,
        parent: Box?,
        pseudoElement: String? = nil,
        siblings: SiblingStyles? = nil
    ) -> ComputedStyle {
        if node.tag == "#text" {
            let inherited = parent?.unanimatedStyle ?? [:]
            let includeBlock = parent.map { $0.isFlex || $0.isGrid || $0.displayKind == .contents } ?? false
            var style = inherited.textInherited(includeBlock: includeBlock)
            style.intern(in: stylePool)
            return style
        }

        let source =
            (node.tag == "#generated" || (node.tag == "#anonymous-box" && pseudoElement != nil))
            ? node.parent ?? node : node
        if pseudoElement == "marker", let parent { return markerStyle(for: source, parent: parent) }
        let rules: StyleSheet.MatchedRules
        if let pseudoElement {
            rules = sheet.match(source, pseudoElement: pseudoElement)
        } else {
            let id = ObjectIdentifier(source)
            rules = matched[id] ?? sheet.match(source)
            matched[id] = rules
        }
        return cascadedStyle(for: source, parent: parent, rules: rules, siblings: siblings)
    }

    func cascadedStyle(
        for source: Node,
        parent: Box?,
        rules: StyleSheet.MatchedRules,
        siblings: SiblingStyles? = nil
    ) -> ComputedStyle {
        if !rules.valueAttributes.isEmpty { generatedAttributes.formUnion(rules.valueAttributes) }
        var style: ComputedStyle
        if let cached = siblings?.lookup(rules) {
            style = cached
        } else {
            style = sheet.style(
                for: rules,
                inheriting: parent?.unanimatedStyle ?? [:],
                containers: parent?.childContainers ?? [],
                rootFontSize: parent?.rootFontSize ?? 16
            )
            style.intern(in: stylePool)
            siblings?.store(rules, values: style)
        }
        // HTML presentational hints still depend on the individual element.
        if source.isListBox {
            style["overflow-x"] = "hidden"
            style["overflow-y"] = "auto"
            style.intern(in: stylePool)
        }
        return style
    }

    func resolvedFontSize(in original: ComputedStyle, parent: Box?) -> ComputedStyle {
        if let px = original.fontSizeDimension?.pixelValue, px >= 0 {
            return original
        }
        let containers = parent?.childContainers ?? []
        let parentSize = parent?.unanimatedFontSize ?? 16
        let root = parent?.node.tag == "html" ? parent : parent?.rootBox
        guard
            let pixels = original.resolveFontSize(
                using: CSSLength(
                    fontSize: parentSize,
                    viewport: viewport,
                    rootFontSize: parent?.rootFontSize ?? 16,
                    zeroAdvance: parent?.zeroAdvance,
                    capHeight: parent?.capHeight,
                    xHeight: parent?.xHeight,
                    icAdvance: parent?.icAdvance,
                    lineHeight: parent?.lineHeight,
                    rootZeroAdvance: root?.zeroAdvance,
                    rootCapHeight: root?.capHeight,
                    rootXHeight: root?.xHeight,
                    rootIcAdvance: root?.icAdvance,
                    rootLineHeight: root?.lineHeight,
                    containerWidth: containers.first(where: { $0.width != nil })?.width,
                    containerHeight: containers.first(where: { $0.height != nil })?.height
                ),
                basis: parentSize
            )
        else { return original }
        var style = original
        // Only a calculation can be negative.
        style.setFontSizePixels(max(0, pixels))
        style.intern(in: stylePool)
        return style
    }

    struct PaintStyleUpdate {
        let attributesChanged: Bool
        let changedIDs: Set<ObjectIdentifier>?
        let ancestorIDs: Set<ObjectIdentifier>?
        var effectsChanged = false
        var invalidatesScrollGeometry = false
        var invalidatedSVG = Set<ObjectIdentifier>()
        var changedBoxes: [(box: Box, parent: Box?)] = []
        var previous:
            [(
                box: Box, style: ComputedStyle, cascaded: ComputedStyle,
                animatedBase: [String: String?], inheritedAnimatedBase: [String: String?], color: Color
            )] = []

        init(
            attributesChanged: Bool = false,
            changedIDs: Set<ObjectIdentifier>? = nil,
            ancestorIDs: Set<ObjectIdentifier>? = nil
        ) {
            self.attributesChanged = attributesChanged
            self.changedIDs = changedIDs
            self.ancestorIDs = ancestorIDs
        }

        func restore() {
            for entry in previous.reversed() {
                entry.box.style = entry.style
                entry.box.cascadedStyle = entry.cascaded
                entry.box.animatedBaseStyle = entry.animatedBase
                entry.box.inheritedAnimatedBaseStyle = entry.inheritedAnimatedBase
                entry.box.color = entry.color
            }
        }
    }

    /// Re-cascades an existing tree without invoking block, flex, grid or inline
    /// layout. Every changed value must be independently paint-only.
    func updatePaintStyles(
        _ box: Box,
        parent: Box? = nil,
        parentInheritedChanged: Bool = false,
        update: inout PaintStyleUpdate
    ) -> Bool {
        if parent == nil { discardOtherContainerContents() }
        let nodeID = ObjectIdentifier(box.node)
        let isSVGInvalidated = update.invalidatedSVG.contains(nodeID)
        if isSVGInvalidated { box.discardSVGImage() }

        let shouldRecascade: Bool
        let isAncestor: Bool
        if let changedIDs = update.changedIDs, let ancestorIDs = update.ancestorIDs {
            let isGeneratedChanged =
                (box.isGenerated || box.pseudoElement != nil)
                && box.node.parent.map { changedIDs.contains(ObjectIdentifier($0)) } == true
            let isSelfChanged = changedIDs.contains(nodeID) || isGeneratedChanged
            isAncestor = ancestorIDs.contains(nodeID) || box.isAnonymousBox
            if parent != nil, !parentInheritedChanged, !isSelfChanged, !isSVGInvalidated, !isAncestor {
                return true
            }
            shouldRecascade = parentInheritedChanged || isSelfChanged
        } else {
            shouldRecascade = true
            isAncestor = true
        }

        // Foreign, table, select, details and dialog subtrees can change structure or top-layer state.
        if update.attributesChanged,
            box.node.namespace != .html || box.isTable || box.displayKind.isTablePart || box.select != nil
                || box.node.tag == "details" || box.node.isHTMLDialog
        {
            return false
        }
        if box.backdrop != nil, shouldRecascade { return false }
        if box.isAnonymousBox && box.pseudoElement == nil {
            for child in box.styleChildren
            where !updatePaintStyles(
                child,
                parent: parent,
                parentInheritedChanged: parentInheritedChanged,
                update: &update
            ) {
                return false
            }
            return true
        }

        var styleChanged = false
        if shouldRecascade {
            let cascaded = cascadedStyle(for: box.node, parent: parent, pseudoElement: box.pseudoElement)
            // Equal used font sizes can have different dependencies on the next viewport size.
            if update.attributesChanged, !box.hasViewportTypography, hasViewportTypography(cascaded) {
                return false
            }
            let updated = resolvedFontSize(in: cascaded, parent: parent)
            if box.overflow.allowsWheelX || box.overflow.allowsWheelY,
                ScrollbarParts(box: box, style: updated, sheet: sheet) != box.scrollbarState?.parts
            {
                return false
            }
            if updated != box.cascadedStyle {
                styleChanged = true
                let changed = updated.changedNames(from: box.cascadedStyle)
                guard changed.allSatisfy({ Self.paintOnlyProperties.contains($0) }) else { return false }
                // Adding or removing a filter can change the containing block.
                for name in ["filter", "backdrop-filter"] where changed.contains(name) {
                    if hasAbsoluteBoxes || update.attributesChanged { return false }
                    let previous = box.cascadedStyle[name] ?? "none"
                    if hasFixedBoxes, (previous == "none") != ((updated[name] ?? "none") == "none") {
                        return false
                    }
                }
                if update.attributesChanged, changed.contains("background-image") { return false }
                // Inline groups, fragment decorations and text visibility are baked into line commands.
                if box.isInlineContainer || box.node.tag == "#text" {
                    if changed.contains(where: {
                        ["opacity", "filter", "backdrop-filter", "mix-blend-mode", "visibility"].contains($0)
                            || $0.hasPrefix("background-")
                            || $0.hasPrefix("border-")
                    }) {
                        return false
                    }
                }
                if !update.invalidatesScrollGeometry,
                    changed.contains(where: { Self.scrollGeometryInvalidatingProperties.contains($0) })
                {
                    update.invalidatesScrollGeometry = true
                }

                if update.attributesChanged {
                    update.previous.append(
                        (
                            box, box.style, box.cascadedStyle, box.animatedBaseStyle,
                            box.inheritedAnimatedBaseStyle, box.color
                        )
                    )
                }
                box.cascadedStyle = updated
                if box.node.tag == "svg", changed.contains("visibility") { box.discardSVGImage() }
                if !changed.isDisjoint(with: ComputedStyle.stackingProperties) { hasPositionedBoxes = true }
                if updated.hasViewportNumbers { box.hasViewportTypography = true }
                box.style.fontSizeBasis = updated.fontSizeBasis
                for property in changed {
                    if box.animatedBaseStyle[property] != nil {
                        box.animatedBaseStyle.updateValue(updated[property], forKey: property)
                    } else if let parent, Box.isInheritedAnimatedProperty(property),
                        parent.animatedBaseStyle[property] != nil
                            || parent.inheritedAnimatedBaseStyle[property] != nil,
                        box.inheritsAnimatedProperty(property, from: parent, sheet: sheet)
                    {
                        box.inheritedAnimatedBaseStyle.updateValue(updated[property], forKey: property)
                        box.style[property] = box.inheritedValue(of: property, from: parent)
                    } else {
                        box.inheritedAnimatedBaseStyle.removeValue(forKey: property)
                        box.style[property] = updated[property]
                    }
                }
                box.color = box.style.colorRGBA ?? parent?.color ?? Color(0, 0, 0, 1)
                box.styleGeneration &+= 1
                if box.isGenerated || box.pseudoElement != nil || box.node.isElement {
                    update.changedBoxes.append((box, parent))
                }
            } else if box.node.showsTextPlaceholder {
                // A selector can change the placeholder without changing the input's style.
                update.changedBoxes.append((box, parent))
            } else if box.isGenerated || box.pseudoElement != nil || box.node.isElement,
                let animName = box.cascadedStyle["animation-name"],
                !animName.isEmpty, animName.lowercased() != "none"
            {
                // Declaration `!important` priority or inherited keyframe values can change
                // a running CSS animation even when the cascaded values are unchanged.
                update.changedBoxes.append((box, parent))
            }
        }

        if let changedIDs = update.changedIDs, !shouldRecascade {
            for child in box.hiddenChildren where changedIDs.contains(ObjectIdentifier(child)) {
                if cascadedStyle(for: child, parent: box).displayKind != .none { return false }
            }
        } else {
            for child in box.hiddenChildren
            where cascadedStyle(for: child, parent: box).displayKind != .none {
                return false
            }
        }

        if shouldRecascade, !box.node.tag.hasPrefix("#"), !box.isReplaced || !box.generatedContent.isEmpty,
            box.select == nil, !box.usesTextControl, !box.hidesElementChildren, !generatedContentMatches(box)
        {
            return false
        }

        if styleChanged || isAncestor {
            for child in box.styleChildren
            where !updatePaintStyles(
                child,
                parent: box,
                parentInheritedChanged: styleChanged,
                update: &update
            ) {
                return false
            }
        }

        // Opacity and filter can change stacking contexts without reflow.
        if parent == nil {
            if let timeline {
                switch timeline.updateChanged(
                    update.changedBoxes,
                    sheet: sheet,
                    viewport: viewport,
                    fonts: fonts
                ) {
                case .rebuild: return false
                case .paint: update.effectsChanged = true
                case .unchanged: break
                }
            }
            if hasStackingLevels
                && (update.invalidatesScrollGeometry || update.effectsChanged || update.changedIDs == nil)
            {
                positionedOrder = PositionedOrder(root: box)
            }
        }
        return true
    }

    func generatedContentMatches(_ box: Box) -> Bool {
        if box.isListItem, !markerMatches(box) { return false }
        let children = box.styleChildren.dropFirst(box.markerBox == nil ? 0 : 1)
        for (pseudo, child) in [("before", children.first), ("after", children.last)] {
            let existing = child.flatMap { $0.pseudoElement == pseudo ? $0.generatedContent : nil }
            guard let rules = sheet.matchGeneratedContent(box.node, pseudoElement: pseudo) else {
                if existing != nil { return false }
                continue
            }
            let style = sheet.style(
                for: rules,
                inheriting: box.style,
                containers: box.childContainers,
                rootFontSize: box.rootFontSize
            )
            let expected =
                style.displayKind == .none
                ? nil : generatedContent(style["content"], on: box.node)
            if existing != expected { return false }
        }
        return true
    }

    static let textInheritedProperties =
        [
            "font-family", "font-size", "font-weight", "font-width", "font-style", "color", "letter-spacing",
            "word-spacing", "line-height", "white-space-collapse", "text-wrap-mode", "text-wrap-style",
            "text-transform", "text-shadow",
            "text-emphasis-style", "text-emphasis-color", "text-emphasis-position", "text-emphasis-skip",
            "-webkit-text-fill-color", "-webkit-text-stroke-width", "-webkit-text-stroke-color",
            "paint-order",
            "overflow-wrap", "word-break", "line-break", "hyphens",
            "hyphenate-character", "hyphenate-limit-chars",
            "cursor", "pointer-events", "visibility", "tab-size",
        ] + CSSFontProperties.details

    private static let blockInheritedProperties = [
        "text-align", "text-align-last", "text-justify", "text-indent", "direction",
    ]

    static let paintOnlyProperties: Set<String> = [
        "accent-color", "backdrop-filter", "background-attachment", "background-blend-mode",
        "background-clip",
        "background-color", "background-image", "background-origin", "background-position",
        "background-position-x", "background-position-y",
        "-webkit-mask-position-x", "-webkit-mask-position-y",
        "background-repeat", "background-size", "border-bottom-color", "border-left-color",
        "border-right-color", "border-top-color", "box-shadow", "caret-color", "cursor", "filter",
        "mix-blend-mode", "opacity", "pointer-events", "visibility",
    ]

    static let scrollGeometryInvalidatingProperties: Set<String> = [
        "visibility", "cursor", "pointer-events", "outline-style", "box-shadow",
        "opacity", "filter", "backdrop-filter", "clip-path", "transform", "mix-blend-mode",
    ]

    func prepare(_ box: Box, width: Double, overrides: AnchorLayoutOverride? = nil) {
        if overrides == nil,
            let prepared = box.preparedState,
            prepared.generation == prepareGeneration,
            prepared.width == width,
            prepared.scale == scale
        {
            return
        }
        if box.overflow.allowsWheelX || box.overflow.allowsWheelY,
            sheet.hasPseudoElementRules("-webkit-scrollbar") || box.scrollbarState?.parts != nil
        {
            let parts = ScrollbarParts(box: box, style: box.style, sheet: sheet)
            if parts != nil && box.scrollbarState == nil { box.scrollbarState = ScrollbarState() }
            box.scrollbarState?.parts = parts
        }
        if overrides == nil && !box.style.hasDeclaredMargin {
            box.margin = Edges()
        } else {
            let marginFallback =
                (overrides != nil || box.style.hasNonInheritedExtras)
                ? (box.value("margin", width, overrides: overrides) ?? 0) : 0
            box.margin = Edges(
                top: box.value(.marginTop, width, overrides: overrides) ?? marginFallback,
                right: box.value(.marginRight, width, overrides: overrides) ?? marginFallback,
                bottom: box.value(.marginBottom, width, overrides: overrides) ?? marginFallback,
                left: box.value(.marginLeft, width, overrides: overrides) ?? marginFallback
            )
            box.margin = box.trimmingMargins(box.margin)
        }
        if !box.style.hasPhysicalBorder {
            box.border = Edges()
        } else {
            box.border = Edges(
                top: box.borderWidth(side: 0, scale: scale),
                right: box.borderWidth(side: 1, scale: scale),
                bottom: box.borderWidth(side: 2, scale: scale),
                left: box.borderWidth(side: 3, scale: scale)
            )
        }
        if box.isTable { tableState(of: box) }
        if let shared = box.collapsedBorder { box.border = shared }
        if box.hasCollapsedBorders || !box.style.hasDeclaredPadding {
            box.padding = Edges()
        } else {
            let paddingFallback = box.style.hasNonInheritedExtras ? (box.value("padding", width) ?? 0) : 0
            // Only a calculation can be negative. CSS Values 4 §10.12 clamps it.
            box.padding = Edges(
                top: max(0, box.value(.paddingTop, width) ?? paddingFallback),
                right: max(0, box.value(.paddingRight, width) ?? paddingFallback),
                bottom: max(0, box.value(.paddingBottom, width) ?? paddingFallback),
                left: max(0, box.value(.paddingLeft, width) ?? paddingFallback)
            )
        }
        box.select?.addInsets(to: &box.padding)
        if overrides != nil {
            box.preparedState = nil
        } else {
            box.preparedState = (width: width, scale: scale, generation: prepareGeneration)
        }
    }

    func layoutDocument(_ root: Box) {
        scrollGeometry = nil
        discardOtherContainerContents()
        timeline?.update(root, sheet: sheet, viewport: viewport, fonts: fonts)
        relayoutForAnimation(root)
        if hasAutoContentVisibility {
            _ = updateContentVisibility(
                for: root,
                scroll: lastContentVisibilityScroll,
                canvasHeight: nil,
                selection: nil
            )
        }
    }

    /// A block with definite insets needs no static position from line layout.
    /// Only reuse the surrounding flow when neither placement nor removal can
    /// change a sibling's layout or the overflow propagated to the parent.
    func layoutIsolatedAbsolute(_ box: Box, in parent: Box, root: Box, inserting: Bool) -> Bool {
        guard !usesCounters, !capitalizesText, !hasQueryContainers, !hasAutoContentVisibility,
            !hasStickyBoxes, !hasFixedBoxes, !hasScrollContainers, topLayerBoxes.isEmpty,
            !parent.establishesFormattingContext, !parent.writingModeKind.isVertical,
            parent.children.allSatisfy({
                $0 === box || $0.displayKind == .block || $0.isCollapsibleWhitespace
            }),
            box.positioning == .absolute, box.displayKind == .block, !box.isTopLayer, !box.isReplaced,
            !box.isHTMLRoot, box.node.tag != "body",
            box.value("left", viewport.width) != nil, box.value("top", viewport.height) != nil,
            box.dimension("width", viewport.width) != nil
        else { return false }

        // Retain the normal containing-block walk, but never position an
        // already laid-out sibling or leave an anchor consumer stale.
        var pending = [root]
        while let current = pending.popLast() {
            if current !== box && current.outOfFlow { return false }
            if !current.children.isEmpty { pending.append(contentsOf: current.children) }
        }

        if inserting {
            defer { clearLayoutMeasurements() }
            positionOutOfFlowBoxes(in: root)
            guard !hasScrollContainers else { return false }
            box.resolveOverflow(offsets: scrollOffsets)
        }
        let bounds = CGRect(origin: .zero, size: parent.contentBox(in: parent.frame).size)
        guard box.overflowExtent == .zero, box.startOverflow == 0, bounds.contains(box.frame) else {
            return false
        }

        if let timeline {
            let isolated = timeline.updateIsolatedDisplay(
                box,
                parent: parent,
                inserting: inserting,
                sheet: sheet,
                viewport: viewport,
                fonts: fonts
            )
            let result = isolated ?? timeline.update(root, sheet: sheet, viewport: viewport, fonts: fonts)
            guard result != .rebuild else { return false }
            if isolated == nil {
                timeline.updateReferenceBoxes(root)
            } else if inserting {
                timeline.updateReferenceBoxes(box)
            }
        }
        scrollGeometry = nil
        positionedOrder = hasStackingLevels ? PositionedOrder(root: root) : nil
        if inserting { recordLastRememberedSizes(in: box) }
        requestPendingFonts()
        return true
    }

    private func clearLayoutMeasurements() {
        columnMinimums.removeAll(keepingCapacity: true)
        intrinsicWidths.removeAll(keepingCapacity: true)
        minimumWidths.removeAll(keepingCapacity: true)
        besideFloatsSizes.removeAll(keepingCapacity: true)
        definiteHeight.dependents.removeAll(keepingCapacity: true)
    }

    @discardableResult
    func relayoutForAnimation(
        _ root: Box,
        retaining positioned: Set<ObjectIdentifier> = [],
        validatingRetainedLayout: (() -> Bool)? = nil
    ) -> Bool {
        scrollGeometry = nil
        sticky?.reset()
        hasScrollContainers = false
        prepareGeneration &+= 1
        recentFontCascades.removeAll(keepingCapacity: true)
        clearLayoutMeasurements()
        if capitalizesText { markWordStarts(in: root) }
        root.propagateOverflowToViewport(offsets: scrollOffsets)
        layout(root, width: viewport.width, height: viewport.height)
        guard validatingRetainedLayout?() != false else { return false }
        if hasAbsoluteBoxes || hasFixedBoxes {
            positionOutOfFlowBoxes(in: root, retaining: positioned)
        }
        positionedOrder = hasStackingLevels ? PositionedOrder(root: root) : nil
        clearLayoutMeasurements()
        // Flex and grid can measure an item several times. Clamp positions only
        // against the final geometry, never against a speculative measurement.
        root.resolveOverflow(offsets: scrollOffsets)
        if scrollOffsets.viewportLeft != 0 {
            scrollOffsets.viewportLeft = root.clampedViewportLeft(
                scrollOffsets.viewportLeft,
                viewport: viewport
            )
        }
        recordLastRememberedSizes(in: root)
        sticky = hasStickyBoxes ? StickyLayout(in: root, viewport: viewport) : nil
        timeline?.updateReferenceBoxes(root)
        requestPendingFonts()
        flushTextMetrics()
        return true
    }

    /// Lay out the in-flow tree while retaining absolute siblings whose
    /// containing block is unchanged. The caller has already rejected every
    /// source of static positioning, scrolling and anchor dependency.
    func relayoutRetainedStyleSubtrees(
        _ root: Box,
        parent: Box,
        retaining: [Box]
    ) -> Bool {
        let previousContainingSize = parent.containingPaddingBox(in: parent.frame).size
        discardOtherContainerContents()
        if case .rebuild? = timeline?.update(root, sheet: sheet, viewport: viewport, fonts: fonts) {
            return false
        }
        return relayoutForAnimation(
            root,
            retaining: Set(retaining.map(ObjectIdentifier.init))
        ) { [self] in
            !hasScrollContainers
                && parent.containingPaddingBox(in: parent.frame).size == previousContainingSize
        }
    }

    func requestPendingFonts() {
        guard !fonts.demand.sources.isEmpty else { return }
        requestFonts?(fonts.demand.sources)
        fonts.demand.sources.removeAll(keepingCapacity: true)
    }

    func layout(
        _ box: Box,
        width: Double,
        height: Double? = nil,
        stretch: (width: Bool, height: Bool) = (false, false),
        fitContentWidth: Bool = false,
        forcedWidth: Double? = nil,
        forcedHeight: Double? = nil,
        forcedHeightIsDefinite: Bool = true,
        ignoreSpecifiedHeight: Bool = false,
        availableWidth: Double? = nil,
        parent: BlockParent? = nil,
        overrides: AnchorLayoutOverride? = nil
    ) {
        guard NativeStackLimit().hasSpace else { return }
        let outerHeight = definiteHeight.value
        defer { definiteHeight.value = outerHeight }
        definiteHeight.value = height
        prepare(box, width: width, overrides: overrides)
        func clearFragments() {
            box.overflowExtent = .zero
            box.startOverflow = 0
            box.flowOffsetY = 0
            box.ellipsized = nil
            box.columnRules.removeAll(keepingCapacity: true)
            box.framesetRules.removeAll(keepingCapacity: true)
            box.columnFragments = nil
            box.legendLayout = nil
            box.lineBaselines = nil
            box.lines.removeAll(keepingCapacity: true)
            box.textStrokes.removeAll(keepingCapacity: true)
            box.emphasisMarks.removeAll(keepingCapacity: true)
            box.textSources.removeAll(keepingCapacity: true)
            box.interactionFragments.removeAll(keepingCapacity: true)
            box.decoratedInlines.removeAll(keepingCapacity: true)
            box.inlineLayers.removeAll(keepingCapacity: true)
            box.unshiftedBaselines = nil
        }
        clearFragments()
        func prop(_ key: String) -> String {
            overrides?.string(for: key, in: box.style) ?? box[key]
        }
        let extra = box.extras
        let available = availableWidth ?? max(0, width - box.margin.horizontal)
        let preferred = intrinsicKeywordWidth(
            of: box,
            width: width,
            available: available,
            overrides: overrides
        )
        let ratio = box.preferredRatio
        // Stretch fills the margin box when no preferred size resolves. Keep
        // the full containing block for percentages and apply min/max below.
        let stretchHeight = stretch.height ? height.map { max(0, $0 - box.margin.vertical) } : nil
        // The row reads a cell's own height, and it never limits the content (CSS 2.2 §17.5.3).
        let isCell = box.isTableCell
        let heightKeyword = box.intrinsicKeyword(.height, overrides: overrides)
        let ownHeight: Double? =
            if isCell || ignoreSpecifiedHeight {
                nil
            } else if box.ignoresContentHeight {
                extra.height
            } else if let dim = box.dimension(
                .height,
                height ?? 0,
                percentagesAreAuto: height == nil,
                overrides: overrides
            ) {
                dim
            } else if heightKeyword == .stretch {
                height.map { max(extra.height, $0 - box.margin.vertical) }
            } else {
                nil
            }
        let specifiedHeight = forcedHeight ?? ownHeight ?? stretchHeight
        let definiteWidth =
            forcedWidth
            ?? box.dimension(.width, width, overrides: overrides)
            ?? (stretch.width ? available : nil)
        let specifiedWidth = forcedWidth ?? preferred ?? definiteWidth
        var transferredWidth: Double?
        if specifiedWidth == nil, let specifiedHeight, let ratio {
            transferredWidth = self.width(
                of: box,
                through: ratio,
                height: specifiedHeight,
                in: width,
                overrides: overrides
            )
        }
        lazy var fittedWidth = shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
        var outer: Double
        if let resolved = specifiedWidth ?? transferredWidth {
            outer = resolved
        } else if box.isTable {
            outer = fittedTableWidth(of: box, available: available)
        } else if let filled = box.widthFromRatio(filling: available, height: height, overrides: overrides) {
            outer = filled
        } else if fitContentWidth {
            outer = fittedWidth
        } else if box.displayKind.isInlinePrefixed || box.isReplaced
            || box.select != nil || box.node.tag == "img" || box.nativeControlSize != nil
            || box.usesTextControl
        {
            // CSS 2 §10.3.2. A replaced element keeps its natural width in a narrower container.
            let useIntrinsicWidth =
                box.isReplaced || box.nativeControlSize != nil || box.usesTextControl
            outer = intrinsic(box, width: available, maxContent: useIntrinsicWidth)
        } else {
            outer = available
        }
        if forcedWidth == nil {
            let keywordMax = box.intrinsicKeyword(.maxWidth, overrides: overrides).flatMap {
                resolveWidthKeyword(
                    $0,
                    of: box,
                    width: width,
                    available: available,
                    fittedWidth: fittedWidth,
                    forLimit: true
                )
            }
            let keywordMin = box.intrinsicKeyword(.minWidth, overrides: overrides).flatMap {
                resolveWidthKeyword(
                    $0,
                    of: box,
                    width: width,
                    available: available,
                    fittedWidth: fittedWidth,
                    forLimit: true
                )
            }
            outer = box.clampWidth(
                outer,
                through: definiteWidth == nil ? ratio : nil,
                in: width,
                height: height,
                defaultMax: keywordMax ?? .infinity,
                overrides: overrides
            )
            if let keywordMin { outer = max(outer, keywordMin) }
        }
        if box.isTable { outer = max(outer, minimumTableWidth(of: box, width: available)) }
        let inner = max(0, outer - extra.width)
        if parent != nil {
            // CSS 2 §10.3.3: resolve auto margins before positioning descendants.
            let leftAuto = overrides == nil ? box.style.isAutoMarginLeft : prop("margin-left") == "auto"
            let rightAuto = overrides == nil ? box.style.isAutoMarginRight : prop("margin-right") == "auto"
            if leftAuto || rightAuto {
                let remaining = max(0, available - inner - extra.width)
                if leftAuto {
                    box.margin.left = rightAuto ? (remaining / 2).layoutUnit() : remaining
                    box.preparedState = nil
                }
                if rightAuto {
                    box.margin.right = remaining - (leftAuto ? box.margin.left : 0)
                    box.preparedState = nil
                }
            }
        }
        let limits =
            forcedHeight.map { max(extra.height, $0)...max(extra.height, $0) }
            ?? (isCell ? extra.height ... .infinity : box.heightLimits(in: height, overrides: overrides))
        let minimumHeight = limits.lowerBound - extra.height
        let maximumHeight = limits.upperBound - extra.height
        let fixed =
            specifiedHeight
            ?? (heightKeyword == nil || heightKeyword == .stretch ? ratio?.height(forWidth: outer) : nil)
        let innerHeight =
            forcedHeightIsDefinite
            ? fixed.map { max(minimumHeight, min($0 - extra.height, maximumHeight)) } : nil
        let empty = box.containment == .both ? emptyHeight(of: box) : nil
        // A scrollbar can cause overflow on the other axis. Add each newly
        // required gutter before sizing descendants, only in this context.
        let bar = box.scrollbarState
        var gutters = Edges()
        if let bar, bar.parts != nil {
            if let prior = bar.measurement, prior.generation == prepareGeneration,
                prior.width == inner, prior.height == innerHeight
            {
                gutters = bar.layoutGutters
            } else {
                gutters = Scrollbar.reservedGutters(
                    for: box,
                    style: scrollbarStyle,
                    overflowsX: false,
                    overflowsY: false
                )
                bar.measurement = (prepareGeneration, inner, innerHeight)
            }
        }
        while true {
            let w = max(0, inner - gutters.horizontal)
            let barHeight = min(gutters.vertical, innerHeight ?? maximumHeight)
            let h = innerHeight.map { $0 - barHeight }
            let minimum = max(0, minimumHeight - barHeight)
            let maximum = maximumHeight - barHeight
            if box.isQueryContainer {
                let actualHeight = empty.map { h ?? max(minimum, min($0, maximum)) }
                resizeContainer(box, to: (width: w, height: actualHeight))
            }
            if box.isPercentageColumnBarrier { percentageColumnBarriers += 1 }
            defer { if box.isPercentageColumnBarrier { percentageColumnBarriers -= 1 } }
            let flowButton = box.isFlowButton
            // CSS 2 §10.1 & §10.5: the root element's containing block is the
            // initial containing block, whose dimensions match the viewport.
            let childHeight = box.node.tag == "#document" ? height : h
            definiteHeight.value = box.isGrid || box.isTable ? nil : childHeight
            var natural = 0.0
            if box.skipsContents {
                natural = empty ?? 0
            } else if box.node.tag == "#text" {
                var lines: InlineLines?
                natural = inline([.box(box, nil)], in: box, y: 0, width: w, lines: &lines)
            } else if box.isReplaced {
                natural = h ?? box.embeddedViewportSize?.height ?? box.naturalDimensions?.size.height ?? 0
            } else if let size = box.nativeControlSize {
                natural = size.height
            } else if box.usesTextControl {
                natural =
                    box.usesContentFieldSizing
                    ? box.textControlContentHeight(width: w) : box.textControlHeight
            } else if box.select != nil, box.node.isListBox {
                natural = box.layoutListBox(width: w)
            } else if box.isGrid {
                natural = grid(box, width: w, height: h, heightLimits: minimum...maximum)
            } else if box.isFlex {
                natural = flex(box, width: w, height: h, heightLimits: minimum...maximum)
            } else if box.isTable {
                natural = table(
                    box,
                    width: w,
                    height: h,
                    heightLimits: minimum...maximum,
                    heightCoversCaptions: forcedHeight != nil || ownHeight == nil && stretchHeight != nil
                )
            } else if box.isFrameset {
                natural = frameset(box, width: w, height: h)
            } else if box.isMultiColumn {
                natural = multiColumn(box, width: w, height: h)
            } else {
                natural = blockWithFloats(
                    box,
                    width: w,
                    height: childHeight,
                    parent: flowButton ? nil : parent
                )
                if box.select != nil || box.node.isButtonInput, box.children.isEmpty {
                    natural = box.lineHeight
                }
            }
            let contentHeight = empty ?? natural
            let minHeightKeyword = box.intrinsicKeyword(.minHeight, overrides: overrides)
            let maxHeightKeyword = box.intrinsicKeyword(.maxHeight, overrides: overrides)
            let keywordMinHeight = minHeightKeyword.flatMap { $0 == .stretch ? nil : natural }
            let keywordMaxHeight = maxHeightKeyword.flatMap { $0 == .stretch ? nil : natural }
            let effectiveMinimum = max(minimum, keywordMinHeight ?? 0)
            let effectiveMaximum = min(maximum, keywordMaxHeight ?? .infinity)
            var used = h ?? contentHeight
            if specifiedHeight == nil, ratio != nil, !box.isReplaced,
                !box.overflow.scrollable,
                overrides == nil
                    ? (box.style.boxDimension(.minHeight) == nil
                        || box.style.boxDimension(.minHeight) == .auto)
                        && box.style.boxLengthExtra(.minHeight) == nil
                    : (prop("min-height").isEmpty || prop("min-height") == "auto")
            {
                used = max(used, contentHeight)
            }
            used =
                box.isTable
                ? natural : max(effectiveMinimum, min(used, max(effectiveMinimum, effectiveMaximum)))
            let tableWidth = box.isTable ? (box.tableState?.layout?.width ?? w) : inner
            box.frame.size = CGSize(
                width: tableWidth + extra.width,
                height: used + extra.height + barHeight
            )
            if isCell {
                // A cell reports its free space here until the table aligns its content.
                box.flowOffsetY = max(0, used - natural)
            } else if let aligned = Self.blockAlignContentOffset(for: box, free: used - natural) {
                box.flowOffsetY += aligned
            } else if flowButton {
                // HTML buttons center their anonymous flow box when it fits. Flex and
                // grid buttons distribute the available space in their own layout.
                box.flowOffsetY = max(0, (used - natural) / 2)
            }
            // A block that clamps its lines has reported where the rest of them end.
            let bottom = max(natural, box.overflowExtent.height)
            box.overflowExtent.height = box.select != nil && box.node.isListBox ? 0 : max(0, bottom - used)
            guard let bar, bar.parts != nil else { break }
            bar.layoutGutters = gutters
            let overflowX =
                gutters.vertical > 0 || box.overflowExtent.width > 0 || box.reachableStartOverflow > 0
                || box.children.contains { !$0.outOfFlow && $0.frame.maxX > w }
            let overflowY = gutters.horizontal > 0 || box.overflowExtent.height > 0
            let needed = Scrollbar.reservedGutters(
                for: box,
                style: scrollbarStyle,
                overflowsX: overflowX,
                overflowsY: overflowY
            )
            guard needed != gutters else { break }
            gutters = needed
            clearFragments()
        }
        if box.overflow.scrollable { hasScrollContainers = true }
    }

    /// CSS Box Alignment 3 §5.1: block-container `align-content` shifts in-flow content
    /// vertically when there is free block space; overflow defaults to `safe`.
    private static func blockAlignContentOffset(for box: Box, free: Double) -> Double? {
        guard !box.isGrid, !box.isFlex, !box.isTable, !box.isReplaced,
            box.select == nil, !box.usesTextControl, box.nativeControlSize == nil,
            box.containment != .both, box.node.tag != "#text",
            box.displayKind.isBlockAlignableContainer
        else { return nil }
        let raw = box["align-content"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let alignment = BoxAlignment(raw)
        if alignment.kind == .normal { return nil }
        if free < 0, !alignment.isUnsafe { return 0 }
        switch alignment.kind {
        case .center: return free / 2
        case .end, .flexEnd, .lastBaseline: return free
        case .start, .flexStart, .baseline, .firstBaseline, .stretch: return 0
        default: return nil
        }
    }

}
