import CSS
import CoreText
import DOM
import Foundation
import Graphics

typealias InlineText = (text: String, box: Box, baselineRoot: Box?)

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
        var followsMarkerSpace = false
        // Decoration of the open inline boxes that repeat it on every line.
        var cloned = (start: 0.0, end: 0.0)
        var reopensClones = false
        let indent = TextIndent(box, basis: 0)
        var lineStart = TextIndent.LineStart.first
        // An indent alone does not make a line.
        func indentation() -> Double {
            previous == nil && line == 0 ? 0 : indent?.advance(at: lineStart) ?? 0
        }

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
            maximum = max(maximum, floatLine + line + indentation())
            if isForced {
                lineStart = .forced
            } else if line != 0 {
                lineStart = .soft
            }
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
            followsMarkerSpace = text?.box.isMarkerPart == true && text?.text.last == " "
        }
        func visit(_ item: Box, baselineRoot: Box? = nil) {
            if item.node.tag == "#text" {
                for piece in inlinePieces(item, mode: whitespaceMode(of: item)) {
                    switch piece {
                    case .break: finishLine(isForced: true)
                    case .space(let left, let right):
                        if line > 0, pendingSpace == nil, !followsMarkerSpace {
                            if previous?.box !== item { startRun() }
                            let spacing = spaceSpacing(in: item, left: left, right: right)
                            let space = (" ", item, baselineRoot)
                            pendingSpace =
                                textWidth(" ", box: item, spacing: spacing)
                                + kerning(from: previous, to: space)
                            previous = space
                        }
                    case .preservedSpace("\t", _):
                        append(tabAdvance(from: line + (pendingSpace ?? 0), box: item), text: nil)
                    case .word(let word, let advanceWidth, _, _), .preservedSpace(let word, let advanceWidth):
                        append(advanceWidth ?? textWidth(word, box: item), text: (word, item, baselineRoot))
                    }
                }
            } else if item.node.tag == "br" {
                finishLine(isForced: true)
            } else if item.isWordBreakOpportunity {
                if constraint == .minContent { finishLine() }
            } else if item.node.tag == "ruby", floatSide(of: item) == nil {
                for pair in RubyLayout.buildPairs(for: item, width: width, engine: self) {
                    if constraint == .minContent { finishLine() }
                    append(pair.width)
                    if constraint == .minContent { finishLine() }
                }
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
                        if advance < 0 { maximum = max(maximum, floatLine + line + indentation()) }
                        floatLine = max(0, floatLine + advance)
                        if float == .left {
                            hasLeftFloat = true
                        } else {
                            hasRightFloat = true
                        }
                    }
                } else if item.display.hasPrefix("inline") {
                    append(advance)
                    followsMarkerSpace = item.isMarkerPart
                } else {
                    var width = advance
                    if floatLine > 0, item.establishesFormattingContext, !clearsActiveFloat(item) {
                        width =
                            contribution
                            + item.margin.besideFloats(
                                width: floatLine,
                                left: hasLeftFloat,
                                right: hasRightFloat
                            )
                    }
                    finishLine()
                    lineStart = .soft
                    maximum = max(maximum, width)
                }
            }
        }
        if box.node.tag == "#text" {
            visit(box)
        } else {
            for child in box.children where !child.outOfFlow { visit(child) }
        }
        return max(maximum, floatLine + line + indentation())
    }

    /// Use the same text transformation and break opportunities as line layout.
    func minimumTextWidth(_ box: Box, indent: TextIndent?, start: inout TextIndent.LineStart) -> Double {
        let mode = whitespaceMode(of: box)
        guard mode.wraps else {
            let width = preferredInlineWidth(of: box, width: 0, percentagesAreAuto: true)
            guard width > 0, let indent else { return width }
            defer { start = .soft }
            return width + indent.advance(at: start)
        }
        let breakWithinWords = box.canBreakLongWords(minContent: true)
        let hyphens = box.hyphenatesAtSoftHyphens
        var width = 0.0
        var advance = 0.0
        var lineStart = start
        defer { start = lineStart }

        // A break opportunity is a position within a run. Round both endpoints
        // to layout units, keeping fractional advances for the next segment.
        func measure(_ segment: String, advanceWidth: Double? = nil, hyphen: Double = 0) {
            let start = advance
            advance += advanceWidth ?? textWidth(segment, box: box)
            let indentation = indent?.advance(at: lineStart) ?? 0
            lineStart = .soft
            width = max(width, (advance + hyphen).layoutUnit(.up, scale: scale, from: start) + indentation)
        }

        for piece in inlinePieces(box, mode: mode) {
            switch piece {
            case .break:
                advance = 0
                lineStart = .forced
            case .space(let left, let right):
                if advance > 0 {
                    advance += textWidth(
                        " ",
                        box: box,
                        spacing: spaceSpacing(in: box, left: left, right: right)
                    )
                }
            case .preservedSpace("\t", _):
                advance += tabAdvance(from: advance, box: box)
            case .preservedSpace(let space, let advanceWidth):
                // CSS Text §4.1.3: preserved spaces hang at the end of each line.
                advance += advanceWidth ?? textWidth(space, box: box)
            case .word(let word, _, _, _) where breakWithinWords:
                for cluster in word { measure(String(cluster)) }
            case .word(let word, let advanceWidth, let breaks, let hyphenBreaks):
                if breaks.isEmpty {
                    measure(word, advanceWidth: advanceWidth)
                    continue
                }
                var start = 0
                for end in breaks where !hyphenBreaks.contains(end) {
                    let segment = word.slice(start..<end)
                    let showsHyphen = hyphens && segment.endsWithSoftHyphen
                    measure(segment, hyphen: showsHyphen ? textWidth(box.hyphenText, box: box) : 0)
                    start = end
                }
                measure(word.slice(start..<word.utf8.count))
            }
        }
        return width
    }

    /// CSS Text 3 §4.2. The tab-stop interval for `box`, in CSS pixels.
    func tabStopSize(for box: Box) -> Double {
        let raw = box["tab-size"]
        let value = raw.isEmpty ? "8" : raw
        if let number = cssNumber(value) {
            guard number > 0, number.isFinite else { return 0 }
            return number * textWidth(" ", box: box, spacing: box.spacing)
        }
        if let length = box.lengths.resolve(value, basis: 0) {
            return max(0, length)
        }
        switch box.lengths.evaluate(value, basis: 0) {
        case .number(let number)? where number > 0 && number.isFinite:
            return number * textWidth(" ", box: box, spacing: box.spacing)
        case .length(let length)? where length > 0 && length.isFinite:
            return length
        default:
            return 0
        }
    }

    /// Distance from inline offset `position` (from line start) to the next tab stop.
    func tabAdvance(from position: Double, box: Box) -> Double {
        let step = tabStopSize(for: box)
        guard step > 0, step.isFinite else { return 0 }
        let remainder = max(0, position).truncatingRemainder(dividingBy: step)
        let advance = step - remainder
        return advance <= 1e-4 ? step : advance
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
            let last = left.text.last, let first = right.text.first,
            last != "\t", first != "\t"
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
        guard haveEqualShapes(font, other) else { return 0 }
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
        if let width = textMeasurements[key] { return width }
        let attributed = attributedText(text, font: font, spacing: spacing)
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        textMeasurements[key] = width
        if !text.utf8.allSatisfy({ (32...126).contains($0) }) {
            textFallbackFonts[key] = Self.fallbackFonts(in: line, excluding: font)
        }
        return width
    }

    fileprivate func usedFonts(
        in text: String,
        font: CTFont,
        primary: CTFont,
        spacing: TextSpacing
    ) -> [CTFont] {
        guard !text.isEmpty else { return [] }
        // Secondary cascade fonts are rare; inspect the shaped runs directly so
        // only fonts that actually produced glyphs (and never primary) are returned.
        if font !== primary && font != primary {
            let attributed = attributedText(text, font: font, spacing: spacing)
            let line = CTLineCreateWithAttributedString(attributed)
            return Self.fallbackFonts(in: line, excluding: primary)
        }
        let key = TextMeasurementKey(text: text, font: font, spacing: spacing)
        if let cached = textFallbackFonts[key] { return cached }
        if text.utf8.allSatisfy({ (32...126).contains($0) }), fontCoversASCII(font) {
            return []
        }
        let attributed = attributedText(text, font: font, spacing: spacing)
        let line = CTLineCreateWithAttributedString(attributed)
        let fallbacks = Self.fallbackFonts(in: line, excluding: font)
        textFallbackFonts[key] = fallbacks
        return fallbacks
    }

    private func fontCoversASCII(_ font: CTFont) -> Bool {
        let id = ObjectIdentifier(font)
        if let cached = asciiFontCoverage[id] { return cached }
        var chars = (32...126).map { UniChar($0) }
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        let covered = CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count)
        asciiFontCoverage[id] = covered
        return covered
    }

    private static func fallbackFonts(in line: CTLine, excluding base: CTFont) -> [CTFont] {
        var result: [CTFont] = []
        let runs = CTLineGetGlyphRuns(line) as NSArray
        for index in 0..<runs.count {
            let run = runs[index] as! CTRun
            guard CTRunGetGlyphCount(run) > 0,
                let value = (CTRunGetAttributes(run) as NSDictionary).object(forKey: kCTFontAttributeName)
            else { continue }
            let font = value as! CTFont
            guard font !== base, font != base, !result.contains(where: { $0 === font || $0 == font })
            else { continue }
            result.append(font)
        }
        return result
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
        floats: FloatContext? = nil,
        startsBlock: Bool = true,
        clamp: LineClamp? = nil,
        firstLine: FirstLineStyle? = nil,
        lines: inout InlineLines?
    ) -> Double {
        let firstLetter = startsBlock ? FirstLetterStyle.resolve(for: container, sheet: sheet) : nil
        var firstLetterMatch:
            (
                index: Int, box: Box, context: InlineContext?, prefix: String, remainder: String
            )?
        if firstLetter != nil {
            findFirstLetter: for (index, child) in children.enumerated() {
                switch child {
                case .float, .outOfFlow, .edge, .wordBreak:
                    continue
                case .box(let item, let context):
                    if item.isMarkerPart { continue }
                    if item.node.tag != "#text" { break findFirstLetter }
                    let mode = whitespaceMode(of: item)
                    switch FirstLetterStyle.slice(item.node.data, collapsesWhitespace: mode.collapses) {
                    case .skip:
                        continue
                    case .stop:
                        break findFirstLetter
                    case .split(let prefix, let remainder):
                        firstLetterMatch = (index, item, context, prefix, remainder)
                        break findFirstLetter
                    }
                }
            }
        }
        let activeFloats: FloatContext?
        var localDropCapBottom: Double?
        var initialSeparator: TextSource.Separator = .block
        var firstLetterBox: Box?
        var firstLetterContext: InlineContext?
        var firstLetterInlineID: ObjectIdentifier?
        var lineStartY = y
        if let firstLetter, let match = firstLetterMatch {
            let parentBox = match.context?.box ?? container
            let styled = firstLetter.styledBox(
                for: match.box,
                parent: parentBox,
                container: container,
                firstLine: firstLine,
                engine: self
            )
            prepare(styled, width: width)
            firstLetterBox = styled
            firstLetterInlineID = ObjectIdentifier(styled)
            if firstLetter.isDropCap {
                let initialSpec = firstLetter.initialLetter
                if let initialSpec {
                    let raise = max(0, (initialSpec.size - Double(initialSpec.sink)) * container.lineHeight)
                    lineStartY = y + raise
                }
                let floatContext = floats ?? FloatContext(width: width)
                activeFloats = floatContext
                let owner = InlineLineAccumulator.interactionOwner(for: match.box.node) ?? container.node
                let bottom = paintFloatedFirstLetter(
                    styled,
                    text: match.prefix,
                    in: container,
                    at: lineStartY,
                    floats: floatContext,
                    owner: owner,
                    initialLetter: initialSpec,
                    align: firstLetter.initialLetterAlign,
                    separator: &initialSeparator
                )
                if floats == nil { localDropCapBottom = bottom }
            } else {
                activeFloats = floats
                firstLetterContext = InlineContext(styled, parent: match.context)
            }
        } else {
            activeFloats = floats
        }
        var output = InlineLineAccumulator(
            engine: self,
            container: container,
            y: lineStartY,
            width: max(0, width),
            floats: activeFloats,
            start: startsBlock ? .first : .soft,
            clamp: clamp,
            firstLine: firstLine,
            initialSeparator: initialSeparator,
            firstLetterBoxID: firstLetterInlineID
        )
        output.lines = lines
        var collapsingSpace = true

        func startsWithPreservedSpace(_ content: ArraySlice<InlineContent>) -> Bool {
            let next = content.first {
                if case .edge = $0 { false } else { true }
            }
            guard case .box(let box, _)? = next, box.node.tag == "#text" else { return false }
            if case .preservedSpace? = inlinePieces(box, mode: whitespaceMode(of: box)).first { return true }
            return false
        }

        /// Whether the line that a collapsed space ends is the last one before a forced break.
        func endsParagraph(_ pieces: ArraySlice<InlinePiece>, before following: ArraySlice<InlineContent>)
            -> Bool
        {
            if let piece = pieces.first { if case .break = piece { return true } else { return false } }
            for (index, content) in zip(following.indices, following) {
                switch content {
                case .float, .outOfFlow, .edge, .wordBreak: continue
                case .box(let box, _):
                    if box.isCollapsibleWhitespace { continue }
                    if box.node.tag == "#text" {
                        let mode = whitespaceMode(of: box)
                        let pieces = inlinePieces(box, mode: mode)
                        guard mode.collapses, case .space? = pieces.first else {
                            if case .break? = pieces.first { return true }
                            return false
                        }
                        return endsParagraph(pieces.dropFirst(), before: following[(index + 1)...])
                    }
                    return box.node.tag == "br"
                }
            }
            return true
        }

        func addText(
            _ box: Box,
            context: InlineContext?,
            before following: ArraySlice<InlineContent>,
            textOverride: String? = nil,
            continuesWord: Bool? = nil,
            preventLeadingBreak: Bool = false
        ) {
            let mode = whitespaceMode(of: box)
            let styledBox = output.styledForFirstLine(box, context: context)
            let usesFirstLine = styledBox !== box
            func add(
                _ text: String,
                _ kind: InlineTextRun.Kind,
                breakBefore: Bool,
                spacing: TextSpacing,
                advanceWidth: Double?,
                breaks: [Int] = [],
                hyphenBreaks: [Int] = [],
                precedesPreservedSpace: Bool = false,
                endsParagraph: Bool = false,
                fallbackText: String? = nil
            ) {
                let run = InlineTextRun(
                    text: text,
                    kind: kind,
                    box: activeBox,
                    context: context,
                    breakBefore: breakBefore,
                    spacing: spacing,
                    advanceWidth: advanceWidth,
                    breaks: breaks,
                    hyphenBreaks: hyphenBreaks,
                    fallbackText: fallbackText
                )
                output.add(
                    .text(run),
                    precedesPreservedSpace: precedesPreservedSpace,
                    endsParagraph: endsParagraph
                )
            }
            let activeBox = styledBox
            let pieces = inlinePieces(
                activeBox,
                mode: mode,
                textOverride: textOverride,
                continuesWord: continuesWord
            )
            var originalPieces: [InlinePiece]? =
                usesFirstLine && activeBox.textTransform != box.textTransform
                ? inlinePieces(
                    box,
                    mode: mode,
                    textOverride: textOverride,
                    continuesWord: continuesWord
                )
                : nil
            for (index, rawPiece) in pieces.enumerated() {
                let pieceBox = output.firstLineActive ? activeBox : box
                let piece: InlinePiece
                if !output.firstLineActive && usesFirstLine {
                    if originalPieces == nil {
                        originalPieces = inlinePieces(
                            box,
                            mode: mode,
                            textOverride: textOverride,
                            continuesWord: continuesWord
                        )
                    }
                    piece =
                        originalPieces.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? rawPiece
                } else {
                    piece = rawPiece
                }
                switch piece {
                case .break:
                    output.forceBreak(in: context)
                    collapsingSpace = true
                case .space(let left, let right):
                    if mode.collapses && collapsingSpace { continue }
                    let spacing = spaceSpacing(in: pieceBox, left: left, right: right)
                    let advanceWidth = singleRunWidth(" ", box: pieceBox, spacing: spacing)
                    // The box that holds a space controls the break there (CSS Text §5.1).
                    // The text before it can still end with an opportunity of its own.
                    let followsWordBreak = output.takeWordBreak()
                    let breakBefore =
                        if preventLeadingBreak && index == 0 {
                            false
                        } else {
                            mode.wraps || followsWordBreak
                                || index == 0 && output.allowsBreak(before: " ", in: context)
                        }
                    let run = InlineTextRun(
                        text: " ",
                        kind: .space,
                        box: pieceBox,
                        context: context,
                        breakBefore: breakBefore,
                        spacing: spacing,
                        advanceWidth: advanceWidth
                    )
                    output.add(
                        .text(run),
                        precedesPreservedSpace: mode.wraps && index == pieces.count - 1
                            && startsWithPreservedSpace(following),
                        endsParagraph: output.alignment.distinguishesLastLine
                            && endsParagraph(pieces[(index + 1)...], before: following)
                    )
                    collapsingSpace = mode.collapses
                case .preservedSpace(let value, let advanceWidth):
                    let followsWordBreak = output.takeWordBreak()
                    let run = InlineTextRun(
                        text: value,
                        kind: .preservedSpace,
                        box: pieceBox,
                        context: context,
                        breakBefore: followsWordBreak,
                        spacing: pieceBox.spacing,
                        advanceWidth: advanceWidth
                    )
                    output.add(.text(run), precedesPreservedSpace: false, endsParagraph: false)
                    collapsingSpace = false
                case .word(let value, let advanceWidth, let breaks, let hyphenBreaks):
                    let breakBefore =
                        (preventLeadingBreak && index == 0)
                        ? false : output.allowsBreak(before: value, in: context)
                    let fallbackWord: String? =
                        if output.firstLineActive, let originalPieces, originalPieces.indices.contains(index),
                            case .word(let original, _, _, _) = originalPieces[index]
                        {
                            original
                        } else {
                            nil
                        }
                    let run = InlineTextRun(
                        text: value,
                        kind: .word,
                        box: pieceBox,
                        context: context,
                        breakBefore: breakBefore,
                        spacing: pieceBox.spacing,
                        advanceWidth: advanceWidth,
                        breaks: breaks,
                        hyphenBreaks: hyphenBreaks,
                        fallbackText: fallbackWord
                    )
                    output.add(.text(run), precedesPreservedSpace: false, endsParagraph: false)
                    collapsingSpace = false
                }
            }
        }

        for (index, child) in children.enumerated() {
            switch child {
            case .float(let box):
                output.addFloat(box)
            case .outOfFlow: break
            case .edge(let edge, let context):
                output.add(.edge(edge, context: context))
            case .wordBreak:
                output.followsWordBreak = true
            case .box(let item, let context):
                if item.node.tag == "#text" {
                    if let match = firstLetterMatch, index == match.index, let firstLetterBox {
                        if let firstLetterContext {
                            if firstLetterContext.decorated {
                                output.add(.edge(.start, context: firstLetterContext))
                            }
                            addText(
                                firstLetterBox,
                                context: firstLetterContext,
                                before: children[(index + 1)...],
                                textOverride: match.prefix,
                                continuesWord: false
                            )
                            if firstLetterContext.decorated {
                                output.add(.edge(.end, context: firstLetterContext))
                            }
                            if !match.remainder.isEmpty {
                                let mode = whitespaceMode(of: item)
                                let remainderStartsWithSpace =
                                    match.remainder.first.map {
                                        $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r"
                                            || $0 == "\u{000C}"
                                    } ?? false
                                let continues =
                                    match.remainder.first.map { $0.isLetter || $0.isNumber } ?? false
                                if mode.collapses && !remainderStartsWithSpace { collapsingSpace = false }
                                addText(
                                    item,
                                    context: context,
                                    before: children[(index + 1)...],
                                    textOverride: match.remainder,
                                    continuesWord: continues,
                                    preventLeadingBreak: !remainderStartsWithSpace
                                )
                            }
                        } else if !match.remainder.isEmpty {
                            let continues = match.remainder.first.map { $0.isLetter || $0.isNumber } ?? false
                            addText(
                                item,
                                context: context,
                                before: children[(index + 1)...],
                                textOverride: match.remainder,
                                continuesWord: continues
                            )
                        }
                    } else {
                        addText(item, context: context, before: children[(index + 1)...])
                    }
                    if item.isMarkerPart, item.node.data.last == " " { collapsingSpace = true }
                } else if item.node.tag == "br" {
                    output.forceBreak(in: context, clear: clearMode(of: item))
                    collapsingSpace = true
                } else if item.node.tag == "ruby" {
                    for pair in RubyLayout.buildPairs(for: item, width: width, engine: self) {
                        let breakBefore = output.allowsBreak(before: nil, in: context)
                        output.addRubyPair(pair, breakBefore: breakBefore, context: context)
                        collapsingSpace = false
                    }
                } else {
                    let breakBefore = output.allowsBreak(before: nil, in: context)
                    output.add(.atomic(item, breakBefore: breakBefore, context: context))
                    // The space beside a marker replaces collapsible space before the contents.
                    collapsingSpace = item.isMarkerPart
                }
            }
        }
        // CSS Inline 3 §2.1. Empty inline boxes without edges do not make a line.
        if output.items.allSatisfy(\.joinsText) { output.items.removeAll(keepingCapacity: true) }
        output.flush(.end)
        lines = output.lines
        // Scroll overflow follows logical line advances, independent of glyph snapping.
        // Lines that start at the right edge overflow the left one.
        if output.alignment.isRightToLeft {
            if -output.minLineStart > output.tolerance {
                container.startOverflow = max(container.startOverflow, -output.minLineStart)
            }
        } else if output.maxLineEnd - width > output.tolerance {
            container.overflowExtent.width = max(container.overflowExtent.width, output.maxLineEnd - width)
        }
        return max(output.cursor, localDropCapBottom ?? output.cursor) - y
    }

    private func paintFloatedFirstLetter(
        _ box: Box,
        text: String,
        in container: Box,
        at y: Double,
        floats: FloatContext,
        owner: DOM.Node,
        initialLetter: FirstLetterStyle.InitialLetter? = nil,
        align: FirstLetterStyle.InitialLetter.Align = .alphabetic,
        separator: inout TextSource.Separator
    ) -> Double {
        let displayText = box.textTransform.apply(to: text, continuesWord: false)
        let spacing = box.spacing
        let textW = textWidth(displayText, box: box, spacing: spacing)
        let marginBoxBottom: Double
        let baseline: Double
        if let initialLetter {
            let lineH = container.lineHeight
            let containerCap = container.capHeight > 0 ? container.capHeight : container.fontSize * 0.72
            let targetCap = (initialLetter.size - 1) * lineH + containerCap
            box.frame.size = CGSize(
                width: textW + box.extras.width,
                height: targetCap + box.extras.height
            )
            let side: FloatSide =
                floatSide(of: box) ?? (container["direction"].lowercased() == "rtl" ? .right : .left)
            let outerWidth = box.frame.width + box.margin.horizontal
            let startY = floats.cleared(max(y, floats.latestTop), by: clearMode(of: box))
            let span = floats.span(at: startY, lineHeight: lineH)
            let x = side == .left ? span.left : span.right - outerWidth
            if align == .borderBox {
                box.frame.origin = CGPoint(x: x + box.margin.left, y: startY + box.margin.top)
                baseline =
                    box.frame.minY + box.border.top + box.padding.top
                    + box.fontMetrics.baseline(lineHeight: targetCap)
            } else {
                let line1Baseline = startY + container.fontMetrics.baseline(lineHeight: lineH)
                let sinkBaseline = line1Baseline + Double(initialLetter.sink - 1) * lineH
                switch align {
                case .hanging:
                    // Match SVGBaseline's fallback hanging offset (ascent * 0.8) since font BASE
                    // tables are rarely present. Anchor the hanging baseline to line 1 for drop
                    // caps (size <= sink) and shift it upward for raised/sunken caps (size > sink)
                    // so the cap does not extend below the excluded sink lines.
                    let line1Hanging = line1Baseline - container.fontMetrics.ascent * 0.8
                    let raise = max(0, initialLetter.size - Double(initialLetter.sink)) * lineH
                    baseline = (line1Hanging - raise) + box.fontMetrics.ascent * 0.8
                case .ideographic:
                    // Match SVGBaseline's ideographic-under offset (-descent in Y-up coordinates,
                    // i.e. +descent below the alphabetic baseline in Y-down coordinates). Align
                    // the initial letter's ideographic baseline with the sink line's.
                    let sinkIdeographic = sinkBaseline + container.fontMetrics.descent
                    baseline = sinkIdeographic - box.fontMetrics.descent
                case .alphabetic, .borderBox:
                    baseline = sinkBaseline
                }
                let contentTop = baseline - targetCap
                box.frame.origin = CGPoint(
                    x: x + box.margin.left,
                    y: contentTop - box.border.top - box.padding.top
                )
            }
            let exclusionHeight =
                Double(initialLetter.sink) * lineH + box.margin.vertical + box.extras.height
            let exclusionBox = CGRect(x: x, y: startY, width: outerWidth, height: exclusionHeight)
            floats.add(FloatRecord(side: side, marginBox: exclusionBox))
            marginBoxBottom = max(exclusionBox.maxY, box.frame.maxY + box.margin.bottom)
        } else {
            let lineH = box.lineHeight
            box.frame.size = CGSize(
                width: textW + box.extras.width,
                height: lineH + box.extras.height
            )
            placeFloat(box, in: floats, at: y)
            marginBoxBottom = box.frame.maxY + box.margin.bottom
            baseline =
                box.frame.minY + box.border.top + box.padding.top
                + box.fontMetrics.baseline(lineHeight: lineH)
        }
        guard !box.isHidden else { return marginBoxBottom }

        let space = PaintSpace(scale: scale)
        let radii = box.cornerRadii(in: box.frame.size)
        let bounds = space.snapped(box.frame)
        let shadows = box.shadows(in: bounds, radii: radii, border: box.border)
        for shadow in shadows where !shadow.inset {
            container.lines.append(.shadow(shadow))
        }
        paintBackground(box, rect: box.frame, in: space, radii: radii, commands: &container.lines)
        for shadow in shadows where shadow.inset {
            container.lines.append(.shadow(shadow))
        }
        box.paintBorder(in: bounds, radii: radii, viewport: bounds, scale: scale, commands: &container.lines)

        let textX = box.frame.minX + box.border.left + box.padding.left
        let shadowStart = container.lines.count
        let sourceStart = container.textSources.count
        let textShadows = box.textShadows
        let decoration = TextDecoration(origin: box, isInline: true, root: container, scale: scale)
        let textSpan = (textX, textX + textW)
        if let decoration {
            let below = decoration.commands(
                aboveText: false,
                from: textSpan.0,
                to: textSpan.1,
                baseline: baseline,
                span: textSpan,
                runs: []
            )
            container.lines.append(contentsOf: below.commands)
        }
        let textStart = container.lines.count
        _ = textWidth(displayText, box: box, spacing: spacing) { run, font, offset, runW in
            let origin = CGPoint(x: textX + offset, y: baseline)
            let command: DrawCommand =
                if let stroke = box.textStroke {
                    .strokedText(run, font, box.textInk, origin: origin, spacing: spacing, stroke: stroke)
                } else {
                    .text(run, font, box.textInk, origin: origin, spacing: spacing)
                }
            let (ascent, descent) = lineExtent(of: font)
            container.textSources.append(
                TextSource(
                    node: ObjectIdentifier(box.node),
                    owner: owner,
                    command: command,
                    bounds: CGRect(
                        x: origin.x,
                        y: origin.y - ascent,
                        width: runW,
                        height: ascent + descent
                    ),
                    separator: separator,
                    selectable: box.usedUserSelect != .none,
                    isVisible: true,
                    isHyphen: false,
                    underlay: container.lines.count - shadowStart,
                    styleSource: box
                )
            )
            separator = .none
            container.lines.append(command)
        }
        container.finishText(baseline: baseline, offset: .zero, lines: textStart, sources: sourceStart)
        if let decoration {
            let above = decoration.commands(
                aboveText: true,
                from: textSpan.0,
                to: textSpan.1,
                baseline: baseline,
                span: textSpan,
                runs: []
            )
            container.lines.append(contentsOf: above.commands)
        }
        if let textShadows {
            var group = container.lines[shadowStart...].map(\.opaqueSilhouette)
            group.isolate(GroupEffects(opacity: 1, filters: [.shadows(textShadows)]), from: 0)
            container.lines.insert(contentsOf: group, at: shadowStart)
        }
        return marginBoxBottom
    }

    fileprivate func whitespaceMode(of box: Box) -> InlineWhitespace {
        InlineWhitespace(
            collapse: box["white-space-collapse"],
            wrapMode: box["text-wrap-mode"]
        )
    }

    fileprivate func singleRunWidth(_ text: String, box: Box, spacing: TextSpacing) -> Double? {
        guard let font = box.fontCascade.singleFont(for: text) else { return nil }
        return runWidth(text, font: font, spacing: spacing)
    }

    private func inlinePieces(
        _ box: Box,
        mode: InlineWhitespace,
        textOverride: String? = nil,
        continuesWord: Bool? = nil
    ) -> [InlinePiece] {
        let source = textOverride ?? box.node.data
        let continues = continuesWord ?? box.continuesWord
        let transform = box.textTransform
        let rules = LineBreakRules(box, wraps: mode.wraps, breaksSpaces: mode.breaksSpaces)
        let useCache = textOverride == nil && continuesWord == nil
        if useCache, let cached = box.inlineTextCache, cached.cascade === box.fontCascade,
            cached.spacing == box.spacing, cached.transform == transform,
            cached.continuesWord == continues, cached.mode == mode,
            cached.rules == rules,
            cached.source.utf8.elementsEqual(source.utf8)
        {
            return cached.pieces
        }
        let input = transform.apply(to: source, continuesWord: continues)
        var result: [InlinePiece] = []
        var word = ""
        var space = ""

        func finishWord() {
            if !word.isEmpty {
                let opportunities = rules.opportunities(in: word)
                result.append(
                    .word(
                        word,
                        singleRunWidth(word, box: box, spacing: box.spacing),
                        opportunities.breaks,
                        opportunities.autoHyphens
                    )
                )
                word = ""
            }
        }
        func finishSpace(before next: Character? = nil) {
            if !space.isEmpty {
                if mode.collapses {
                    let previous: Character?
                    if case .word(let value, _, _, _) = result.last {
                        previous = value.last
                    } else {
                        previous = nil
                    }
                    result.append(.space(previous, next))
                } else {
                    let advanceWidth = singleRunWidth(space, box: box, spacing: box.spacing)
                    result.append(
                        mode.wraps ? .preservedSpace(space, advanceWidth) : .word(space, advanceWidth, [], [])
                    )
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
            } else if character == "\t", !mode.collapses {
                finishWord()
                finishSpace()
                result.append(.preservedSpace("\t", nil))
            } else if !mode.breaksSpaces,
                character == " " || character == "\t" || character == "\u{000C}" || character == "\n"
            {
                finishWord()
                if mode.collapses { space = " " } else { space.append(character) }
            } else {
                finishSpace(before: character)
                word.append(character)
            }
        }
        finishWord()
        finishSpace()
        if useCache {
            box.inlineTextCache = InlineTextCache(
                box: box,
                transform: transform,
                mode: mode,
                rules: rules,
                pieces: result
            )
        }
        return result
    }
}

