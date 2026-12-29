import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics

/// SVG 2 §11.1. The characters of a `text` element that remain after white space processing.
/// DOM methods index them by UTF-16 code unit.
package struct SVGTextContent {
    struct Run {
        var range: Range<Int>
        let element: Node
        let style: ComputedStyle
    }

    package private(set) var units: [UInt16] = []
    /// The text node and offset that each character comes from.
    package private(set) var sources: [(node: Node, offset: Int)] = []
    private(set) var runs: [Run] = []
    /// Elements after their descendants, each with the characters it contains.
    private(set) var elements: [(element: Node, style: ComputedStyle, range: Range<Int>)] = []
    private var endsWithCollapsibleSpace = true

    /// Without styles this assumes the initial value of every property.
    package init(
        _ text: Node,
        style: ComputedStyle = [:],
        childStyle: (Node, ComputedStyle) -> ComputedStyle = { _, _ in [:] }
    ) {
        collect(text, style: style, childStyle: childStyle)
        guard endsWithCollapsibleSpace, !units.isEmpty else { return }
        units.removeLast()
        sources.removeLast()
        let count = units.count
        for index in runs.indices { runs[index].range = runs[index].range.clamped(to: 0..<count) }
        runs.removeAll { $0.range.isEmpty }
        for index in elements.indices { elements[index].range = elements[index].range.clamped(to: 0..<count) }
    }

    package func range(of element: Node) -> Range<Int> {
        elements.first { $0.element === element }?.range ?? 0..<0
    }

    /// An element whose children are not all collected yet.
    private struct OpenElement {
        let element: Node
        let style: ComputedStyle
        /// Whether `xml:space`, which descendants inherit, preserves white space.
        let preservesByAttribute: Bool
        let preserves: Bool
        let start: Int
        var children: IndexingIterator<[Node]>

        init(_ element: Node, style: ComputedStyle, preserving inherited: Bool, start: Int) {
            self.element = element
            self.style = style
            self.start = start
            let space = element.attributeList[QualifiedName("space", namespace: QualifiedName.xml)]
            preservesByAttribute = space.map { $0 == "preserve" } ?? inherited
            let collapse = style.whiteSpaceCollapseKind
            preserves = preservesByAttribute || collapse == .preserve || collapse == .breakSpaces
            children = element.children.makeIterator()
        }
    }

    private mutating func collect(
        _ text: Node,
        style: ComputedStyle,
        childStyle: (Node, ComputedStyle) -> ComputedStyle
    ) {
        var open = [OpenElement(text, style: style, preserving: false, start: 0)]
        while let parent = open.last {
            guard let child = open[open.count - 1].children.next() else {
                elements.append((parent.element, parent.style, parent.start..<units.count))
                open.removeLast()
                continue
            }
            if child.tag == "#text" || child.tag == "#cdata-section" {
                append(child, of: parent.element, style: parent.style, preserving: parent.preserves)
            } else if child.namespace == .svg, ["tspan", "textPath", "textpath", "a"].contains(child.tag) {
                let style = childStyle(child, parent.style)
                guard !style.displayKind.isNone else { continue }
                open.append(
                    OpenElement(
                        child,
                        style: style,
                        preserving: parent.preservesByAttribute,
                        start: units.count
                    )
                )
            }
        }
    }

    private mutating func append(
        _ text: Node,
        of element: Node,
        style: ComputedStyle,
        preserving: Bool
    ) {
        let start = units.count
        for (offset, unit) in text.data.utf16.enumerated() {
            let isSpace = unit == 32 || unit == 9 || unit == 10 || unit == 13
            if isSpace, !preserving {
                guard !endsWithCollapsibleSpace else { continue }
                endsWithCollapsibleSpace = true
            } else {
                endsWithCollapsibleSpace = false
            }
            units.append(isSpace ? 32 : unit)
            sources.append((text, offset))
        }
        if start < units.count {
            runs.append(Run(range: start..<units.count, element: element, style: style))
        }
    }
}

