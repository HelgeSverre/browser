import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

extension Box {
    // CSS Text §5.5: break-word permits emergency wrapping during layout,
    // but those opportunities do not reduce the min-content size.
    func canBreakLongWords(minContent: Bool = false) -> Bool {
        let wrapping = overflowWrapKind
        return wrapping == .anywhere || (!minContent && wrapping == .breakWord)
            || wordBreakKind == .breakWord
    }

    /// CSS 2.2 §10.8.1 leaves the shift of `sub` and `super` to the browser. Other engines use these
    /// fractions of the parent's font size.
    var subscriptDrop: Double { (fontSize.layoutUnit() / 5).layoutUnit() + 1 }
    var superscriptRise: Double { (fontSize.layoutUnit() / 3).layoutUnit() + 1 }

    var changesBaseline: Bool {
        verticalAlignKind != .baseline
    }

    /// CSS Fragmentation §5.4: each fragment gets its own margin, border and padding.
    var clonesDecoration: Bool {
        boxDecorationBreakKind == .clone
    }

    var isInlineContainer: Bool {
        displayKind == .inline && !outOfFlow && !isReplaced && !isTable && nativeControlSize == nil
            && !hidesElementChildren && node.tag != "#text" && node.tag != "br"
            && !usesTextControl
    }

    var isWhitespaceOnlyText: Bool {
        node.tag == "#text"
            && node.data.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 || $0 == 12 })
    }

    var preservesLineBreaks: Bool {
        InlineWhitespace(collapse: whiteSpaceCollapseKind, wrapMode: .wrap).preservesNewlines
    }

    var isCollapsibleWhitespace: Bool {
        guard isWhitespaceOnlyText else { return false }
        let mode = InlineWhitespace(collapse: whiteSpaceCollapseKind, wrapMode: textWrapModeKind)
        return mode.collapses && (!mode.preservesNewlines || !node.data.contains("\n"))
    }
}

struct InlineWhitespace: Equatable {
    let collapses: Bool
    let preservesNewlines: Bool
    let wraps: Bool
    /// Preserved spaces take room and wrap like letters, instead of hanging.
    let breaksSpaces: Bool

    init(collapse: WhiteSpaceCollapse, wrapMode: TextWrapMode) {
        switch collapse {
        case .collapse:
            collapses = true
            preservesNewlines = false
        case .preserveBreaks:
            collapses = true
            preservesNewlines = true
        case .preserve, .breakSpaces:
            collapses = false
            preservesNewlines = true
        case .preserveSpaces:
            collapses = false
            preservesNewlines = false
        }
        wraps = wrapMode != .nowrap
        breaksSpaces = wraps && collapse == .breakSpaces
    }
}

/// Reuse only width-independent pieces. Wrapping, boundary kerning and
/// collapsed spaces still depend on the surrounding line each time.
final class InlineTextCache {
    let source: String
    let styleGeneration: UInt64
    let transform: TextTransform
    let continuesWord: Bool
    let writingMode: WritingMode
    let mode: InlineWhitespace
    let rules: LineBreakRules
    let cascade: FontCascade
    let spacing: TextSpacing
    let pieces: [InlinePiece]

    init(
        box: Box,
        transform: TextTransform,
        mode: InlineWhitespace,
        rules: LineBreakRules,
        pieces: [InlinePiece]
    ) {
        source = box.node.data
        styleGeneration = box.styleGeneration
        self.transform = transform
        continuesWord = box.continuesWord
        writingMode = box.writingModeKind
        self.mode = mode
        self.rules = rules
        cascade = box.fontCascade
        spacing = box.spacing
        self.pieces = pieces
    }
}

/// Snapshot of a self-contained inline formatting run so unchanged paragraphs
/// can skip word splitting, CoreText shaping, line breaking and DrawCommand
/// building across relayouts when their inputs and available width are unchanged.
final class InlineLayoutCache {
    struct ContextKey: Equatable {
        let boxID: ObjectIdentifier
        let styleGeneration: UInt64
        let inlineOffset: CGPoint
        let margin: Edges
        let border: Edges
        let padding: Edges
    }