extension Box {
    // CSS Text §5.5: break-word permits emergency wrapping during layout,
    // but those opportunities do not reduce the min-content size.
    fileprivate func canBreakLongWords(minContent: Bool = false) -> Bool {
        let wrapping = self["overflow-wrap"]
        return wrapping == "anywhere" || (!minContent && wrapping == "break-word")
            || self["word-break"] == "break-word"
    }

    /// CSS 2.2 §10.8.1 leaves the shift of `sub` and `super` to the browser. Other engines use these
    /// fractions of the parent's font size.
    fileprivate var subscriptDrop: Double { (fontSize.layoutUnit() / 5).layoutUnit() + 1 }
    fileprivate var superscriptRise: Double { (fontSize.layoutUnit() / 3).layoutUnit() + 1 }

    fileprivate var changesBaseline: Bool {
        let alignment = self["vertical-align"].lowercased()
        return !alignment.isEmpty && alignment != "baseline"
    }

    /// CSS Fragmentation §5.4: each fragment gets its own margin, border and padding.
    fileprivate var clonesDecoration: Bool {
        self["box-decoration-break"].lowercased() == "clone"
    }

    var isInlineContainer: Bool {
        display == "inline" && !outOfFlow && !isReplaced && !isTable && nativeControlSize == nil
            && !hidesElementChildren && node.tag != "#text" && node.tag != "br" && node.tag != "ruby"
            && !usesTextControl
    }

