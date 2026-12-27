import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform

/// The used shape of a `clip-path`. Rounded rectangles and ellipses clip without an isolated surface.
struct BoxClip {
    enum Outline {
        case rounded(CornerRadii, isEllipse: Bool)
        case path(CGPath, evenOdd: Bool)
    }

    let bounds: CGRect
    let outline: Outline

    /// The path and fill rule of a shape that needs an isolated surface.
    var path: (path: CGPath, evenOdd: Bool)? {
        if case .path(let path, let evenOdd) = outline { return (path, evenOdd) }
        return nil
    }

    /// The clip as a shape for the surface of a group.
    var shape: ClipShape {
        switch outline {
        case .rounded(let radii, _): ClipShape(path: radii.path(in: bounds), evenOdd: false)
        case .path(let path, let evenOdd): ClipShape(path: path, evenOdd: evenOdd)
        }
    }

    func offset(by point: CGPoint) -> Self {
        let bounds = bounds.offsetBy(dx: point.x, dy: point.y)
        guard case .path(let path, let evenOdd) = outline else {
            return Self(bounds: bounds, outline: outline)
        }
        var transform = CGAffineTransform(translationX: point.x, y: point.y)
        return Self(bounds: bounds, outline: .path(path.copy(using: &transform) ?? path, evenOdd: evenOdd))
    }
}

extension HitClip {
    func intersecting(_ clip: BoxClip?) -> HitClip {
        guard let clip else { return self }
        switch clip.outline {
        case .rounded(let radii, _): return intersecting(clip.bounds, radii: radii)
        case .path(let path, let evenOdd): return intersecting(path, evenOdd: evenOdd)
        }
    }
}

extension Box {
    var hasClipPath: Bool {
        guard let value = style["clip-path"] else { return false }
        return value.lowercased() != "none"
    }

    /// The shape of the `clip-path` in the coordinate system of the frame.
    func clipPath(in frame: CGRect) -> BoxClip? {
        guard hasClipPath, let value = style["clip-path"].flatMap(CSSClipPath.init) else { return nil }
        var frame = frame
        if isInlineContainer, frame.size == .zero {
            // The first fragment is the reference box of an inline box.
            guard let first = inlineFragments?.first else { return nil }
            frame = first.offsetBy(dx: frame.minX, dy: frame.minY)
        }
        let reference = referenceBox(value.reference, in: frame)
        let geometry = ShapeGeometry(reference: reference, lengths: lengths)
        switch value.shape {
        case .box:
            // CSS Masking 1 §5.1. A lone box includes the shape of its corners.
            let radii = cornerRadii(in: frame.size).inset(from: frame, to: reference)
            return BoxClip(bounds: reference, outline: .rounded(radii, isEllipse: false))
        case .inset(let inset): return geometry.clip(inset)
        case .ellipse(let ellipse): return geometry.clip(ellipse)
        case .polygon(let points, let evenOdd):
            let vertices = points.compactMap { geometry.point($0) }
            guard vertices.count == points.count else { return nil }
            let path = CGMutablePath()
            path.addLines(between: vertices)
            path.closeSubpath()
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .path(let segments, let evenOdd):
            var origin = CGAffineTransform(translationX: reference.minX, y: reference.minY)
            guard let path = svgPathData(segments.text)?.copy(using: &origin) else { return nil }
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .commands(let commands, let from, let evenOdd):
            guard let path = geometry.path(commands, from: from) else { return nil }
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .url(let url):
            return svgClipPath(url, in: reference)
        }
    }

    private func svgClipPath(_ url: String, in reference: CGRect) -> BoxClip? {
        var visitedClipPaths: Set<ObjectIdentifier> = []
        guard
            let resolved = resolveSVGClipPath(
                url,
                from: node,
                in: reference,
                visitedClipPaths: &visitedClipPaths
            )
        else { return nil }
        guard !resolved.path.isEmpty else {
            return BoxClip(bounds: .zero, outline: .path(resolved.path, evenOdd: false))
        }
        return BoxClip(
            bounds: resolved.path.boundingBoxOfPath,
            outline: .path(resolved.path, evenOdd: resolved.evenOdd)
        )
    }