/// SVG 2 §11.5. The position of every character of a `text` element in its user space.
package struct SVGTextLayout {
    /// Code units of one glyph cluster share its cell. Only the first has an advance.
    package struct Character {
        package fileprivate(set) var origin = CGPoint.zero
        package fileprivate(set) var advance = 0.0
        /// Clockwise degrees about the origin.
        package fileprivate(set) var rotation = 0.0
        package fileprivate(set) var startsCluster = false
        /// Characters that do not fit on a text path are not rendered.
        package fileprivate(set) var isRendered = true
        fileprivate var isRightToLeft = false
        /// True when laid out in a vertical `writing-mode` (`vertical-rl`, `vertical-lr`, `tb`, `tb-rl`, `sideways-*`).
        package fileprivate(set) var isVertical = false
        /// True when a vertical character keeps upright orientation (0° base rotation) rather than sideways (±90°).
        package fileprivate(set) var isUpright = false
        /// Horizontal advance of the cluster, used to center upright glyphs on the vertical inline axis.
        fileprivate(set) var inlineWidth = 0.0
        fileprivate(set) var ascent = 0.0
        fileprivate(set) var descent = 0.0
        /// The distance from the position down to the alphabetic baseline of the glyphs.
        fileprivate(set) var baseline = 0.0
        /// How much `textLength` widens the glyphs along the inline axis.
        fileprivate(set) var stretch = 1.0

        /// Maps the character to user space, with its inline start at the origin.
        var space: CGAffineTransform {
            CGAffineTransform(translationX: origin.x, y: origin.y).rotated(by: rotation * .pi / 180)
        }
        package var start: CGPoint {
            if isVertical && isUpright { return origin }
            return CGPoint(x: isRightToLeft ? advance : 0, y: 0).applying(space)
        }
        package var end: CGPoint {
            if isVertical && isUpright { return CGPoint(x: 0, y: advance).applying(space) }
            return CGPoint(x: isRightToLeft ? 0 : advance, y: 0).applying(space)
        }
        private var cell: CGRect {
            if isVertical && isUpright {
                let width = max(inlineWidth, 0)
                return CGRect(x: -width / 2, y: 0, width: width, height: advance)
            }
            return CGRect(x: 0, y: baseline - ascent, width: advance, height: ascent + descent)
        }
        package var extent: CGRect {
            rotation == 0 ? cell.offsetBy(dx: origin.x, dy: origin.y) : cell.applying(space)
        }

        package func contains(_ point: CGPoint) -> Bool {
            cell.contains(point.applying(space.inverted()))
        }
    }

    /// A glyph of the character that starts a cluster, placed relative to that character.
    struct Glyph {
        let id: CGGlyph
        let font: CTFont
        let character: Int
        fileprivate(set) var offset: CGPoint
    }

    package let content: SVGTextContent
    package private(set) var characters: [Character]
    private(set) var glyphs: [Glyph] = []
    /// Effective writing mode of the `<text>` element.
    let writingMode: SVGTextWritingMode
    private var rootUnicodeBidi: UnicodeBidi = .normal
    private var baseIsRightToLeft = false

    init(_ text: Node, style: ComputedStyle, in fragment: SVGBounds) {
        writingMode = SVGTextWritingMode(style["writing-mode"])
        content = SVGTextContent(text, style: style) { fragment.style(of: $0, inheriting: $1) }
        characters = Array(repeating: Character(), count: content.units.count)
        guard !characters.isEmpty else { return }
        var runOfCharacter = [Int](repeating: 0, count: characters.count)
        for (runIndex, run) in content.runs.enumerated() {
            for index in run.range { runOfCharacter[index] = runIndex }
        }
        shape(text: text, style: style, in: fragment, runOfCharacter: runOfCharacter)
        position(in: fragment, styles: runOfCharacter)
        // The other code units of a cluster report the same cell.
        for index in characters.indices.dropFirst() where !characters[index].startsCluster {
            characters[index] = characters[index - 1]
            characters[index].startsCluster = false
        }
    }

    package func characters(of element: Node) -> ArraySlice<Character> {
        characters[content.range(of: element)]
    }

    /// The area of the character cells, or nil without a rendered character.
    func bounds(of element: Node) -> CGRect? {
        characters(of: element).reduce(nil as CGRect?) { bounds, character in
            guard character.startsCluster, character.isRendered else { return bounds }
            return bounds?.union(character.extent) ?? character.extent
        }
    }

    private static func effectiveUnicodeBidi(of element: Node, style: ComputedStyle) -> UnicodeBidi {
        if let cssValue = style["unicode-bidi"], !cssValue.isEmpty {
            return UnicodeBidi(cssValue)
        }
        if let attr = element["unicode-bidi"], !attr.isEmpty {
            return UnicodeBidi(attr)
        }
        return .normal
    }

    /// UAX #9 directional controls wrapping an element span per CSS Writing Modes 3 §2.2 / SVG 2 §11.6.
    private static func bidiControls(
        for element: Node,
        style: ComputedStyle,
        isRoot: Bool
    ) -> (open: [UInt16], close: [UInt16]) {
        let mode = effectiveUnicodeBidi(of: element, style: style)
        let rtl = style.directionKind.isRTL
        if isRoot {
            switch mode {
            case .bidiOverride, .isolateOverride:
                return ([rtl ? 0x202E : 0x202D], [0x202C])
            case .normal, .embed, .isolate, .plaintext:
                return ([], [])
            }
        }
        switch mode {
        case .normal:
            return ([], [])
        case .embed:
            return ([rtl ? 0x202B : 0x202A], [0x202C])
        case .bidiOverride:
            return ([rtl ? 0x202E : 0x202D], [0x202C])
        case .isolate:
            return ([rtl ? 0x2067 : 0x2066], [0x2069])
        case .isolateOverride:
            return ([rtl ? 0x2067 : 0x2066, rtl ? 0x202E : 0x202D], [0x202C, 0x2069])
        case .plaintext:
            return ([0x2068], [0x2069])
        }
    }

    /// UAX #9 P2–P3 first-strong base direction for `unicode-bidi: plaintext`,
    /// skipping isolated descendant spans and explicit Unicode isolate sequences.
    private func firstStrongIsRTL(in range: Range<Int>, excludingIsolatesOf container: Node? = nil) -> Bool {
        var isolatedRanges: [Range<Int>] = []
        for (element, elemStyle, elemRange) in content.elements
        where !elemRange.isEmpty && element !== container && range.lowerBound <= elemRange.lowerBound
            && elemRange.upperBound <= range.upperBound
        {
            switch Self.effectiveUnicodeBidi(of: element, style: elemStyle) {
            case .isolate, .isolateOverride, .plaintext:
                isolatedRanges.append(elemRange)
            case .normal, .embed, .bidiOverride:
                break
            }
        }
        var isolateDepth = 0
        var i = range.lowerBound
        while i < range.upperBound {
            if let skip = isolatedRanges.first(where: { $0.lowerBound == i }) {
                i = skip.upperBound
                continue
            }
            let unit = content.units[i]
            let scalar: Unicode.Scalar?
            if UTF16.isLeadSurrogate(unit), i + 1 < range.upperBound,
                UTF16.isTrailSurrogate(content.units[i + 1])
            {
                scalar = UTF16.decode(UTF16.EncodedScalar([unit, content.units[i + 1]]))
                i += 2
            } else {
                scalar = Unicode.Scalar(unit)
                i += 1
            }
            guard let scalar else { continue }
            switch scalar.value {
            case 0x2066, 0x2067, 0x2068:
                isolateDepth += 1
            case 0x2069:
                if isolateDepth > 0 { isolateDepth -= 1 }
            default:
                guard isolateDepth == 0 else { continue }
                switch Bidi.bidiClass(of: scalar) {
                case .l: return false
                case .r, .al: return true
                default: break
                }
            }
        }
        return false
    }

    /// Lay out the whole text on one line, as CSS does, before SVG moves any character.
    private mutating func shape(
        text root: Node,
        style rootStyle: ComputedStyle,
        in fragment: SVGBounds,
        runOfCharacter: [Int]
    ) {
        rootUnicodeBidi = Self.effectiveUnicodeBidi(of: root, style: rootStyle)
        if rootUnicodeBidi == .plaintext {
            baseIsRightToLeft = firstStrongIsRTL(in: 0..<content.units.count, excludingIsolatesOf: root)
        } else {
            baseIsRightToLeft = rootStyle.directionKind.isRTL
        }

        // Collect element-boundary UAX #9 directional controls:
        // reverse post-order = outer-to-inner for openings; forward post-order = inner-to-outer for closings.
        var openings = [[UInt16]](repeating: [], count: content.units.count + 1)
        var closings = [[UInt16]](repeating: [], count: content.units.count + 1)
        for (element, elemStyle, range) in content.elements.reversed() where !range.isEmpty {
            let controls = Self.bidiControls(for: element, style: elemStyle, isRoot: element === root)
            if !controls.open.isEmpty {
                openings[range.lowerBound].append(contentsOf: controls.open)
            }
        }
        for (element, elemStyle, range) in content.elements where !range.isEmpty {
            let controls = Self.bidiControls(for: element, style: elemStyle, isRoot: element === root)
            if !controls.close.isEmpty {
                closings[range.upperBound].append(contentsOf: controls.close)
            }
        }

        let attributed = NSMutableAttributedString()
        var shapedToOriginal: [Int?] = []
        shapedToOriginal.reserveCapacity(content.units.count)
        var runMetrics: [(letterSpacing: Double, wordSpacing: Double, fontSize: Double)] = []
        runMetrics.reserveCapacity(content.runs.count)
        var lastFont: CTFont?

        func appendControls(_ units: [UInt16], font: CTFont) {
            guard !units.isEmpty else { return }
            let controlString = String(decoding: units, as: UTF16.self)
            attributed.append(
                attributedText(
                    controlString,
                    font: font,
                    spacing: TextSpacing(letter: 0, word: 0),
                    keepsLength: true
                )
            )
            shapedToOriginal.append(contentsOf: repeatElement(nil, count: units.count))
        }

        for run in content.runs {
            let lengths = fragment.lengths(run.style)
            let size = fragment.fontSize(run.style)
            func spacing(_ name: String) -> Double {
                run.style[name].flatMap { lengths.resolve($0, basis: size) } ?? 0
            }
            let letterSpacing = spacing("letter-spacing")
            let wordSpacing = spacing("word-spacing")
            runMetrics.append((letterSpacing, wordSpacing, size))
            let cascade = Box.cascade(style: run.style, size: size, fonts: fragment.fonts)
            let controlFont = cascade.primary
            appendControls(closings[run.range.lowerBound], font: lastFont ?? controlFont)
            appendControls(openings[run.range.lowerBound], font: controlFont)
            lastFont = controlFont
            let gaps = TextSpacing(letter: letterSpacing, word: wordSpacing)
            var originalCursor = run.range.lowerBound
            cascade.forEachRun(in: text(of: run)) { text, font in
                let segment = attributedText(text, font: font, spacing: gaps, keepsLength: true)
                attributed.append(segment)
                let segmentLength = segment.length
                for offset in 0..<segmentLength {
                    shapedToOriginal.append(originalCursor + offset)
                }
                originalCursor += segmentLength
            }
            let rawBaseline = run.style["dominant-baseline"]
            let effectiveBaseline =
                (writingMode.isVertical && (rawBaseline == nil || rawBaseline == "auto"))
                ? "central"
                : rawBaseline
            let baseline = SVGBaseline(effectiveBaseline).offset(in: cascade)
            let metrics = cascade.metrics(scale: 1)
            for index in run.range {
                characters[index].ascent = metrics.ascent
                characters[index].descent = metrics.descent
                characters[index].baseline = baseline
            }
        }
        if let lastFont {
            appendControls(closings[content.units.count], font: lastFont)
        }
        var base: CTWritingDirection = baseIsRightToLeft ? .rightToLeft : .leftToRight
        let paragraph = withUnsafeBytes(of: &base) { bytes in
            var setting = CTParagraphStyleSetting(
                spec: .baseWritingDirection,
                valueSize: bytes.count,
                value: bytes.baseAddress!
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        attributed.addAttribute(
            .init(kCTParagraphStyleAttributeName as String),
            value: paragraph,
            range: NSRange(location: 0, length: attributed.length)
        )
        let line = CTLineCreateWithAttributedString(attributed)
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            var ids = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &ids)
            let font = drawingFont(of: run)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            let isRightToLeft = CTRunGetStatus(run).contains(.rightToLeft)
            for ((shapedIndex, position), id) in zip(zip(indices, positions), ids) {
                guard shapedToOriginal.indices.contains(shapedIndex),
                    let index = shapedToOriginal[shapedIndex],
                    characters.indices.contains(index)
                else { continue }
                glyphs.append(Glyph(id: id, font: font, character: index, offset: position))
                let isFirst = !characters[index].startsCluster
                characters[index].startsCluster = true
                characters[index].isRightToLeft = isRightToLeft
                if isFirst || position.x < characters[index].origin.x {
                    characters[index].origin.x = position.x
                }
            }
        }
        characters[0].startsCluster = true
        for index in glyphs.indices {
            let glyph = glyphs[index]
            glyphs[index].offset = CGPoint(
                x: glyph.offset.x - characters[glyph.character].origin.x,
                y: -glyph.offset.y
            )
        }
        let visual = clusters(in: characters.indices).sorted {
            (characters[$0].origin.x, $0) < (characters[$1].origin.x, $1)
        }
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        for (position, index) in visual.enumerated() {
            let next = position + 1 < visual.count ? characters[visual[position + 1]].origin.x : width
            characters[index].advance = max(0, next - characters[index].origin.x)
        }

        guard writingMode.isVertical else { return }

        var firstGlyphOfCharacter: [Int: Glyph] = [:]
        for glyph in glyphs where firstGlyphOfCharacter[glyph.character] == nil {
            firstGlyphOfCharacter[glyph.character] = glyph
        }

        var cursorY = 0.0
        for index in visual {
            let runIdx = runOfCharacter[index]
            let runStyle = content.runs[runIdx].style
            let metrics = runMetrics[runIdx]
            let hAdvance = characters[index].advance
            let upright = isClusterUpright(at: index, style: runStyle)
            characters[index].isVertical = true
            characters[index].isUpright = upright
            characters[index].origin = CGPoint(x: 0, y: cursorY)

            if upright {
                characters[index].inlineWidth = max(0, hAdvance - metrics.letterSpacing)
                let boxHeight = characters[index].ascent + characters[index].descent
                var baseVerticalAdvance = boxHeight > 0 ? boxHeight : metrics.fontSize
                if let glyph = firstGlyphOfCharacter[index] {
                    var gid = glyph.id
                    var adv = CGSize.zero
                    CTFontGetAdvancesForGlyphs(glyph.font, .vertical, &gid, &adv, 1)
                    let reported = abs(adv.height) > 0 ? abs(adv.height) : abs(adv.width)
                    if reported.isFinite, reported > metrics.fontSize * 0.2 {
                        baseVerticalAdvance = max(baseVerticalAdvance, reported)
                    }
                }
                let isSpace = content.units[index] == 32
                let vAdvance = max(
                    0,
                    baseVerticalAdvance + metrics.letterSpacing + (isSpace ? metrics.wordSpacing : 0)
                )
                characters[index].advance = vAdvance
                characters[index].baseline =
                    (vAdvance + characters[index].ascent - characters[index].descent) / 2
                characters[index].rotation = 0
                cursorY += vAdvance
            } else {
                characters[index].inlineWidth = characters[index].ascent + characters[index].descent
                characters[index].advance = hAdvance
                characters[index].rotation = writingMode == .sidewaysLR ? -90 : 90
                cursorY += hAdvance
            }
        }
    }

    private func isClusterUpright(at index: Int, style: ComputedStyle) -> Bool {
        if writingMode == .sidewaysRL || writingMode == .sidewaysLR {
            return false
        }
        let orientation = SVGTextOrientation(style["text-orientation"])
        switch orientation {
        case .upright:
            return true
        case .sideways:
            return false
        case .mixed:
            // CSS Writing Modes 3 §7.2: legacy `glyph-orientation-vertical` overrides default `mixed`.
            switch SVGGlyphOrientationVertical(style["glyph-orientation-vertical"]) {
            case .upright:
                return true
            case .sideways:
                return false
            case .auto:
                return firstScalar(at: index).map(isVerticallyUprightScalar) ?? false
            }
        }
    }

    private func firstScalar(at index: Int) -> Unicode.Scalar? {
        guard content.units.indices.contains(index) else { return nil }
        let first = content.units[index]
        if UTF16.isLeadSurrogate(first), index + 1 < content.units.count {
            let second = content.units[index + 1]
            if UTF16.isTrailSurrogate(second) {
                return UTF16.decode(UTF16.EncodedScalar([first, second]))
            }
        }
        return Unicode.Scalar(first)
    }

    /// DOM methods count the characters of the source, so a transformation applies only to
    /// characters that keep their length.
    private func text(of run: SVGTextContent.Run) -> String {
        let source = String(decoding: content.units[run.range], as: UTF16.self)
        guard let style = run.style["text-transform"], style != "none" else { return source }
        let transform = TextTransform(style, of: run.element)
        let preceding = String(decoding: content.units[..<run.range.lowerBound], as: UTF16.self)
        var insideWord = TextTransform.endsInsideWord(preceding)
        return source.reduce(into: "") { result, character in
            let original = String(character)
            let changed = transform.apply(to: original, continuesWord: insideWord)
            insideWord = TextTransform.endsInsideWord(original, after: insideWord)
            result += changed.utf16.count == original.utf16.count ? changed : original
        }
    }

    private func clusters(in range: Range<Int>) -> [Int] {
        range.filter { characters[$0].startsCluster }
    }

    /// The start and end inline edges of a range (X in horizontal mode, Y in vertical mode).
    private func edges(of clusters: [Int]) -> (start: Double, end: Double) {
        if writingMode.isVertical {
            return clusters.reduce((Double.infinity, -Double.infinity)) { edges, index in
                let top = characters[index].origin.y
                return (min(edges.0, top), max(edges.1, top + characters[index].advance))
            }
        }
        return clusters.reduce((Double.infinity, -Double.infinity)) { edges, index in
            let left = characters[index].origin.x
            return (min(edges.0, left), max(edges.1, left + characters[index].advance))
        }
    }

    /// SVG 2 §11.5.1. Apply the positioning attributes in the order the standard defines.
    private mutating func position(in fragment: SVGBounds, styles: [Int]) {
        let count = characters.count
        var x = [Double?](repeating: nil, count: count)
        var y = x
        var dx = x
        var dy = x
        var paths: [(range: Range<Int>, element: Node, style: ComputedStyle)] = []
        var userRotations = [Double](repeating: 0, count: count)
        // Ancestors come first, so a descendant overrides their values.
        for (element, style, range) in content.elements.reversed() where !range.isEmpty {
            let onPath = ["textPath", "textpath"].contains(element.tag)
            if onPath {
                for index in range {
                    x[index] = nil
                    y[index] = nil
                }
                x[range.lowerBound] = 0
                y[range.lowerBound] = 0
                paths.append((range, element, style))
            }
            guard element.tag != "a" else { continue }
            lazy var lengths = fragment.lengths(of: element, style: style)
            func assign(_ name: String, _ axis: SVGAxis, to values: inout [Double?]) {
                for (index, token) in zip(range, svgListTokens(element[name])) {
                    values[index] = lengths.value(token, axis)
                }
            }
            if !onPath {
                assign("x", .horizontal, to: &x)
                assign("y", .vertical, to: &y)
            }
            assign("dx", .horizontal, to: &dx)
            assign("dy", .vertical, to: &dy)
            let angles = svgListTokens(element["rotate"]).map { Double($0) ?? 0 }
            // The last angle also applies to the characters after it.
            if let last = angles.last {
                for (offset, index) in range.enumerated() {
                    userRotations[index] = offset < angles.count ? angles[offset] : last
                }
            }
        }
        for index in 0..<count {
            characters[index].rotation += userRotations[index]
        }
        // Only the inline axis can restart a chunk along the path.
        for path in paths {
            for index in path.range.dropFirst() {
                if writingMode.isVertical { x[index] = nil } else { y[index] = nil }
            }
        }

        var shift = CGPoint.zero
        for index in 0..<count {
            shift.x += dx[index] ?? 0
            shift.y += dy[index] ?? 0
            characters[index].origin.x += shift.x
            characters[index].origin.y += shift.y
        }
        fitTextLengths(in: fragment)
        if x[0] == nil { x[0] = 0 }
        if y[0] == nil { y[0] = 0 }
        for path in paths where path.range.upperBound < count {
            // Text after a path starts a new chunk where the path ends.
            let next = path.range.upperBound
            guard let resolved = path.element.svgTextPath(in: fragment, style: path.style),
                let end = resolved.point(at: resolved.measure.length)?.point
            else { continue }
            if x[next] == nil { x[next] = end.x }
            if y[next] == nil { y[next] = end.y }
        }
        moveChunks(x: x, y: y, dx: dx, dy: dy, styles: styles)
        shiftBaselines(in: fragment)
        for path in paths {
            place(path.range, styles: styles, on: path.element.svgTextPath(in: fragment, style: path.style))
        }
    }

    /// CSS Inline 3 §4. Elements inside the text can move away from its baseline.
    private mutating func shiftBaselines(in fragment: SVGBounds) {
        for (element, style, range) in content.elements where element.tag != "text" && !range.isEmpty {
            var shift = 0.0
            if let value = style["alignment-baseline"], value != "baseline", value != "auto" {
                let cascade = Box.cascade(style: style, size: fragment.fontSize(style), fonts: fragment.fonts)
                shift = SVGBaseline(value).offset(in: cascade)
            }
            if let value = style["baseline-shift"], value != "baseline" {
                let size = fragment.fontSize(style)
                let metrics = Box.cascade(style: style, size: size, fonts: fragment.fonts).metrics(scale: 1)
                switch value {
                case "sub": shift += (metrics.ascent + metrics.descent) / 2
                case "super": shift -= (metrics.ascent + metrics.descent) / 2
                default:
                    let context = fragment.lengths(style, in: CGSize(width: size, height: size))
                    shift -= context.value(value, .other) ?? 0
                }
            }
            guard shift != 0 else { continue }
            if writingMode.isVertical {
                let sign = writingMode == .sidewaysLR ? 1.0 : -1.0
                for index in range { characters[index].origin.x += sign * shift }
            } else {
                for index in range { characters[index].origin.y += shift }
            }
        }
    }

    /// SVG 2 §11.5.1 "resolve text length". Nested adjusted elements move as one unit.
    private mutating func fitTextLengths(in fragment: SVGBounds) {
        var resolved: [Range<Int>] = []
        let inlineAxis: SVGAxis = writingMode.isVertical ? .vertical : .horizontal
        for (element, style, range) in content.elements where !range.isEmpty {
            guard let text = element["textLength"],
                let target = fragment.lengths(of: element, style: style).value(text, inlineAxis),
                target >= 0, target.isFinite
            else { continue }
            let clusters = clusters(in: range)
            let (startEdge, endEdge) = edges(of: clusters)
            guard startEdge.isFinite, endEdge.isFinite else { continue }
            let delta = target - (endEdge - startEdge)
            if element["lengthAdjust"] == "spacingAndGlyphs" {
                guard endEdge > startEdge else { continue }
                let scale = target / (endEdge - startEdge)
                for index in range {
                    if writingMode.isVertical {
                        characters[index].origin.y =
                            startEdge + (characters[index].origin.y - startEdge) * scale
                    } else {
                        characters[index].origin.x =
                            startEdge + (characters[index].origin.x - startEdge) * scale
                    }
                    characters[index].advance *= scale
                    characters[index].stretch *= scale
                }
            } else {
                let units = clusters.filter { index in
                    !resolved.contains { $0.contains(index) && index != $0.lowerBound }
                }
                guard units.count > 1 else { continue }
                var visual =
                    units.sorted {
                        writingMode.isVertical
                            ? characters[$0].origin.y < characters[$1].origin.y
                            : characters[$0].origin.x < characters[$1].origin.x
                    }[...]
                let step = delta / Double(units.count - 1)
                var shift = 0.0
                while let index = visual.popFirst() {
                    let unit = resolved.last { $0.contains(index) } ?? index..<index + 1
                    for member in unit {
                        if writingMode.isVertical {
                            characters[member].origin.y += shift
                        } else {
                            characters[member].origin.x += shift
                        }
                    }
                    shift += step
                }
            }
            for index in range.upperBound..<characters.count {
                if writingMode.isVertical {
                    characters[index].origin.y += delta
                } else {
                    characters[index].origin.x += delta
                }
            }
            resolved.append(range)
        }
    }

    /// Each absolute position starts a chunk, which `text-anchor` aligns with that position.
    private mutating func moveChunks(x: [Double?], y: [Double?], dx: [Double?], dy: [Double?], styles: [Int])
    {
        let starts = characters.indices.filter {
            characters[$0].startsCluster && (x[$0] != nil || y[$0] != nil)
        }
        var baseline = 0.0
        var pen = 0.0
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1] : characters.count
            let clusters = clusters(in: start..<end)
            let (startEdge, endEdge) = edges(of: clusters)
            let first = characters[start]
            let run = content.runs[styles[start]]
            let style = run.style
            let chunkBidi = Self.effectiveUnicodeBidi(of: run.element, style: style)
            let isRightToLeft: Bool
            if chunkBidi == .plaintext {
                isRightToLeft = firstStrongIsRTL(in: start..<end, excludingIsolatesOf: run.element)
            } else if rootUnicodeBidi == .plaintext {
                isRightToLeft = baseIsRightToLeft
            } else {
                isRightToLeft = style.directionKind.isRTL
            }
            let anchor = SVGTextAnchor(style["text-anchor"])
            let anchored: Double
            switch anchor {
            case .middle: anchored = (startEdge + endEdge) / 2
            case .end: anchored = isRightToLeft ? startEdge : endEdge
            case .start: anchored = isRightToLeft ? endEdge : startEdge
            }

            if writingMode.isVertical {
                let naturalEdge = first.origin.y
                let reference = y[start].map { $0 + (dy[start] ?? 0) } ?? naturalEdge + pen
                if let x = x[start] { baseline = x + (dx[start] ?? 0) - first.origin.x }
                for index in start..<end {
                    characters[index].origin.x += baseline
                    characters[index].origin.y += reference - anchored
                }
                pen = reference - anchored
            } else {
                let naturalEdge = first.isRightToLeft ? first.origin.x + first.advance : first.origin.x
                let reference = x[start].map { $0 + (dx[start] ?? 0) } ?? naturalEdge + pen
                if let y = y[start] { baseline = y + (dy[start] ?? 0) - first.origin.y }
                for index in start..<end {
                    characters[index].origin.x += reference - anchored
                    characters[index].origin.y += baseline
                }
                // A later chunk without its own x continues from this one.
                pen = reference - anchored
            }
        }
    }

    private mutating func place(_ range: Range<Int>, styles: [Int], on path: ResolvedTextPath?) {
        for index in range where characters[index].startsCluster {
            let character = characters[index]
            let inline = character.isVertical ? character.origin.y : character.origin.x
            let baseline = character.isVertical ? -character.origin.x : character.origin.y
            let center = inline + character.advance / 2
            guard let path, let sample = path.point(at: path.offset + center) else {
                characters[index].isRendered = false
                continue
            }
            if path.measure.isClosed {
                // SVG 2 permits a single circuit relative to the anchor, even when startOffset wraps.
                let style = content.runs[styles[index]].style
                let length = path.measure.length
                let lower: Double
                switch SVGTextAnchor(style["text-anchor"]) {
                case .middle: lower = -length / 2
                case .start: lower = style.directionKind.isRTL ? -length : 0
                case .end: lower = style.directionKind.isRTL ? 0 : -length
                }
                guard (lower...(lower + length)).contains(center) else {
                    characters[index].isRendered = false
                    continue
                }
            }
            var (point, angle) = sample
            if path.method == .stretch, character.advance > 0, character.advance.isFinite {
                let start = path.offset + inline
                let end = start + character.advance
                let d0 = path.measure.isClosed ? start : max(0, start)
                let d1 = path.measure.isClosed ? end : min(path.measure.length, end)
                if d1 > d0, let p0 = path.point(at: d0)?.point, let p1 = path.point(at: d1)?.point {
                    let dx = p1.x - p0.x
                    let dy = p1.y - p0.y
                    let factor = hypot(dx, dy) / (d1 - d0)
                    if factor > 0, (factor * character.advance).isFinite {
                        point = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
                        angle = atan2(dy, dx)
                        characters[index].advance *= factor
                        characters[index].stretch *= factor
                    }
                }
            }
            let half = characters[index].advance / 2
            characters[index].origin = CGPoint(
                x: point.x - cos(angle) * half - sin(angle) * baseline,
                y: point.y - sin(angle) * half + cos(angle) * baseline
            )
            characters[index].rotation += angle * 180 / .pi - (character.isVertical ? 90 : 0)
        }
    }
}