    var isWhitespaceOnlyText: Bool {
        node.tag == "#text"
            && node.data.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 || $0 == 12 })
    }

    var preservesLineBreaks: Bool {
        InlineWhitespace(collapse: self["white-space-collapse"], wrapMode: "").preservesNewlines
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
    /// Preserved spaces take room and wrap like letters, instead of hanging.
    let breaksSpaces: Bool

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
        breaksSpaces = wraps && mode.lowercased() == "break-spaces"
    }
}

/// Reuse only width-independent pieces. Wrapping, boundary kerning and
/// collapsed spaces still depend on the surrounding line each time.
final class InlineTextCache {
    fileprivate let source: String
    fileprivate let transform: TextTransform
    fileprivate let continuesWord: Bool
    fileprivate let mode: InlineWhitespace
    fileprivate let rules: LineBreakRules
    fileprivate let cascade: FontCascade
    fileprivate let spacing: TextSpacing
    fileprivate let pieces: [InlinePiece]

    fileprivate init(
        box: Box,
        transform: TextTransform,
        mode: InlineWhitespace,
        rules: LineBreakRules,
        pieces: [InlinePiece]
    ) {
        source = box.node.data
        self.transform = transform
        continuesWord = box.continuesWord
        self.mode = mode
        self.rules = rules
        cascade = box.fontCascade
        spacing = box.spacing
        self.pieces = pieces
    }
}