    struct DecorationKey: Equatable {
        let boxID: ObjectIdentifier
        let styleGeneration: UInt64
    }

    enum ItemKey: Equatable {
        case wordBreak
        case br(boxID: ObjectIdentifier, styleGeneration: UInt64, contexts: [ContextKey])
        case edge(isStart: Bool, context: ContextKey)
        case text(
            boxID: ObjectIdentifier,
            styleGeneration: UInt64,
            data: String,
            cascadeID: ObjectIdentifier,
            spacing: TextSpacing,
            continuesWord: Bool,
            writingMode: WritingMode,
            mode: InlineWhitespace,
            rules: LineBreakRules,
            contexts: [ContextKey]
        )
    }

    let width: Double
    let y: Double
    let scale: Double
    let startsBlock: Bool
    let viewport: CGSize
    let writingMode: WritingMode
    let direction: TextDirection
    let containerCascadeID: ObjectIdentifier
    let containerStyleGeneration: UInt64
    let containerLineHeight: Double
    let containerUsesNormalLineHeight: Bool
    let containerSpacing: TextSpacing
    let decorationParents: [DecorationKey]
    let items: [ItemKey]

    let height: Double
    let lines: [DrawCommand]
    let textStrokes: [DrawCommand]
    let emphasisMarks: [DrawCommand]
    let textSources: [TextSource]
    let interactionFragments: [(CGRect, Node)]
    let decoratedInlines: Set<ObjectIdentifier>
    let inlineLayers: Set<ObjectIdentifier>
    let unshiftedBaselines: (first: Double, last: Double)?
    let lineBaselines: (first: Double, last: Double)?
    let overflowWidth: Double
    let startOverflow: Double
    let ellipsized: EllipsizedContent?

    init(
        container: Box,
        width: Double,
        y: Double,
        scale: Double,
        startsBlock: Bool,
        decorationParents: [DecorationKey],
        items: [ItemKey],
        height: Double
    ) {
        self.width = width
        self.y = y
        self.scale = scale
        self.startsBlock = startsBlock
        viewport = container.viewport
        writingMode = container.writingModeKind
        direction = container.directionKind
        containerCascadeID = ObjectIdentifier(container.fontCascade)
        containerStyleGeneration = container.styleGeneration
        containerLineHeight = container.lineHeight
        containerUsesNormalLineHeight = container.usesNormalLineHeight
        containerSpacing = container.spacing
        self.decorationParents = decorationParents
        self.items = items
        self.height = height
        lines = container.lines
        textStrokes = container.textStrokes
        emphasisMarks = container.emphasisMarks
        textSources = container.textSources
        interactionFragments = container.interactionFragments
        decoratedInlines = container.decoratedInlines
        inlineLayers = container.inlineLayers
        unshiftedBaselines = container.unshiftedBaselines
        lineBaselines = container.lineBaselines
        overflowWidth = container.overflowExtent.width
        startOverflow = container.startOverflow
        ellipsized = container.ellipsized
    }

    func matches(
        container: Box,
        width: Double,
        y: Double,
        scale: Double,
        startsBlock: Bool,
        decorationParents: [DecorationKey],
        items: [ItemKey]
    ) -> Bool {
        self.width == width && self.y == y && self.scale == scale && self.startsBlock == startsBlock
            && viewport == container.viewport && writingMode == container.writingModeKind
            && direction == container.directionKind
            && containerCascadeID == ObjectIdentifier(container.fontCascade)
            && containerStyleGeneration == container.styleGeneration
            && containerLineHeight == container.lineHeight
            && containerUsesNormalLineHeight == container.usesNormalLineHeight
            && containerSpacing == container.spacing
            && self.decorationParents == decorationParents
            && self.items == items
    }

