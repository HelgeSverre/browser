import CSS
import CoreText
import DOM
import Foundation
import Graphics

private typealias InlineText = (text: String, box: Box, baselineRoot: Box?)

/// A boundary inside a word with unchanged shaping and ink must not
/// accumulate a layout unit of rounding per DOM text node. Explicit
/// letter spacing adds a trailing advance to each separately tracked run.
private func startsTextFragment(_ left: InlineText?, _ right: InlineText?) -> Bool {
    guard left?.box !== right?.box else { return false }
    guard let left, let right, left.text != " ", right.text != " ",
        left.baselineRoot === right.baselineRoot, left.box.spacing == right.box.spacing,
        left.box.spacing.letter == 0,
        left.box.fontCascade.spaceKerning === right.box.fontCascade.spaceKerning,
        left.box.textInk == right.box.textInk
    else { return true }
    return false
}

package func textTransform(_ text: String, style: String) -> String {
    guard !style.isEmpty, style != "none" else { return text }
    switch style.lowercased() {
    case "uppercase": return text.uppercased()
    case "lowercase": return text.lowercased()
    case "capitalize":
        return text.split(whereSeparator: \.isWhitespace).map { word in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    default: return text
    }
}

extension Engine {
    /// Measure lines without soft breaks, as for max-content or nowrap. Defer a collapsed
    /// space until the next run, including across inline element boundaries.
    func preferredInlineWidth(
        of box: Box,
        width: Double,
        percentagesAreAuto: Bool,
        constraint: WidthConstraint = .available
    ) -> Double {
        var maximum = 0.0
        var line = 0.0
        var floatLine = 0.0
        var hasLeftFloat = false
        var hasRightFloat = false
        var runStart = 0.0
        var pendingSpace: Double?
        var previous: InlineText?
        // Decoration of the open inline boxes that repeat it on every line.
        var cloned = (start: 0.0, end: 0.0)
        var reopensClones = false

        // Start the next fragment at a layout-unit boundary. Keep the last
        // fragment fractional until the sizing algorithm rounds the line.
        func startRun() {
            if previous != nil {
                line = runStart + (line - runStart).layoutUnit(.up, scale: scale)
            }
            runStart = line
        }
        func finishLine(isForced: Bool = false) {
            pendingSpace = nil
            if cloned != (0, 0), isForced || !reopensClones {
                append(cloned.end)
                reopensClones = true
            }
            maximum = max(maximum, floatLine + line)
            line = 0
            floatLine = 0
            hasLeftFloat = false
            hasRightFloat = false
            runStart = 0
            previous = nil
        }
        func clearsActiveFloat(_ item: Box) -> Bool {
            switch item["clear"].lowercased() {
            case "left", "inline-start": return hasLeftFloat
            case "right", "inline-end": return hasRightFloat
            case "both": return hasLeftFloat || hasRightFloat
            default: return false
            }
        }
        func append(_ advance: Double, text: InlineText? = nil) {
            if reopensClones {
                reopensClones = false
                line += cloned.start
            }
            if let pendingSpace { line += pendingSpace }
            pendingSpace = nil
            if startsTextFragment(previous, text) { startRun() }
            line += advance + kerning(from: previous, to: text)
            previous = text
        }
        func visit(_ item: Box, baselineRoot: Box? = nil) {
            if item.node.tag == "#text" {
                for piece in inlinePieces(item, mode: whitespaceMode(of: item)) {
                    switch piece {
                    case .break: finishLine(isForced: true)
                    case .space(let left, let right):
                        if line > 0, pendingSpace == nil {
                            if previous?.box !== item { startRun() }
                            let spacing = spaceSpacing(in: item, left: left, right: right)
                            let space = (" ", item, baselineRoot)
                            pendingSpace =
                                textWidth(" ", box: item, spacing: spacing)
                                + kerning(from: previous, to: space)
                            previous = space
                        }
                    case .word(let word, let advanceWidth):
                        append(advanceWidth ?? textWidth(word, box: item), text: (word, item, baselineRoot))
                    }
                }
            } else if item.node.tag == "br" {
                finishLine(isForced: true)
            } else if item.isInlineContainer, floatSide(of: item) == nil {
                prepare(item, width: width)
                let start = InlineEdge.start.advance(in: item)
                let end = InlineEdge.end.advance(in: item)
                let clones = (start != 0 || end != 0) && item.clonesDecoration
                if start != 0 || clones { append(start) }
                let outer = cloned
                if clones { cloned = (outer.start + start, outer.end + end) }
                let root = item.changesBaseline ? item : baselineRoot
                for child in item.children where !child.outOfFlow { visit(child, baselineRoot: root) }
                cloned = outer
                // The break has already closed a clone without content on this line.
                if clones, reopensClones {
                    reopensClones = outer != (0, 0)
                } else if end != 0 {
                    append(end)
                }
            } else {
                // A nested box can restore wrapping even when this line cannot wrap.
                let contribution =
                    constraint == .minContent
                    ? minimumIntrinsicWidth(of: item, width: width)
                    : intrinsic(
                        item,
                        width: width,
                        percentagesAreAuto: percentagesAreAuto,
                        maxContent: constraint == .maxContent
                    )
                let advance = contribution + item.margin.horizontal
                if let float = floatSide(of: item) {
                    if constraint == .minContent {
                        maximum = max(maximum, advance)
                    } else {
                        // CSS 2.1 §10.3.7 / CSS Sizing 3 §5.2: floats accumulate on the
                        // current preferred line without participating in inline whitespace
                        // collapsing until an explicit clear or line break ends the band.
                        if clearsActiveFloat(item) { finishLine() }
                        if advance < 0 { maximum = max(maximum, floatLine + line) }
                        floatLine = max(0, floatLine + advance)
                        if float == .left {
                            hasLeftFloat = true
                        } else {
                            hasRightFloat = true
                        }
                    }
                } else if item.display.hasPrefix("inline") {
                    append(advance)
                } else {
                    finishLine()
                    maximum = max(maximum, advance)
                }
            }
        }
        if box.node.tag == "#text" {
            visit(box)
        } else {
            for child in box.children where !child.outOfFlow { visit(child) }
        }
        return max(maximum, floatLine + line)
    }

    /// Use the same text transformation and break opportunities as line layout.
    func minimumTextWidth(_ box: Box) -> Double {
        let mode = whitespaceMode(of: box)
        guard mode.wraps else { return preferredInlineWidth(of: box, width: 0, percentagesAreAuto: true) }
        let breakWithinWords = box.canBreakLongWords(minContent: true)
        var width = 0.0
        var advance = 0.0

        // A break opportunity is a position within a run. Round both endpoints
        // to layout units, keeping fractional advances for the next segment.
        func measure(_ segment: String, advanceWidth: Double? = nil) {
            let start = advance
            advance += advanceWidth ?? textWidth(segment, box: box)
            width = max(width, advance.layoutUnit(.up, scale: scale, from: start))
        }

        for piece in inlinePieces(box, mode: mode) {
            switch piece {
            case .break:
                advance = 0
            case .space(let left, let right):
                if advance > 0 {
                    advance += textWidth(
                        " ",
                        box: box,
                        spacing: spaceSpacing(in: box, left: left, right: right)
                    )
                }
            case .word(let word, _) where breakWithinWords:
                for cluster in word { measure(String(cluster)) }
            case .word(let word, let advanceWidth):
                let breaks = hyphenBreaks(in: word)
                if breaks.isEmpty {
                    measure(word, advanceWidth: advanceWidth)
                    continue
                }
                var start = word.startIndex
                for end in breaks {
                    measure(String(word[start..<end]))
                    start = end
                }
                measure(String(word[start...]))
            }
        }
        return width
    }

    /// Measures shaped text in CSS pixels.  Tracking is encoded in the
    /// attributed string so glyph shaping and the display command agree.
    func textWidth(
        _ text: String,
        box: Box,
        spacing: TextSpacing? = nil,
        measured: Double? = nil,
        onRun: (String, CTFont, Double, Double) -> Void = { _, _, _, _ in }
    ) -> Double {
        var advance = 0.0
        box.fontCascade.forEachRun(in: text) { run, font in
            let width = measured ?? runWidth(run, font: font, spacing: spacing ?? box.spacing)
            onRun(run, font, advance, width)
            advance += width
        }
        return advance
    }

    // A collapsed separator keeps its pair kerning until the line breaks there.
    // Attach both pair adjustments to the space so trimming it removes them.
    // Only measure adjacent clusters, reusing the text width cache.
    fileprivate func spaceSpacing(in box: Box, left: Character?, right: Character?) -> TextSpacing {
        let kern = spaceKerning(in: box, left: left, right: right)
        return TextSpacing(letter: box.spacing.letter, word: box.spacing.word + kern)
    }

    private func spaceKerning(in box: Box, left: Character?, right: Character?) -> Double {
        func width(_ text: String) -> Double {
            textWidth(text, box: box, spacing: TextSpacing())
        }
        let pairs = box.fontCascade.spaceKerning
        var kern = 0.0
        if let left { kern += pairs.adjustment(left, side: .before, width: width) }
        if let right { kern += pairs.adjustment(right, side: .after, width: width) }
        return kern
    }

    // A change of color or link ownership does not interrupt shaping (CSS Text §8.2).
    // Only adjust a pair of separate, horizontal glyphs. A ligature or contextual
    // substitution cannot be reproduced by moving independently shaped runs.
    fileprivate func kerning(from left: InlineText?, to right: InlineText?) -> Double {
        guard let left, let right, left.box !== right.box,
            left.baselineRoot === right.baselineRoot, left.box.spacing == right.box.spacing,
            let last = left.text.last, let first = right.text.first
        else { return 0 }
        if left.box.fontCascade.spaceKerning === right.box.fontCascade.spaceKerning {
            if last == " " { return spaceKerning(in: left.box, left: nil, right: first) }
            if first == " " { return spaceKerning(in: left.box, left: last, right: nil) }
        }
        let lhs = String(last)
        let rhs = String(first)
        guard lhs.utf16.count == 1, rhs.utf16.count == 1 else { return 0 }
        var font = left.box.font
        var other = right.box.font
        left.box.fontCascade.forEachRun(in: lhs) { font = $1 }
        right.box.fontCascade.forEachRun(in: rhs) { other = $1 }
        guard font == other else { return 0 }
        let pair = lhs + rhs
        let key = TextMeasurementKey(text: pair, font: font, spacing: TextSpacing(), isKerning: true)
        return measurement(key) { pairKerning(pair, font: font) }
    }

    private func pairKerning(_ pair: String, font: CTFont) -> Double {
        var glyphs = [CGGlyph](repeating: 0, count: 2)
        guard CTFontGetGlyphsForCharacters(font, Array(pair.utf16), &glyphs, 2) else { return 0 }
        let line = CTLineCreateWithAttributedString(attributedText(pair, font: font, spacing: TextSpacing()))
        let runs = CTLineGetGlyphRuns(line) as NSArray
        guard runs.count == 1 else { return 0 }
        let run = runs[0] as! CTRun
        guard CTRunGetGlyphCount(run) == 2, !CTRunGetStatus(run).contains(.rightToLeft) else { return 0 }
        var shaped = [CGGlyph](repeating: 0, count: 2)
        CTRunGetGlyphs(run, CFRangeMake(0, 2), &shaped)
        guard shaped == glyphs else { return 0 }
        let advance = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, nil, 2)
        return CTLineGetTypographicBounds(line, nil, nil, nil) - advance
    }

    fileprivate func runWidth(_ text: String, font: CTFont, spacing: TextSpacing) -> Double {
        guard !text.isEmpty else { return 0 }
        let key = TextMeasurementKey(text: text, font: font, spacing: spacing)
        return measurement(key) {
            let attributed = attributedText(text, font: font, spacing: spacing)
            let line = CTLineCreateWithAttributedString(attributed)
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
    }

    private func measurement(_ key: TextMeasurementKey, compute: () -> Double) -> Double {
        if let width = textMeasurements[key] { return width }
        let width = compute()
        textMeasurements[key] = width
        return width
    }

    /// Lay out an inline formatting context. `y` is the first line's block
    /// coordinate within the containing box's content area.
    @discardableResult
    func inline(
        _ children: [InlineContent],
        in container: Box,
        y: Double,
        width: Double,
        floats: FloatContext? = nil
    ) -> Double {
        var output = InlineLineAccumulator(
            engine: self,
            container: container,
            y: y,
            width: max(0, width),
            floats: floats
        )
        var collapsingSpace = true

        func addText(_ box: Box, context: InlineContext?) {
            let mode = whitespaceMode(of: box)
            for piece in inlinePieces(box, mode: mode) {
                switch piece {
                case .break:
                    output.forceBreak(in: context)
                    collapsingSpace = true
                case .space(let left, let right):
                    if mode.collapses && collapsingSpace { continue }
                    let spacing = spaceSpacing(in: box, left: left, right: right)
                    let advanceWidth = singleRunWidth(" ", box: box, spacing: spacing)
                    output.add(
                        .text(
                            " ",
                            box: box,
                            breakBefore: true,
                            context: context,
                            spacing: spacing,
                            advanceWidth: advanceWidth
                        ),
                        wraps: mode.wraps
                    )
                    collapsingSpace = mode.collapses
                case .word(let value, let advanceWidth):
                    output.add(
                        .text(
                            value,
                            box: box,
                            breakBefore: output.items.last { !$0.isClosingEdge }?.isAtomic == true,
                            context: context,
                            spacing: box.spacing,
                            advanceWidth: advanceWidth
                        ),
                        wraps: mode.wraps
                    )
                    collapsingSpace = false
                }
            }
        }

        for child in children {
            switch child {
            case .float(let box):
                output.addFloat(box)
            case .edge(let edge, let context):
                output.add(.edge(edge, context: context))
            case .box(let item, let context):
                if item.node.tag == "#text" {
                    addText(item, context: context)
                } else if item.node.tag == "br" {
                    output.forceBreak(in: context)
                    collapsingSpace = true
                } else {
                    output.add(.atomic(item, context: context))
                    collapsingSpace = false
                }
            }
        }
        output.flush(.end)
        // Scroll overflow follows logical line advances, independent of glyph snapping.
        container.overflowExtent.width = max(container.overflowExtent.width, output.maxLineEnd - width)
        return output.cursor - y
    }

    fileprivate func whitespaceMode(of box: Box) -> InlineWhitespace {
        InlineWhitespace(
            collapse: box["white-space-collapse"],
            wrapMode: box["text-wrap-mode"]
        )
    }

    private func singleRunWidth(_ text: String, box: Box, spacing: TextSpacing) -> Double? {
        guard let font = box.fontCascade.singleFont(for: text) else { return nil }
        return runWidth(text, font: font, spacing: spacing)
    }

    private func inlinePieces(_ box: Box, mode: InlineWhitespace) -> [InlinePiece] {
        let source = box.node.data
        let transform = box["text-transform"]
        if let cached = box.inlineTextCache, cached.cascade === box.fontCascade,
            cached.spacing == box.spacing, cached.transform == transform, cached.mode == mode,
            cached.source.utf8.elementsEqual(source.utf8)
        {
            return cached.pieces
        }
        let input = textTransform(source, style: transform)
        var result: [InlinePiece] = []
        var word = ""
        var space = ""

        func finishWord() {
            if !word.isEmpty {
                result.append(.word(word, singleRunWidth(word, box: box, spacing: box.spacing)))
                word = ""
            }
        }
        func finishSpace(before next: Character? = nil) {
            if !space.isEmpty {
                if mode.collapses {
                    let previous: Character?
                    if case .word(let value, _) = result.last {
                        previous = value.last
                    } else {
                        previous = nil
                    }
                    result.append(.space(previous, next))
                } else {
                    result.append(.word(space, singleRunWidth(space, box: box, spacing: box.spacing)))
                }
                space = ""
            }
        }
        for character in input {
            if character == "\r" { continue }
            if character == "\n" && mode.preservesNewlines {
                finishWord()
                finishSpace()
                result.append(.break)
            } else if character == " " || character == "\t" || character == "\u{000C}" || character == "\n" {
                finishWord()
                if mode.collapses { space = " " } else { space.append(character == "\t" ? "\t" : character) }
            } else {
                finishSpace(before: character)
                word.append(character)
            }
        }
        finishWord()
        finishSpace()
        box.inlineTextCache = InlineTextCache(box: box, transform: transform, mode: mode, pieces: result)
        return result
    }
}

extension Box {
    // CSS Text §5.5: break-word permits emergency wrapping during layout,
    // but those opportunities do not reduce the min-content size.
    fileprivate func canBreakLongWords(minContent: Bool = false) -> Bool {
        let wrapping = self["overflow-wrap"].lowercased()
        return wrapping == "anywhere" || (!minContent && wrapping == "break-word")
            || self["word-break"].lowercased() == "break-all"
    }

    fileprivate var changesBaseline: Bool {
        let alignment = self["vertical-align"].lowercased()
        return !alignment.isEmpty && alignment != "baseline"
    }

    /// CSS Fragmentation §5.4: each fragment gets its own margin, border and padding.
    fileprivate var clonesDecoration: Bool {
        self["box-decoration-break"].lowercased() == "clone"
    }

    var isInlineContainer: Bool {
        display == "inline" && !isReplaced && !isTable && !usesNativeRange && node.tag != "#text"
            && node.tag != "br" && !usesTextControl
    }

    var isWhitespaceOnlyText: Bool {
        node.tag == "#text"
            && node.data.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 || $0 == 12 })
    }

    var isCollapsibleWhitespace: Bool {
        guard isWhitespaceOnlyText else { return false }
        let mode = InlineWhitespace(collapse: self["white-space-collapse"], wrapMode: self["text-wrap-mode"])
        return mode.collapses && (!mode.preservesNewlines || !node.data.contains("\n"))
    }
}

