import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Platform

/// What a list item's `::marker` box shows, in the order of CSS Lists 3 §3.2.
enum MarkerContent: Equatable {
    case text([GeneratedContent.Item])
    case shape(MarkerShape)
    /// The size of the `list-style-image`.
    case image(CGSize)
}

/// The counter styles that are drawn instead of written (CSS Counter Styles 3 §6.3).
enum MarkerShape: String {
    case disc, circle, square
    case disclosureOpen = "disclosure-open"
    case disclosureClosed = "disclosure-closed"
}

extension Box {
    /// CSS Display 3 §2.3. A list item lays out its contents like its other `display` keywords, which
    /// default to a block. Only its marker is different.
    static func usedDisplay(_ value: String?) -> (display: String, isListItem: Bool) {
        guard let value else { return ("inline", false) }
        guard value.utf8.count >= 9, value.asciiLowercased.contains("list-item") else {
            return (value, false)
        }
        let keywords = splitWhitespace(value.asciiLowercased)
        let isRoot = keywords.contains("flow-root")
        if keywords.contains("inline") { return (isRoot ? "inline-block" : "inline", true) }
        return (isRoot ? "flow-root" : "block", true)
    }

    /// A shape is drawn in place of a character, so it gives its line the height of text.
    var isShapeMarker: Bool {
        if case .shape = markerContent { return true }
        return false
    }

    var markerBox: Box? { styleChildren.first.flatMap { $0.markerContent == nil ? nil : $0 } }

    /// An inline list item has no block edge for a marker to be outside of.
    fileprivate var hasOutsideMarker: Bool {
        displayKind != .inline && listStylePositionKind != .inside
    }

    /// The first baseline of a line or block below this box's content edge, for a marker outside it.
    /// Floats are not part of the first line.
    fileprivate var firstContentBaseline: Double? {
        var result = lineBaselines?.first
        func visit(_ children: [Box]) -> Bool {
            for child in children
            where !child.outOfFlow && !child.floatSideKind.isFloating {
                if child.isInlineContainer {
                    // An inline around blocks leaves them in this box's coordinates.
                    if visit(child.children) { return true }
                } else if !(child.displayKind == .inline || child.displayKind.isInlinePrefixed),
                    child.node.tag != "#text",
                    let baseline = child.leadingBaseline
                {
                    let y = child.frame.minY + baseline
                    result = min(result ?? y, y)
                    return true
                }
            }
            return false
        }
        _ = visit(children)
        return result
    }

    private var leadingBaseline: Double? {
        let display = displayKind
        guard display == .block || display == .flowRoot else { return firstBaseline }
        return firstContentBaseline.map { border.top + padding.top + flowOffsetY + $0 } ?? firstBaseline
    }

    func paintMarker(_ shape: MarkerShape, in bounds: CGRect, commands: inout [DrawCommand]) {
        guard !bounds.isEmpty else { return }
        switch shape {
        case .disc:
            commands.append(.fill(bounds, color, radius: bounds.width / 2))
        case .square:
            commands.append(.fill(bounds, color, radius: 0))
        case .circle:
            // The line is centered on the edge of the disc.
            let rect = bounds.insetBy(dx: -0.5, dy: -0.5)
            commands.append(.stroke(rect, color, width: 1, radius: rect.width / 2))
        case .disclosureOpen, .disclosureClosed:
            if let image = disclosureTriangle(shape, side: bounds.width) {
                commands.append(.image(image, bounds))
            }
        }
    }

    private func disclosureTriangle(_ shape: MarkerShape, side: Double) -> CGImage? {
        let pixels = (side * scale).rounded(.up)
        guard pixels >= 1, pixels <= Double(DecodedImage.maximumTextureDimension) else { return nil }
        let pixelCount = Int(pixels)
        let isRTL = directionKind.isRTL
        if let markerImage,
            markerImage.color == color,
            markerImage.shape == shape,
            markerImage.pixels == pixelCount,
            markerImage.isRTL == isRTL
        {
            return markerImage.image
        }
        guard
            let context = CGContext(
                data: nil,
                width: pixelCount,
                height: pixelCount,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        // Points of a unit square from its bottom left.
        let points: [CGPoint]
        if shape == .disclosureOpen {
            points = [CGPoint(x: 0, y: 0.93), CGPoint(x: 1, y: 0.93), CGPoint(x: 0.5, y: 0.07)]
        } else if isRTL {
            points = [CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0.14, y: 0.5)]
        } else {
            points = [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 0.86, y: 0.5)]
        }
        context.scaleBy(x: pixels, y: pixels)
        context.addLines(between: points)
        context.closePath()
        context.setFillColor(color.cgColor)
        context.fillPath()
        guard let image = context.makeImage() else { return nil }
        markerImage = (image, color, shape, pixelCount, isRTL)
        return image
    }
}