    func apply(to container: Box) {
        container.lines = lines
        container.textStrokes = textStrokes
        container.emphasisMarks = emphasisMarks
        container.textSources = textSources
        container.interactionFragments = interactionFragments
        container.decoratedInlines = decoratedInlines
        container.inlineLayers = inlineLayers
        container.unshiftedBaselines = unshiftedBaselines
        if let lineBaselines {
            container.lineBaselines = (
                container.lineBaselines?.first ?? lineBaselines.first, lineBaselines.last
            )
        }
        container.ellipsized = ellipsized
        if startOverflow > 0 { container.startOverflow = max(container.startOverflow, startOverflow) }
        if overflowWidth > 0 {
            container.overflowExtent.width = max(container.overflowExtent.width, overflowWidth)
        }
    }
}

enum InlinePiece {
    /// The text, its advance, the UTF-8 offsets where a line can end inside it,
    /// and the subset of those offsets created by automatic hyphenation.
    case word(String, Double?, [Int], [Int])
    case space(Character?, Character?)
    /// White space that is kept and hangs at the end of a line.
    case preservedSpace(String, Double?)
    case `break`
}

enum InlineContent {
    case float(Box)
    case box(Box, InlineContext?)
    case edge(InlineEdge, InlineContext)
    /// Takes no space on the line, which can still give the box its static position.
    case outOfFlow(Box, InlineContext?)
    case wordBreak
}

/// Internal line breaks cut through the padding, border and rounded corners.
struct InlineSlice {
    let start: Bool
    let end: Bool

    static let whole = InlineSlice(start: true, end: true)

    func edges(_ value: Edges) -> Edges {
        var result = value
        if !start { result.left = 0 }
        if !end { result.right = 0 }
        return result
    }
}

/// The horizontal edges participate in line breaking. A wrap generates another
/// pair of edges only for box-decoration-break: clone (CSS Fragmentation §5.4).
enum InlineEdge {
    case start, end

    func advance(in box: Box) -> Double {
        switch self {
        case .start: box.margin.left + box.border.left + box.padding.left
        case .end: box.padding.right + box.border.right + box.margin.right
        }
    }
}

final class InlineContext {
    struct Group {
        let box: Box
        let effects: GroupEffects
    }

    let box: Box
    let parent: InlineContext?
    let baselineRoot: Box?
    let groups: [Group]
    let decorated: Bool
    let clones: Bool
    /// The boxes of an inline containing block for positioned descendants have to be known.
    let isContainingBlock: Bool
    /// CSS Position 3 §3.4. The relative offsets of this box and its inline ancestors.
    let offset: CGPoint
    /// Total advances of the edges cloned by this box and its ancestors. Nil
    /// when none of them clones, even if the advances are zero.
    let clonedEdges: (start: Double, end: Double)?

    init(_ box: Box, parent: InlineContext?, isContainingBlock: Bool = false) {
        self.box = box
        self.parent = parent
        self.isContainingBlock = isContainingBlock
        offset = CGPoint(
            x: (parent?.offset.x ?? 0) + box.inlineOffset.x,
            y: (parent?.offset.y ?? 0) + box.inlineOffset.y
        )
        // Ruby and atomic inlines have independent vertical bounds. Measure
        // their parent from its own edges instead of unioning child rectangles.
        decorated =
            isContainingBlock || box.padding.horizontal != 0 || box.padding.vertical != 0
            || box.margin.left != 0 || box.margin.right != 0
            || box.border.horizontal != 0 || box.border.vertical != 0 || box.hasBackground
            || box.hasBoxShadow
            || box.children.contains { child in
                child.displayKind != .inline && child.displayKind.isInlineLevel
                    && !child.outOfFlow && child.floatSideKind == .none
            }
        clones = decorated && box.clonesDecoration
        let outer = parent?.clonedEdges
        clonedEdges =
            clones
            ? (
                start: (outer?.start ?? 0) + InlineEdge.start.advance(in: box),
                end: (outer?.end ?? 0) + InlineEdge.end.advance(in: box)
            ) : outer
        baselineRoot = box.changesBaseline ? box : parent?.baselineRoot
        var groups = parent?.groups ?? []
        if box.isInlineStackingContext {
            var effects = box.groupEffects ?? GroupEffects(opacity: 1)
            effects.inlineLayer = ObjectIdentifier(box.node)
            groups.append(Group(box: box, effects: effects))
        }
        self.groups = groups
    }

