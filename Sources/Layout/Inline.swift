import CSS
import CoreText
import DOM
import Foundation
import Graphics

private typealias InlineText = (text: String, box: Box, baselineRoot: Box?)

extension Engine {
    /// Max-content measurement takes forced breaks only. Defer a collapsed
    /// space until the next run, including across inline element boundaries.
    func preferredInlineWidth(of box: Box, width: Double, percentagesAreAuto: Bool) -> Double {
        var maximum = 0.0
        var line = 0.0
        var pendingSpace: Double?
        var previous: InlineText?

        func finishLine() {
            maximum = max(maximum, line)
            line = 0
            pendingSpace = nil
            previous = nil
        }
        func append(_ advance: Double, text: InlineText? = nil) {
            if let pendingSpace { line += pendingSpace }
            pendingSpace = nil
            line += advance + kerning(from: previous, to: text)
            previous = text
        }
        func visit(_ item: Box, baselineRoot: Box? = nil) {
            if item.node.tag == "#text" {
                for piece in inlinePieces(item, mode: whitespaceMode(of: item)) {
                    switch piece {
                    case .break: finishLine()
                    case .space(let left, let right):
                        if line > 0, pendingSpace == nil {
                            let spacing = spaceSpacing(in: item, left: left, right: right)
                            let space = (" ", item, baselineRoot)
                            pendingSpace =
                                textWidth(" ", box: item, spacing: spacing)
                                + kerning(from: previous, to: space)
                            previous = space
                        }
                    case .word(let word): append(textWidth(word, box: item), text: (word, item, baselineRoot))
                    }
                }
            } else if item.node.tag == "br" {
                finishLine()
            } else if item.isInlineContainer, floatSide(of: item) == nil {
                prepare(item, width: width)
                let edges = item.extras.width + item.margin.horizontal
                if edges != 0 { append(edges) }
                let root = item.changesBaseline ? item : baselineRoot
                for child in item.children where !child.outOfFlow { visit(child, baselineRoot: root) }
            } else {
                let advance =
                    intrinsic(item, width: width, percentagesAreAuto: percentagesAreAuto)
                    + item.margin.horizontal
                if item.display.hasPrefix("inline") {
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
        return max(maximum, line)
    }

    /// Use the same text transformation and break opportunities as line layout.
    func minimumTextWidth(_ box: Box) -> Double {
        let mode = whitespaceMode(of: box)
        guard mode.wraps else { return preferredInlineWidth(of: box, width: 0, percentagesAreAuto: true) }
        let breakWithinWords = box.canBreakLongWords(minContent: true)
        var width = 0.0
        for piece in inlinePieces(box, mode: mode) {
            guard case .word(let word) = piece else { continue }
            if breakWithinWords {
                for cluster in word {
                    width = max(width, textWidth(String(cluster), box: box))
                }
            } else {
                width = max(width, textWidth(word, box: box))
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
        onRun: (String, CTFont, Double, Double) -> Void = { _, _, _, _ in }
    ) -> Double {
        var advance = 0.0
        box.fontCascade.forEachRun(in: text) { run, font in
            let width = runWidth(run, font: font, spacing: spacing ?? box.spacing)
            onRun(run, font, advance, width)
            advance += width
        }
        return advance
    }

    // A collapsed separator keeps its pair kerning until the line breaks there.
    // Attach both pair adjustments to the space so trimming it removes them.
    // Only measure adjacent clusters, reusing the bounded text width cache.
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
        let shouldCache = text.utf8.count <= Self.textMeasurementStringLimit
        let key =
            shouldCache
            ? TextMeasurementKey(text: text, font: font, spacing: spacing)
            : nil
        return measurement(key) {
            let attributed = attributedText(text, font: font, spacing: spacing)
            let line = CTLineCreateWithAttributedString(attributed)
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
    }

    private func measurement(_ key: TextMeasurementKey?, compute: () -> Double) -> Double {
        if let key, let width = textMeasurements[key] { return width }
        let width = compute()
        guard let key else { return width }
        if textMeasurements.count >= Self.textMeasurementLimit {
            textMeasurements.removeAll(keepingCapacity: true)
        }
        textMeasurements[key] = width
        return width
    }

    /// Lay out an inline formatting context. `y` is the first line's block
    /// coordinate within the containing box's content area.
    @discardableResult
    func inline(
        _ children: [(Box, InlineContext?)],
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
                    output.flush(.forced)
                    collapsingSpace = true
                case .space(let left, let right):
                    if mode.collapses && collapsingSpace { continue }
                    let spacing = spaceSpacing(in: box, left: left, right: right)
                    output.add(.text(" ", box: box, breakBefore: true, context: context, spacing: spacing))
                    collapsingSpace = mode.collapses
                case .word(let value):
                    output.add(
                        .text(
                            value,
                            box: box,
                            breakBefore: output.items.last?.isAtomic == true,
                            context: context,
                            spacing: box.spacing
                        )
                    )
                    collapsingSpace = false
                }
            }
        }

        for (item, context) in children {
            if item.node.tag == "#text" {
                addText(item, context: context)
            } else if item.node.tag == "br" {
                output.flush(.forced)
                collapsingSpace = true
            } else {
                output.add(.atomic(item, context: context))
                collapsingSpace = false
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

    private func textTransform(_ text: String, style: String) -> String {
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

    private func inlinePieces(_ box: Box, mode: InlineWhitespace) -> [InlinePiece] {
        let input = textTransform(box.node.data, style: box["text-transform"])
        var result: [InlinePiece] = []
        var word = ""
        var space = ""

        func finishWord() {
            if !word.isEmpty {
                result.append(.word(word))
                word = ""
            }
        }
        func finishSpace(before next: Character? = nil) {
            if !space.isEmpty {
                if mode.collapses {
                    let previous: Character?
                    if case .word(let value) = result.last { previous = value.last } else { previous = nil }
                    result.append(.space(previous, next))
                } else {
                    result.append(.word(space))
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

private struct InlineWhitespace {
    let collapse: String
    let wrapMode: String

    init(collapse: String, wrapMode: String) {
        self.collapse = collapse.isEmpty ? "collapse" : collapse.lowercased()
        self.wrapMode = wrapMode.lowercased()
    }

    var collapses: Bool { collapse == "collapse" || collapse == "preserve-breaks" }
    var preservesNewlines: Bool {
        collapse == "preserve" || collapse == "preserve-breaks" || collapse == "break-spaces"
    }
    var wraps: Bool { wrapMode != "nowrap" }
}

private enum InlinePiece {
    case word(String)
    case space(Character?, Character?)
    case `break`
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

    init(_ box: Box, parent: InlineContext?) {
        self.box = box
        self.parent = parent
        baselineRoot = box.changesBaseline ? box : parent?.baselineRoot
        var groups = parent?.groups ?? []
        if let effects = box.groupEffects {
            groups.append(Group(box: box, effects: effects))
        }
        self.groups = groups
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
    case text(String, box: Box, breakBefore: Bool, context: InlineContext?, spacing: TextSpacing)
    case atomic(Box, context: InlineContext?)

    var text: InlineText? {
        guard case .text(let string, let box, _, let context, _) = self else { return nil }
        return (string, box, context?.baselineRoot)
    }

    var box: Box {
        switch self {
        case .text(_, let box, _, _, _), .atomic(let box, _): return box
        }
    }

    var isAtomic: Bool {
        if case .atomic = self { return true }
        return false
    }

    var isSpace: Bool {
        if case .text(" ", _, _, _, _) = self { return true }
        return false
    }

    var canBreakBefore: Bool {
        switch self {
        case .text(_, _, let allowed, _, _): return allowed
        case .atomic: return true
        }
    }

    var context: InlineContext? {
        switch self {
        case .text(_, _, _, let context, _), .atomic(_, let context): return context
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
    var cursor: Double
    private(set) var maxLineEnd = 0.0
    private let floats: Engine.FloatContext?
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

    init(engine: Engine, container: Box, y: Double, width: Double, floats: Engine.FloatContext?) {
        self.engine = engine
        self.container = container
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

    mutating func add(_ item: InlineItem) {
        if case .atomic(let box, _) = item, box.frame.size == .zero {
            // Atomic inline boxes establish their own formatting context. Text
            // nodes never reach this path, which prevents recursive text layout.
            engine.layout(box, width: width)
        }
        let itemWidth = measure(item)
        let doesWrap = engine.whitespaceMode(of: item.box).wraps
        if doesWrap, items.isEmpty, itemWidth > width, width > 0, item.box.canBreakLongWords(),
            case .text(let text, let box, _, let context, let spacing) = item
        {
            let fragments = breakText(text, box: box, width: width)
            for (index, fragment) in fragments.enumerated() {
                let part = InlineItem.text(
                    fragment,
                    box: box,
                    breakBefore: false,
                    context: context,
                    spacing: spacing
                )
                append(part, width: measure(part))
                if index + 1 < fragments.count {
                    flush(.soft, then: .none)
                }
            }
            return
        }
        let kern = engine.kerning(from: items.last?.text, to: item.text)
        if doesWrap, !items.isEmpty, used + kern + itemWidth > width {
            if item.isSpace {
                // A collapsed space at the beginning of a wrapped line is
                // discarded by CSS whitespace processing.
                flush(.soft, space: item)
                return
            }
            if item.canBreakBefore {
                flush(.soft)
            } else if let boundary = items.lastIndex(where: \.canBreakBefore), boundary > 0 {
                let boundaryItem = items[boundary]
                let trailing: [InlineItem]
                if boundaryItem.isSpace {
                    trailing = Array(items[(boundary + 1)...])
                } else {
                    trailing = Array(items[boundary...])
                }
                items.removeSubrange(boundary...)
                used = lineWidth()
                flush(.soft, space: boundaryItem.isSpace ? boundaryItem : nil)
                items = trailing
                used = lineWidth()
            } else if item.box.canBreakLongWords() {
                flush(.soft, then: .none)
            }
        }
        // An unbreakable first item that cannot fit next to a float
        // starts on the next available line below a float edge.
        if let floats, items.isEmpty {
            while itemWidth > width, width < floats.width, let bottom = floats.nextBottom(after: cursor) {
                cursor = bottom
                updateSpan()
            }
        }
        append(item, width: itemWidth + (items.isEmpty ? 0 : kern))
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
            if reason != .end { updateSpan() }
        }
        if reason == .end { transition(to: []) }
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
        guard final > 0, pending[final].width < minimum, pending[final].items.count == 1,
            case .text(_, let box, _, _, _) = pending[final].items[0],
            engine.whitespaceMode(of: box).collapses
        else { return }

        if wrapStyle == .pretty, let lines = rebalancedLines(requiring: box) {
            pending = lines
            return
        }

        // Keep the local orphan repair for avoid-short-last-line and for
        // endings that cannot be scored as a single homogeneous text run.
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

    private typealias Word = (items: Range<Int>, start: Double, end: Double)

    // A word can cross inline boundaries. Measure on either side of
    // each collapsible space so a break drops both kerning adjustments.
    private func measuredWords(in text: [InlineItem], requiring box: Box?) -> [Word]? {
        var words: [Word] = []
        var first = 0
        var wordStart = 0.0
        var advance = 0.0
        var previous: InlineText?
        for (index, item) in text.enumerated() {
            guard let run = item.text, box == nil || item.box === box else { return nil }
            let mode = engine.whitespaceMode(of: item.box)
            guard mode.collapses && mode.wraps else { return nil }
            if item.isSpace {
                guard first < index else { return nil }
                words.append((first..<index, wordStart, advance))
                first = index + 1
            }
            advance += engine.kerning(from: previous, to: run)
            if first == index { wordStart = advance }
            advance += measure(item)
            previous = run
        }
        guard first < text.count else { return nil }
        words.append((first..<text.count, wordStart, advance))
        return words
    }

    private func rebalancedLines(requiring box: Box? = nil) -> [InlineLine]? {
        let lineCount = pending.count
        // The search compares pairs of break opportunities. Limit the
        // text to 128 words including their intervening spaces.
        guard lineCount > 1, pending.reduce(0, { $0 + $1.items.count + 1 }) <= 256 else { return nil }

        var text: [InlineItem] = []
        for (index, line) in pending.enumerated() {
            if index > 0 {
                guard let space = pending[index - 1].spaceAfter else { return nil }
                text.append(space)
            }
            text.append(contentsOf: line.items)
        }
        guard let words = measuredWords(in: text, requiring: box) else { return nil }
        let wordCount = words.count
        guard wordCount > lineCount else { return nil }

        func usedWidth(from start: Int, to end: Int) -> Double {
            words[end - 1].end - words[start].start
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
                    items: Array(text[words[start].items.lowerBound..<words[end - 1].items.upperBound]),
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
        // Round only at fragment boundaries. Words in one text node share
        // their fractional advance, even when drawn in separate commands.
        var fragmentStart = x
        var paintShift = 0.0
        var leading = 0.0
        for index in items.indices {
            let item = items[index]
            let position = positions[index]
            let box = item.box
            switch item {
            case .text(let string, _, _, let context, let spacing):
                if !openGroups.isEmpty || context?.groups.isEmpty == false {
                    transition(to: context?.groups ?? [])
                }
                let baseline = position.group.offset + position.baseline
                let next = index + 1 < items.count ? items[index + 1].text : nil
                // Split pair kerning between the two fragments. The second
                // glyph receives both halves, including its leading offset.
                let trailing = engine.kerning(from: item.text, to: next) / 2
                let paintX = x + paintShift + leading
                let visibleGroup = !openGroups.contains { $0.group.effects.opacity == 0 }
                let owner = interactionOwner(for: box.node) ?? interactionOwner(for: container.node)
                let visible = visibleGroup && !["hidden", "collapse"].contains(box["visibility"])
                let generated = box.node.parent?.tag == "#generated"
                var remaining = string.utf8.count
                let advance = engine.textWidth(string, box: box, spacing: spacing) {
                    run,
                    font,
                    offset,
                    width in
                    let origin = CGPoint(x: paintX + offset, y: baseline)
                    let command = DrawCommand.text(run, font, box.color, origin: origin, spacing: spacing)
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
                if let owner = interactionOwner(for: box.node) {
                    container.interactionFragments.append(
                        (CGRect(x: x, y: cursor, width: itemWidth, height: height), owner)
                    )
                }
                x += itemWidth
                if next?.box !== box {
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
                if let owner = interactionOwner(for: box.node) {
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
                    let group = visible.count
                    visible.append(contentsOf: truncate(children[...]))
                    visible.isolate(effects, from: group)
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
                container.color,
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

    private func lineWidth() -> Double {
        var previous: InlineText?
        var total = 0.0
        for item in items {
            total += engine.kerning(from: previous, to: item.text) + measure(item)
            previous = item.text
        }
        return total
    }

    private func measure(_ item: InlineItem) -> Double {
        switch item {
        case .text(let string, let box, _, _, let spacing):
            return engine.textWidth(string, box: box, spacing: spacing)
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
    private func alignLine() -> (positions: [InlinePosition], height: Double, baseline: Double) {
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

        let leaves = items.map { place($0.box, context: $0.context, atomic: $0.isAtomic) }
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
        return (leaves, height, root.offset)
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
                return box.margin.top + box.padding.top + box.border.top + baseline
            }
        }
        return height + box.margin.vertical
    }

    private mutating func append(_ item: InlineItem, width: Double) {
        items.append(item)
        used += width
    }

    private mutating func discardTrailingCollapsedSpace() {
        guard let last = items.last, last.isSpace, engine.whitespaceMode(of: last.box).collapses
        else { return }
        items.removeLast()
        used -= measure(last) + engine.kerning(from: items.last?.text, to: last.text)
    }

    private func breakText(_ text: String, box: Box, width: Double) -> [String] {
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
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, width))
            let end = min(length, start + count)
            guard let range = Range(NSRange(location: start, length: end - start), in: text) else { break }
            result.append(String(text[range]))
            start = end
        }
        return result
    }

    private func appendTextDecorations(for box: Box, x: Double, baseline: Double, width: Double) {
        let declaration = (box["text-decoration"] + " " + box["text-decoration-line"]).lowercased()
        let underline = declaration.contains("underline")
        let strike = declaration.contains("line-through")
        guard width > 0, underline || strike, !declaration.contains("none") else { return }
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

    private func interactionOwner(for node: DOM.Node) -> DOM.Node? {
        var current: DOM.Node? = node
        while let candidate = current {
            if !candidate.tag.hasPrefix("#") { return candidate }
            current = candidate.parent
        }
        return nil
    }
}