private enum InlinePiece {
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
        decorated =
            isContainingBlock || box.padding.horizontal != 0 || box.padding.vertical != 0
            || box.margin.left != 0 || box.margin.right != 0
            || box.border.horizontal != 0 || box.border.vertical != 0 || box.hasBackground
            || box.hasBoxShadow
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

private struct InlineLine {
    var items: [InlineItem]
    var width: Double
    var separator: TextSource.Separator
    var spaceAfter: InlineItem?
    /// Closing edges that followed the space, replaced by cloned edges on this line.
    var closedAfterSpace: [InlineItem] = []
    /// The part of the width that hangs past the end of the line.
    var hanging = 0.0
    var indentation = 0.0
    var endsParagraph = false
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
    private struct TextBoxTrim {
        let start: Bool
        let end: Bool
        let overEdge: Double
        let underEdge: Double

        init?(container: Box, scale: Double) {
            let trim = container["text-box-trim"].lowercased()
            let start = trim == "trim-start" || trim == "trim-both"
            let end = trim == "trim-end" || trim == "trim-both"
            guard start || end else { return nil }
            let tokens = splitWhitespace(container["text-box-edge"].lowercased())
            let over: String
            let under: String
            if tokens.isEmpty || tokens == ["auto"] {
                over = "text"
                under = "text"
            } else if tokens.count == 1 {
                over = tokens[0]
                under = (over == "cap" || over == "ex") ? "alphabetic" : over
            } else {
                over = tokens[0]
                under = tokens[1]
            }
            let metrics = container.fontMetrics
            switch over {
            case "cap":
                overEdge = container.capHeight.layoutUnit(.toNearestOrAwayFromZero, scale: scale)
            case "ex":
                overEdge = container.xHeight.layoutUnit(.toNearestOrAwayFromZero, scale: scale)
            default:
                overEdge = metrics.ascent
            }
            underEdge = under == "alphabetic" ? 0 : metrics.descent
            self.start = start
            self.end = end
        }
    }

    var cursor: Double
    private let startY: Double
    private let textBoxTrim: TextBoxTrim?
    private var isFirstLine: Bool
    private let firstLine: FirstLineStyle?
    private let firstLineContainer: Box?
    private let firstLetterBoxID: ObjectIdentifier?
    var firstLineActive: Bool
    private var firstLineBoxes: [ObjectIdentifier: Box] = [:]
    private var originalByFirstLineBox: [ObjectIdentifier: Box] = [:]
    private var declaredCache: [ObjectIdentifier: Set<String>] = [:]
    private var lastLineEndTrim: Double?
    private(set) var maxLineEnd = 0.0
    private(set) var minLineStart = 0.0
    private let floats: Engine.FloatContext?
    private var deferredFloats: [Box] = []
    private var left = 0.0
    private var width: Double
    /// Records the painted lines when set.
    var lines: InlineLines?
    /// The width was rounded down to a layout unit, so text that fills it exactly
    /// can look up to one unit too wide.
    let tolerance: Double
    private let indent: TextIndent?
    private var start: TextIndent.LineStart { didSet { updateIndentation() } }
    /// The indent of the line being built or painted. A negative one adds room.
    private var indentation = 0.0
    private var available: Double { width - indentation }
    private var limit: Double { available + tolerance }
    private let wrapStyle: WrapStyle
    private var skipBalance = false
    var items: [InlineItem] = []
    private var pending: [InlineLine] = []
    private var separator = TextSource.Separator.block
    private var openGroups: [(group: InlineContext.Group, commandStart: Int, sourceStart: Int)] = []
    /// The measured advance of `items`. Keeping this incrementally avoids
    /// rescanning and reshaping every preceding run when adding a word.
    var used = 0.0
    /// The advance of the spaces that hang from the line being painted.
    private var hanging = 0.0
    let alignment: LineAlignment
    private let clamp: LineClamp?
    /// Whether the line being painted is the last one before a forced break or the end.
    private var endsParagraph = false
    /// Cached paragraph base direction when `unicode-bidi: plaintext` is active.
    private var plaintextParagraphRTL: Bool?
    /// The last item that lets the line end before it or inside it.
    private var lastOpportunity: Int?
    /// The number of items without an emergency break between or inside them.
    private var undividedItems = 0
    /// Whether a `wbr` element precedes the next item.
    var followsWordBreak = false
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
    /// The decorations of the last text. The words of one text follow each other.
    private var decorated: (box: Box, decorations: [TextDecoration])?
    /// The decorations of each box that has any, which hold on to it.
    private var decorationsByOrigin: [ObjectIdentifier: TextDecoration] = [:]
    /// The extent of the patterned decorations that continue from the last text.
    private var decorationSpans: [ObjectIdentifier: (start: Double, end: Double)] = [:]
    /// The relative offset of the last decorated text. Lines do not continue at another offset.
    private var decorationOffset = CGPoint.zero
    /// Pre-measured atomic ruby pairs keyed by their placeholder `Box` identity.
    private var rubyPairs: [ObjectIdentifier: RubyPairLayout] = [:]

    mutating func addRubyPair(_ pair: RubyPairLayout, breakBefore: Bool, context: InlineContext?) {
        rubyPairs[ObjectIdentifier(pair.box)] = pair
        add(.atomic(pair.box, breakBefore: breakBefore, context: context))
    }
    private var solidDecorations = SolidDecorations()

    init(
        engine: Engine,
        container: Box,
        y: Double,
        width: Double,
        floats: Engine.FloatContext?,
        start: TextIndent.LineStart,
        clamp: LineClamp?,
        firstLine: FirstLineStyle? = nil,
        initialSeparator: TextSource.Separator = .block,
        firstLetterBoxID: ObjectIdentifier? = nil
    ) {
        self.engine = engine
        self.clamp = clamp
        self.container = container
        self.containerOwner = Self.interactionOwner(for: container.node)
        self.cursor = y
        self.startY = y
        self.textBoxTrim = TextBoxTrim(container: container, scale: engine.scale)
        self.isFirstLine = start == .first
        self.firstLine = firstLine
        self.firstLetterBoxID = firstLetterBoxID
        self.firstLineActive = firstLine != nil && start == .first
        self.separator = initialSeparator
        if let firstLine, start == .first {
            var cache: [ObjectIdentifier: Set<String>] = [:]
            self.firstLineContainer = firstLine.styledBox(
                for: container,
                container: container,
                inlineAncestors: [],
                engine: engine,
                declaredCache: &cache
            )
            self.declaredCache = cache
        } else {
            self.firstLineContainer = nil
        }
        self.width = width
        self.tolerance = 1 / (64 * engine.scale)
        self.floats = floats
        alignment = LineAlignment(container)
        indent = TextIndent(container, basis: width)
        self.start = start
        if firstLine == nil, floats == nil, firstLetterBoxID == nil,
            engine.whitespaceMode(of: container).wraps
        {
            wrapStyle = WrapStyle(rawValue: container["text-wrap-style"].lowercased()) ?? .auto
        } else {
            wrapStyle = .auto
        }
        updateIndentation()
        updateSpan()
    }

    mutating func styledForFirstLine(_ box: Box, context: InlineContext?) -> Box {
        guard firstLineActive, let firstLine, ObjectIdentifier(box) != firstLetterBoxID else { return box }
        let id = ObjectIdentifier(box)
        if let cached = firstLineBoxes[id] { return cached }
        var ancestors: [Box] = []
        var current = context
        while let inline = current {
            ancestors.append(inline.box)
            current = inline.parent
        }
        let clone = firstLine.styledBox(
            for: box,
            container: container,
            inlineAncestors: ancestors,
            engine: engine,
            declaredCache: &declaredCache
        )
        firstLineBoxes[id] = clone
        if clone !== box { originalByFirstLineBox[ObjectIdentifier(clone)] = box }
        return clone
    }

    private func restoreOriginalStyle(_ item: InlineItem) -> InlineItem {
        guard case .text(let run) = item,
            let original = originalByFirstLineBox[ObjectIdentifier(run.box)]
        else { return item }
        let text = run.fallbackText ?? run.text
        let spacing = original.spacing
        let advance: Double? =
            run.kind == .word || run.kind == .space || run.kind == .preservedSpace
            ? engine.singleRunWidth(text, box: original, spacing: spacing)
            : run.advanceWidth
        return .text(
            InlineTextRun(
                text: text,
                kind: run.kind,
                box: original,
                context: run.context,
                breakBefore: run.breakBefore,
                spacing: spacing,
                advanceWidth: advance,
                breaks: text.utf8.count == run.text.utf8.count ? run.breaks : [],
                hyphenBreaks: text.utf8.count == run.text.utf8.count ? run.hyphenBreaks : [],
                endsWithAutoHyphen: run.endsWithAutoHyphen
            )
        )
    }

    private mutating func restoreOriginalStyles(in slice: inout ArraySlice<InlineItem>) {
        guard !originalByFirstLineBox.isEmpty else { return }
        slice = slice.map { restoreOriginalStyle($0) }[...]
    }