/// Effective SVG `writing-mode` including legacy SVG 1.1 keywords (`tb`, `tb-rl`, `lr`, `rl`).
enum SVGTextWritingMode: Equatable, Sendable {
    case horizontalTB
    case verticalRL
    case verticalLR
    case sidewaysRL
    case sidewaysLR

    init(_ raw: String?) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !keyword.isEmpty
        else {
            self = .horizontalTB
            return
        }
        switch keyword {
        case "vertical-rl", "tb", "tb-rl": self = .verticalRL
        case "vertical-lr": self = .verticalLR
        case "sideways-rl": self = .sidewaysRL
        case "sideways-lr": self = .sidewaysLR
        default: self = .horizontalTB
        }
    }

    var isVertical: Bool { self != .horizontalTB }
}

private enum SVGTextOrientation: Equatable {
    case mixed
    case upright
    case sideways

    init(_ raw: String?) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !keyword.isEmpty
        else {
            self = .mixed
            return
        }
        switch keyword {
        case "upright": self = .upright
        case "sideways", "sideways-right": self = .sideways
        default: self = .mixed
        }
    }
}

private enum SVGGlyphOrientationVertical: Equatable {
    case auto
    case upright
    case sideways

    init(_ raw: String?) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !keyword.isEmpty, keyword != "auto"
        else {
            self = .auto
            return
        }
        guard let degrees = cssAngle(keyword, allowingUnitless: true), degrees.isFinite else {
            self = .auto
            return
        }
        // SVG 1.1 §10.7.3 rounds to the nearest 90° increment; CSS Writing Modes 3 maps 0° to upright and 90° to sideways.
        var normalized = degrees.truncatingRemainder(dividingBy: 360)
        if normalized < 0 { normalized += 360 }
        let quadrant = Int((normalized / 90).rounded()) % 4
        self = quadrant == 0 ? .upright : .sideways
    }
}