private struct InlineWhitespace: Equatable {
    let collapses: Bool
    let preservesNewlines: Bool
    let wraps: Bool

    init(collapse: String, wrapMode: String) {
        let mode = collapse.isEmpty ? "collapse" : collapse
        switch mode {
        case "collapse":
            collapses = true
            preservesNewlines = false
        case "preserve-breaks":
            collapses = true
            preservesNewlines = true
        case "preserve", "break-spaces":
            collapses = false
            preservesNewlines = true
        default:
            let lower = mode.lowercased()
            collapses = lower == "collapse" || lower == "preserve-breaks"
            preservesNewlines =
                lower == "preserve" || lower == "preserve-breaks" || lower == "break-spaces"
        }
        switch wrapMode {
        case "", "wrap":
            wraps = true
        case "nowrap":
            wraps = false
        default:
            wraps = wrapMode.lowercased() != "nowrap"
        }
    }
}

// CSS Text §5.3: visible hyphens are ordinary line break opportunities,
// including under hyphens:none. Restrict the platform's UAX #14 boundaries
// to intraword hyphens, keeping word-initial hyphens with the next letter.
private func hyphenBreaks(in word: String) -> [String.Index] {
    guard word.unicodeScalars.contains(where: { $0 == "-" || $0 == "\u{2010}" }) else { return [] }
    guard
        let tokenizer = CFStringTokenizerCreate(
            nil,
            word as CFString,
            CFRangeMake(0, word.utf16.count),
            kCFStringTokenizerUnitLineBreak,
            Locale(identifier: "und") as CFLocale
        )
    else { return [] }
    var breaks: [String.Index] = []
    for index in word.indices.dropFirst() where word[index] == "-" || word[index] == "\u{2010}" {
        let after = word.index(after: index)
        guard after < word.endIndex else { break }
        let before = word[word.index(before: index)]
        guard before.isLetter || before.unicodeScalars.first?.properties.generalCategory == .decimalNumber
        else { continue }

        // CSS allows an alphanumeric prefix followed by a hyphen-minus and
        // digits, where untailored LB25 would keep a signed number together.
        let offset = index.utf16Offset(in: word)
        CFStringTokenizerGoToTokenAtIndex(tokenizer, offset)
        let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
        if token.location + token.length == offset + 1
            || (word[index] == "-"
                && word[after].unicodeScalars.first?.properties.generalCategory == .decimalNumber)
        {
            breaks.append(after)
        }
    }
    return breaks
}