    private mutating func updateIndentation() {
        if let indent { indentation = indent.advance(at: start) }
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
        let occupied = used - (trailingCollapsedSpace?.advance ?? 0) - trailingPreservedSpace + reserve
        if !deferredFloats.isEmpty
            || (!items.isEmpty && occupied + box.frame.width + box.margin.horizontal > available)
        {
            deferredFloats.append(box)
        } else {
            engine.placeFloat(box, in: floats, at: cursor)
            updateSpan()
        }
    }

    /// Break the line after the content of `context`. An empty line has cloned edges.
    mutating func forceBreak(in context: InlineContext?, clear: Engine.ClearMode = .none) {
        followsWordBreak = false
        // A collapsed space without room has ended the line that this break
        // belongs to (CSS Text §4.1.2). Boxes opened since then stay open.
        if separator == .space, items.allSatisfy(\.joinsText) {
            let edges = items
            items.removeAll(keepingCapacity: true)
            start = .forced
            if pending.isEmpty {
                separator = .block
                skipBalance = false
            } else {
                flush(.forced)
            }
            items = edges
        } else {
            if items.isEmpty { openClones(in: context) }
            flush(.forced)
        }
        if clear != .none, let floats {
            let cleared = floats.cleared(cursor, by: clear)
            if cleared > cursor {
                cursor = cleared
                updateSpan()
            }
        }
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
        var offset = 0.0
        var previous: InlineText?
        for var item in content where resume(at: item) {
            if case .text(let run) = item, run.kind == .preservedSpace, run.text == "\t" {
                let advance = engine.tabAdvance(from: offset, box: run.box)
                item = .text(
                    InlineTextRun(
                        text: "\t",
                        kind: .preservedSpace,
                        box: run.box,
                        context: run.context,
                        breakBefore: run.breakBefore,
                        spacing: run.spacing,
                        advanceWidth: advance
                    )
                )
            }
            if !item.joinsText {
                offset += engine.kerning(from: previous, to: item.text) + measure(item)
                previous = item.text
            }
            items.append(item)
        }
        lastOpportunity = items.lastIndex(where: \.hasOpportunity)
    }

    mutating func takeWordBreak() -> Bool {
        defer { followsWordBreak = false }
        return followsWordBreak
    }

    /// Whether the line can end between the preceding content and this text, or
    /// an atomic inline without text. The innermost box around both controls that
    /// break, except after a space, whose own box does (CSS Text §5.1).
    mutating func allowsBreak(before text: String?, in context: InlineContext?) -> Bool {
        if takeWordBreak() { return true }
        guard let last = items.last(where: { !$0.isEdge }) else { return false }
        if last.isPreservedSpace { return true }
        if last.isSpace, text != nil { return false }
        let box = InlineContext.common(last.context, context)?.box ?? container
        let mode = engine.whitespaceMode(of: box)
        guard mode.wraps else { return false }
        guard case .text(let run) = last else { return text?.startsWithGlue != true }
        guard let text else { return !run.text.endsWithGlue }
        let rules = LineBreakRules(box, wraps: true, breaksSpaces: mode.breaksSpaces)
        return rules.allowsBreak(between: run.text, and: text)
    }

    mutating func add(
        _ rawItem: InlineItem,
        precedesPreservedSpace: Bool = false,
        endsParagraph: Bool = false
    ) {
        var item =
            !firstLineActive && !originalByFirstLineBox.isEmpty
            ? restoreOriginalStyle(rawItem)
            : rawItem
        if case .text(let run) = item, run.kind == .preservedSpace, run.text == "\t", run.advanceWidth == nil
        {
            item = .text(
                InlineTextRun(
                    text: "\t",
                    kind: .preservedSpace,
                    box: run.box,
                    context: run.context,
                    breakBefore: run.breakBefore,
                    spacing: run.spacing,
                    advanceWidth: engine.tabAdvance(from: used, box: run.box)
                )
            )
        }
        guard resume(at: item) else { return }
        if case .atomic(let box, _, _) = item, rubyPairs[ObjectIdentifier(box)] == nil,
            box.frame.size == .zero || box.usesPercentageHeight
        {
            // Atomic inline boxes establish their own formatting context. Text
            // nodes never reach this path, which prevents recursive text layout.
            engine.layout(box, width: width, height: engine.definiteHeight.value)
        }
        let itemWidth = measure(item)
        let kern = item.text == nil ? 0 : engine.kerning(from: precedingText, to: item.text)
        if fits(item, advance: itemWidth + kern) || item.isPreservedSpace || item.isOpeningEdge {
            // An opening edge belongs to the content after it, which decides
            // where the line ends.
            append(item, width: itemWidth + kern)
        } else if item.isSpace {
            if used - trailingPreservedSpace > limit, let opportunity = lastBreak(allowedAtEnd: false) {
                wrap(at: opportunity)
                add(item, precedesPreservedSpace: precedesPreservedSpace, endsParagraph: endsParagraph)
                return
            }
            // The preserved spaces that follow hang on this line, so it cannot end yet.
            if precedesPreservedSpace { return }
            // A collapsed space at the beginning of a wrapped line is
            // discarded by CSS whitespace processing.
            if item.canBreakBefore, wraps(item.box), !items.allSatisfy(\.isClonedEdge) {
                flush(.soft, space: item, endsParagraph: endsParagraph)
            } else {
                append(item, width: itemWidth + kern)
                if item.canBreakBefore, let index = breakIndex(before: items.count - 1) {
                    wrap(at: (index, 0))
                }
            }
        } else if case .text(let run) = item, wraps(run.box) {
            place(run)
        } else {
            place(item, width: itemWidth)
        }
    }

    private func wraps(_ box: Box) -> Bool { engine.whitespaceMode(of: box).wraps }

    private func fits(_ item: InlineItem, advance: Double) -> Bool {
        let hanging = item.isClosingEdge ? trailingPreservedSpace : 0
        return used + advance + item.reserve - hanging <= limit
    }

    /// Add an item that cannot be divided. It moves to a new line if the line
    /// has an earlier break opportunity, and overflows otherwise.
    private mutating func place(_ initialItem: InlineItem, width initialWidth: Double) {
        var item = initialItem
        var itemWidth = initialWidth
        while true {
            guard resume(at: item) else { return }
            let kern = item.text == nil ? 0 : engine.kerning(from: precedingText, to: item.text)
            if !fits(item, advance: itemWidth + kern) {
                if let position = lastBreak(allowedAtEnd: item.canBreakBefore)
                    ?? lastResort(before: item, allowedAtEnd: item.canBreakBefore)
                {
                    let wasFirstLine = firstLineActive
                    wrap(at: position)
                    if wasFirstLine && !firstLineActive {
                        item = restoreOriginalStyle(item)
                        itemWidth = measure(item)
                    }
                    continue
                }
                if moveBelowFloat() { continue }
            }
            append(item, width: itemWidth + kern)
            return
        }
    }

    /// Fill the line up to the last break opportunity that fits, and continue the
    /// word on new lines. Shape the unbroken text on each line as a whole.
    private mutating func place(_ word: InlineTextRun) {
        let length = word.text.utf8.count
        let reserve = word.context?.clonedEdges?.end ?? 0
        var ends = word.breaks + [length]
        var next = 0
        var start = 0
        // Emergency breaks apply only to the segments that need them.
        var divided = 0
        while true {
            resume(at: .text(word))
            let first = word.part(start..<ends[next])
            let kern = engine.kerning(from: precedingText, to: InlineItem.text(first).text)
            let available = limit - used - kern - reserve
            var last = lastFitting(ends[next...], of: word, from: start, available: available)
            if last == nil {
                let allowedAtEnd = start == 0 && word.breakBefore
                if let opportunity = lastBreak(allowedAtEnd: allowedAtEnd) {
                    let wasFirstLine = firstLineActive
                    wrap(at: opportunity)
                    if wasFirstLine && !firstLineActive,
                        case .text(let restored) = restoreOriginalStyle(.text(word.suffix(from: start))),
                        restored.box !== word.box
                    {
                        place(restored)
                        return
                    }
                    continue
                }
                if width > 0 || floats == nil, divided < ends[next], word.box.canBreakLongWords() {
                    divided = ends[next]
                    ends.insert(contentsOf: word.text.characterBoundaries(in: start..<divided), at: next)
                    continue
                }
                if let position = lastResort(before: .text(word), allowedAtEnd: allowedAtEnd) {
                    let wasFirstLine = firstLineActive
                    wrap(at: position)
                    if wasFirstLine && !firstLineActive,
                        case .text(let restored) = restoreOriginalStyle(.text(word.suffix(from: start))),
                        restored.box !== word.box
                    {
                        place(restored)
                        return
                    }
                    // The word may fit whole after the rest of the divided text.
                    ends = word.breaks + [length]
                    next = 0
                    divided = 0
                    continue
                }
                if moveBelowFloat() { continue }
                last = next
            }
            let end = ends[last ?? next]
            let part = end == length ? word.suffix(from: start) : word.part(start..<end)
            append(.text(part), width: kern + measure(.text(part)))
            if end == length { return }
            let wasFirstLine = firstLineActive
            flush(.soft, then: .none)
            if wasFirstLine && !firstLineActive,
                case .text(let restored) = restoreOriginalStyle(.text(word.suffix(from: end))),
                restored.box !== word.box
            {
                place(restored)
                return
            }
            start = end
            next = (last ?? next) + 1
        }
    }

    /// The last of the ends that leaves the text from `start` within the available width.
    private func lastFitting(
        _ ends: ArraySlice<Int>,
        of word: InlineTextRun,
        from start: Int,
        available: Double
    ) -> Int? {
        func advance(to index: Int) -> Double { measure(.text(word.part(start..<ends[index]))) }
        guard advance(to: ends.startIndex) <= available else { return nil }
        // Bracket the fitting prefix before bisecting. Measuring every
        // growing prefix would cache quadratic amounts of shaped text.
        var last = ends.startIndex
        var step = 1
        while last + step < ends.endIndex, advance(to: last + step) <= available {
            last += step
            step *= 2
        }
        var limit = min(last + step, ends.endIndex)
        while last + 1 < limit {
            let mid = last + (limit - last) / 2
            if advance(to: mid) <= available { last = mid } else { limit = mid }
        }
        // A break at a soft hyphen also needs room for the visible hyphen.
        while ends[last] < word.text.utf8.count {
            // An emergency break leaves the soft hyphen with the text before it.
            if last > ends.startIndex, word.text.hasSoftHyphen(at: ends[last]),
                word.box.hyphenatesAtSoftHyphens
            {
                last -= 1
                continue
            }
            let part = word.part(start..<ends[last])
            let hyphen = hyphenWidth(after: part)
            if hyphen == 0 || measure(.text(part)) + hyphen <= available { break }
            guard last > ends.startIndex else { return nil }
            last -= 1
        }
        return last
    }

    /// The hyphen that a line shows when it ends after this text.
    private func hyphen(after run: InlineTextRun) -> InlineItem? {
        guard run.kind == .word, run.endsWithHyphen else {
            return nil
        }
        return .text(
            InlineTextRun(
                text: run.box.hyphenText,
                kind: .hyphen,
                box: run.box,
                context: run.context,
                spacing: run.spacing
            )
        )
    }