private enum SVGTextAnchor: Equatable {
    case start
    case middle
    case end

    init(_ raw: String?) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            self = .start
            return
        }
        switch keyword {
        case "middle": self = .middle
        case "end": self = .end
        default: self = .start
        }
    }
}

/// UAX #50 vertical orientation classification for `text-orientation: mixed`.
/// Returns true for CJK, Kana, Hangul, fullwidth, and pictographic characters that stay upright.
private func isVerticallyUprightScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    switch v {
    case 0x1100...0x11FF,  // Hangul Jamo
        0x2600...0x27BF,  // Misc Symbols & Dingbats
        0x2E80...0x3007,  // CJK Radicals, Ideographic Symbols (up to 〇)
        0x3012...0x3013,  // Postal marks
        0x3020...0x302F,  // Suzhou numerals & diacritics
        0x3031...0x303F,  // CJK repeat marks
        0x3040...0x30FB,  // Hiragana & Katakana (excluding 0x30FC prolonged sound mark)
        0x30FD...0x4DBF,  // Katakana iteration, Bopomofo, Hangul Compat, CJK Ext A
        0x4E00...0x9FFF,  // CJK Unified Ideographs
        0xA960...0xA97F,  // Hangul Jamo Extended-A
        0xAC00...0xD7FF,  // Hangul Syllables & Jamo Extended-B
        0xF900...0xFAFF,  // CJK Compatibility Ideographs
        0xFE10...0xFE1F,  // Vertical Forms
        0xFE30...0xFE6F,  // CJK Compatibility Forms
        0xFF01...0xFF07,  // Fullwidth punctuation (non-bracket)
        0xFF0A...0xFF0C,
        0xFF0E...0xFF19,
        0xFF1F...0xFF3A,  // Fullwidth Latin uppercase
        0xFF3C,
        0xFF41...0xFF5A,  // Fullwidth Latin lowercase
        0xFFE0...0xFFE6,  // Fullwidth currency/symbols
        0x1F300...0x1FAFF,  // Emoji & Pictographs
        0x20000...0x3FFFF:  // CJK Unified Ideographs Ext B–I
        return true
    default:
        return false
    }
}