    /// This box and its ancestors that clone their decoration, innermost first.
    var cloningBoxes: [InlineContext] {
        guard clonedEdges != nil else { return [] }
        var result: [InlineContext] = []
        var current: InlineContext? = self
        while let context = current, context.clonedEdges != nil {
            if context.clones { result.append(context) }
            current = context.parent
        }
        return result
    }

    /// The innermost inline box that contains both positions.
    static func common(_ first: InlineContext?, _ second: InlineContext?) -> InlineContext? {
        var ancestor = first
        while let candidate = ancestor {
            var other = second
            while let context = other {
                if context === candidate { return candidate }
                other = context.parent
            }
            ancestor = candidate.parent
        }
        return nil
    }
}

final class AlignedSubtree {
    enum Alignment { case baseline, top, bottom }

    let alignment: Alignment
    var top = Double.infinity
    var bottom = -Double.infinity
    var offset = 0.0
    var height: Double { max(0, bottom - top) }

    init(_ alignment: Alignment) { self.alignment = alignment }

    func include(top: Double, height: Double) {
        self.top = min(self.top, top)
        bottom = max(bottom, top + height)
    }
}

struct InlinePosition {
    let group: AlignedSubtree
    let top: Double
    let baseline: Double
}

/// A class, because line building copies its items often.
final class InlineTextRun {
    enum Kind {
        case word
        /// Collapsible, and removed at the end of a line.
        case space
        /// Kept, and hanging at the end of a line.
        case preservedSpace
        /// Drawn after a break at a soft hyphen. It is not part of the document's text.
        case hyphen
    }

    let text: String
    let kind: Kind
    let box: Box
    let context: InlineContext?
    let breakBefore: Bool
    let spacing: TextSpacing
    let advanceWidth: Double?
    /// The UTF-8 offsets where a line can end inside the text.
    let breaks: [Int]
    /// The subset of `breaks` created by automatic hyphenation.
    let hyphenBreaks: [Int]
    /// Whether this fragment ends at an automatic hyphenation break point.
    let endsWithAutoHyphen: Bool
    /// Untransformed/original text for reverting a `::first-line` run that spills to line 2.
    let fallbackText: String?

    var endsWithHyphen: Bool {
        endsWithAutoHyphen || (text.endsWithSoftHyphen && box.hyphenatesAtSoftHyphens)
    }

    init(
        text: String,
        kind: Kind,
        box: Box,
        context: InlineContext?,
        breakBefore: Bool = false,
        spacing: TextSpacing,
        advanceWidth: Double? = nil,
        breaks: [Int] = [],
        hyphenBreaks: [Int] = [],
        endsWithAutoHyphen: Bool = false,
        fallbackText: String? = nil
    ) {
        self.text = text
        self.kind = kind
        self.box = box
        self.context = context
        self.breakBefore = breakBefore
        self.spacing = spacing
        self.advanceWidth = advanceWidth
        self.breaks = breaks
        self.hyphenBreaks = hyphenBreaks
        self.endsWithAutoHyphen = endsWithAutoHyphen
        self.fallbackText = fallbackText
    }

