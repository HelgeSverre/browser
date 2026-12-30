import CSS
import CoreText
import DOM
import Foundation
import Graphics

typealias InlineText = (text: String, box: Box, baselineRoot: Box?)

/// A boundary inside a word with unchanged shaping and ink must not
/// accumulate a layout unit of rounding per DOM text node. Explicit
/// letter spacing adds a trailing advance to each separately tracked run.
func startsTextFragment(_ left: InlineText?, _ right: InlineText?) -> Bool {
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
            switch item.clearSideKind {
            case .left, .inlineStart: return hasLeftFloat
            case .right, .inlineEnd: return hasRightFloat
            case .both: return hasLeftFloat || hasRightFloat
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
            } else if item.displayKind == .ruby, floatSide(of: item) == nil {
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
                } else if item.displayKind == .inline || item.displayKind.isInlinePrefixed {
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
    func spaceSpacing(in box: Box, left: Character?, right: Character?) -> TextSpacing {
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
    func kerning(from left: InlineText?, to right: InlineText?) -> Double {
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
        let cache = metrics(for: font)
        if let cached = cache.kerningPairs[pair] { return cached }
        let value = pairKerning(pair, metrics: cache)
        cache.kerningPairs[pair] = value
        cache.hasUnsavedChanges = true
        return value
    }

    private func pairKerning(_ pair: String, metrics cache: FontTextMetrics) -> Double {
        let font = cache.font
        var glyphs = [CGGlyph](repeating: 0, count: 2)
        guard CTFontGetGlyphsForCharacters(font, Array(pair.utf16), &glyphs, 2) else { return 0 }
        let line = cache.plainLine(pair)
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

    private static func isPrintableASCII(_ text: String) -> Bool {
        for byte in text.utf8 where byte < 32 || byte > 126 { return false }
        return true
    }

    func runWidth(_ text: String, font: CTFont, spacing: TextSpacing) -> Double {
        guard !text.isEmpty else { return 0 }
        let cache = metrics(for: font)
        if spacing.letter == 0, spacing.word == 0 {
            let utf8 = text.utf8
            if utf8.count == 1, let byte = utf8.first, byte >= 32, byte <= 126, !cache.isCapitalized {
                if let cached = cache.singleASCIIWidth(at: Int(byte)) { return cached }
                if cache.coversASCIIByte(byte) {
                    let width: Double
                    if let simple = cache.simpleASCIIWidth(text) {
                        width = simple
                    } else {
                        width = CTLineGetTypographicBounds(cache.plainLine(text), nil, nil, nil)
                    }
                    cache.setSingleASCIIWidth(width, at: Int(byte))
                    return width
                }
            }
            if let width = cache.plainWidths[text] { return width }
            if let simple = cache.simpleASCIIWidth(text) {
                cache.plainWidths[text] = simple
                cache.hasUnsavedChanges = true
                return simple
            }
            let line = cache.plainLine(text)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            cache.plainWidths[text] = width
            if !Self.isPrintableASCII(text) {
                cache.plainFallbackFonts[text] = Self.fallbackFonts(in: line, excluding: font)
            }
            cache.hasUnsavedChanges = true
            return width
        }
        // Tracking adds advance after the single space grapheme, and word
        // spacing applies to that same separator.
        if text == " ", !cache.isCapitalized, spacing.letter + spacing.word >= 0 {
            let base = runWidth(" ", font: font, spacing: TextSpacing())
            return base + spacing.letter + spacing.word
        }
        let key = SpacedTextKey(text: text, spacing: spacing)
        if let width = cache.spacedWidths[key] { return width }
        let line: CTLine
        if spacing.word == 0 {
            line = cache.trackedLine(text, letter: spacing.letter)
        } else {
            line = CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: spacing))
        }
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        cache.spacedWidths[key] = width
        if !Self.isPrintableASCII(text) {
            cache.spacedFallbackFonts[key] = Self.fallbackFonts(in: line, excluding: font)
        }
        cache.hasUnsavedChanges = true
        return width
    }

    func usedFonts(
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
        let cache = metrics(for: font)
        if spacing.letter == 0, spacing.word == 0 {
            if let cached = cache.plainFallbackFonts[text] { return cached }
            if Self.isPrintableASCII(text), cache.coversASCII { return [] }
            let line = cache.plainLine(text)
            let fallbacks = Self.fallbackFonts(in: line, excluding: font)
            cache.plainFallbackFonts[text] = fallbacks
            cache.hasUnsavedChanges = true
            return fallbacks
        }
        let key = SpacedTextKey(text: text, spacing: spacing)
        if let cached = cache.spacedFallbackFonts[key] { return cached }
        if Self.isPrintableASCII(text), cache.coversASCII { return [] }
        let attributed = attributedText(text, font: font, spacing: spacing)
        let line = CTLineCreateWithAttributedString(attributed)
        let fallbacks = Self.fallbackFonts(in: line, excluding: font)
        cache.spacedFallbackFonts[key] = fallbacks
        cache.hasUnsavedChanges = true
        return fallbacks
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
}