    private func hyphenWidth(after run: InlineTextRun) -> Double { hyphen(after: run).map(measure) ?? 0 }

    /// CSS 2 §9.5: content that does not fit next to a float starts below it.
    private mutating func moveBelowFloat() -> Bool {
        guard let floats, width < floats.width, items.allSatisfy(\.isOpeningEdge),
            let bottom = floats.nextBottom(after: cursor)
        else { return false }
        cursor = bottom
        updateSpan()
        return true
    }

    /// The line ends before an item, or at an offset inside its text.
    private typealias BreakPosition = (index: Int, offset: Int)

    private mutating func wrap(at position: BreakPosition) {
        var trailing = items[position.index...]
        items.removeSubrange(position.index...)
        var space: InlineItem?
        if position.offset > 0, case .text(let run)? = trailing.popFirst() {
            items.append(.text(run.part(0..<position.offset)))
            trailing = [.text(run.suffix(from: position.offset))] + trailing[...]
        } else if let first = trailing.firstIndex(where: { !$0.isOpeningEdge }), trailing[first].isSpace {
            space = trailing.remove(at: first)
        }
        let wasFirstLine = firstLineActive
        used = lineWidth()
        flush(.soft, then: space == nil ? .none : .space, space: space)
        if wasFirstLine && !firstLineActive {
            restoreOriginalStyles(in: &trailing)
        }
        startLine(with: trailing)
        used = lineWidth()
    }

    /// The last break opportunity on the line, including one at its current end.
    /// It leaves room for the hyphen after a soft hyphen, unless `hyphenOverflows`.
    private func lastBreak(allowedAtEnd: Bool, hyphenOverflows: Bool = false) -> BreakPosition? {
        func position(before end: Int) -> BreakPosition? {
            guard let index = breakIndex(before: end), hyphenOverflows || hasRoomForHyphen(before: index)
            else { return nil }
            return (index, 0)
        }
        if allowedAtEnd, let position = position(before: items.count) { return position }
        var candidate = lastOpportunity
        while let index = candidate {
            if case .text(let run) = items[index], !run.breaks.isEmpty {
                for offset in run.breaks.reversed() {
                    let part = run.part(0..<offset)
                    let hyphen = hyphenWidth(after: part)
                    if hyphen == 0 || hyphenOverflows { return (index, offset) }
                    let start = used - lineWidth(from: index)
                    if start + measure(.text(part)) + hyphen <= limit { return (index, offset) }
                }
            }
            if items[index].canBreakBefore, let position = position(before: index) { return position }
            candidate = items[..<index].lastIndex(where: \.hasOpportunity)
        }
        return nil
    }

    private func hasRoomForHyphen(before index: Int) -> Bool {
        if index < items.count, items[index].isSpace { return true }
        guard case .text(let run)? = items[..<index].last(where: { !$0.isClosingEdge }) else { return true }
        let hyphen = hyphenWidth(after: run)
        return hyphen == 0 || used - lineWidth(from: index) + hyphen <= limit
    }

    /// Where to end the line before an item when no opportunity fits.
    private mutating func lastResort(before item: InlineItem, allowedAtEnd: Bool) -> BreakPosition? {
        emergencyBreak(before: item) ?? lastBreak(allowedAtEnd: allowedAtEnd, hyphenOverflows: true)
    }

    /// CSS Text §5.5: `overflow-wrap` lets the line end between any two characters.
    /// A closing edge stays with the character before it.
    private mutating func emergencyBreak(before item: InlineItem) -> BreakPosition? {
        var next = item.isEdge ? nil : item
        var end = items.count
        // Long unbreakable lines only search the items added since the last time.
        let searched = max(0, undividedItems - 1)
        for index in items[searched...].indices.reversed() where !items[index].isEdge {
            let current = items[index]
            if let next, divides(between: current, and: next), let index = breakIndex(before: end) {
                return (index, 0)
            }
            if case .text(let run) = current, run.kind == .word, wraps(run.box), run.box.canBreakLongWords(),
                let offset = run.lastEmergencyBreak
            {
                return (index, offset)
            }
            next = current
            end = index
        }
        undividedItems = (items.lastIndex { !$0.isEdge } ?? -1) + 1
        return nil
    }

    /// The innermost box around both items controls an emergency break between them.
    private func divides(between left: InlineItem, and right: InlineItem) -> Bool {
        let box = InlineContext.common(left.context, right.context)?.box ?? container
        guard box.canBreakLongWords(), wraps(box) else { return false }
        guard case .text(let run) = left else { return true }
        // The break at a hyphen needs room for the hyphen.
        if run.endsWithHyphen { return false }
        guard case .text(let following) = right, let last = run.text.last, let first = following.text.first
        else { return true }
        // Combining marks in another box stay with their character.
        return "\(last)\(first)".count == 2
    }

    /// A break before an atomic inline carries its enclosing opening
    /// edges to the next line. An edge alone cannot form a preceding line.
    private func breakIndex(before end: Int) -> Int? {
        var index = end
        while index > 0, items[index - 1].isOpeningEdge { index -= 1 }
        // The line ends at a space inside the box, so its opening edge stays.
        if index > 0, end < items.count, items[end].isSpace, wraps(items[end].box) { return end }
        if index > 0, items[index - 1].isSpace { index -= 1 }
        return index > 0 ? index : nil
    }

    enum LineBreak { case soft, forced, end }