    /// A piece of the word. Its first character keeps the break before the word.
    func part(_ range: Range<Int>, breaks: [Int] = [], hyphenBreaks: [Int] = []) -> InlineTextRun {
        if range == 0..<text.utf8.count { return self }
        let atAutoHyphen =
            range.upperBound == text.utf8.count
            ? endsWithAutoHyphen : self.hyphenBreaks.contains(range.upperBound)
        let slicedFallback =
            fallbackText.flatMap { fallback -> String? in
                guard range.upperBound <= fallback.utf8.count else { return nil }
                return fallback.slice(range)
            }
        return InlineTextRun(
            text: text.slice(range),
            kind: kind,
            box: box,
            context: context,
            breakBefore: range.lowerBound == 0 && breakBefore,
            spacing: spacing,
            breaks: breaks,
            hyphenBreaks: hyphenBreaks,
            endsWithAutoHyphen: atAutoHyphen,
            fallbackText: slicedFallback
        )
    }

    /// The last place where `overflow-wrap` divides the text. It only separates a
    /// soft hyphen from the text before it when there is no other place.
    var lastEmergencyBreak: Int? {
        let breaks = text.characterBoundaries(in: 0..<text.utf8.count)
        guard box.hyphenatesAtSoftHyphens else { return breaks.last }
        let candidates = breaks.filter { !text.hasSoftHyphen(at: $0 - 2) }
        return candidates.last { !text.hasSoftHyphen(at: $0) } ?? candidates.first
    }

    /// The rest of the word with its remaining break opportunities.
    func suffix(from start: Int) -> InlineTextRun {
        if start == 0 { return self }
        return part(
            start..<text.utf8.count,
            breaks: breaks.compactMap { $0 > start ? $0 - start : nil },
            hyphenBreaks: hyphenBreaks.compactMap { $0 > start ? $0 - start : nil }
        )
    }
}

enum InlineItem {
    case text(InlineTextRun)
    case atomic(Box, breakBefore: Bool, context: InlineContext?)
    /// A line break adds cloned edges, beyond the two in the content.
    case edge(InlineEdge, context: InlineContext, isCloned: Bool = false)

    var text: InlineText? {
        guard case .text(let run) = self, run.kind != .hyphen else { return nil }
        return (run.text, run.box, run.context?.baselineRoot)
    }

    var box: Box {
        switch self {
        case .text(let run): return run.box
        case .atomic(let box, _, _): return box
        case .edge(_, let context, _): return context.box
        }
    }

    var isAtomic: Bool {
        if case .atomic = self { return true }
        return false
    }

    // CSS Text §8.2 permits shaping across a boundary without horizontal separation.
    var joinsText: Bool {
        if case .edge(let edge, let context, _) = self { return edge.advance(in: context.box) == 0 }
        return false
    }

    var isEdge: Bool {
        if case .edge = self { return true }
        return false
    }

    var isClosingEdge: Bool {
        if case .edge(.end, _, _) = self { return true }
        return false
    }

    var isOpeningEdge: Bool {
        if case .edge(.start, _, _) = self { return true }
        return false
    }

    var isClonedEdge: Bool {
        if case .edge(_, _, isCloned: true) = self { return true }
        return false
    }

    /// The innermost inline box around the position before this item.
    var contextBefore: InlineContext? {
        if case .edge(.start, let context, _) = self { return context.parent }
        return context
    }

    /// The innermost inline box around the position after this item.
    var contextAfter: InlineContext? {
        if case .edge(.end, let context, _) = self { return context.parent }
        return context
    }

    /// The space to keep on the line for closing cloned boxes after this item.
    /// A break can still move an opening edge to the next line with its content,
    /// and a collapsible space at the end of a line takes no room.
    var reserve: Double {
        if isSpace && canBreakBefore { return 0 }
        if case .edge(_, let context, _) = self { return context.parent?.clonedEdges?.end ?? 0 }
        return context?.clonedEdges?.end ?? 0
    }

    var isSpace: Bool {
        if case .text(let run) = self { return run.kind == .space }
        return false
    }

    var isPreservedSpace: Bool {
        if case .text(let run) = self { return run.kind == .preservedSpace }
        return false
    }

    var canBreakBefore: Bool {
        switch self {
        case .text(let run): return run.breakBefore
        case .atomic(_, let allowed, _): return allowed
        case .edge: return false
        }
    }