extension Engine {
    /// The cascaded style of `::marker`. Only text properties apply to it (CSS Pseudo-Elements 4 §4.1).
    func markerStyle(for source: Node, parent item: Box) -> ComputedStyle {
        let inherited = styleInheritedByMarker(from: item.unanimatedStyle)
        var style = inherited
        // A generated item inherits from its own box, but selectors match
        // the originating element using the full pseudo-element chain.
        let rules: StyleSheet.MatchedRules
        if let pseudo = item.pseudoElement, pseudo == "before" || pseudo == "after",
            let origin = item.node.parent
        {
            rules = sheet.match(origin, pseudoElement: pseudo + "::marker")
        } else {
            rules = sheet.match(source, pseudoElement: "marker")
        }
        if !rules.isEmpty {
            style = sheet.style(
                for: rules,
                inheriting: inherited,
                containers: item.childContainers,
                rootFontSize: item.rootFontSize
            )
        }
        var result: ComputedStyle = [:]
        if !rules.isEmpty { result["content"] = style["content"] }
        result["direction"] = style["direction"]
        // A decoration of the list item belongs to its lines, not to its marker.
        for property in Self.textInheritedProperties {
            result[property] = style[property]
        }
        // Only apply `::-webkit-details-marker` to a disclosure `<summary>` element.
        if source.tag == "summary", source.namespace == .html,
            source.parent?.isHTMLDetails == true,
            source.parent?.disclosureSummary === source
        {
            let webkitRules = sheet.match(source, pseudoElement: "-webkit-details-marker")
            if !webkitRules.isEmpty {
                let webkitStyle = sheet.style(
                    for: webkitRules,
                    inheriting: style,
                    containers: item.childContainers,
                    rootFontSize: item.rootFontSize
                )
                if webkitStyle.displayKind.isNone {
                    result["content"] = "none"
                } else if let content = webkitStyle["content"], content != "normal" {
                    result["content"] = content
                }
                if let direction = webkitStyle["direction"] { result["direction"] = direction }
                for property in Self.textInheritedProperties {
                    if let value = webkitStyle[property] { result[property] = value }
                }
            }
        }
        return result
    }

    private func markerContent(_ style: ComputedStyle, of item: Box) -> MarkerContent? {
        let content = style["content"]?.asciiLowercased ?? "normal"
        if content == "none" { return nil }
        if content != "normal", let items = generatedContent(style["content"], on: item.node) {
            return items.allSatisfy { $0 == .text("") } ? nil : .text(items)
        }
        let rawImage = item["list-style-image"].trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawImage.isEmpty, rawImage.caseInsensitiveCompare("none") != .orderedSame {
            // CSS Lists 3 §3.3: an image without a size of its own fills a square of 1em. One that
            // can't be shown leaves the type.
            let square = CGSize(width: item.fontSize, height: item.fontSize)
            if let size = resolveListMarkerImageSize(
                rawImage,
                item: item,
                square: square,
                stack: NativeStackLimit()
            ), size.width > 0, size.height > 0 {
                return .image(size)
            }
        }
        func markerItems(
            counter: GeneratedContent.Item,
            prefix: String,
            suffix: String
        ) -> [GeneratedContent.Item] {
            // The affixes surround the counter in the direction of the marker, which is isolated.
            // Inside the item, the line places boxes from left to right.
            var items: [GeneratedContent.Item] = []
            if item.hasOutsideMarker && style.directionKind.isRTL {
                if !suffix.isEmpty { items.append(.text(String(suffix.reversed()))) }
                items.append(counter)
                if !prefix.isEmpty { items.append(.text(String(prefix.reversed()))) }
            } else {
                if !prefix.isEmpty { items.append(.text(prefix)) }
                items.append(counter)
                if !suffix.isEmpty { items.append(.text(suffix)) }
            }
            return items
        }

        switch ListStyleType(item["list-style-type"]) {
        case .none: return nil
        case .string(let string): return string.isEmpty ? nil : .text([.text(string)])
        case .counter(let name):
            if sheet.counterStyles[name] == nil, let shape = MarkerShape(rawValue: name) {
                return .shape(shape)
            }
            let counter = GeneratedContent.Item.counter(
                name: "list-item",
                separator: nil,
                style: .named(name)
            )
            let (prefix, suffix) = CounterStyle.affixes(for: name, custom: sheet.counterStyles)
            return .text(markerItems(counter: counter, prefix: prefix, suffix: suffix))
        case .symbols(let symbols):
            let counter = GeneratedContent.Item.counter(
                name: "list-item",
                separator: nil,
                style: .symbols(symbols)
            )
            let counterStyle = symbols.counterStyle
            return .text(
                markerItems(counter: counter, prefix: counterStyle.prefix, suffix: counterStyle.suffix)
            )
        }
    }