/// Reuse only width-independent pieces. Wrapping, boundary kerning and
/// collapsed spaces still depend on the surrounding line each time.
final class InlineTextCache {
    fileprivate let source: String
    fileprivate let transform: String
    fileprivate let mode: InlineWhitespace
    fileprivate let cascade: FontCascade
    fileprivate let spacing: TextSpacing
    fileprivate let pieces: [InlinePiece]

    fileprivate init(box: Box, transform: String, mode: InlineWhitespace, pieces: [InlinePiece]) {
        source = box.node.data
        self.transform = transform
        self.mode = mode
        cascade = box.fontCascade
        spacing = box.spacing
        self.pieces = pieces
    }
}

private enum InlinePiece {
    case word(String, Double?)
    case space(Character?, Character?)
    case `break`
}

enum InlineContent {
    case float(Box)
    case box(Box, InlineContext?)
    case edge(InlineEdge, InlineContext)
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
    /// Total advances of the edges cloned by this box and its ancestors. Nil
    /// when none of them clones, even if the advances are zero.
    let clonedEdges: (start: Double, end: Double)?

    init(_ box: Box, parent: InlineContext?) {
        self.box = box
        self.parent = parent
        decorated =
            box.padding.horizontal != 0 || box.padding.vertical != 0
            || box.margin.left != 0 || box.margin.right != 0
            || box.border.horizontal != 0 || box.border.vertical != 0 || box.hasBackground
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
        if let effects = box.groupEffects {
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
}

private final class AlignedSubtree {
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

private struct InlinePosition {
    let group: AlignedSubtree
    let top: Double
    let baseline: Double
}

private enum InlineItem {
    case text(
        String,
        box: Box,
        breakBefore: Bool,
        context: InlineContext?,
        spacing: TextSpacing,
        advanceWidth: Double? = nil
    )
    case atomic(Box, context: InlineContext?)
    /// A line break adds cloned edges, beyond the two in the content.
    case edge(InlineEdge, context: InlineContext, isCloned: Bool = false)

    var text: InlineText? {
        guard case .text(let string, let box, _, let context, _, _) = self else { return nil }
        return (string, box, context?.baselineRoot)
    }

    var box: Box {
        switch self {
        case .text(_, let box, _, _, _, _), .atomic(let box, _): return box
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
        if case .text(" ", _, _, _, _, _) = self { return true }
        return false
    }

    var canBreakBefore: Bool {
        switch self {
        case .text(_, _, let allowed, _, _, _): return allowed
        case .atomic: return true
        case .edge: return false
        }
    }

    var context: InlineContext? {
        switch self {
        case .text(_, _, _, let context, _, _), .atomic(_, let context): return context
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

private struct InlineLine {
    var items: [InlineItem]
    var width: Double
    var separator: TextSource.Separator
    var spaceAfter: InlineItem?
    /// Closing edges that followed the space, replaced by cloned edges on this line.
    var closedAfterSpace: [InlineItem] = []
}

private struct InlineLineAccumulator {
    private enum WrapStyle: String {
        case auto, balance, pretty
        case avoidShortLastLine = "avoid-short-last-line"
    }

    // CSS Text 4 permits greedy wrapping above this limit.
    private static let balanceLineLimit = 10

    let engine: Engine
    let container: Box
    private let containerOwner: DOM.Node?
    private var lastOwnerNode: DOM.Node?
    private var lastOwner: DOM.Node?
    private var ownerCache: [ObjectIdentifier: DOM.Node?] = [:]
    var cursor: Double
    private(set) var maxLineEnd = 0.0
    private let floats: Engine.FloatContext?
    private var deferredFloats: [Box] = []
    private var left = 0.0
    private var width: Double
    private let wrapStyle: WrapStyle
    private var skipBalance = false
    var items: [InlineItem] = []
    private var pending: [InlineLine] = []
    private var separator = TextSource.Separator.block
    private var openGroups: [(group: InlineContext.Group, commandStart: Int, sourceStart: Int)] = []
    /// The measured advance of `items`. Keeping this incrementally avoids
    /// rescanning and reshaping every preceding run when adding a word.
    var used = 0.0
    /// The text each fragment clips its background to, and the current fragment of each inline.
    private var fragmentText: [[DrawCommand]] = []
    private var textFragments: [ObjectIdentifier: Int] = [:]
    private var clipsBackgroundsToText: Bool { !fragmentText.isEmpty }
    /// Multi-line inline fragments with `box-decoration-break: slice` defer
    /// background painting until every fragment width is known (CSS Break §5.4).
    private struct SlicedBackground {
        let box: Box
        let painted: CGRect
        let radii: CornerRadii
        let slice: InlineSlice
        let textFragment: Int
    }
    private var slicedBackgrounds: [SlicedBackground] = []
    private var slicedGroups: [ObjectIdentifier: [Int]] = [:]

    init(engine: Engine, container: Box, y: Double, width: Double, floats: Engine.FloatContext?) {
        self.engine = engine
        self.container = container
        self.containerOwner = Self.interactionOwner(for: container.node)
        self.cursor = y
        self.width = width
        self.floats = floats
        if floats == nil, engine.whitespaceMode(of: container).wraps {
            wrapStyle = WrapStyle(rawValue: container["text-wrap-style"].lowercased()) ?? .auto
        } else {
            wrapStyle = .auto
        }
        updateSpan()
    }

    private mutating func updateSpan() {
        guard let floats else { return }
        let span = floats.span(at: cursor, lineHeight: container.lineHeight)
        left = span.left
        width = span.width
    }

    // CSS 2 §9.5: a fitting float shortens the current line, including
    // content before it. A wider float waits for the line's final height,
    // leaving room for following text. Later floats must wait with it.
    mutating func addFloat(_ box: Box) {
        guard let floats else { preconditionFailure("Float requires a formatting context") }
        let reserve = items.last?.contextAfter?.clonedEdges?.end ?? 0
        let occupied = used - (trailingCollapsedSpace?.advance ?? 0) + reserve
        if !deferredFloats.isEmpty
            || (!items.isEmpty && occupied + box.frame.width + box.margin.horizontal > width)
        {
            deferredFloats.append(box)
        } else {
            engine.placeFloat(box, in: floats, at: cursor)
            updateSpan()
        }
    }

    /// Break the line after the content of `context`. An empty line has cloned edges.
    mutating func forceBreak(in context: InlineContext?) {
        // A collapsed space without room has ended the line that this break
        // belongs to (CSS Text §4.1.2). Boxes opened since then stay open.
        if separator == .space, items.allSatisfy(\.joinsText) {
            let edges = items
            items.removeAll(keepingCapacity: true)
            if pending.isEmpty {
                separator = .block
                skipBalance = false
            } else {
                flush(.forced)
            }
            items = edges
            return
        }
        if items.isEmpty { openClones(in: context) }
        flush(.forced)
    }

    private mutating func openClones(in context: InlineContext?) {
        guard let context, context.clonedEdges != nil else { return }
        for clone in context.cloningBoxes.reversed() {
            append(
                .edge(.start, context: clone, isCloned: true),
                width: InlineEdge.start.advance(in: clone.box)
            )
        }
    }

    private mutating func closeClones() {
        guard let context = items.last?.contextAfter, context.clonedEdges != nil else { return }
        for clone in context.cloningBoxes {
            append(.edge(.end, context: clone, isCloned: true), width: InlineEdge.end.advance(in: clone.box))
        }
    }

    /// Repeat the opening edges when the first content reaches a new line, so
    /// decoration alone never creates one. Returns false for the closing edge of
    /// a box without content on this line, which the previous break has closed.
    @discardableResult
    private mutating func resume(at item: InlineItem) -> Bool {
        guard items.isEmpty, item.context?.clonedEdges != nil else { return true }
        if case .edge(.end, let context, _) = item, context.clones {
            if !pending.isEmpty { pending[pending.count - 1].closedAfterSpace.append(item) }
            return false
        }
        openClones(in: item.contextBefore)
        return true
    }

    private mutating func startLine(with content: ArraySlice<InlineItem>) {
        items.removeAll(keepingCapacity: true)
        for item in content where resume(at: item) { items.append(item) }
    }

    mutating func add(_ item: InlineItem, wraps: Bool? = nil) {
        guard resume(at: item) else { return }
        if case .atomic(let box, _) = item, box.frame.size == .zero {
            // Atomic inline boxes establish their own formatting context. Text
            // nodes never reach this path, which prevents recursive text layout.
            engine.layout(box, width: width)
        }
        let itemWidth = measure(item)
        let doesWrap = wraps ?? engine.whitespaceMode(of: item.box).wraps
        let kern = item.text == nil ? 0 : engine.kerning(from: precedingText, to: item.text)
        if doesWrap, used + kern + itemWidth + item.reserve > width, let text = item.text?.text {
            let breaks = hyphenBreaks(in: text)
            if !breaks.isEmpty {
                addHyphenated(item, text: text, ends: breaks + [text.endIndex])
                return
            }
        }
        addUnbreakable(item, itemWidth: itemWidth, doesWrap: doesWrap, kern: kern)
    }

    private mutating func addUnbreakable(_ item: InlineItem, itemWidth: Double, doesWrap: Bool, kern: Double)
    {
        let reserve = item.reserve
        if doesWrap, itemWidth + used + reserve > width, width > 0, item.box.canBreakLongWords(),
            items.allSatisfy(\.isOpeningEdge),
            case .text(let text, let box, _, let context, let spacing, _) = item
        {
            let fragments = breakText(
                text,
                box: box,
                width: width - reserve,
                indent: used,
                hangingIndent: context?.clonedEdges?.start ?? 0
            )
            for (index, fragment) in fragments.enumerated() {
                let part = InlineItem.text(
                    fragment,
                    box: box,
                    breakBefore: false,
                    context: context,
                    spacing: spacing
                )
                resume(at: part)
                append(part, width: measure(part))
                if index + 1 < fragments.count {
                    flush(.soft, then: .none)
                }
            }
            return
        }
        // Repeated edges alone do not make a line to break.
        if doesWrap, used + kern + itemWidth + reserve > width, !items.allSatisfy(\.isClonedEdge) {
            if item.isSpace {
                // A collapsed space at the beginning of a wrapped line is
                // discarded by CSS whitespace processing.
                flush(.soft, space: item)
                return
            }
            if let boundary = breakIndex(before: item) {
                wrap(at: boundary)
            } else if item.text != nil, item.box.canBreakLongWords() {
                flush(.soft, then: .none)
            }
        }
        guard resume(at: item) else { return }
        // An unbreakable first item that cannot fit next to a float
        // starts on the next available line below a float edge.
        let isFirst = items.allSatisfy(\.isClonedEdge)
        if let floats, isFirst {
            while used + itemWidth + reserve > width, width < floats.width,
                let bottom = floats.nextBottom(after: cursor)
            {
                cursor = bottom
                updateSpan()
            }
        }
        append(item, width: itemWidth + (isFirst ? 0 : kern))
    }

    // Shape the entire unbroken span, including all unused opportunities.
    // Only measure alternative endings when a word overflows the line.
    private mutating func addHyphenated(_ item: InlineItem, text: String, ends: [String.Index]) {
        var start = text.startIndex
        var first = 0
        while first < ends.count {
            func fragment(through end: Int) -> InlineItem {
                .text(
                    String(text[start..<ends[end]]),
                    box: item.box,
                    breakBefore: first == 0 && item.canBreakBefore,
                    context: item.context,
                    spacing: item.box.spacing
                )
            }
            resume(at: item)
            let prefix = fragment(through: first)
            let kern = engine.kerning(from: precedingText, to: prefix.text)
            let available = width - used - kern - item.reserve
            if first == 0, measure(prefix) > available, let boundary = breakIndex(before: prefix) {
                wrap(at: boundary)
                continue
            }
            // Bracket the fitting prefix before bisecting. Measuring every
            // growing prefix would cache quadratic amounts of shaped text.
            var last = first
            var step = 1
            while last + step < ends.count, measure(fragment(through: last + step)) <= available {
                last += step
                step *= 2
            }
            var limit = min(last + step, ends.count)
            while last + 1 < limit {
                let mid = last + (limit - last) / 2
                if measure(fragment(through: mid)) <= available { last = mid } else { limit = mid }
            }
            let part = fragment(through: last)
            addUnbreakable(part, itemWidth: measure(part), doesWrap: true, kern: kern)
            first = last + 1
            start = ends[last]
            if first < ends.count { flush(.soft, then: .none) }
        }
    }

    private mutating func wrap(at boundary: Int) {
        let space = boundary < items.count && items[boundary].isSpace ? items[boundary] : nil
        let trailing = items[(boundary + (space == nil ? 0 : 1))...]
        items.removeSubrange(boundary...)
        used = lineWidth()
        flush(.soft, space: space)
        startLine(with: trailing)
        used = lineWidth()
    }

    /// A break before an atomic inline carries its enclosing opening
    /// edges to the next line. An edge alone cannot form a preceding line.
    private func breakIndex(before item: InlineItem) -> Int? {
        guard var index = item.canBreakBefore ? items.count : items.lastIndex(where: \.canBreakBefore)
        else { return nil }
        while index > 0, items[index - 1].isOpeningEdge { index -= 1 }
        if index > 0, items[index - 1].isSpace { index -= 1 }
        return index > 0 ? index : nil
    }

    enum LineBreak { case soft, forced, end }

    mutating func flush(
        _ reason: LineBreak,
        then next: TextSource.Separator = .space,
        space: InlineItem? = nil
    ) {
        defer {
            separator = reason == .soft ? next : .block
            if reason == .forced { skipBalance = false }
        }
        // CSS Text §4.1.2 removes collapsible line-end spaces before alignment.
        discardTrailingCollapsedSpace()
        closeClones()
        if reason == .soft && wrapStyle != .auto && !skipBalance {
            pending.append(InlineLine(items: items, width: used, separator: separator, spaceAfter: space))
            items = []
            used = 0
            if wrapStyle == .balance {
                // Never balance just a suffix of a long group of lines.
                if pending.count > Self.balanceLineLimit {
                    skipBalance = true
                    paintPending()
                }
            } else if pending.count == (wrapStyle == .pretty ? 4 : 3) {
                paint(pending.removeFirst())
            }
        } else if !pending.isEmpty {
            if !items.isEmpty { pending.append(InlineLine(items: items, width: used, separator: separator)) }
            if wrapStyle == .balance {
                if pending.count <= Self.balanceLineLimit, let lines = rebalancedLines() { pending = lines }
            } else {
                improveEnding()
            }
            paintPending()
        } else if reason == .forced || !items.isEmpty {
            paintCurrentLine()
            if let floats, !deferredFloats.isEmpty {
                for box in deferredFloats { engine.placeFloat(box, in: floats, at: cursor) }
                deferredFloats.removeAll(keepingCapacity: true)
            }
            if reason != .end { updateSpan() }
        }
        if reason == .end {
            transition(to: [])
            if !slicedBackgrounds.isEmpty {
                let resolved = resolveSlicedBackgrounds()
                container.lines = container.lines.splicingSlicedBackgrounds(from: resolved)
                if let lines = container.ellipsized?.lines {
                    container.ellipsized?.lines = lines.splicingSlicedBackgrounds(from: resolved)
                }
            }
            if clipsBackgroundsToText {
                container.lines = container.lines.map { $0.fillingTextMasks(from: fragmentText) }
                if let lines = container.ellipsized?.lines {
                    container.ellipsized?.lines = lines.map { $0.fillingTextMasks(from: fragmentText) }
                }
            }
        }
    }

    private mutating func paintPending() {
        for line in pending { paint(line) }
        pending.removeAll(keepingCapacity: true)
    }

    // Adjacent words and wrapped lines of one inline share the same surface.
    // Close only the groups that are no longer ancestors of the next run.
    private mutating func transition(to groups: [InlineContext.Group]) {
        var shared = 0
        while shared < min(openGroups.count, groups.count),
            openGroups[shared].group.box === groups[shared].box
        {
            shared += 1
        }
        while openGroups.count > shared {
            let (group, commandStart, sourceStart) = openGroups.removeLast()
            container.lines.isolate(group.effects, from: commandStart)
            if container.lines.count == commandStart {
                container.textSources.removeSubrange(sourceStart...)
            }
        }
        for group in groups.dropFirst(shared) {
            openGroups.append((group, container.lines.count, container.textSources.count))
        }
    }

    private mutating func improveEnding() {
        let final = pending.count - 1
        let minimum = width / 3
        guard final > 0, pending[final].width < minimum else { return }
        let ending = pending[final].items

        // A single trailing word may contain several independently painted runs.
        if wrapStyle == .pretty, !ending.contains(where: \.isSpace),
            let run = ending.lazy.compactMap(\.text).first,
            let lines = rebalancedLines(requiring: run)
        {
            pending = lines
            return
        }

        // Keep the local orphan repair for avoid-short-last-line and for
        // endings that cannot be scored as a single homogeneous text run.
        guard ending.count == 1, let box = ending[0].text?.box,
            engine.whitespaceMode(of: box).collapses
        else { return }
        for index in stride(from: final, through: max(1, final - 1), by: -1) {
            let source = pending[index - 1]
            let destination = pending[index]
            guard source.items.count >= 3,
                source.items.allSatisfy({ $0.box === box }),
                let word = source.items.last, word.text != nil,
                let space = source.spaceAfter, space.box === box,
                source.items[source.items.count - 2].isSpace
            else { break }

            // Restore the original separator and its pair adjustments.
            let oldSpace = source.items[source.items.count - 2]
            let advance = measure(word)
            let before = source.width - (measure(oldSpace) + advance)
            let after = destination.width + (measure(space) + advance)
            guard before >= minimum, after <= width else { break }
            if index != final, abs(before - after) >= abs(source.width - destination.width) { break }

            pending[index - 1].items.removeLast(2)
            pending[index - 1].width = before
            pending[index].items.insert(contentsOf: [word, space], at: 0)
            pending[index].width = after
        }
    }

    private typealias Word = (
        items: Range<Int>, start: Double, end: Double, cloned: (start: Double, end: Double)
    )

    // A word can cross inline boundaries. Measure on either side of
    // each collapsible space so a break drops both kerning adjustments.
    private func measuredWords(in text: [InlineItem], requiring reference: InlineText?) -> [Word]? {
        var words: [Word] = []
        var first = 0
        var wordStart: Double?
        var advance = 0.0
        var previous: InlineText?
        func add(_ items: Range<Int>, start: Double) {
            words.append((items, start, advance, clonedAdvances(around: text[items])))
        }
        for (index, item) in text.enumerated() {
            if case .edge = item {
                // Preserve paint-only edges in the word's item range without
                // counting them as text or interrupting the kerning pair.
                if reference != nil {
                    guard item.joinsText else { return nil }
                    continue
                }
                if first == index { wordStart = advance }
                if !item.joinsText { previous = nil }
                advance += measure(item)
                continue
            }
            guard let run = item.text else { return nil }
            if let reference, run.box !== reference.box {
                guard run.baselineRoot === reference.baselineRoot,
                    run.box.font == reference.box.font, run.box.lineHeight == reference.box.lineHeight,
                    run.box.spacing == reference.box.spacing
                else { return nil }
            }
            let mode = engine.whitespaceMode(of: item.box)
            guard mode.collapses && mode.wraps else { return nil }
            if item.isSpace {
                guard let start = wordStart else { return nil }
                add(first..<index, start: start)
                first = index + 1
                wordStart = nil
            }
            advance += engine.kerning(from: previous, to: run)
            if !item.isSpace && wordStart == nil { wordStart = advance }
            advance += measure(item)
            previous = run
        }
        guard let wordStart else { return nil }
        add(first..<text.count, start: wordStart)
        return words
    }

    /// The change in width when a line starts or ends with these items.
    private func clonedAdvances(around word: ArraySlice<InlineItem>) -> (start: Double, end: Double) {
        let end = word.last?.contextAfter?.clonedEdges?.end ?? 0
        var start = 0.0
        for item in word {
            guard item.context?.clonedEdges != nil else { break }
            if case .edge(.end, let context, _) = item, context.clones {
                start -= measure(item)
            } else {
                start += item.contextBefore?.clonedEdges?.start ?? 0
                break
            }
        }
        return (start, end)
    }

    private mutating func line(of content: ArraySlice<InlineItem>) -> [InlineItem] {
        startLine(with: content)
        closeClones()
        return items
    }

    private mutating func rebalancedLines(requiring reference: InlineText? = nil) -> [InlineLine]? {
        let lineCount = pending.count
        guard lineCount > 1 else { return nil }

        var text: [InlineItem] = []
        for (index, line) in pending.enumerated() {
            if index > 0 {
                guard let space = pending[index - 1].spaceAfter else { return nil }
                text.append(space)
                text.append(contentsOf: pending[index - 1].closedAfterSpace)
            }
            text.append(contentsOf: line.items.lazy.filter { !$0.isClonedEdge })
        }
        guard let words = measuredWords(in: text, requiring: reference) else { return nil }
        let wordCount = words.count
        guard wordCount > lineCount else { return nil }

        func usedWidth(from start: Int, to end: Int) -> Double {
            words[end - 1].end + words[end - 1].cloned.end - words[start].start + words[start].cloned.start
        }

        // Balance minimizes deviation from the natural mean, including
        // the last line. Pretty fills earlier lines and repairs the orphan.
        let balance = wrapStyle == .balance
        let target = balance ? pending.reduce(0.0) { $0 + $1.width } / Double(lineCount) : width
        func penalty(_ used: Double) -> Double { (target - used) * (target - used) }

        typealias Break = (cost: Double, start: Int)
        let unreachable: Break = (.infinity, 0)
        var breaks = Array(
            repeating: Array(repeating: unreachable, count: wordCount + 1),
            count: lineCount + 1
        )
        breaks[0][0] = (0, 0)
        for line in 1...lineCount {
            let isLast = line == lineCount
            let repairOrphan = isLast && !balance
            let earliestEnd = isLast ? wordCount : line
            let latestEnd = wordCount - (lineCount - line)
            for end in earliestEnd...latestEnd {
                let latestStart = end - (repairOrphan ? 2 : 1)
                for start in ((line - 1)...latestStart).reversed() {
                    let used = usedWidth(from: start, to: end)
                    guard used <= width else { continue }
                    let cost = breaks[line - 1][start].cost + (repairOrphan ? 0 : penalty(used))
                    if cost < breaks[line][end].cost { breaks[line][end] = (cost, start) }
                }
            }
        }
        let cost = breaks[lineCount][wordCount].cost
        guard cost.isFinite else { return nil }
        if balance, cost >= pending.reduce(0.0, { $0 + penalty($1.width) }) { return nil }

        var result: [InlineLine] = []
        var end = wordCount
        for line in (1...lineCount).reversed() {
            let start = breaks[line][end].start
            result.append(
                InlineLine(
                    items: self.line(
                        of: text[words[start].items.lowerBound..<words[end - 1].items.upperBound]
                    ),
                    width: usedWidth(from: start, to: end),
                    separator: pending[line - 1].separator
                )
            )
            end = start
        }
        return result.reversed()
    }

    private mutating func paint(_ line: InlineLine) {
        items = line.items
        separator = line.separator
        used = line.width
        paintCurrentLine()
    }

    private mutating func paintCurrentLine() {
        let (positions, height, baseline) = alignLine()
        let elide = used > width && container.overflow.clipsX && container["text-overflow"] == "ellipsis"
        if elide { transition(to: []) }
        let lineStart = container.lines.count
        var x = left + alignedX(for: used)
        let lineEnd = x + used
        // Find the closing edges before emitting backgrounds. A continued
        // inline has no opening edge on this line, so reopen its ancestors
        // in paint order at the first item's position.
        var ends: [ObjectIdentifier: Double] = [:]
        if let last = items.lastIndex(where: \.isClosingEdge) {
            var right = x
            var leading = 0.0
            for index in 0...last {
                let item = items[index]
                right += measure(item)
                if item.text != nil {
                    let trailing = engine.kerning(from: item.text, to: followingText(after: index)) / 2
                    right += leading + trailing
                    leading = trailing
                }
                if case .edge(.end, let context, _) = item {
                    ends[ObjectIdentifier(context.box)] = right - context.box.margin.right
                }
            }
        }
        // A box that continues on the next line ends inside its cloned ancestors.
        func endOfFragment(_ context: InlineContext) -> Double {
            ends[ObjectIdentifier(context.box)] ?? lineEnd - (context.parent?.clonedEdges?.end ?? 0)
        }
        func paintContinuations(before item: InlineItem, inside outer: InlineContext?) {
            var ancestors: [InlineContext] = []
            var current = item.contextBefore
            while let context = current, context !== outer {
                if context.decorated { ancestors.append(context) }
                current = context.parent
            }
            for context in ancestors.reversed() {
                let id = ObjectIdentifier(context.box)
                guard let position = positions[id] else { continue }
                paintFragment(
                    context,
                    from: x,
                    to: endOfFragment(context),
                    position: position,
                    slice: InlineSlice(start: false, end: ends[id] != nil)
                )
            }
        }
        if let first = items.first { paintContinuations(before: first, inside: nil) }
        // Round only at fragment boundaries. Words in one text node share
        // their fractional advance, even when drawn in separate commands.
        var fragmentStart = x
        var paintShift = 0.0
        var leading = 0.0
        for index in items.indices {
            let item = items[index]
            let box = item.box
            guard let position = positions[ObjectIdentifier(box)] else { continue }
            switch item {
            case .edge(let edge, let context, _):
                if edge == .start {
                    paintFragment(
                        context,
                        from: x + box.margin.left,
                        to: endOfFragment(context),
                        position: position,
                        slice: InlineSlice(start: true, end: ends[ObjectIdentifier(box)] != nil),
                        shift: paintShift
                    )
                }
                x += edge.advance(in: box)
                fragmentStart = x
                if edge == .start, item.isClonedEdge {
                    paintContinuations(before: items[index + 1], inside: context)
                }
            case .text(let string, _, _, let context, let spacing, let advanceWidth):
                if !openGroups.isEmpty || context?.groups.isEmpty == false {
                    transition(to: context?.groups ?? [])
                }
                let baseline = position.group.offset + position.baseline
                let next = followingText(after: index)
                // Split pair kerning between the two fragments. The second
                // glyph receives both halves, including its leading offset.
                let trailing = engine.kerning(from: item.text, to: next) / 2
                let paintX = x + paintShift + leading
                let visibleGroup =
                    openGroups.isEmpty || !openGroups.contains { $0.group.effects.isAlwaysTransparent }
                let boxOwner = cachedInteractionOwner(for: box.node)
                let owner = boxOwner ?? containerOwner
                let visible = visibleGroup && !box.isHidden
                let generated = box.node.parent?.tag == "#generated"
                var remaining = string.utf8.count
                let shadowStart = container.lines.count
                let advance = engine.textWidth(string, box: box, spacing: spacing, measured: advanceWidth) {
                    run,
                    font,
                    offset,
                    width in
                    let origin = CGPoint(x: paintX + offset, y: baseline)
                    let command = DrawCommand.text(
                        run,
                        font,
                        box.textInk,
                        origin: origin,
                        spacing: spacing
                    )
                    let ascent = CTFontGetAscent(font)
                    // Selection backgrounds meet at the logical edge even
                    // when the glyphs overlap it. Only adjust the outer runs.
                    let start = remaining == string.utf8.count && leading != 0 ? x : origin.x
                    remaining -= run.utf8.count
                    let end =
                        remaining == 0 && trailing != 0
                        ? x + leading + offset + width + trailing : origin.x + width
                    container.textSources.append(
                        TextSource(
                            node: ObjectIdentifier(box.node),
                            owner: owner,
                            command: command,
                            bounds: CGRect(
                                x: start,
                                y: origin.y - ascent,
                                width: end - start,
                                height: ascent + CTFontGetDescent(font)
                            ),
                            separator: separator,
                            selectable: visible && !generated && box.usedUserSelect != .none,
                            isVisible: visible,
                            styleSource: box
                        )
                    )
                    if visible && !generated { separator = .none }
                    container.lines.append(command)
                }
                let itemWidth = advance + leading + trailing
                appendTextDecorations(
                    for: box,
                    x: x,
                    baseline: baseline,
                    width: itemWidth
                )
                if visibleGroup {
                    let ink = container.lines[shadowStart...].map(\.opaqueSilhouette)
                    for stroke in ink {
                        if case .fill = stroke { container.textStrokes.append(stroke) }
                    }
                    var ancestor = clipsBackgroundsToText ? context : nil
                    while let inline = ancestor {
                        if let id = textFragments[ObjectIdentifier(inline.box)] { fragmentText[id] += ink }
                        ancestor = inline.parent
                    }
                }
                if let shadows = box.textShadows {
                    // CSS Text Decoration §4: shadows lie beneath the text and
                    // its decorations. Glyph shapes cast them at full strength,
                    // whatever the text's own alpha.
                    var group = container.lines[shadowStart...].map(\.opaqueSilhouette)
                    group.isolate(GroupEffects(opacity: 1, filters: [.shadows(shadows)]), from: 0)
                    container.lines.insert(contentsOf: group, at: shadowStart)
                }
                if let owner = boxOwner,
                    !container.decoratedInlines.contains(ObjectIdentifier(owner))
                {
                    container.interactionFragments.append(
                        (CGRect(x: x, y: cursor, width: itemWidth, height: height), owner)
                    )
                }
                x += itemWidth
                // A separating edge already advances x and starts a new fragment.
                if let next, startsTextFragment(item.text, next) {
                    let fragmentWidth = x - fragmentStart
                    paintShift += fragmentWidth.layoutUnit(.up) - fragmentWidth
                    fragmentStart = x
                }
                leading = trailing
            case .atomic(let box, _):
                separator = .block
                let itemWidth = measure(item)
                let outerTop = position.group.offset + position.top
                box.frame.origin = CGPoint(x: x + box.margin.left, y: outerTop + box.margin.top)
                var ancestor = clipsBackgroundsToText ? item.contextBefore : nil
                while let inline = ancestor {
                    if let id = textFragments[ObjectIdentifier(inline.box)] {
                        let local = box.positionedFrame(at: .zero, parentSize: container.frame.size)
                        fragmentText[id] += box.textSilhouettes(at: box.scrolledContent(in: local).origin)
                    }
                    ancestor = inline.parent
                }
                if let owner = cachedInteractionOwner(for: box.node) {
                    container.interactionFragments.append((box.frame, owner))
                }
                x += itemWidth
                fragmentStart = x
                paintShift = 0
            }
        }
        if elide {
            transition(to: [])
            if container.ellipsized == nil {
                container.ellipsized = EllipsizedContent(lines: Array(container.lines[..<lineStart]))
            }
            appendEllipsizedLine(from: lineStart, baseline: baseline)
        } else if container.ellipsized != nil {
            transition(to: [])
            container.ellipsized?.lines.append(contentsOf: container.lines[lineStart...])
        }
        maxLineEnd = max(maxLineEnd, x)
        cursor += height
        items.removeAll(keepingCapacity: true)
        used = 0
    }

    private mutating func paintFragment(
        _ context: InlineContext,
        from left: Double,
        to right: Double,
        position: InlinePosition,
        slice: InlineSlice,
        shift: Double = 0
    ) {
        let box = context.box
        transition(to: context.groups)
        let metrics = box.fontMetrics
        let baseline = position.group.offset + position.baseline
        let rect = CGRect(
            x: left,
            y: baseline - metrics.ascent - box.padding.top - box.border.top,
            width: max(0, right - left),
            height: metrics.ascent + metrics.descent + box.padding.vertical + box.border.vertical
        )
        guard !rect.isEmpty else { return }
        if let owner = cachedInteractionOwner(for: box.node) {
            container.decoratedInlines.insert(ObjectIdentifier(box.node))
            container.interactionFragments.append((rect, owner))
        }
        guard !box.isHidden else { return }
        let space = PaintSpace(scale: engine.scale)
        let painted = rect.offsetBy(dx: shift, dy: 0)
        let radii = box.cornerRadii(in: painted.size, slice: slice)
        // The text of this fragment follows its background.
        let fragment = fragmentText.count
        if box["background-clip"].lowercased().contains("text") {
            fragmentText.append([])
            textFragments[ObjectIdentifier(box)] = fragment
        }
        if !box.clonesDecoration, !slice.start || !slice.end, box.hasBackgroundImage {
            let id = slicedBackgrounds.count
            slicedBackgrounds.append(
                SlicedBackground(
                    box: box,
                    painted: painted,
                    radii: radii,
                    slice: slice,
                    textFragment: fragment
                )
            )
            slicedGroups[ObjectIdentifier(box), default: []].append(id)
            let bounds = space.snapped(painted)
            var placeholder = GroupEffects(opacity: 1)
            placeholder.mask = GroupMask(commands: [], bounds: bounds, clip: bounds, fragment: -(id + 1))
            container.lines.append(.group(bounds: bounds, effects: placeholder, commands: []))
        } else {
            engine.paintBackground(
                box,
                rect: painted,
                in: space,
                radii: radii,
                slice: slice,
                unclipped: true,
                textMask: { GroupMask(commands: [], bounds: $0, clip: $0, fragment: fragment) },
                commands: &container.lines
            )
        }
        let bounds = space.snapped(painted)
        box.paintBorder(
            in: bounds,
            radii: radii,
            slice: slice,
            viewport: bounds,
            scale: engine.scale,
            commands: &container.lines
        )
    }

    private func resolveSlicedBackgrounds() -> [[DrawCommand]] {
        var resolved = Array(repeating: [DrawCommand](), count: slicedBackgrounds.count)
        let space = PaintSpace(scale: engine.scale)
        for indices in slicedGroups.values {
            let totalWidth = indices.reduce(0.0) { $0 + slicedBackgrounds[$1].painted.width }
            let rtl = slicedBackgrounds[indices[0]].box["direction"].lowercased() == "rtl"
            var before = 0.0
            for index in indices {
                let entry = slicedBackgrounds[index]
                let width = entry.painted.width
                let after = totalWidth - before - width
                let offset = rtl ? after : before
                let positioning = CGRect(
                    x: entry.painted.minX - offset,
                    y: entry.painted.minY,
                    width: totalWidth,
                    height: entry.painted.height
                )
                var commands: [DrawCommand] = []
                engine.paintBackground(
                    entry.box,
                    rect: entry.painted,
                    in: space,
                    radii: entry.radii,
                    slice: entry.slice,
                    positioningRect: positioning,
                    unclipped: true,
                    textMask: {
                        GroupMask(commands: [], bounds: $0, clip: $0, fragment: entry.textFragment)
                    },
                    commands: &commands
                )
                resolved[index] = commands
                before += width
            }
        }
        return resolved
    }

    // CSS Overflow 3 §6.1. The block supplies the marker's font, color and
    // baseline, even when the last visible glyph belongs to a styled span.
    private func appendEllipsizedLine(from start: Int, baseline: Double) {
        var markerFont = container.font
        let markerWidth = engine.textWidth("…", box: container) { _, font, _, _ in markerFont = font }
        let rtl = container["direction"] == "rtl" && !items.contains(where: \.isAtomic)
        let edge = rtl ? left + width : left
        let limit = width - markerWidth
        var retained = 0.0
        var firstText = items.first?.isAtomic != true
        for (index, item) in items.enumerated() where item.isAtomic {
            let box = item.box
            let end = box.frame.maxX + box.margin.right - left
            if index == 0 || end <= limit {
                retained = max(retained, end)
            } else {
                container.ellipsized?.hidden.insert(ObjectIdentifier(box))
            }
        }

        func truncate(_ commands: ArraySlice<DrawCommand>) -> [DrawCommand] {
            var visible: [DrawCommand] = []
            let ordered = rtl ? ArraySlice(commands.reversed()) : commands
            for command in ordered {
                switch command {
                case .text(let string, let font, let color, var origin, let spacing):
                    if !rtl, !firstText, origin.x - left >= limit { continue }
                    let advance = engine.runWidth(string, font: font, spacing: spacing)
                    let offset = rtl ? used - (origin.x - left) - advance : origin.x - left
                    let remaining = limit - offset
                    let keepFirst = firstText
                    firstText = false
                    guard remaining > 0 || keepFirst else { continue }
                    var painted = string
                    var length = advance
                    if length > remaining {
                        painted = fittingText(
                            string,
                            font: font,
                            spacing: spacing,
                            available: remaining,
                            rtl: rtl,
                            keepFirst: keepFirst
                        )
                        guard !painted.isEmpty else { continue }
                        length = engine.runWidth(painted, font: font, spacing: spacing)
                    }
                    retained = max(retained, offset + length)
                    if rtl { origin.x = edge - offset - length }
                    visible.append(.text(painted, font, color, origin: origin, spacing: spacing))
                case .fill(var rect, let color, let radii):
                    // Inline fills are decorations belonging to the preceding run.
                    if rtl {
                        rect.origin.x += width - used
                        let right = rect.maxX
                        rect.origin.x = max(rect.minX, edge - limit)
                        rect.size.width = right - rect.origin.x
                    } else {
                        rect.size.width = min(rect.width, edge + retained - rect.minX)
                    }
                    if rect.size.width > 0 { visible.append(.fill(rect, color, radii: radii)) }
                case .group(_, let effects, let children):
                    if let id = effects.mask?.fragment, id < 0 {
                        visible.append(command)
                        continue
                    }
                    let group = visible.count
                    // A shadow repeats the run that follows it and must not
                    // claim the first run's right to stay visible.
                    let first = firstText
                    visible.append(contentsOf: truncate(children[...]))
                    visible.isolate(effects, from: group)
                    if effects.paintsOnlyShadows { firstText = first }
                default: visible.append(command)
                }
            }
            if rtl { visible.reverse() }
            return visible
        }
        let visible = truncate(container.lines[start...])
        container.ellipsized?.lines.append(contentsOf: visible)
        guard retained < width else { return }
        let x = rtl ? edge - retained - markerWidth : edge + retained
        container.ellipsized?.lines.append(
            .text(
                "…",
                markerFont,
                container.textInk,
                origin: CGPoint(x: x, y: baseline),
                spacing: container.spacing
            )
        )
    }

    private func fittingText(
        _ text: String,
        font: CTFont,
        spacing: TextSpacing,
        available: Double,
        rtl: Bool,
        keepFirst: Bool
    ) -> String {
        let line = CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: spacing))
        let runs = CTLineGetGlyphRuns(line) as NSArray
        let reversed = runs.count > 0 && CTRunGetStatus(runs[0] as! CTRun).contains(.rightToLeft)
        func fragment(_ count: Int) -> String {
            String(rtl == reversed ? text.prefix(count) : text.suffix(count))
        }
        // Swift Character boundaries protect composed sequences. Measure
        // shaped fragments because kerning can change at the new edge.
        var low = keepFirst ? 1 : 0
        var high = text.count
        while low < high {
            let mid = (low + high + 1) / 2
            if engine.runWidth(fragment(mid), font: font, spacing: spacing) <= available {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return fragment(low)
    }

    private var precedingText: InlineText? { items.last { !$0.joinsText }?.text }

    private func followingText(after index: Int) -> InlineText? {
        items[(index + 1)...].first { !$0.joinsText }?.text
    }

    private func lineWidth() -> Double {
        var previous: InlineText?
        var total = 0.0
        for item in items {
            if item.joinsText { continue }
            total += engine.kerning(from: previous, to: item.text) + measure(item)
            previous = item.text
        }
        return total
    }

    private func measure(_ item: InlineItem) -> Double {
        switch item {
        case .text(let string, let box, _, _, let spacing, let advanceWidth):
            return advanceWidth ?? engine.textWidth(string, box: box, spacing: spacing)
        case .edge(let edge, let context, _): return edge.advance(in: context.box)
        case .atomic(let box, _):
            // Atomic layout ran before measuring. A zero size, including an
            // empty inline-block without a native appearance, is meaningful.
            return box.frame.width + box.margin.horizontal
        }
    }

    private func alignedX(for used: Double) -> Double {
        switch container["text-align"].lowercased() {
        case "right", "end": return max(0, width - used)
        case "center": return max(0, (width - used) / 2)
        default: return 0
        }
    }

    /// Resolve every box once in its nearest aligned subtree. A top or bottom
    /// alignment starts a separate subtree whose whole bounds meet the line edge.
    private func alignLine() -> (
        positions: [ObjectIdentifier: InlinePosition], height: Double, baseline: Double
    ) {
        let root = AlignedSubtree(.baseline)
        let strut = container.fontMetrics.baseline(lineHeight: container.lineHeight)
        root.include(top: -strut, height: container.lineHeight)
        var edges: [AlignedSubtree] = []
        var positions: [ObjectIdentifier: InlinePosition] = [:]

        func place(_ box: Box, context: InlineContext?, atomic: Bool) -> InlinePosition {
            let id = ObjectIdentifier(box)
            if let position = positions[id] { return position }

            let parent: Box
            let parentPosition: InlinePosition
            if let context {
                parent = context.box
                parentPosition = place(parent, context: context.parent, atomic: false)
            } else {
                parent = container
                parentPosition = InlinePosition(group: root, top: -strut, baseline: 0)
            }

            let height = atomic ? box.frame.height + box.margin.vertical : box.lineHeight
            let baseline = atomic ? inlineBaseline(box) : box.fontMetrics.baseline(lineHeight: height)
            var group = parentPosition.group
            let top: Double
            let alignment = box["vertical-align"].lowercased()
            switch alignment {
            case "middle":
                top = parentPosition.baseline - (xHeight(of: parent) + height) / 2
            case "text-top":
                top = parentPosition.baseline - parent.fontMetrics.ascent
            case "text-bottom":
                top = parentPosition.baseline + parent.fontMetrics.descent - height
            case "top", "bottom":
                group = AlignedSubtree(alignment == "top" ? .top : .bottom)
                edges.append(group)
                top = 0
            default:
                let raise = alignment.isEmpty ? 0 : box.length(alignment, box.lineHeight) ?? 0
                top = parentPosition.baseline - baseline - raise
            }
            group.include(top: top, height: height)
            let position = InlinePosition(group: group, top: top, baseline: top + baseline)
            positions[id] = position
            return position
        }

        for item in items {
            if case .edge(_, let context, _) = item {
                _ = place(context.box, context: context.parent, atomic: false)
            } else {
                _ = place(item.box, context: item.context, atomic: item.isAtomic)
            }
        }
        var height = root.height
        var above = -root.top
        for edge in edges {
            height = max(height, edge.height)
            if edge.alignment == .bottom { above = max(above, edge.height - root.bottom) }
        }
        root.offset = cursor + above
        for edge in edges {
            edge.offset = cursor + (edge.alignment == .top ? -edge.top : height - edge.bottom)
        }
        return (positions, height, root.offset)
    }

    private func xHeight(of box: Box) -> Double {
        // Layout uses a 1/64 CSS-pixel grid; quantize the font metric when it
        // becomes an alignment distance, like other resolved layout lengths.
        Double(CTFontGetXHeight(box.font)).layoutUnit(.toNearestOrAwayFromZero, scale: engine.scale)
    }

    private func inlineBaseline(_ box: Box) -> Double {
        let height = box.frame.height
        if let baseline = box.textControlBaseline { return box.margin.top + baseline }
        if box.display == "inline-flex" || box.display == "inline-grid", let first = box.firstBaseline {
            return box.margin.top + first
        }
        if box.display == "inline-block", !box.overflow.clipsY {
            if let baseline = box.lines.textBaseline(last: true) {
                return box.margin.top + box.padding.top + box.border.top + box.flowOffsetY + baseline
            }
        }
        return height + box.margin.vertical
    }

    private mutating func append(_ item: InlineItem, width: Double) {
        items.append(item)
        used += width
    }

    private var trailingCollapsedSpace: (index: Int, advance: Double)? {
        guard let index = items.lastIndex(where: { !$0.isClosingEdge }),
            items[index].isSpace, engine.whitespaceMode(of: items[index].box).collapses
        else { return nil }
        let last = items[index]
        let previous = items[..<index].last { !$0.joinsText }?.text
        return (index, measure(last) + engine.kerning(from: previous, to: last.text))
    }

    private mutating func discardTrailingCollapsedSpace() {
        guard let space = trailingCollapsedSpace else { return }
        items.remove(at: space.index)
        used -= space.advance
    }

    private func breakText(
        _ text: String,
        box: Box,
        width: Double,
        indent: Double,
        hangingIndent: Double
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        let attributed = NSMutableAttributedString(string: "")
        box.fontCascade.forEachRun(in: text) { run, font in
            attributed.append(attributedText(run, font: font, spacing: box.spacing))
        }
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length
        var start = 0
        var result: [String] = []
        while start < length {
            let available = max(0, width - (start == 0 ? indent : hangingIndent))
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, available))
            let end = min(length, start + count)
            guard let range = Range(NSRange(location: start, length: end - start), in: text) else { break }
            result.append(String(text[range]))
            start = end
        }
        return result
    }

    private func appendTextDecorations(for box: Box, x: Double, baseline: Double, width: Double) {
        let decoration = box["text-decoration"]
        let line = box["text-decoration-line"]
        guard width > 0, !decoration.isEmpty || !line.isEmpty else { return }
        if decoration.isEmpty && line == "none" { return }
        let declaration: String
        if decoration.isEmpty {
            declaration = line.lowercased()
        } else if line.isEmpty {
            declaration = decoration.lowercased()
        } else {
            declaration = (decoration + " " + line).lowercased()
        }
        let underline = declaration.contains("underline")
        let strike = declaration.contains("line-through")
        guard underline || strike, !declaration.contains("none") else { return }
        let color = parseColor(box["text-decoration-color"]) ?? box.color
        // CSS Text Decoration §2.4 rounds strokes in device pixels. For auto,
        // choose a tenth of an em, as in Blink's TextDecorationThickness.
        let scale = engine.scale
        let requested = box["text-decoration-thickness"]
        let thicknessPixels: Double
        if requested.lowercased() == "from-font", CTFontGetUnderlineThickness(box.font) > 0 {
            thicknessPixels = (CTFontGetUnderlineThickness(box.font) * scale).rounded()
        } else if let length = box.length(requested, box.fontSize), length >= 0 {
            thicknessPixels = (length * scale).rounded()
        } else {
            thicknessPixels = box.fontSize * scale / 10
        }
        let thickness = max(1, thicknessPixels.rounded(.down)) / scale
        if underline {
            let offset = box.value("text-underline-offset", box.fontSize)
            let gap = max(1, ceil(thicknessPixels / 2)) / scale
            let distance: Double
            switch box["text-underline-position"].lowercased() {
            case "from-font":
                distance = -CTFontGetUnderlinePosition(box.font) + (offset ?? 0)
            case "under":
                distance = box.fontMetrics.descent + (offset ?? gap)
            default:
                distance = offset ?? gap
            }
            let position = baseline + (distance * scale).rounded() / scale
            container.lines.append(
                .fill(CGRect(x: x, y: position, width: width, height: thickness), color, radius: 0)
            )
        }
        if strike {
            let position = baseline - Double(CTFontGetXHeight(box.font)) * 0.35
            container.lines.append(
                .fill(CGRect(x: x, y: position, width: width, height: thickness), color, radius: 0)
            )
        }
    }

    private mutating func cachedInteractionOwner(for node: DOM.Node) -> DOM.Node? {
        if let last = lastOwnerNode {
            if last === node { return lastOwner }
            let id = ObjectIdentifier(node)
            if let cached = ownerCache[id] {
                lastOwnerNode = node
                lastOwner = cached
                return cached
            }
            if ownerCache.isEmpty {
                ownerCache[ObjectIdentifier(last)] = lastOwner
            }
            let owner = Self.interactionOwner(for: node)
            ownerCache[id] = owner
            lastOwnerNode = node
            lastOwner = owner
            return owner
        }
        let owner = Self.interactionOwner(for: node)
        lastOwnerNode = node
        lastOwner = owner
        return owner
    }

    private static func interactionOwner(for node: DOM.Node) -> DOM.Node? {
        var current: DOM.Node? = node
        while let candidate = current {
            if !candidate.tag.hasPrefix("#") { return candidate }
            current = candidate.parent
        }
        return nil
    }
}

extension Box {
    /// The used `text-shadow` list, or nil when the text casts no shadow. CSS
    /// Text Decoration §4 takes the blur radius from the Backgrounds rule:
    /// a Gaussian with a standard deviation of half the radius.
    var textShadows: [CastShadow]? {
        let value = self["text-shadow"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.lowercased() != "none", value.last != "," else { return nil }
        var shadows: [CastShadow] = []
        for entry in splitTopLevel(value, separator: ",") {
            // The color may precede or follow the two or three adjacent lengths.
            var sizes: [Double] = []
            var ink: Color?
            var closed = false
            for token in splitWhitespace(entry) {
                if let size = length(token, 0) {
                    guard !closed, sizes.count < 3 else { return nil }
                    sizes.append(size)
                } else {
                    guard ink == nil else { return nil }
                    if token.lowercased() == "currentcolor" {
                        ink = color
                    } else if let parsed = parseColor(token) {
                        ink = parsed
                    } else {
                        return nil
                    }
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
}

extension Box {
    /// Compatibility §5.3.2: glyphs use the fill color, which follows `color` initially.
    var textInk: Color {
        let value = self["-webkit-text-fill-color"]
        if !value.isEmpty, value.lowercased() != "currentcolor", let fill = parseColor(value) { return fill }
        return visitedInk ?? color
    }
}

extension Array where Element == DrawCommand {
    fileprivate func splicingSlicedBackgrounds(from backgrounds: [[DrawCommand]]) -> [DrawCommand] {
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
    fileprivate func fillingTextMasks(from text: [[DrawCommand]]) -> DrawCommand {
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

    /// The command with opaque ink, so its shape casts a full-strength shadow.
    var opaqueSilhouette: DrawCommand {
        switch self {
        case .text(let text, let font, var color, let origin, let spacing):
            color.w = 1
            return .text(text, font, color, origin: origin, spacing: spacing)
        case .fill(let rect, var color, let radii):
            color.w = 1
            return .fill(rect, color, radii: radii)
        default:
            return self
        }
    }
}