    /// Whether the line can end before this item or inside it.
    var hasOpportunity: Bool {
        if case .text(let run) = self { return run.breakBefore || !run.breaks.isEmpty }
        return canBreakBefore
    }

    var context: InlineContext? {
        switch self {
        case .text(let run): return run.context
        case .atomic(_, _, let context): return context
        case .edge(_, let context, _): return context
        }
    }
}

// A display-only alternative. Keep complete sources and lines for selection,
// scrolling, baseline calculations, and inline hit testing.
struct EllipsizedContent {
    var lines: [DrawCommand]
    var hidden = Set<ObjectIdentifier>()
}

extension Box {
    /// The used `text-shadow` list, or nil when the text casts no shadow. CSS
    /// Text Decoration §4 takes the blur radius from the Backgrounds rule:
    /// a Gaussian with a standard deviation of half the radius.
    var textShadows: [CastShadow]? {
        Layout.textShadows(in: style, color: color, lengths: lengths)
    }
}

func textShadows(in style: ComputedStyle, color: Color, lengths: CSSLength) -> [CastShadow]? {
    guard let specified = style["text-shadow"], specified != "none" else { return nil }
    let value = specified.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.lowercased() != "none", value.last != "," else { return nil }
    var shadows: [CastShadow] = []
    for entry in splitTopLevel(value, separator: ",") {
        // The color may precede or follow the two or three adjacent lengths.
        var sizes: [Double] = []
        var ink: Color?
        var closed = false
        for token in splitWhitespace(entry) {
            if let size = lengths.resolve(token, basis: 0)?.layoutUnit() {
                guard !closed, sizes.count < 3 else { return nil }
                sizes.append(sizes.count == 2 ? (token.last == ")" ? max(0, size) : size) : size)
            } else {
                guard ink == nil, let parsed = parseColor(token, currentColor: color) else { return nil }
                ink = parsed
                closed = !sizes.isEmpty
            }
        }
        guard sizes.count >= 2, sizes.count == 2 || sizes[2] >= 0 else { return nil }
        let shadow = CastShadow(
            offset: CGSize(width: sizes[0], height: sizes[1]),
            blur: sizes.count > 2 ? sizes[2] / 2 : 0,
            color: ink ?? color
        )
        if shadow.color.w > 0 { shadows.append(shadow) }
    }
    return shadows.isEmpty ? nil : shadows
}

extension Box {
    /// Compatibility §5.3.2: glyphs use the fill color, which follows `color` initially.
    var textInk: Color {
        // A hidden run keeps its place among the runs of the line.
        isHidden ? Color(0, 0, 0, 0) : textFill
    }

    /// The color of glyphs whether or not this box is visible, as its decorations need it on
    /// visible descendants.
    var textFill: Color {
        let ink = visitedInk ?? color
        guard style.hasTextFillColor else { return ink }
        let value = self["-webkit-text-fill-color"]
        return value.isEmpty ? ink : parseColor(value, currentColor: ink) ?? ink
    }

    /// Stroke parameters for `-webkit-text-stroke` and `paint-order` on HTML text.
    /// Returns `nil` when stroke width or alpha is zero so text uses the fill-only glyph atlas.
    var textStroke: TextStroke? {
        guard !isHidden, style.hasTextStrokeWidth else { return nil }
        let widthText = self["-webkit-text-stroke-width"].lowercased()
        let width: Double
        switch widthText {
        case "": return nil
        case "thin": width = 1
        case "medium": width = 3
        case "thick": width = 5
        default:
            guard let resolved = length(widthText, 0), resolved > 0 else { return nil }
            width = resolved
        }
        let ink = visitedInk ?? color
        let colorText = self["-webkit-text-stroke-color"]
        let strokeColor = colorText.isEmpty ? ink : parseColor(colorText, currentColor: ink) ?? ink
        guard strokeColor.w > 0 else { return nil }
        let order = splitWhitespace(self["paint-order"].lowercased())
        let strokeIndex = order.firstIndex(of: "stroke")
        let fillIndex = order.firstIndex(of: "fill")
        let strokeFirst = strokeIndex != nil && (fillIndex == nil || strokeIndex! < fillIndex!)
        return TextStroke(width: width, color: strokeColor, strokeFirst: strokeFirst)
    }