private enum TextPathSide: String {
    case left
    case right

    init(_ raw: String?) {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !normalized.isEmpty
        else {
            self = .left
            return
        }
        self = Self(rawValue: normalized) ?? .left
    }
}

private enum TextPathMethod: String {
    case align
    case stretch

    init(_ raw: String?) {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !normalized.isEmpty
        else {
            self = .align
            return
        }
        self = Self(rawValue: normalized) ?? .align
    }
}

private struct ResolvedTextPath {
    let measure: SVGPathMeasure
    let offset: Double
    let side: TextPathSide
    let method: TextPathMethod

    /// Evaluates position and tangent angle at `distance` along the textPath direction.
    /// For `side="right"`, traversal runs from `measure.length` backwards with tangent rotated by π.
    func point(at distance: Double) -> (point: CGPoint, angle: Double)? {
        guard distance.isFinite else { return nil }
        var distance = distance
        if measure.isClosed {
            distance = distance.truncatingRemainder(dividingBy: measure.length)
            if distance < 0 { distance += measure.length }
        } else if distance < 0 || distance > measure.length {
            return nil
        }
        let sampleDistance = side == .right ? measure.length - distance : distance
        guard let (pt, angle) = measure.point(at: sampleDistance) else { return nil }
        return (pt, side == .right ? angle + .pi : angle)
    }
}