    private func resolveSVGClipPath(
        _ url: String,
        from originNode: Node,
        in reference: CGRect,
        visitedClipPaths: inout Set<ObjectIdentifier>
    ) -> (path: CGPath, evenOdd: Bool)? {
        let stack = NativeStackLimit()
        guard stack.hasSpace else { return nil }
        guard let clipElement = svgFragmentElement(url, tag: "clippath", from: originNode) else {
            return nil
        }
        let clipID = ObjectIdentifier(clipElement)
        guard visitedClipPaths.insert(clipID).inserted else { return nil }
        defer { visitedClipPaths.remove(clipID) }

        let units = SVGClipPathUnits(svgAttribute(clipElement, "clipPathUnits"))
        let isObjectBBox = units == .objectBoundingBox
        if isObjectBBox, reference.width <= 0 || reference.height <= 0 {
            return (CGMutablePath(), false)
        }
        let viewport = isObjectBBox ? CGSize(width: 1, height: 1) : reference.size
        var referenceTransform = CGAffineTransform(translationX: reference.minX, y: reference.minY)
        if isObjectBBox {
            referenceTransform = referenceTransform.scaledBy(x: reference.width, y: reference.height)
        }
        let clipTransform = SVGImage.transform(of: clipElement)
        let rootTransform = clipTransform.concatenating(referenceTransform)
        guard rootTransform.isFinite else { return (CGMutablePath(), false) }

        var accumulated: CGPath?
        var visitedElements: Set<ObjectIdentifier> = [clipID]
        let baseLengths = SVGLengthContext(viewport: viewport, lengths: lengths)
        let initialStyle = inheritedSVGClipStyle(for: clipElement, viewport: viewport)

        func mergePath(_ path: CGPath, evenOdd: Bool, element: Node) {
            guard !path.isEmpty else { return }
            let contribution: CGPath
            if let nestedURL = nestedClipPathURL(on: element),
                let nested = resolveSVGClipPath(
                    nestedURL,
                    from: element,
                    in: reference,
                    visitedClipPaths: &visitedClipPaths
                )
            {
                contribution = intersectClipPaths(
                    path,
                    evenOdd: evenOdd,
                    with: nested.path,
                    evenOdd: nested.evenOdd
                )
            } else {
                contribution =
                    evenOdd
                    ? path.normalized(using: .evenOdd)
                    : path.normalized(using: .winding)
            }
            guard !contribution.isEmpty else { return }
            if let existing = accumulated {
                accumulated = existing.union(contribution, using: .winding)
            } else {
                accumulated = contribution
            }
        }

        func collectChildren(
            of parent: Node,
            transform: CGAffineTransform,
            inherited: SVGClipStyle
        ) {
            guard stack.hasSpace else { return }
            for child in parent.renderedSVGChildren {
                let childTransform = SVGImage.transform(of: child).concatenating(transform)
                guard childTransform.isFinite else { continue }
                collectElement(child, transform: childTransform, inherited: inherited)
            }
        }

        func collectElement(
            _ element: Node,
            transform: CGAffineTransform,
            inherited: SVGClipStyle
        ) {
            guard stack.hasSpace, element.passesSVGConditions, !svgClipChildIsDisplayNone(element) else {
                return
            }
            let elementStyle = resolveSVGClipStyle(
                on: element,
                inheriting: inherited,
                viewport: viewport
            )
            let tag = SVGClipChildTag(element.tag)
            switch tag {
            case .group, .switchContainer:
                let id = ObjectIdentifier(element)
                guard visitedElements.insert(id).inserted else { return }
                defer { visitedElements.remove(id) }
                collectChildren(of: element, transform: transform, inherited: elementStyle)
            case .use:
                guard let href = element.svgReference ?? element["xlink:href"],
                    let target = svgFragmentElement(href, tag: nil, from: element)
                else { return }
                let id = ObjectIdentifier(target)
                guard visitedElements.insert(id).inserted else { return }
                defer { visitedElements.remove(id) }
                let dx = element["x"].flatMap { baseLengths.value($0, .horizontal) } ?? 0
                let dy = element["y"].flatMap { baseLengths.value($0, .vertical) } ?? 0
                let offsetTransform = CGAffineTransform(translationX: dx, y: dy).concatenating(transform)
                let targetTransform = SVGImage.transform(of: target).concatenating(offsetTransform)
                guard targetTransform.isFinite else { return }
                collectElement(target, transform: targetTransform, inherited: elementStyle)
            case .text:
                appendText(element, transform: transform, style: elementStyle)
            case .shape:
                guard elementStyle.visible else { return }
                appendShape(element, transform: transform, style: elementStyle)
            }
        }

        func appendShape(_ element: Node, transform: CGAffineTransform, style: SVGClipStyle) {
            guard
                let rawPath = SVGImage.path(
                    for: element,
                    number: { attr, axis in
                        element[attr].flatMap { baseLengths.value($0, axis) }
                    }
                ), !rawPath.isEmpty
            else { return }
            var t = transform
            guard let transformed = rawPath.copy(using: &t), !transformed.isEmpty else { return }
            mergePath(transformed, evenOdd: style.clipRule == .evenOdd, element: element)
        }

        func appendText(_ element: Node, transform: CGAffineTransform, style: SVGClipStyle) {
            guard
                let outline = svgClipTextOutline(
                    of: element,
                    style: style,
                    transform: transform,
                    viewport: viewport
                ), !outline.isEmpty
            else { return }
            // `svgClipTextOutline` already normalizes each glyph with its own clip-rule and unions them.
            mergePath(outline, evenOdd: false, element: element)
        }

        collectChildren(of: clipElement, transform: rootTransform, inherited: initialStyle)

        guard let combined = accumulated, !combined.isEmpty else {
            return (CGMutablePath(), false)
        }

        // CSS Masking 1 §7.1: a `<clipPath>`'s own `clip-path="url(#...)"` intersects its clip region.
        if let nestedURL = nestedClipPathURL(on: clipElement),
            let nested = resolveSVGClipPath(
                nestedURL,
                from: clipElement,
                in: reference,
                visitedClipPaths: &visitedClipPaths
            )
        {
            let intersected = intersectClipPaths(
                combined,
                evenOdd: false,
                with: nested.path,
                evenOdd: nested.evenOdd
            )
            return (intersected, false)
        }

        return (combined, false)
    }