    mutating func flush(
        _ reason: LineBreak,
        then next: TextSource.Separator = .space,
        space: InlineItem? = nil,
        endsParagraph: Bool = false
    ) {
        var next = next
        defer {
            separator = reason == .soft ? next : .block
            if reason == .forced { skipBalance = false }
            start = reason == .forced ? .forced : .soft
            lastOpportunity = nil
            undividedItems = 0
        }
        // CSS Text §4.1.2 removes collapsible line-end spaces before alignment.
        if discardTrailingCollapsedSpace() {
            next = .space
        } else if reason == .soft, space == nil {
            appendHyphen()
        }
        // CSS Text §4.1.3: preserved spaces hang after a soft break. Before any
        // other break they only hang when they do not fit.
        hanging = trailingPreservedSpace
        if hanging > 0, reason != .soft { hanging = min(hanging, max(0, used - available)) }
        closeClones()
        self.endsParagraph = endsParagraph || reason != .soft
        if reason == .soft && wrapStyle != .auto && !skipBalance {
            pending.append(
                InlineLine(
                    items: items,
                    width: used,
                    separator: separator,
                    spaceAfter: space,
                    hanging: hanging,
                    indentation: indentation
                )
            )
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
            if !items.isEmpty {
                pending.append(
                    InlineLine(
                        items: items,
                        width: used,
                        separator: separator,
                        hanging: hanging,
                        indentation: indentation
                    )
                )
            }
            if wrapStyle == .balance {
                if pending.count <= Self.balanceLineLimit, let lines = rebalancedLines() { pending = lines }
            } else {
                improveEnding()
            }
            pending[pending.count - 1].endsParagraph = true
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
            if let textBoxTrim, textBoxTrim.end, let lastLineEndTrim {
                cursor = max(startY, cursor - lastLineEndTrim)
            }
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
            if group.effects.isAlwaysTransparent {
                container.lines.removeSubrange(commandStart...)
                container.textSources.removeSubrange(sourceStart...)
            } else {
                container.lines.gatherInlineLayer(group.effects, from: commandStart)
            }
        }
        for group in groups.dropFirst(shared) {
            openGroups.append((group, container.lines.count, container.textSources.count))
            container.inlineLayers.insert(ObjectIdentifier(group.box.node))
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
            guard before >= minimum, after + destination.indentation <= width + tolerance else { break }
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
        func extent(_ line: InlineLine) -> Double { line.width + line.indentation }
        let target = balance ? pending.reduce(0.0) { $0 + extent($1) } / Double(lineCount) : width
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
                    let used = usedWidth(from: start, to: end) + pending[line - 1].indentation
                    guard used <= width + tolerance else { continue }
                    let cost = breaks[line - 1][start].cost + (repairOrphan ? 0 : penalty(used))
                    if cost < breaks[line][end].cost { breaks[line][end] = (cost, start) }
                }
            }
        }
        let cost = breaks[lineCount][wordCount].cost
        guard cost.isFinite else { return nil }
        if balance, cost >= pending.reduce(0.0, { $0 + penalty(extent($1)) }) { return nil }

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
                    separator: pending[line - 1].separator,
                    indentation: pending[line - 1].indentation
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
        hanging = line.hanging
        indentation = line.indentation
        endsParagraph = line.endsParagraph
        paintCurrentLine()
    }

    private mutating func paintCurrentLine() {
        justifyLine()
        var (positions, height, rootBaseline) = alignLine()
        if isFirstLine, let textBoxTrim, textBoxTrim.start {
            let startTrim = (rootBaseline - cursor) - textBoxTrim.overEdge
            if startTrim != 0 {
                rootBaseline -= startTrim
                var shiftedGroups: Set<ObjectIdentifier> = []
                for position in positions.values
                where shiftedGroups.insert(ObjectIdentifier(position.group)).inserted {
                    position.group.offset -= startTrim
                }
                height = max(0, height - startTrim)
            }
        }
        let paintedFirstLine = isFirstLine
        isFirstLine = false
        firstLineActive = false
        if let textBoxTrim, textBoxTrim.end {
            lastLineEndTrim = (cursor + height - rootBaseline) - textBoxTrim.underEdge
        }
        if container.firstLineBaseline == nil { container.firstLineBaseline = rootBaseline }
        decorationSpans.removeAll(keepingCapacity: true)
        decorationOffset = .zero
        solidDecorations = SolidDecorations()
        let overflows =
            used - hanging > limit && container.overflow.clipsX && container["text-overflow"] == "ellipsis"
        let clamps = clamp?.isAtLastLine == true
        let elide = overflows || clamps
        if elide { transition(to: []) }
        let lineStart = container.lines.count
        if paintedFirstLine, let firstLineContainer,
            let bg = firstLineContainer.resolvedColor("background-color"), bg.w > 0
        {
            container.lines.append(
                .fill(CGRect(x: left, y: cursor, width: available, height: height), bg, radius: 0)
            )
        }
        // Text that starts at the right edge has its indent there.
        let lineAlignment: LineAlignment
        if alignment.isPlaintext {
            let isRTL =
                plaintextParagraphRTL ?? Bidi.firstStrongDirection(in: items) ?? alignment.isRightToLeft
            plaintextParagraphRTL = isRTL
            lineAlignment = alignment.withParagraphDirection(rtl: isRTL)
        } else {
            lineAlignment = alignment
        }
        items = Bidi.reorder(items, container: container, baseRTL: lineAlignment.isRightToLeft)
        let indented = lineAlignment.isRightToLeft ? left : left + indentation
        var x = indented + lineAlignment.offset(of: available - (used - hanging), isLast: endsParagraph)
        let lineLeft = x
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
            case .text(let run):
                let string = run.text
                let context = run.context
                let spacing = run.spacing
                let isHyphen = run.kind == .hyphen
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
                let isHidden = box.isHidden
                let visible = visibleGroup && !isHidden
                let generated = box.node.parent?.tag == "#generated"
                var remaining = string.utf8.count
                let shadowStart = container.lines.count
                let sourceStart = container.textSources.count
                let offset = context?.offset ?? .zero
                if offset != decorationOffset {
                    decorationOffset = offset
                    decorationSpans.removeAll(keepingCapacity: true)
                    solidDecorations = SolidDecorations()
                }
                let itemWidth = measure(item) + leading + trailing
                let decorated = (left: x + offset.x, right: x + offset.x + itemWidth)
                let shadows = box.textShadows
                let decorations = isHidden ? [] : self.decorations(of: run)
                var textRuns: [TextDecoration.Run] = []
                if decorations.contains(where: { $0.skipInk != .none }) {
                    _ = engine.textWidth(string, box: box, spacing: spacing, measured: run.advanceWidth) {
                        piece,
                        font,
                        runOffset,
                        _ in
                        textRuns.append(
                            TextDecoration.Run(
                                text: piece,
                                font: font,
                                origin: CGPoint(x: paintX + runOffset + offset.x, y: baseline + offset.y),
                                spacing: spacing
                            )
                        )
                    }
                }
                func strokes(aboveText: Bool) -> [SolidDecorations.Strokes] {
                    decorations.map { decoration in
                        let id = ObjectIdentifier(decoration.origin)
                        let line = decoration.reference === decoration.origin ? positions[id] : nil
                        let built = decoration.commands(
                            aboveText: aboveText,
                            from: decorated.left,
                            to: decorated.right,
                            baseline: offset.y + (line.map { $0.group.offset + $0.baseline } ?? rootBaseline),
                            span: decorationSpans[id] ?? (decorated.left, decorated.right),
                            runs: aboveText ? [] : textRuns
                        )
                        return (decoration, built.commands, built.skipped)
                    }
                }
                var decorationStart = shadowStart
                var ink: [DrawCommand] = []
                if !decorations.isEmpty {
                    for decoration in decorations where decoration.isPatterned {
                        let id = ObjectIdentifier(decoration.origin)
                        if let span = decorationSpans[id], decorated.left + itemWidth / 2 < span.end {
                            continue
                        }
                        let end = decorationEnd(
                            of: decoration.origin,
                            from: index,
                            at: decorated.left,
                            leading: leading
                        )
                        decorationSpans[id] = (decorated.left, end)
                    }
                    // Each text casts its own shadow, so its lines stay separate.
                    if shadows != nil { solidDecorations = SolidDecorations() }
                    let below = strokes(aboveText: false)
                    (decorationStart, ink) = solidDecorations.paintBelow(
                        below,
                        from: decorated.left,
                        to: decorated.right,
                        groups: openGroups.count,
                        in: &container.lines
                    )
                }
                let textStart = container.lines.count
                if !(run.kind == .preservedSpace && run.text == "\t") {
                    _ = engine.textWidth(string, box: box, spacing: spacing, measured: run.advanceWidth) {
                        run,
                        font,
                        offset,
                        width in
                        let origin = CGPoint(x: paintX + offset, y: baseline)
                        let command: DrawCommand =
                            if let stroke = box.textStroke {
                                .strokedText(
                                    run,
                                    font,
                                    box.textInk,
                                    origin: origin,
                                    spacing: spacing,
                                    stroke: stroke
                                )
                            } else {
                                .text(
                                    run,
                                    font,
                                    box.textInk,
                                    origin: origin,
                                    spacing: spacing
                                )
                            }
                        let (ascent, descent) = lineExtent(of: font)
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
                                    height: ascent + descent
                                ),
                                separator: separator,
                                selectable: visible && !generated && !isHyphen && box.usedUserSelect != .none,
                                isVisible: visible,
                                isHyphen: isHyphen,
                                underlay: container.lines.count - decorationStart,
                                styleSource: box
                            )
                        )
                        if visible && !generated && !isHyphen { separator = .none }
                        container.lines.append(command)
                        if visible && !isHyphen, let emphasis = TextEmphasis(box: box) {
                            emphasis.paint(
                                text: run,
                                font: font,
                                spacing: spacing,
                                origin: origin,
                                into: &container.emphasisMarks
                            )
                        }
                    }
                }
                container.finishText(
                    baseline: baseline,
                    offset: offset,
                    lines: textStart,
                    sources: sourceStart
                )
                let texts = clipsBackgroundsToText ? Array(container.lines[textStart...]) : []
                if !decorations.isEmpty {
                    let above = strokes(aboveText: true)
                    ink += solidDecorations.paintAbove(above, in: &container.lines)
                    ink = ink.map(\.opaqueSilhouette)
                }
                if visible {
                    container.textStrokes += ink
                    if clipsBackgroundsToText { ink += texts.map(\.opaqueSilhouette) }
                    var ancestor = clipsBackgroundsToText ? context : nil
                    while let inline = ancestor {
                        if let id = textFragments[ObjectIdentifier(inline.box)] { fragmentText[id] += ink }
                        ancestor = inline.parent
                    }
                }
                if !isHidden, let shadows {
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
                    let line = CGRect(x: x, y: cursor, width: itemWidth, height: height)
                    container.interactionFragments.append((line.offsetBy(dx: offset.x, dy: offset.y), owner))
                }
                x += itemWidth
                // A separating edge already advances x and starts a new fragment.
                if let next, startsTextFragment(item.text, next) {
                    let fragmentWidth = x - fragmentStart
                    paintShift += fragmentWidth.layoutUnit(.up) - fragmentWidth
                    fragmentStart = x
                }
                leading = trailing
            case .atomic(let box, _, let context):
                separator = .block
                let offset = context?.offset ?? .zero
                let itemWidth = measure(item)
                var outerTop = position.group.offset + position.top
                if box.isShapeMarker {
                    outerTop += position.baseline - position.top - box.frame.height - box.margin.vertical
                }
                box.frame.origin = CGPoint(x: x + box.margin.left, y: outerTop + box.margin.top)
                if let rubyPair = rubyPairs[ObjectIdentifier(box)] {
                    if !openGroups.isEmpty || context?.groups.isEmpty == false {
                        transition(to: context?.groups ?? [])
                    }
                    let owner = cachedInteractionOwner(for: rubyPair.ruby.node)
                    if let owner {
                        let frame = box.frame.offsetBy(dx: offset.x, dy: offset.y)
                        container.interactionFragments.append((frame, owner))
                    }
                    paintRubyRuns(
                        rubyPair.base,
                        startX: x + (rubyPair.width - rubyPair.baseWidth) / 2 + offset.x,
                        baseline: outerTop + rubyPair.baseline + offset.y,
                        owner: owner
                    )
                    separator = .block
                    paintRubyRuns(
                        rubyPair.annotation,
                        startX: x + (rubyPair.width - rubyPair.annotationWidth) / 2 + offset.x,
                        baseline: outerTop + rubyPair.annotationBaseline + offset.y,
                        owner: owner
                    )
                    separator = .block
                } else {
                    var ancestor = clipsBackgroundsToText ? item.contextBefore : nil
                    while let inline = ancestor {
                        if let id = textFragments[ObjectIdentifier(inline.box)] {
                            let local = box.positionedFrame(at: offset, parentSize: container.frame.size)
                            fragmentText[id] += box.textSilhouettes(at: box.scrolledContent(in: local).origin)
                        }
                        ancestor = inline.parent
                    }
                    if let owner = cachedInteractionOwner(for: box.node) {
                        let frame = box.frame.offsetBy(dx: offset.x, dy: offset.y)
                        container.interactionFragments.append((frame, owner))
                    }
                }
                x += itemWidth
                fragmentStart = x
                paintShift = 0
            }
        }
        var restore: (() -> Void)?
        if elide {
            transition(to: [])
            if !overflows {
                restore = { [container, original = container.ellipsized] in
                    container.ellipsized = original
                    container.ellipsized?.lines.append(contentsOf: container.lines[lineStart...])
                }
            }
            if container.ellipsized == nil {
                container.ellipsized = EllipsizedContent(lines: Array(container.lines[..<lineStart]))
            }
            appendEllipsizedLine(from: lineStart, at: lineLeft, baseline: rootBaseline, clamps: clamps)
        } else if container.ellipsized != nil {
            transition(to: [])
            container.ellipsized?.lines.append(contentsOf: container.lines[lineStart...])
        }
        maxLineEnd = max(maxLineEnd, x - hanging)
        minLineStart = min(minLineStart, lineLeft)
        lines?.append(top: cursor, height: height, boxes: items.lazy.map(\.box))
        if endsParagraph { plaintextParagraphRTL = nil }
        cursor += height
        clamp?.endLine(at: cursor, restore: restore)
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
        let fragment = CGRect(
            x: left,
            y: baseline - metrics.ascent - box.padding.top - box.border.top,
            width: max(0, right - left),
            height: metrics.ascent + metrics.descent + box.padding.vertical + box.border.vertical
        )
        if context.isContainingBlock { box.includeInlineFragment(fragment) }
        guard !fragment.isEmpty else { return }
        let rect = fragment.offsetBy(dx: context.offset.x, dy: context.offset.y)
        if let owner = cachedInteractionOwner(for: box.node) {
            container.decoratedInlines.insert(ObjectIdentifier(box.node))
            container.interactionFragments.append((rect, owner))
        }
        guard !box.isHidden else { return }
        let space = PaintSpace(scale: engine.scale)
        let painted = rect.offsetBy(dx: shift, dy: 0)
        let radii = box.cornerRadii(in: painted.size, slice: slice)
        let bounds = space.snapped(painted)
        let shadows = box.shadows(in: bounds, radii: radii, border: slice.edges(box.border))
        for shadow in shadows where !shadow.inset {
            container.lines.append(.shadow(shadow))
        }
        // The text of this fragment follows its background.
        let textMask = fragmentText.count
        if box["background-clip"].lowercased().contains("text") {
            fragmentText.append([])
            textFragments[ObjectIdentifier(box)] = textMask
        }
        if !box.clonesDecoration, !slice.start || !slice.end, box.hasBackgroundImage {
            let id = slicedBackgrounds.count
            slicedBackgrounds.append(
                SlicedBackground(
                    box: box,
                    painted: painted,
                    radii: radii,
                    slice: slice,
                    textFragment: textMask
                )
            )
            slicedGroups[ObjectIdentifier(box), default: []].append(id)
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
                textMask: { GroupMask(commands: [], bounds: $0, clip: $0, fragment: textMask) },
                commands: &container.lines
            )
        }
        for shadow in shadows where shadow.inset {
            container.lines.append(.shadow(shadow))
        }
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
    private func appendEllipsizedLine(from start: Int, at line: Double, baseline: Double, clamps: Bool) {
        var markerFont = container.font
        let markerWidth = engine.textWidth("…", box: container) { _, font, _, _ in markerFont = font }
        let rtl = alignment.isRightToLeft
        let content = used - hanging
        // The start edge of the text. The marker replaces what follows at the other end.
        let edge = rtl ? line + content : line
        let limit = available - markerWidth
        let first = rtl ? items.count - 1 : 0
        var retained = 0.0
        var firstText = (rtl ? items.last : items.first)?.isAtomic != true
        for (index, item) in items.enumerated() where item.isAtomic {
            let box = item.box
            let end =
                rtl ? edge - box.frame.minX + box.margin.left : box.frame.maxX + box.margin.right - edge
            if index == first || end <= limit {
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
                    if !rtl, !firstText, origin.x - edge >= limit { continue }
                    let advance = engine.runWidth(string, font: font, spacing: spacing)
                    let offset = rtl ? edge - origin.x - advance : origin.x - edge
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
                case .strokedText(let string, let font, let color, var origin, let spacing, let stroke):
                    if !rtl, !firstText, origin.x - edge >= limit { continue }
                    let advance = engine.runWidth(string, font: font, spacing: spacing)
                    let offset = rtl ? edge - origin.x - advance : origin.x - edge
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
                    visible.append(
                        .strokedText(painted, font, color, origin: origin, spacing: spacing, stroke: stroke)
                    )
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
        // A line that leaves room for the marker keeps all of its text.
        let fits = clamps && content <= limit
        if fits { retained = content }
        var visible = fits ? Array(container.lines[start...]) : truncate(container.lines[start...])
        // Decorations end with the last visible text.
        if !fits {
            let extent = rtl ? edge - retained ... .infinity : -.infinity...edge + retained
            visible = visible.compactMap { $0.clippingFills(to: extent) }
        }
        container.ellipsized?.lines.append(contentsOf: visible)
        guard clamps || retained < available else { return }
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

    private func lineWidth(from start: Int = 0) -> Double {
        var previous: InlineText?
        var total = 0.0
        for item in items[start...] {
            if item.joinsText { continue }
            total += engine.kerning(from: previous, to: item.text) + measure(item)
            previous = item.text
        }
        return total
    }

    private func measure(_ item: InlineItem) -> Double {
        switch item {
        case .text(let run):
            return run.advanceWidth ?? engine.textWidth(run.text, box: run.box, spacing: run.spacing)
        case .edge(let edge, let context, _): return edge.advance(in: context.box)
        case .atomic(let box, _, _):
            // Atomic layout ran before measuring. A zero size, including an
            // empty inline-block without a native appearance, is meaningful.
            return box.frame.width + box.margin.horizontal
        }
    }

    private mutating func justifyLine() {
        guard (endsParagraph ? alignment.last : alignment.line) == .justify else { return }
        let room = available - (used - hanging)
        guard
            let spread = alignment.justification.distribute(room, over: items, measure: { measure($0) })
        else { return }
        items = spread
        used += room
    }

    /// Resolve every box once in its nearest aligned subtree. A top or bottom
    /// alignment starts a separate subtree whose whole bounds meet the line edge.
    private func alignLine() -> (
        positions: [ObjectIdentifier: InlinePosition], height: Double, baseline: Double
    ) {
        let root = AlignedSubtree(.baseline)
        let rootBox = (isFirstLine ? firstLineContainer : nil) ?? container
        let strut = rootBox.fontMetrics.baseline(lineHeight: rootBox.lineHeight)
        root.include(top: -strut, height: rootBox.lineHeight)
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
            case "sub":
                top = parentPosition.baseline - baseline + parent.subscriptDrop
            case "super":
                top = parentPosition.baseline - baseline - parent.superscriptRise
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

        func includeFallbackFonts(of run: InlineTextRun, at position: InlinePosition) {
            let box = run.box
            let cascade = box.fontCascade
            let scale = engine.scale
            let primary = box.font
            var seen: [ObjectIdentifier] = []
            cascade.forEachRun(in: run.text) { piece, font in
                let fonts = engine.usedFonts(
                    in: piece,
                    font: font,
                    primary: primary,
                    spacing: run.spacing
                )
                for used in fonts {
                    let id = ObjectIdentifier(used)
                    guard !seen.contains(id) else { continue }
                    seen.append(id)
                    let metrics = cascade.metrics(for: used, scale: scale)
                    let above = metrics.baseline(lineHeight: metrics.normalHeight)
                    position.group.include(top: position.baseline - above, height: metrics.normalHeight)
                }
            }
        }

        for item in items {
            if case .edge(_, let context, _) = item {
                _ = place(context.box, context: context.parent, atomic: false)
            } else {
                let position = place(
                    item.box,
                    context: item.context,
                    atomic: item.isAtomic && !item.box.isShapeMarker
                )
                if case .text(let run) = item, run.box.usesNormalLineHeight,
                    !(run.kind == .preservedSpace && run.text == "\t"), !run.text.isEmpty
                {
                    includeFallbackFonts(of: run, at: position)
                }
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

    private mutating func paintRubyRuns(
        _ runs: [RubyRun],
        startX: Double,
        baseline: Double,
        owner: DOM.Node?
    ) {
        var curX = startX
        for run in runs where !run.text.isEmpty {
            let box = run.box
            let spacing = box.spacing
            let visible = !box.isHidden
            _ = engine.textWidth(run.text, box: box, spacing: spacing) { piece, font, offset, runWidth in
                let origin = CGPoint(x: curX + offset, y: baseline)
                let command: DrawCommand =
                    if let stroke = box.textStroke {
                        .strokedText(
                            piece,
                            font,
                            box.textInk,
                            origin: origin,
                            spacing: spacing,
                            stroke: stroke
                        )
                    } else {
                        .text(piece, font, box.textInk, origin: origin, spacing: spacing)
                    }
                let (ascent, descent) = lineExtent(of: font)
                container.textSources.append(
                    TextSource(
                        node: ObjectIdentifier(box.node),
                        owner: owner,
                        command: command,
                        bounds: CGRect(
                            x: origin.x,
                            y: origin.y - ascent,
                            width: runWidth,
                            height: ascent + descent
                        ),
                        separator: separator,
                        selectable: visible && box.usedUserSelect != .none,
                        isVisible: visible,
                        isHyphen: false,
                        underlay: 0,
                        styleSource: box
                    )
                )
                if visible { separator = .none }
                container.lines.append(command)
            }
            curX += run.width
        }
    }

    private func inlineBaseline(_ box: Box) -> Double {
        if let ruby = rubyPairs[ObjectIdentifier(box)] { return ruby.baseline }
        let height = box.frame.height
        if let baseline = box.textControlBaseline { return box.margin.top + baseline }
        if box.display == "inline-flex" || box.display == "inline-grid", let first = box.firstBaseline {
            return box.margin.top + first
        }
        if box.display == "inline-block", !box.overflow.clipsY {
            // Lines that a clamp hides do not align the box.
            let clamps = LegacyFlexbox(box.style)?.lineClamp != nil
            let content = height - box.extras.height
            let baseline =
                clamps
                ? box.lines.filter { [$0].textBaseline() ?? 0 <= content }.textBaseline(last: true)
                : box.textBaseline(last: true)
            if let baseline {
                return box.margin.top + box.padding.top + box.border.top + box.flowOffsetY + baseline
            }
        }
        return height + box.margin.vertical
    }

    private mutating func append(_ item: InlineItem, width: Double) {
        if item.hasOpportunity { lastOpportunity = items.count }
        items.append(item)
        used += width
    }

    private var trailingCollapsedSpace: (index: Int, advance: Double)? {
        guard let index = items.lastIndex(where: { !$0.isClosingEdge && !$0.joinsText }),
            items[index].isSpace
        else { return nil }
        let last = items[index]
        let previous = items[..<index].last { !$0.joinsText }?.text
        return (index, measure(last) + engine.kerning(from: previous, to: last.text))
    }

    private mutating func discardTrailingCollapsedSpace() -> Bool {
        guard let space = trailingCollapsedSpace else { return false }
        items.remove(at: space.index)
        used -= space.advance
        return true
    }

    /// The advance of the preserved spaces at the end of the line.
    private var trailingPreservedSpace: Double {
        var advance = 0.0
        for item in items.reversed() where !item.isClosingEdge {
            guard item.isPreservedSpace else { break }
            advance += measure(item)
        }
        return advance
    }

    /// Show a hyphen inside the box whose soft hyphen ends the line.
    private mutating func appendHyphen() {
        guard let index = items.lastIndex(where: { !$0.isClosingEdge }), case .text(let run) = items[index],
            let hyphen = hyphen(after: run)
        else { return }
        items.insert(hyphen, at: index + 1)
        used += measure(hyphen)
    }

    /// The boxes that decorate this text. The line places the decorations of the inline boxes on it.
    private mutating func decorations(of run: InlineTextRun) -> [TextDecoration] {
        if let decorated, decorated.box === run.box { return decorated.decorations }
        let decorations = run.box.decoratingBoxes.compactMap { (origin) -> TextDecoration? in
            if let known = decorationsByOrigin[ObjectIdentifier(origin)] { return known }
            var context = run.context
            while let inline = context, inline.box !== origin { context = inline.parent }
            let decoration = TextDecoration(
                origin: origin,
                isInline: context != nil,
                root: container,
                scale: engine.scale
            )
            decorationsByOrigin[ObjectIdentifier(origin)] = decoration
            return decoration
        }
        decorated = (run.box, decorations)
        return decorations
    }

    /// The end of the adjoining texts that share this decoration.
    private mutating func decorationEnd(of origin: Box, from index: Int, at x: Double, leading: Double)
        -> Double
    {
        var end = x
        var leading = leading
        let groups = items[index].context?.groups.count
        for next in index..<items.count {
            let item = items[next]
            if item.joinsText { continue }
            guard case .text(let run) = item, item.context?.groups.count == groups,
                decorations(of: run).contains(where: { $0.origin === origin })
            else { break }
            let trailing = engine.kerning(from: item.text, to: followingText(after: next)) / 2
            end += measure(item) + leading + trailing
            leading = trailing
        }
        return end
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

    static func interactionOwner(for node: DOM.Node) -> DOM.Node? {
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
        let value = self["-webkit-text-fill-color"]
        return value.isEmpty ? ink : parseColor(value, currentColor: ink) ?? ink
    }

    /// Stroke parameters for `-webkit-text-stroke` and `paint-order` on HTML text.
    /// Returns `nil` when stroke width or alpha is zero so text uses the fill-only glyph atlas.
    var textStroke: TextStroke? {
        guard !isHidden else { return nil }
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
    var isClearText: Bool {
        switch self {
        case .text(_, _, let color, _, _): return color.w == 0
        case .strokedText(_, _, let color, _, _, let stroke):
            return color.w == 0 && (stroke.width <= 0 || stroke.color.w == 0)
        default: return false
        }
    }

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

    /// The command without the part of its fills outside the extent, or nil when nothing remains.
    fileprivate func clippingFills(to extent: ClosedRange<Double>) -> DrawCommand? {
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