    /// CSS Values 4 §10.12 clamps a negative calculation. Another negative size is invalid.
    func nonNegative(_ size: Double, from token: String) -> Double {
        token.last == ")" ? max(0, size) : size
    }
}

extension Array where Element == DrawCommand {
    func splicingSlicedBackgrounds(from backgrounds: [[DrawCommand]]) -> [DrawCommand] {
        var result: [DrawCommand] = []
        result.reserveCapacity(count)
        for command in self {
            if case .group(let bounds, let effects, let children) = command {
                if let id = effects.mask?.fragment, id < 0 {
                    result.append(contentsOf: backgrounds[-id - 1])
                } else {
                    result.append(
                        .group(
                            bounds: bounds,
                            effects: effects,
                            commands: children.splicingSlicedBackgrounds(from: backgrounds)
                        )
                    )
                }
            } else {
                result.append(command)
            }
        }
        return result
    }
}

extension DrawCommand {
    var isClearText: Bool {
        switch self {
        case .text(_, _, let color, _, _): return color.w == 0
        case .strokedText(_, _, let color, _, _, let stroke):
            return color.w == 0 && (stroke.width <= 0 || stroke.color.w == 0)
        default: return false
        }
    }

    func fillingTextMasks(from text: [[DrawCommand]]) -> DrawCommand {
        guard case .group(let bounds, var effects, let commands) = self else { return self }
        if let id = effects.mask?.fragment {
            effects.mask?.commands = text[id]
            effects.mask?.fragment = nil
        }
        return .group(
            bounds: bounds,
            effects: effects,
            commands: commands.map { $0.fillingTextMasks(from: text) }
        )
    }

    /// The command without the part of its fills outside the extent, or nil when nothing remains.
    func clippingFills(to extent: ClosedRange<Double>) -> DrawCommand? {
        func clipped(_ rect: CGRect) -> CGRect? {
            let start = max(rect.minX, extent.lowerBound)
            let end = min(rect.maxX, extent.upperBound)
            guard start < end else { return nil }
            return CGRect(x: start, y: rect.minY, width: end - start, height: rect.height)
        }
        switch self {
        case .fill(let rect, let color, let radii):
            return clipped(rect).map { .fill($0, color, radii: radii) }
        case .tile(let image, let rect, let pattern, let sampling):
            return clipped(rect).map { .tile(image, $0, pattern: pattern, sampling: sampling) }
        case .group(let bounds, let effects, let commands):
            return .group(
                bounds: bounds,
                effects: effects,
                commands: commands.compactMap { $0.clippingFills(to: extent) }
            )
        default: return self
        }
    }

    /// The command with opaque ink, so its shape casts a full-strength shadow.
    var opaqueSilhouette: DrawCommand {
        switch self {
        case .text(let text, let font, var color, let origin, let spacing):
            color.w = 1
            return .text(text, font, color, origin: origin, spacing: spacing)
        case .strokedText(let text, let font, var color, let origin, let spacing, let stroke):
            if color.w > 0 { color.w = 1 }
            let opaqueStroke = TextStroke(
                width: stroke.width,
                color: Color(stroke.color.x, stroke.color.y, stroke.color.z, 1),
                strokeFirst: stroke.strokeFirst
            )
            return .strokedText(text, font, color, origin: origin, spacing: spacing, stroke: opaqueStroke)
        case .fill(let rect, var color, let radii):
            color.w = 1
            return .fill(rect, color, radii: radii)
        case .group(_, _, let commands) where commands.count == 1:
            return commands[0].opaqueSilhouette
        default:
            return self
        }
    }
}