    private func inlineStyleProperty(_ element: Node, _ property: String) -> String? {
        guard let inline = element["style"] else { return nil }
        var matched: String?
        for part in inline.split(separator: ";") {
            let pair = part.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if name.caseInsensitiveCompare(property) == .orderedSame {
                matched = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return matched
    }

    private func svgPresentationProperty(_ element: Node, _ property: String) -> String? {
        inlineStyleProperty(element, property) ?? svgAttribute(element, property)
    }

    private func svgClipChildIsDisplayNone(_ element: Node) -> Bool {
        if let displayRaw = svgPresentationProperty(element, "display"),
            Display(displayRaw).isNone
        {
            return true
        }
        return false
    }

    private func inheritedSVGClipStyle(for clipElement: Node, viewport: CGSize) -> SVGClipStyle {
        var ancestors: [Node] = []
        var cursor: Node? = clipElement
        while let current = cursor, current.isElement, current.namespace == .svg {
            ancestors.append(current)
            if current.tag.caseInsensitiveCompare("svg") == .orderedSame { break }
            cursor = current.parent
        }
        var style = SVGClipStyle()
        for ancestor in ancestors.reversed() {
            style = resolveSVGClipStyle(
                on: ancestor,
                inheriting: style,
                viewport: viewport,
                inheritVisibility: ancestor === clipElement
            )
        }
        return style
    }

    private func resolveSVGClipStyle(
        on element: Node,
        inheriting inherited: SVGClipStyle,
        viewport: CGSize,
        inheritVisibility: Bool = true
    ) -> SVGClipStyle {
        var resolved = inherited
        if let family = svgPresentationProperty(element, "font-family")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !family.isEmpty,
            family.caseInsensitiveCompare("inherit") != .orderedSame
        {
            resolved.fontFamily = family
        }
        if let rawSize = svgPresentationProperty(element, "font-size")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawSize.isEmpty,
            rawSize.caseInsensitiveCompare("inherit") != .orderedSame,
            let size = resolveSVGClipFontSize(
                rawSize,
                inherited: inherited.fontSize,
                rootFontSize: rootFontSize,
                viewport: viewport
            )
        {
            resolved.fontSize = size
        }
        if let rawWeight = svgPresentationProperty(element, "font-weight")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawWeight.isEmpty,
            rawWeight.caseInsensitiveCompare("inherit") != .orderedSame
        {
            if let keyword = SVGClipFontWeightKeyword(rawWeight) {
                resolved.fontWeight = keyword.resolved(inherited: inherited.fontWeight)
            } else if let numeric = cssNumber(rawWeight), (1...1000).contains(numeric) {
                resolved.fontWeight = numeric
            }
        }
        if let rawStyle = svgPresentationProperty(element, "font-style")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawStyle.isEmpty,
            rawStyle.caseInsensitiveCompare("inherit") != .orderedSame,
            let fontStyle = CSSFontStyle(rawStyle)
        {
            resolved.fontStyle = fontStyle
        }
        if let rawAnchor = svgPresentationProperty(element, "text-anchor")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawAnchor.isEmpty,
            let anchor = SVGClipTextAnchor(rawAnchor)
        {
            resolved.textAnchor = anchor
        }
        if let rawRule = svgPresentationProperty(element, "clip-rule")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawRule.isEmpty,
            let rule = SVGClipRule(rawRule)
        {
            resolved.clipRule = rule
        }
        if inheritVisibility,
            let rawVisibility = svgPresentationProperty(element, "visibility")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawVisibility.isEmpty,
            rawVisibility.caseInsensitiveCompare("inherit") != .orderedSame
        {
            resolved.visible = !Visibility(rawVisibility).isHidden
        }
        return resolved
    }

    private func resolveSVGClipFontSize(
        _ raw: String,
        inherited: Double,
        rootFontSize: Double,
        viewport: CGSize
    ) -> Double? {
        if let keyword = SVGClipFontSizeKeyword(raw) {
            return keyword.resolved(inherited: inherited)
        }
        let lengthContext = CSSLength(
            fontSize: inherited,
            viewport: viewport,
            rootFontSize: rootFontSize
        )
        switch lengthContext.evaluate(raw, basis: inherited) {
        case .number(let value), .length(let value):
            return value.isFinite && value >= 0 ? value : nil
        case nil:
            return nil
        }
    }

    /// Extracts transformed, unioned glyph outlines for an SVG `<text>` element (and nested `<tspan>` children)
    /// inside `<clipPath>`, honoring positioning (`x`, `y`, `dx`, `dy`), typography (`font-size`, `font-family`,
    /// `font-weight`, `font-style`), `text-anchor`, `transform`, and `clip-rule`.
    private func svgClipTextOutline(
        of textElement: Node,
        style rootStyle: SVGClipStyle,
        transform: CGAffineTransform,
        viewport: CGSize
    ) -> CGPath? {
        struct Run {
            var range: Range<Int>
            let style: SVGClipStyle
        }
        struct ElementSpan {
            let element: Node
            let style: SVGClipStyle
            var range: Range<Int>
        }
        struct OpenNode {
            let element: Node
            let style: SVGClipStyle
            let preservesByAttribute: Bool
            let preserves: Bool
            let start: Int
            var children: IndexingIterator<[Node]>
        }

        func preservesWhitespace(_ element: Node, inheritedAttribute: Bool) -> (attr: Bool, effective: Bool) {
            let xmlSpace = element.attributeList[QualifiedName("space", namespace: QualifiedName.xml)]
            let byAttr = xmlSpace.map { $0 == "preserve" } ?? inheritedAttribute
            let cssSpace = svgPresentationProperty(element, "white-space")
            let byCSS =
                cssSpace.map { WhiteSpaceCollapse($0) == .preserve || WhiteSpaceCollapse($0) == .breakSpaces }
                ?? false
            return (byAttr, byAttr || byCSS)
        }

        var units: [UInt16] = []
        var runs: [Run] = []
        var elements: [ElementSpan] = []
        var endsWithCollapsibleSpace = true

        let rootSpace = preservesWhitespace(textElement, inheritedAttribute: false)
        var open: [OpenNode] = [
            OpenNode(
                element: textElement,
                style: rootStyle,
                preservesByAttribute: rootSpace.attr,
                preserves: rootSpace.effective,
                start: 0,
                children: textElement.children.makeIterator()
            )
        ]

        while let parent = open.last {
            guard let child = open[open.count - 1].children.next() else {
                elements.append(
                    ElementSpan(
                        element: parent.element,
                        style: parent.style,
                        range: parent.start..<units.count
                    )
                )
                open.removeLast()
                continue
            }
            if child.tag == "#text" || child.tag == "#cdata-section" {
                let start = units.count
                for unit in child.data.utf16 {
                    let isSpace = unit == 32 || unit == 9 || unit == 10 || unit == 13
                    if isSpace, !parent.preserves {
                        guard !endsWithCollapsibleSpace else { continue }
                        endsWithCollapsibleSpace = true
                    } else {
                        endsWithCollapsibleSpace = false
                    }
                    units.append(isSpace ? 32 : unit)
                }
                if start < units.count {
                    runs.append(Run(range: start..<units.count, style: parent.style))
                }
            } else if child.namespace == .svg,
                child.tag.caseInsensitiveCompare("tspan") == .orderedSame
                    || child.tag.caseInsensitiveCompare("a") == .orderedSame
            {
                guard child.passesSVGConditions, !svgClipChildIsDisplayNone(child) else { continue }
                let childStyle = resolveSVGClipStyle(
                    on: child,
                    inheriting: parent.style,
                    viewport: viewport
                )
                let childSpace = preservesWhitespace(
                    child,
                    inheritedAttribute: parent.preservesByAttribute
                )
                open.append(
                    OpenNode(
                        element: child,
                        style: childStyle,
                        preservesByAttribute: childSpace.attr,
                        preserves: childSpace.effective,
                        start: units.count,
                        children: child.children.makeIterator()
                    )
                )
            }
        }

        if endsWithCollapsibleSpace, !units.isEmpty {
            units.removeLast()
            let count = units.count
            for index in runs.indices { runs[index].range = runs[index].range.clamped(to: 0..<count) }
            runs.removeAll { $0.range.isEmpty }
            for index in elements.indices {
                elements[index].range = elements[index].range.clamped(to: 0..<count)
            }
        }

        guard !units.isEmpty, !runs.isEmpty else { return nil }

        // Scale up tiny font sizes (e.g. `clipPathUnits="objectBoundingBox"`) so CoreText
        // avoids minimum-size clamping, then rescale glyph positions and outlines back.
        let positiveSizes = runs.map(\.style.fontSize).filter { $0 > 0 && $0.isFinite }
        guard let minPositiveSize = positiveSizes.min() else { return nil }
        let shapeScale = minPositiveSize < 16 ? (16.0 / minPositiveSize) : 1.0
        let invScale = 1.0 / shapeScale

        let attributed = NSMutableAttributedString()
        var shapedToOriginal: [Int] = []
        shapedToOriginal.reserveCapacity(units.count)
        for run in runs {
            let runText = String(decoding: units[run.range], as: UTF16.self)
            let effectiveSize = max(run.style.fontSize, 0) * shapeScale
            let request = FontRequest(
                family: run.style.fontFamily,
                size: max(effectiveSize, 0.1),
                weight: run.style.fontWeight,
                style: run.style.fontStyle
            )
            let cascade = systemFontCascade(for: request)
            var cursor = run.range.lowerBound
            cascade.forEachRun(in: runText) { segmentText, font in
                let segment = attributedText(
                    segmentText,
                    font: font,
                    spacing: TextSpacing(letter: 0, word: 0),
                    keepsLength: true
                )
                attributed.append(segment)
                for offset in 0..<segment.length {
                    shapedToOriginal.append(cursor + offset)
                }
                cursor += segment.length
            }
        }

        guard attributed.length > 0 else { return nil }

        struct CharacterCell {
            var origin = CGPoint.zero
            var advance = 0.0
            var startsCluster = false
            var isRightToLeft = false
        }
        struct PlacedGlyph {
            let id: CGGlyph
            let font: CTFont
            let character: Int
            var offset: CGPoint
        }

        let count = units.count
        var characters = [CharacterCell](repeating: CharacterCell(), count: count)
        var glyphs: [PlacedGlyph] = []

        let line = CTLineCreateWithAttributedString(attributed)
        for ctRun in CTLineGetGlyphRuns(line) as! [CTRun] {
            let glyphCount = CTRunGetGlyphCount(ctRun)
            guard glyphCount > 0 else { continue }
            var positions = [CGPoint](repeating: .zero, count: glyphCount)
            var indices = [CFIndex](repeating: 0, count: glyphCount)
            var ids = [CGGlyph](repeating: 0, count: glyphCount)
            CTRunGetGlyphs(ctRun, CFRange(), &ids)
            CTRunGetPositions(ctRun, CFRange(), &positions)
            CTRunGetStringIndices(ctRun, CFRange(), &indices)
            let font = drawingFont(of: ctRun)
            let isRTL = CTRunGetStatus(ctRun).contains(.rightToLeft)
            for ((shapedIndex, position), id) in zip(zip(indices, positions), ids) {
                guard shapedToOriginal.indices.contains(shapedIndex) else { continue }
                let charIndex = shapedToOriginal[shapedIndex]
                guard characters.indices.contains(charIndex) else { continue }
                let scaledPos = CGPoint(x: position.x * invScale, y: position.y * invScale)
                glyphs.append(PlacedGlyph(id: id, font: font, character: charIndex, offset: scaledPos))
                let isFirst = !characters[charIndex].startsCluster
                characters[charIndex].startsCluster = true
                characters[charIndex].isRightToLeft = isRTL
                if isFirst || scaledPos.x < characters[charIndex].origin.x {
                    characters[charIndex].origin.x = scaledPos.x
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
        let visual = characters.indices.filter { characters[$0].startsCluster }.sorted {
            (characters[$0].origin.x, $0) < (characters[$1].origin.x, $1)
        }
        let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil) * invScale
        for (pos, charIndex) in visual.enumerated() {
            let nextX = pos + 1 < visual.count ? characters[visual[pos + 1]].origin.x : lineWidth
            characters[charIndex].advance = max(0, nextX - characters[charIndex].origin.x)
        }

        // Apply positioning attributes (`x`, `y`, `dx`, `dy`) from ancestors down to `<tspan>`s.
        var x = [Double?](repeating: nil, count: count)
        var y = [Double?](repeating: nil, count: count)
        var dx = [Double?](repeating: nil, count: count)
        var dy = [Double?](repeating: nil, count: count)

        for span in elements.reversed() where !span.range.isEmpty {
            guard span.element.tag.caseInsensitiveCompare("a") != .orderedSame else { continue }
            let spanLengths = SVGLengthContext(
                viewport: viewport,
                lengths: CSSLength(
                    fontSize: span.style.fontSize,
                    viewport: viewport,
                    rootFontSize: rootFontSize
                )
            )
            func assign(_ attr: String, _ axis: SVGAxis, to target: inout [Double?]) {
                for (charIndex, token) in zip(span.range, svgListTokens(span.element[attr])) {
                    target[charIndex] = spanLengths.value(token, axis)
                }
            }
            assign("x", .horizontal, to: &x)
            assign("y", .vertical, to: &y)
            assign("dx", .horizontal, to: &dx)
            assign("dy", .vertical, to: &dy)
        }

        var shift = CGPoint.zero
        for index in 0..<count {
            shift.x += dx[index] ?? 0
            shift.y += dy[index] ?? 0
            characters[index].origin.x += shift.x
            characters[index].origin.y += shift.y
        }
        if x[0] == nil { x[0] = 0 }
        if y[0] == nil { y[0] = 0 }

        var runOfChar = [Int](repeating: 0, count: count)
        for (runIndex, run) in runs.enumerated() {
            for charIndex in run.range { runOfChar[charIndex] = runIndex }
        }

        let chunkStarts = characters.indices.filter {
            characters[$0].startsCluster && (x[$0] != nil || y[$0] != nil)
        }
        var baseline = 0.0
        var pen = 0.0
        for (pos, start) in chunkStarts.enumerated() {
            let end = pos + 1 < chunkStarts.count ? chunkStarts[pos + 1] : count
            let chunkClusters = (start..<end).filter { characters[$0].startsCluster }
            guard !chunkClusters.isEmpty else { continue }
            let (startEdge, endEdge) = chunkClusters.reduce((Double.infinity, -Double.infinity)) {
                edges,
                charIndex in
                let left = characters[charIndex].origin.x
                return (min(edges.0, left), max(edges.1, left + characters[charIndex].advance))
            }
            guard startEdge.isFinite, endEdge.isFinite else { continue }
            let first = characters[start]
            let anchor = runs[runOfChar[start]].style.textAnchor
            let anchored: Double
            switch anchor {
            case .middle: anchored = (startEdge + endEdge) / 2
            case .end: anchored = first.isRightToLeft ? startEdge : endEdge
            case .start: anchored = first.isRightToLeft ? endEdge : startEdge
            }
            let naturalEdge = first.isRightToLeft ? first.origin.x + first.advance : first.origin.x
            let referenceX = x[start].map { $0 + (dx[start] ?? 0) } ?? (naturalEdge + pen)
            if let yStart = y[start] { baseline = yStart + (dy[start] ?? 0) - first.origin.y }
            for charIndex in start..<end {
                characters[charIndex].origin.x += referenceX - anchored
                characters[charIndex].origin.y += baseline
            }
            pen = referenceX - anchored
        }

        // Propagate cluster positions to trailing code units of multi-unit clusters.
        for index in 1..<count where !characters[index].startsCluster {
            characters[index] = characters[index - 1]
            characters[index].startsCluster = false
        }

        // Extract transformed glyph outlines via CoreText and accumulate via geometric union.
        var combinedOutline: CGPath?
        for glyph in glyphs {
            let runStyle = runs[runOfChar[glyph.character]].style
            guard runStyle.visible, runStyle.fontSize > 0 else { continue }
            let cell = characters[glyph.character]
            let placement = CGAffineTransform(
                a: invScale,
                b: 0,
                c: 0,
                d: -invScale,
                tx: cell.origin.x + glyph.offset.x,
                ty: cell.origin.y + glyph.offset.y
            ).concatenating(transform)
            guard placement.isFinite else { continue }
            guard let glyphPath = svgClipGlyphOutline(id: glyph.id, font: glyph.font, transform: placement),
                !glyphPath.isEmpty
            else { continue }
            let normalized =
                runStyle.clipRule == .evenOdd
                ? glyphPath.normalized(using: .evenOdd)
                : glyphPath.normalized(using: .winding)
            guard !normalized.isEmpty else { continue }
            if let existing = combinedOutline {
                combinedOutline = existing.union(normalized, using: .winding)
            } else {
                combinedOutline = normalized
            }
        }
        return combinedOutline
    }

    private func svgClipGlyphOutline(
        id: CGGlyph,
        font: CTFont,
        transform: CGAffineTransform
    ) -> CGPath? {
        let synthesis = GlyphStyle(font)
        var skew = CGAffineTransform(a: 1, b: 0, c: synthesis.slant, d: 1, tx: 0, ty: 0)
        guard
            let raw = CTFontCreatePathForGlyph(font, id, &skew)
        else { return nil }
        let outlined: CGPath
        if synthesis.boldness != 0 {
            let stroke = raw.copy(
                strokingWithWidth: synthesis.boldness,
                lineCap: .butt,
                lineJoin: .miter,
                miterLimit: 4
            )
            outlined = raw.union(stroke, using: .winding)
        } else {
            outlined = raw
        }
        var placement = transform
        return outlined.copy(using: &placement)
    }

    private func nestedClipPathURL(on element: Node) -> String? {
        guard let raw = svgPresentationProperty(element, "clip-path"),
            let parsed = CSSClipPath(raw),
            case .url(let url) = parsed.shape
        else { return nil }
        return url
    }

    private func intersectClipPaths(
        _ first: CGPath,
        evenOdd firstEvenOdd: Bool,
        with second: CGPath,
        evenOdd secondEvenOdd: Bool
    ) -> CGPath {
        guard !first.isEmpty, !second.isEmpty else { return CGMutablePath() }
        let lhs = firstEvenOdd ? first.normalized(using: .evenOdd) : first.normalized(using: .winding)
        let rhs = secondEvenOdd ? second.normalized(using: .evenOdd) : second.normalized(using: .winding)
        return lhs.intersection(rhs, using: .winding)
    }

    private func referenceBox(_ box: CSSClipPath.ReferenceBox, in frame: CGRect) -> CGRect {
        switch box {
        case .margin:
            return frame.inset(
                by: Edges(top: -margin.top, right: -margin.right, bottom: -margin.bottom, left: -margin.left)
            )
        case .border: return frame
        case .halfBorder:
            return frame.inset(
                by: Edges(
                    top: border.top / 2,
                    right: border.right / 2,
                    bottom: border.bottom / 2,
                    left: border.left / 2
                )
            )
        case .padding: return frame.inset(by: border)
        case .content: return contentBox(in: frame)
        }
    }
}

/// Resolves the coordinates of a basic shape against its reference box.
private struct ShapeGeometry {
    let reference: CGRect
    let lengths: CSSLength

    /// CSS Shapes 1 §3.1. The basis of a percentage that applies to both axes.
    private var diagonal: Double { hypot(reference.width, reference.height) / 2.0.squareRoot() }

    private func offset(_ point: CSSClipPath.Point) -> CGPoint? {
        guard let x = lengths.resolve(point.x, basis: reference.width),
            let y = lengths.resolve(point.y, basis: reference.height)
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    func point(_ point: CSSClipPath.Point) -> CGPoint? {
        offset(point).map { CGPoint(x: reference.minX + $0.x, y: reference.minY + $0.y) }
    }

    func clip(_ inset: CSSClipPath.Inset) -> BoxClip? {
        let edges = inset.edges.enumerated().compactMap { index, edge in
            lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
        }
        guard edges.count == 4 else { return nil }
        // CSS Shapes proportionally reduces opposing offsets when their sum
        // exceeds the corresponding dimension, leaving a zero-width or zero-height clip.
        func axis(_ size: Double, _ start: Double, _ end: Double) -> (offset: Double, size: Double) {
            let extent = start + end
            if extent > size { return (start * size / extent, 0) }
            return (start, size - extent)
        }
        let x = axis(reference.width, edges[3], edges[1])
        let y = axis(reference.height, edges[0], edges[2])
        let bounds = CGRect(
            x: reference.minX + x.offset,
            y: reference.minY + y.offset,
            width: x.size,
            height: y.size
        )
        guard let radii = inset.radii else {
            return BoxClip(bounds: bounds, outline: .rounded(.zero, isEllipse: false))
        }
        let horizontal = radii.x.compactMap { lengths.resolve($0, basis: bounds.width).map { max(0, $0) } }
        let vertical = radii.y.compactMap { lengths.resolve($0, basis: bounds.height).map { max(0, $0) } }
        guard horizontal.count == 4, vertical.count == 4 else { return nil }
        let corners = zip(horizontal, vertical).map { CGSize(width: $0, height: $1) }
        let fitted = CornerRadii(
            topLeft: corners[0],
            topRight: corners[1],
            bottomRight: corners[2],
            bottomLeft: corners[3]
        ).fitted(to: bounds.size)
        return BoxClip(bounds: bounds, outline: .rounded(fitted, isEllipse: false))
    }

    func clip(_ ellipse: CSSClipPath.Ellipse) -> BoxClip? {
        guard let center = offset(ellipse.center) else { return nil }
        let horizontal: [Double] = [abs(center.x), abs(reference.width - center.x)]
        let vertical: [Double] = [abs(center.y), abs(reference.height - center.y)]
        func radius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
            switch value {
            case "closest-side": distances.min()
            case "farthest-side": distances.max()
            default: lengths.resolve(value, basis: basis).map { max(0, $0) }
            }
        }
        let size: CGSize
        if ellipse.isCircle {
            guard let radius = radius(ellipse.radii[0], horizontal + vertical, basis: diagonal) else {
                return nil
            }
            size = CGSize(width: radius, height: radius)
        } else {
            guard let x = radius(ellipse.radii[0], horizontal, basis: reference.width),
                let y = radius(ellipse.radii[1], vertical, basis: reference.height)
            else { return nil }
            size = CGSize(width: x, height: y)
        }
        let bounds = CGRect(
            x: reference.minX + center.x - size.width,
            y: reference.minY + center.y - size.height,
            width: 2 * size.width,
            height: 2 * size.height
        )
        let radii = CornerRadii(topLeft: size, topRight: size, bottomRight: size, bottomLeft: size)
        return BoxClip(bounds: bounds, outline: .rounded(radii, isEllipse: true))
    }

    /// CSS Shapes 2 §3.4.
    func path(_ commands: [CSSClipPath.Command], from start: CSSClipPath.Point) -> CGPath? {
        guard var current = point(start) else { return nil }
        let path = CGMutablePath()
        path.move(to: current)
        var subpath = current
        // The last control point of the previous curve, which a smooth curve reflects.
        var quadratic: CGPoint?
        var cubic: CGPoint?

        func end(_ target: CSSClipPath.Command.Target) -> CGPoint? {
            if target.isAbsolute { return point(target.point) }
            return offset(target.point).map { CGPoint(x: current.x + $0.x, y: current.y + $0.y) }
        }
        func control(_ control: CSSClipPath.Command.Control, end: CGPoint) -> CGPoint? {
            let origin =
                switch control.from {
                case .origin: reference.origin
                case .start: current
                case .end: end
                }
            return offset(control.point).map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
        }
        func reflected(_ point: CGPoint?) -> CGPoint {
            point.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        }

        for command in commands {
            var next = current
            var nextQuadratic: CGPoint?
            var nextCubic: CGPoint?
            switch command {
            case .move(let target):
                guard let point = end(target) else { return nil }
                next = point
                subpath = point
                path.move(to: point)
            case .line(let target):
                guard let point = end(target) else { return nil }
                next = point
                path.addLine(to: point)
            case .horizontal(let value, let isAbsolute, _):
                guard let x = lengths.resolve(value, basis: reference.width) else { return nil }
                next.x = (isAbsolute ? reference.minX : current.x) + x
                path.addLine(to: next)
            case .vertical(let value, let isAbsolute, _):
                guard let y = lengths.resolve(value, basis: reference.height) else { return nil }
                next.y = (isAbsolute ? reference.minY : current.y) + y
                path.addLine(to: next)
            case .curve(let target, let first, let second):
                guard let point = end(target), let start = control(first, end: point) else { return nil }
                next = point
                if let second {
                    guard let last = control(second, end: point) else { return nil }
                    path.addCurve(to: point, control1: start, control2: last)
                    nextCubic = last
                } else {
                    path.addQuadCurve(to: point, control: start)
                    nextQuadratic = start
                }
            case .smooth(let target, let last):
                guard let point = end(target) else { return nil }
                next = point
                if let last {
                    guard let last = control(last, end: point) else { return nil }
                    path.addCurve(to: point, control1: reflected(cubic), control2: last)
                    nextCubic = last
                } else {
                    let middle = reflected(quadratic)
                    path.addQuadCurve(to: point, control: middle)
                    nextQuadratic = middle
                }
            case .arc(let target, let arc):
                let isUniform = arc.radii.count == 1
                guard let point = end(target),
                    let rx = lengths.resolve(arc.radii[0], basis: isUniform ? diagonal : reference.width),
                    let ry = isUniform ? rx : lengths.resolve(arc.radii[1], basis: reference.height)
                else { return nil }
                next = point
                addSVGArc(
                    from: current,
                    to: point,
                    rx: rx,
                    ry: ry,
                    rotation: arc.rotation,
                    large: arc.isLarge,
                    sweep: arc.isClockwise,
                    path: path
                )
            case .close:
                path.closeSubpath()
                next = subpath
            }
            current = next
            quadratic = nextQuadratic
            cubic = nextCubic
        }
        return path
    }
}

/// Typed `clipPathUnits` attribute keyword for HTML `clip-path: url(#...)`.
private enum SVGClipPathUnits: String, CaseIterable {
    case userSpaceOnUse
    case objectBoundingBox

    init(_ raw: String?) {
        let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self =
            Self.allCases.first { keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame }
            ?? .userSpaceOnUse
    }
}

/// Typed `clip-rule` keyword for HTML `clip-path: url(#...)`.
private enum SVGClipRule: String, CaseIterable {
    case nonzero
    case evenOdd = "evenodd"

    init?(_ raw: String?) {
        let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard
            let match = Self.allCases.first(where: {
                keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }
}

/// Typed `text-anchor` keyword for `<text>` inside HTML `clip-path: url(#...)`.
private enum SVGClipTextAnchor: String, CaseIterable {
    case start
    case middle
    case end

    init?(_ raw: String?) {
        let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard
            let match = Self.allCases.first(where: {
                keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }
}

/// Typed `font-weight` keywords for `<text>` inside HTML `clip-path: url(#...)`.
private enum SVGClipFontWeightKeyword: String, CaseIterable {
    case normal
    case bold
    case bolder
    case lighter

    init?(_ raw: String) {
        guard
            let match = Self.allCases.first(where: {
                raw.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }

    func resolved(inherited: Double) -> Double {
        switch self {
        case .normal: return CSSFontWeight.normal
        case .bold: return 700
        case .bolder:
            if inherited < 350 { return 400 }
            if inherited < 550 { return 700 }
            return max(900, inherited)
        case .lighter:
            if inherited < 550 { return min(100, inherited) }
            if inherited < 750 { return 400 }
            return 700
        }
    }
}

/// Typed `font-size` keywords for `<text>` inside HTML `clip-path: url(#...)`.
private enum SVGClipFontSizeKeyword: String, CaseIterable {
    case xxSmall = "xx-small"
    case xSmall = "x-small"
    case small
    case medium
    case large
    case xLarge = "x-large"
    case xxLarge = "xx-large"
    case xxxLarge = "xxx-large"
    case smaller
    case larger

    init?(_ raw: String) {
        guard
            let match = Self.allCases.first(where: {
                raw.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }

    func resolved(inherited: Double) -> Double {
        switch self {
        case .xxSmall: return 9.6
        case .xSmall: return 12
        case .small: return 13.333333333333334
        case .medium: return 16
        case .large: return 19.2
        case .xLarge: return 24
        case .xxLarge: return 32
        case .xxxLarge: return 48
        case .smaller: return inherited / 1.2
        case .larger: return inherited * 1.2
        }
    }
}

/// Inherited presentation state inside an SVG `<clipPath>` subtree.
private struct SVGClipStyle {
    var fontFamily = "Times"
    var fontSize = 16.0
    var fontWeight = CSSFontWeight.normal
    var fontStyle: CSSFontStyle = .normal
    var textAnchor: SVGClipTextAnchor = .start
    var clipRule: SVGClipRule = .nonzero
    var visible = true
}

/// Element category inside an SVG `<clipPath>` subtree.
private enum SVGClipChildTag {
    case group
    case switchContainer
    case use
    case text
    case shape

    init(_ rawTag: String) {
        if rawTag.caseInsensitiveCompare("g") == .orderedSame {
            self = .group
        } else if rawTag.caseInsensitiveCompare("switch") == .orderedSame {
            self = .switchContainer
        } else if rawTag.caseInsensitiveCompare("use") == .orderedSame {
            self = .use
        } else if rawTag.caseInsensitiveCompare("text") == .orderedSame {
            self = .text
        } else {
            self = .shape
        }
    }
}

extension CGAffineTransform {
    fileprivate var isFinite: Bool {
        a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite
    }
}

/// Resolves a same-document `#id` fragment URL to an element matching `tag`
/// (case-insensitively when `tag` is non-nil). Preserves fragment case sensitivity.
func svgFragmentElement(_ reference: String, tag: String?, from node: Node) -> Node? {
    guard reference.first == "#" else { return nil }
    let rawID = String(reference.dropFirst())
    guard !rawID.isEmpty else { return nil }
    let scope = node.root(composed: false)
    func lookup(_ id: String) -> Node? {
        scope.elementByID(.unicode(id)) ?? (scope.isElement && scope["id"] == id ? scope : nil)
    }
    guard
        let found = lookup(rawID)
            ?? rawID.removingPercentEncoding.flatMap({ $0 == rawID ? nil : lookup($0) })
    else { return nil }
    if let tag, found.tag.lowercased() != tag { return nil }
    return found
}

/// Case-insensitive attribute lookup for SVG elements parsed by either HTML or XML parsers.
func svgAttribute(_ element: Node, _ name: String) -> String? {
    if let exact = element[name] { return exact }
    return element[name.lowercased()]
}