    /// Resolves CSS Images 4 `cross-fade()`, `image()`, `image-set()`, `url()`, and gradients
    /// for `list-style-image`. Returns `nil` when all candidates fail so the caller falls back
    /// to `list-style-type`.
    private func resolveListMarkerImageSize(
        _ raw: String,
        item: Box,
        square: CGSize,
        stack: NativeStackLimit
    ) -> CGSize? {
        resolveListMarkerImage(raw, item: item, square: square, stack: stack)?.size
    }

    private func resolveListMarkerImage(
        _ raw: String,
        item: Box,
        square: CGSize,
        stack: NativeStackLimit
    ) -> (size: CGSize, hasIntrinsicSize: Bool)? {
        guard stack.hasSpace else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("none") != .orderedSame else {
            return nil
        }

        if let crossFade = CSSCrossFade.parse(trimmed) {
            let weights = crossFade.normalizedWeights()
            var hasAny = false
            var allIntrinsic = true
            var weightedWidth = 0.0
            var weightedHeight = 0.0
            var totalWeight = 0.0
            for (entry, weight) in zip(crossFade.items, weights) where weight > 0 {
                let resolved: (size: CGSize, hasIntrinsicSize: Bool)?
                if entry.isColor {
                    resolved =
                        parseColor(entry.value, currentColor: item.color) != nil
                        ? (square, false) : nil
                } else {
                    resolved = resolveListMarkerImage(
                        entry.value,
                        item: item,
                        square: square,
                        stack: stack
                    )
                }
                guard let resolved else { continue }
                hasAny = true
                if resolved.hasIntrinsicSize {
                    weightedWidth += Double(resolved.size.width) * weight
                    weightedHeight += Double(resolved.size.height) * weight
                    totalWeight += weight
                } else {
                    allIntrinsic = false
                }
            }
            guard hasAny else { return nil }
            if allIntrinsic, totalWeight > 0 {
                return (
                    CGSize(width: weightedWidth / totalWeight, height: weightedHeight / totalWeight),
                    true
                )
            }
            return (square, false)
        }

        if let imageFunction = CSSImageFunction.parse(trimmed) {
            let resolved = resolveCSSImageFunction(imageFunction, box: item, images: images)
            if let decoded = resolved.image {
                return (decoded.tileSize(in: square), decoded.hasIntrinsicDimensions)
            }
            if resolved.color != nil {
                return (square, false)
            }
            return nil
        }

        if let resolved = resolveImageLayer(trimmed, box: item, images: images, scale: scale) {
            switch resolved {
            case .image(let decoded):
                return (decoded.tileSize(in: square), decoded.hasIntrinsicDimensions)
            case .gradient:
                return (square, false)
            case .empty:
                return nil
            }
        }

        if GradientFunctionKind(layer: trimmed) != nil {
            return (square, false)
        }
        return nil
    }

    func buildMarker(for item: Box) -> Box? {
        let cascaded = markerStyle(for: item.node, parent: item)
        let style = resolvedFontSize(in: cascaded, parent: item)
        guard let content = markerContent(style, of: item) else { return nil }
        let generated = Node(tag: "#generated")
        generated.parent = item.node
        let isOutside = item.hasOutsideMarker
        var used = style
        used["display"] = isOutside ? "block" : "inline"
        if case .text = content {} else if !isOutside { used["display"] = "inline-block" }
        let marker = Box(
            node: generated,
            style: used,
            parent: item,
            engine: self,
            isGenerated: true,
            pseudoElement: "marker"
        )
        marker.cascadedStyle = style
        marker.hasViewportTypography = hasViewportTypography(cascaded)
        marker.markerContent = content
        marker.isMarkerPart = true
        marker.isOutsideMarker = isOutside
        if case .text(let items) = content { addText(items, to: marker) }
        marker.sizeMarker(item: item)
        return marker
    }

