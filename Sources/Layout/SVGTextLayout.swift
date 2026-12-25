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
        let style: [String: String]
    }

    package private(set) var units: [UInt16] = []
    /// The text node and offset that each character comes from.
    package private(set) var sources: [(node: Node, offset: Int)] = []
    private(set) var runs: [Run] = []
    /// Elements after their descendants, each with the characters it contains.
    private(set) var elements: [(element: Node, style: [String: String], range: Range<Int>)] = []
    private var endsWithCollapsibleSpace = true

    /// Without styles this assumes the initial value of every property.
    package init(
        _ text: Node,
        style: [String: String] = [:],
        childStyle: (Node, [String: String]) -> [String: String] = { _, _ in [:] }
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
        let style: [String: String]
        /// Whether `xml:space`, which descendants inherit, preserves white space.
        let preservesByAttribute: Bool
        let preserves: Bool
        let start: Int
        var children: IndexingIterator<[Node]>

        init(_ element: Node, style: [String: String], preserving inherited: Bool, start: Int) {
            self.element = element
            self.style = style
            self.start = start
            let space = element.attributeList[QualifiedName("space", namespace: QualifiedName.xml)]
            preservesByAttribute = space.map { $0 == "preserve" } ?? inherited
            preserves =
                preservesByAttribute
                || ["preserve", "break-spaces"].contains(style["white-space-collapse"] ?? "collapse")
            children = element.children.makeIterator()
        }
    }

    private mutating func collect(
        _ text: Node,
        style: [String: String],
        childStyle: (Node, [String: String]) -> [String: String]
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
                guard style["display"] != "none" else { continue }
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
        style: [String: String],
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
        fileprivate var ascent = 0.0
        fileprivate var descent = 0.0
        /// The distance from the position down to the alphabetic baseline of the glyphs.
        fileprivate(set) var baseline = 0.0
        /// How much `textLength` widens the glyphs.
        fileprivate(set) var stretch = 1.0

        /// Maps the character to user space, with its left edge at the origin.
        var space: CGAffineTransform {
            CGAffineTransform(translationX: origin.x, y: origin.y).rotated(by: rotation * .pi / 180)
        }
        package var start: CGPoint { CGPoint(x: isRightToLeft ? advance : 0, y: 0).applying(space) }
        package var end: CGPoint { CGPoint(x: isRightToLeft ? 0 : advance, y: 0).applying(space) }
        private var cell: CGRect {
            CGRect(x: 0, y: baseline - ascent, width: advance, height: ascent + descent)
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

    init(_ text: Node, style: [String: String], in fragment: SVGBounds) {
        content = SVGTextContent(text, style: style) { fragment.style(of: $0, inheriting: $1) }
        characters = Array(repeating: Character(), count: content.units.count)
        guard !characters.isEmpty else { return }
        shape(direction: style["direction"], in: fragment)
        position(in: fragment)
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

    /// Lay out the whole text on one line, as CSS does, before SVG moves any character.
    private mutating func shape(direction: String?, in fragment: SVGBounds) {
        let attributed = NSMutableAttributedString()
        for run in content.runs {
            let lengths = fragment.lengths(run.style)
            let size = fragment.fontSize(run.style)
            func spacing(_ name: String) -> Double {
                run.style[name].flatMap { lengths.resolve($0, basis: size) } ?? 0
            }
            let cascade = Box.cascade(style: run.style, size: size, fonts: fragment.fonts)
            let gaps = TextSpacing(letter: spacing("letter-spacing"), word: spacing("word-spacing"))
            cascade.forEachRun(in: text(of: run)) { text, font in
                attributed.append(attributedText(text, font: font, spacing: gaps))
            }
            let baseline = SVGBaseline(run.style["dominant-baseline"]).offset(in: cascade)
            let metrics = cascade.metrics(scale: 1)
            for index in run.range {
                characters[index].ascent = metrics.ascent
                characters[index].descent = metrics.descent
                characters[index].baseline = baseline
            }
        }
        var base: CTWritingDirection = direction == "rtl" ? .rightToLeft : .leftToRight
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
            let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            let isRightToLeft = CTRunGetStatus(run).contains(.rightToLeft)
            for ((index, position), id) in zip(zip(indices, positions), ids)
            where characters.indices.contains(index) {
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
    }

    /// DOM methods count the characters of the source, so a transformation applies only to
    /// characters that keep their length.
    private func text(of run: SVGTextContent.Run) -> String {
        let source = String(decoding: content.units[run.range], as: UTF16.self)
        guard let transform = run.style["text-transform"], transform != "none" else { return source }
        let capitalizes = transform.lowercased() == "capitalize"
        var startsWord = run.range.lowerBound == 0 || content.units[run.range.lowerBound - 1] == 32
        return source.reduce(into: "") { result, character in
            let original = String(character)
            let changed = capitalizes && !startsWord ? original : textTransform(original, style: transform)
            startsWord = character.isWhitespace
            result += changed.utf16.count == original.utf16.count ? changed : original
        }
    }

    private func clusters(in range: Range<Int>) -> [Int] {
        range.filter { characters[$0].startsCluster }
    }

    /// The left and right edges of a range on its line.
    private func edges(of clusters: [Int]) -> (left: Double, right: Double) {
        clusters.reduce((Double.infinity, -Double.infinity)) { edges, index in
            let left = characters[index].origin.x
            return (min(edges.0, left), max(edges.1, left + characters[index].advance))
        }
    }

    /// SVG 2 §11.5.1. Apply the positioning attributes in the order the standard defines.
    private mutating func position(in fragment: SVGBounds) {
        let count = characters.count
        var x = [Double?](repeating: nil, count: count)
        var y = x
        var dx = x
        var dy = x
        var paths: [(range: Range<Int>, element: Node, style: [String: String])] = []
        // Ancestors come first, so a descendant overrides their values.
        for (element, style, range) in content.elements.reversed() where !range.isEmpty {
            if ["textPath", "textpath"].contains(element.tag) {
                for index in range {
                    x[index] = nil
                    y[index] = nil
                }
                x[range.lowerBound] = 0
                y[range.lowerBound] = 0
                paths.append((range, element, style))
                continue
            }
            guard element.tag != "a" else { continue }
            lazy var lengths = fragment.lengths(of: element, style: style)
            func assign(_ name: String, _ axis: SVGAxis, to values: inout [Double?]) {
                for (index, token) in zip(range, svgListTokens(element[name])) {
                    values[index] = lengths.value(token, axis)
                }
            }
            assign("x", .horizontal, to: &x)
            assign("y", .vertical, to: &y)
            assign("dx", .horizontal, to: &dx)
            assign("dy", .vertical, to: &dy)
            let angles = svgListTokens(element["rotate"]).map { Double($0) ?? 0 }
            // The last angle also applies to the characters after it.
            if let last = angles.last {
                for (offset, index) in range.enumerated() {
                    characters[index].rotation = offset < angles.count ? angles[offset] : last
                }
            }
        }
        // Inside a path the vertical coordinate is a distance from the path.
        for path in paths { for index in path.range.dropFirst() { y[index] = nil } }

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
            guard let measure = path.element.svgTextPath(in: fragment, style: path.style)?.measure,
                let end = measure.point(at: measure.length)?.point
            else { continue }
            if x[next] == nil { x[next] = end.x }
            if y[next] == nil { y[next] = end.y }
        }
        moveChunks(x: x, y: y, dx: dx, dy: dy)
        shiftBaselines(in: fragment)
        for path in paths {
            place(path.range, on: path.element.svgTextPath(in: fragment, style: path.style))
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
                    let context = SVGLengthContext(
                        viewport: CGSize(width: size, height: size),
                        lengths: fragment.lengths(style)
                    )
                    shift -= context.value(value, .other) ?? 0
                }
            }
            guard shift != 0 else { continue }
            for index in range { characters[index].origin.y += shift }
        }
    }

    /// SVG 2 §11.5.1 "resolve text length". Nested adjusted elements move as one unit.
    private mutating func fitTextLengths(in fragment: SVGBounds) {
        var resolved: [Range<Int>] = []
        for (element, style, range) in content.elements where !range.isEmpty {
            guard let text = element["textLength"],
                let target = fragment.lengths(of: element, style: style).value(text, .horizontal),
                target >= 0
            else { continue }
            let clusters = clusters(in: range)
            let (left, right) = edges(of: clusters)
            let delta = target - (right - left)
            if element["lengthAdjust"] == "spacingAndGlyphs" {
                guard right > left else { continue }
                let scale = target / (right - left)
                for index in range {
                    characters[index].origin.x = left + (characters[index].origin.x - left) * scale
                    characters[index].advance *= scale
                    characters[index].stretch *= scale
                }
            } else {
                let units = clusters.filter { index in
                    !resolved.contains { $0.contains(index) && index != $0.lowerBound }
                }
                guard units.count > 1 else { continue }
                var visual = units.sorted { characters[$0].origin.x < characters[$1].origin.x }[...]
                let step = delta / Double(units.count - 1)
                var shift = 0.0
                while let index = visual.popFirst() {
                    let unit = resolved.last { $0.contains(index) } ?? index..<index + 1
                    for member in unit { characters[member].origin.x += shift }
                    shift += step
                }
            }
            for index in range.upperBound..<characters.count { characters[index].origin.x += delta }
            resolved.append(range)
        }
    }

    /// Each absolute position starts a chunk, which `text-anchor` aligns with that position.
    private mutating func moveChunks(x: [Double?], y: [Double?], dx: [Double?], dy: [Double?]) {
        var styles = [Int](repeating: 0, count: characters.count)
        for (position, run) in content.runs.enumerated() {
            for index in run.range { styles[index] = position }
        }
        let starts = characters.indices.filter {
            characters[$0].startsCluster && (x[$0] != nil || y[$0] != nil)
        }
        var baseline = 0.0
        var pen = 0.0
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1] : characters.count
            let clusters = clusters(in: start..<end)
            let (left, right) = edges(of: clusters)
            let first = characters[start]
            let naturalEdge = first.isRightToLeft ? first.origin.x + first.advance : first.origin.x
            let reference = x[start].map { $0 + (dx[start] ?? 0) } ?? naturalEdge + pen
            if let y = y[start] { baseline = y + (dy[start] ?? 0) - first.origin.y }
            let style = content.runs[styles[start]].style
            let isRightToLeft = style["direction"] == "rtl"
            let anchored =
                switch style["text-anchor"] {
                case "middle": (left + right) / 2
                case "end": isRightToLeft ? left : right
                default: isRightToLeft ? right : left
                }
            for index in start..<end {
                characters[index].origin.x += reference - anchored
                characters[index].origin.y += baseline
            }
            // A later chunk without its own x continues from this one.
            pen = reference - anchored
        }
    }

    private mutating func place(_ range: Range<Int>, on path: (measure: SVGPathMeasure, offset: Double)?) {
        for index in range where characters[index].startsCluster {
            let character = characters[index]
            let middle = (path?.offset ?? 0) + character.origin.x + character.advance / 2
            guard let path, middle >= 0, middle <= path.measure.length,
                let (point, angle) = path.measure.point(at: middle)
            else {
                characters[index].isRendered = false
                continue
            }
            // Center the glyph on the point, then move it away from the path by its baseline offset.
            characters[index].origin = CGPoint(
                x: point.x - cos(angle) * character.advance / 2 - sin(angle) * character.origin.y,
                y: point.y - sin(angle) * character.advance / 2 + cos(angle) * character.origin.y
            )
            characters[index].rotation += angle * 180 / .pi
        }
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
    /// SVG 2 §11.8. The outline a `textPath` refers to and where its text starts along it.
    fileprivate func svgTextPath(
        in fragment: SVGBounds,
        style: [String: String]
    ) -> (measure: SVGPathMeasure, offset: Double)? {
        guard let shape = fragment.element(svgReference), shape.namespace == .svg else { return nil }
        let shapeStyle = fragment.styleOfReference(shape) ?? [:]
        guard
            let outline = SVGImage.measurablePath(
                for: shape,
                style: shapeStyle,
                lengths: fragment.lengths(of: shape, style: shapeStyle)
            )
        else { return nil }
        var transform = SVGImage.transform(of: shape)
        let measure = SVGPathMeasure(outline.copy(using: &transform) ?? outline)
        guard let start = self["startOffset"] else { return (measure, 0) }
        if let (number, unit) = svgDimension(start), unit == "%" {
            return (measure, measure.length * number / 100)
        }
        let offset = fragment.lengths(of: self, style: style).value(start, .horizontal) ?? 0
        // An author's path length rescales distances along the path.
        guard let declared = shape["pathLength"].flatMap(Double.init), declared > 0 else {
            return (measure, offset)
        }
        return (measure, offset * measure.length / declared)
    }
}