/// CSS Inline 3 §4.2. The line of a font that is placed at the position of the text.
private struct SVGBaseline {
    let name: String

    init(_ name: String?) { self.name = name ?? "auto" }

    /// How far the alphabetic baseline lies below that line.
    func offset(in cascade: FontCascade) -> Double {
        if name == "auto" || name == "alphabetic" { return 0 }
        let metrics = cascade.metrics(scale: 1)
        switch name {
        case "middle": return CTFontGetXHeight(cascade.primary) / 2
        case "central": return (metrics.ascent - metrics.descent) / 2
        // The font tables of hanging and mathematical baselines are rare. These are their usual heights.
        case "hanging": return metrics.ascent * 0.8
        case "mathematical": return metrics.ascent / 2
        case "text-before-edge", "before-edge": return metrics.ascent
        case "text-after-edge", "after-edge", "ideographic": return -metrics.descent
        default: return 0
        }
    }
}

/// The entries of a list separated by white space or commas.
package func svgListTokens(_ text: String?) -> [String] {
    text?.split { $0 == "," || $0.isWhitespace }.map(String.init) ?? []
}

extension Node {
    /// SVG 2 §11.8. The outline a `textPath` follows (preferring inline `path` over `href`),
    /// where its text starts along it, its `side`, and its layout `method`.
    fileprivate func svgTextPath(
        in fragment: SVGBounds,
        style: ComputedStyle
    ) -> ResolvedTextPath? {
        let measure: SVGPathMeasure
        let declaredLength: Double?
        if let rawInline = self["path"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawInline.isEmpty {
            guard let inlinePath = svgPathData(rawInline) else { return nil }
            measure = SVGPathMeasure(inlinePath)
            declaredLength = self["pathLength"].flatMap(Double.init)
        } else {
            guard let shape = fragment.element(svgReference), shape.namespace == .svg else { return nil }
            let shapeStyle = fragment.styleOfReference(shape) ?? [:]
            guard
                let outline = SVGImage.measurablePath(
                    for: shape,
                    style: shapeStyle,
                    lengths: fragment.lengths(of: shape, style: shapeStyle)
                )
            else { return nil }
            var transform = fragment.elementTransform(of: shape, style: shapeStyle)
            measure = SVGPathMeasure(outline.copy(using: &transform) ?? outline)
            declaredLength = shape["pathLength"].flatMap(Double.init)
        }
        guard measure.length.isFinite, measure.length > 0 else { return nil }
        let side = TextPathSide(self["side"])
        let method = TextPathMethod(self["method"])
        guard let start = self["startOffset"] else {
            return ResolvedTextPath(measure: measure, offset: 0, side: side, method: method)
        }
        if let (number, unit) = svgDimension(start), unit == "%" {
            return ResolvedTextPath(
                measure: measure,
                offset: measure.length * number / 100,
                side: side,
                method: method
            )
        }
        let offset = fragment.lengths(of: self, style: style).value(start, .horizontal) ?? 0
        // An author's path length rescales distances along the path.
        guard let declared = declaredLength, declared > 0, declared.isFinite else {
            return ResolvedTextPath(measure: measure, offset: offset, side: side, method: method)
        }
        return ResolvedTextPath(
            measure: measure,
            offset: offset * measure.length / declared,
            side: side,
            method: method
        )
    }
}