    func markerMatches(_ item: Box) -> Bool {
        let style = resolvedFontSize(in: markerStyle(for: item.node, parent: item), parent: item)
        return markerContent(style, of: item) == item.markerBox?.markerContent
    }

    /// Lays out the marker beside the border edge of its list item and on the first baseline of the
    /// contents, and returns the height of the contents together with the marker.
    func placeOutsideMarker(
        _ marker: Box,
        of item: Box,
        width: Double,
        height: Double,
        beside floats: FloatContext,
        before count: Int
    ) -> Double {
        prepare(marker, width: width)
        var ascent = marker.fontMetrics.baseline(lineHeight: marker.lineHeight)
        var lineHeight = marker.lineHeight
        if case .text = marker.markerContent {
            let content = intrinsicContentWidth(
                of: marker,
                width: width,
                percentagesAreAuto: false,
                maxContent: true
            )
            layout(marker, width: width, forcedWidth: content)
            ascent = marker.firstBaseline ?? ascent
            lineHeight = marker.frame.height
        } else {
            layout(marker, width: width)
        }
        // A shape or an image stands on the baseline, but only an image adds its own height to the line.
        let outerHeight = marker.frame.height + marker.margin.vertical
        if case .image = marker.markerContent {
            let extra = max(0, outerHeight - ascent)
            ascent += extra
            lineHeight += extra
        }
        var above = 0.0
        if case .text = marker.markerContent {} else { above = ascent - outerHeight }
        let baseline = item.firstContentBaseline
        // A marker with a taller ascent than the first line moves the contents down.
        let top = (baseline ?? ascent) - ascent
        item.flowOffsetY = max(0, -top)
        // Floats from before the list item move its first line and the marker beside it.
        let span = floats.span(at: max(0, top), lineHeight: lineHeight, before: count)
        let x =
            item.directionKind.isRTL
            ? span.right + item.padding.right + item.border.right + marker.margin.left
            : span.left - item.padding.left - item.border.left - marker.margin.right - marker.frame.width
        marker.frame.origin = CGPoint(x: x, y: top + above + marker.margin.top)
        return baseline == nil ? max(height, lineHeight) : height + item.flowOffsetY
    }
}

extension Box {
    /// CSS Lists 3 leaves the size of a shape and the space beside a marker to the browser. These follow
    /// Chromium's `ListMarker`, which derives them from the font's ascent and size.
    fileprivate func sizeMarker(item: Box) {
        let size: CGSize
        var gap: Double
        var top = 0.0
        var bottom = 0.0
        switch markerContent {
        case .shape(.disc), .shape(.circle), .shape(.square):
            let ascent = Int(fontMetrics.ascent.rounded())
            let side = (ascent * 2 / 3 + 1) / 2
            top = Double(3 * (ascent - ascent * 2 / 3) / 2)
            bottom = Double(ascent - side) - top
            size = CGSize(width: side, height: side)
            gap = isOutsideMarker ? Double(ascent * 2 / 3 + 7 - side) : fontSize + 1
        case .shape:
            size = CGSize(width: fontSize * 0.66, height: fontSize * 0.66)
            gap = isOutsideMarker ? 8 : fontSize * 0.4
        case .image(let natural):
            size = natural
            gap = 7
            // The image paints like a background of the marker.
            style["background-image"] = item["list-style-image"]
            style["background-size"] = "100% 100%"
            style["background-repeat"] = "no-repeat"
            if let orientation = item.style["image-orientation"] {
                style["image-orientation"] = orientation
            }
            if let rendering = item.style["image-rendering"] {
                style["image-rendering"] = rendering
            }
        case .text, nil: return
        }
        style["width"] = "\(size.width)px"
        style["height"] = "\(size.height)px"
        style["margin-top"] = "\(top)px"
        style["margin-bottom"] = "\(bottom)px"
        style[isOutsideMarker && item.directionKind.isRTL ? "margin-left" : "margin-right"] = "\(gap)px"
    }
}
