import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Platform

/// Paints the elements of an SVG fragment into a bitmap. The software and Metal renderers
/// both show the bitmap.
struct SVGRenderer {
    /// What one bitmap shares between all its elements.
    final class Resources {
        let currentColor: Color
        /// Whether an image that arrives later can change the bitmap.
        var hasImages = false
        fileprivate var servers: [ObjectIdentifier: SVGPaintServer?] = [:]
        /// The patterns whose contents are being painted.
        fileprivate var patterns: [Node] = []
        /// The markers whose contents are being painted, preventing reference cycles.
        fileprivate var markers: [Node] = []
        /// The masks whose contents are being rasterized, preventing reference cycles.
        fileprivate var masks: Set<ObjectIdentifier> = []
        /// The `<clipPath>` elements currently being collected, preventing reference cycles.
        fileprivate var clips: Set<ObjectIdentifier> = []
        /// The `<filter>` elements currently being evaluated, preventing reference cycles.
        fileprivate var filters: Set<ObjectIdentifier> = []
        /// The `<foreignObject>` elements currently being rendered, preventing reference cycles.
        fileprivate var foreignObjects: Set<ObjectIdentifier> = []
        /// Paints a `<foreignObject>` HTML subtree into the SVG bitmap context.
        fileprivate let foreignObjectPainter:
            ((Node, ComputedStyle, CGRect, Bool, CGContext, Resources) -> Void)?
        /// The resolved fill and stroke brushes of the element currently painting a marker.
        fileprivate var contextPaint: (fill: SVGBrush, stroke: SVGBrush)?
        /// Declarative SMIL animation overrides resolved at `animationTime`.
        fileprivate let animations: SVGAnimationState

        init(
            currentColor: Color,
            animations: SVGAnimationState = .empty,
            foreignObjectPainter: ((Node, ComputedStyle, CGRect, Bool, CGContext, Resources) -> Void)? = nil
        ) {
            self.currentColor = currentColor
            self.animations = animations
            self.foreignObjectPainter = foreignObjectPainter
        }
    }

    let context: CGContext
    let resources: Resources
    /// Maps CSS pixels to bitmap pixels.
    private let host: CGAffineTransform
    private(set) var fragment: SVGBounds
    /// The size of 100%.
    private(set) var viewport: CGSize
    private let stack = NativeStackLimit()

    private final class WeakBox {
        weak var value: Box?
        init(_ value: Box) { self.value = value }
    }

    private final class OverflowOriginCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [ObjectIdentifier: (box: WeakBox, origin: CGPoint)] = [:]

        func set(_ origin: CGPoint, for box: Box) {
            let key = ObjectIdentifier(box)
            lock.lock()
            defer { lock.unlock() }
            if origin == .zero {
                entries.removeValue(forKey: key)
                return
            }
            if entries.count > 64 {
                entries = entries.filter { $0.value.box.value != nil }
            }
            entries[key] = (WeakBox(box), origin)
        }

        func get(for box: Box) -> CGPoint {
            let key = ObjectIdentifier(box)
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key], entry.box.value === box else { return .zero }
            return entry.origin
        }
    }

    private static let overflowOrigins = OverflowOriginCache()

    static func overflowVisibility(of node: Node, style: ComputedStyle) -> (x: Bool, y: Bool) {
        let fallback = OverflowMode(node["overflow"] ?? "hidden", default: .hidden)
        let x = style["overflow-x"].map { OverflowMode($0, default: fallback) } ?? fallback
        let y = style["overflow-y"].map { OverflowMode($0, default: fallback) } ?? fallback
        return (x == .visible || x == .auto, y == .visible || y == .auto)
    }

    static func overflowOrigin(for box: Box) -> CGPoint {
        overflowOrigins.get(for: box)
    }

    fileprivate static func recordOverflowOrigin(_ origin: CGPoint, for box: Box) {
        overflowOrigins.set(origin, for: box)
    }

    private static func expandedAxis(
        viewportExtent: Double,
        paintedMin: Double,
        paintedMax: Double,
        scale: Double
    ) -> (originPx: Int, pixelExtent: Int) {
        let maxDim = Double(DecodedImage.maximumTextureDimension)
        let viewportPx = (viewportExtent * scale).rounded(.up)
        let rawMin = min(0, paintedMin)
        let rawMax = max(viewportExtent, paintedMax)
        guard rawMin.isFinite, rawMax.isFinite else {
            return (0, max(1, Int(min(viewportPx, maxDim))))
        }
        var minPx = (rawMin * scale).rounded(.down)
        var maxPx = (rawMax * scale).rounded(.up)
        if maxPx - minPx > maxDim {
            let clampedViewport = min(viewportPx, maxDim)
            let budget = max(0, maxDim - clampedViewport)
            let wantNeg = -minPx
            let wantPos = max(0, maxPx - clampedViewport)
            let neg = min(wantNeg, max((budget / 2).rounded(.down), budget - wantPos))
            let pos = min(wantPos, budget - neg)
            minPx = -neg.rounded(.down)
            maxPx = clampedViewport + pos.rounded(.down)
        }
        return (Int(minPx), max(1, Int(maxPx - minPx)))
    }

    static func rasterize(
        _ fragment: SVGBounds,
        scale: Double,
        currentColor: Color,
        contentSize: CGSize? = nil,
        stretches: Bool = false,
        appliesRootOpacity: Bool = false,
        allowsOverflow: Bool = false,
        animationTime: Double = 0,
        foreignObjectPainter: ((Node, ComputedStyle, CGRect, Bool, CGContext, Resources) -> Void)? = nil
    ) -> (bitmap: CGImage, hasImages: Bool, originOffset: CGPoint)? {
        let node = fragment.root
        let size = fragment.rootSize
        guard node.tag == "svg", scale > 0, scale.isFinite, size.width > 0, size.height > 0 else {
            return nil
        }
        let animations = SVGAnimationState(fragment: fragment, time: animationTime)
        var style = fragment.rootStyle
        if !appliesRootOpacity { style["opacity"] = nil }
        let rootTransform = animations.apply(
            to: node,
            style: &style,
            currentColor: currentColor
        )
        let viewBoxRaw = style["viewBox"] ?? node["viewBox"]
        if SVGViewBox.disablesRendering(viewBoxRaw) {
            guard let context = makeContext(size, scaleX: scale, scaleY: scale) else { return nil }
            return context.makeImage().map { ($0, false, .zero) }
        }
        // Without a viewBox a standalone image is scaled from its declared dimensions.
        let content = contentSize ?? size
        let declared = SVGViewBox(viewBoxRaw)
        let viewBox = declared ?? SVGViewBox(x: 0, y: 0, width: content.width, height: content.height)
        guard viewBox.width > 0, viewBox.height > 0 else { return nil }
        let viewportTransform = SVGImage.viewportTransform(
            viewBox,
            to: size,
            preserveAspectRatio: declared == nil && stretches
                ? "none"
                : (style["preserveAspectRatio"] ?? node["preserveAspectRatio"])
        )

        var originOffset = CGPoint.zero
        let context: CGContext?
        let overflow =
            allowsOverflow
            ? Self.overflowVisibility(of: node, style: style)
            : (x: false, y: false)
        if overflow.x || overflow.y,
            let painted = fragment.paintedBounds(in: viewportTransform, viewport: viewBox.size)
        {
            let xAxis =
                overflow.x
                ? expandedAxis(
                    viewportExtent: size.width,
                    paintedMin: painted.minX,
                    paintedMax: painted.maxX,
                    scale: scale
                )
                : (
                    originPx: 0,
                    pixelExtent: max(
                        1,
                        Int(
                            min(
                                (size.width * scale).rounded(.up),
                                Double(DecodedImage.maximumTextureDimension)
                            )
                        )
                    )
                )
            let yAxis =
                overflow.y
                ? expandedAxis(
                    viewportExtent: size.height,
                    paintedMin: painted.minY,
                    paintedMax: painted.maxY,
                    scale: scale
                )
                : (
                    originPx: 0,
                    pixelExtent: max(
                        1,
                        Int(
                            min(
                                (size.height * scale).rounded(.up),
                                Double(DecodedImage.maximumTextureDimension)
                            )
                        )
                    )
                )
            originOffset = CGPoint(x: Double(xAxis.originPx) / scale, y: Double(yAxis.originPx) / scale)
            context = makeContext(
                pixelWidth: xAxis.pixelExtent,
                pixelHeight: yAxis.pixelExtent,
                scaleX: scale,
                scaleY: scale
            )
        } else {
            context = makeContext(size, scaleX: scale, scaleY: scale)
        }
        guard let context else { return nil }
        if originOffset != .zero {
            context.translateBy(x: -originOffset.x, y: -originOffset.y)
        }
        let resources = Resources(
            currentColor: currentColor,
            animations: animations,
            foreignObjectPainter: foreignObjectPainter
        )
        let host = context.ctm
        context.concatenate(viewportTransform)
        let renderer = SVGRenderer(
            context: context,
            resources: resources,
            host: host,
            fragment: fragment,
            viewport: viewBox.size
        )
        renderer.render(node, style: style, preAppliedTransform: rootTransform)
        return context.makeImage().map { ($0, resources.hasImages, originOffset) }
    }

    /// Rasterizes an inline SVG `<mask>` element into a mask bitmap whose alpha
    /// channel carries luminance * alpha (or raw alpha for `mask-type: alpha` /
    /// `mask-mode: alpha`).
    static func rasterizeMask(
        _ maskElement: Node,
        box: Box,
        area: CGRect,
        clip: CGRect,
        engine: Engine,
        scale: Double,
        usesAlphaMode: Bool? = nil
    ) -> (bitmap: CGImage, rect: CGRect)? {
        guard maskElement.tag.lowercased() == "mask", area.width > 0, area.height > 0 else { return nil }
        let maskUnits = (svgAttribute(maskElement, "maskUnits") ?? "objectBoundingBox").lowercased()
        let isUnitsObjectBBox = maskUnits == "objectboundingbox"
        let unitsLengths = SVGLengthContext(
            viewport: isUnitsObjectBBox ? CGSize(width: 1, height: 1) : area.size,
            lengths: box.lengths
        )
        let rx = unitsLengths.value(maskElement["x"] ?? "-10%", .horizontal) ?? -0.1
        let ry = unitsLengths.value(maskElement["y"] ?? "-10%", .vertical) ?? -0.1
        let rw = unitsLengths.value(maskElement["width"] ?? "120%", .horizontal) ?? 1.2
        let rh = unitsLengths.value(maskElement["height"] ?? "120%", .vertical) ?? 1.2
        let maskRegion =
            isUnitsObjectBBox
            ? CGRect(
                x: area.minX + rx * area.width,
                y: area.minY + ry * area.height,
                width: rw * area.width,
                height: rh * area.height
            )
            : CGRect(x: area.minX + rx, y: area.minY + ry, width: rw, height: rh)
        let targetRect = maskRegion.intersection(clip)
        guard !targetRect.isNull, targetRect.width > 0, targetRect.height > 0,
            let context = makeContext(targetRect.size, scaleX: scale, scaleY: scale)
        else { return nil }

        let contentUnits = (svgAttribute(maskElement, "maskContentUnits") ?? "userSpaceOnUse").lowercased()
        let isContentObjectBBox = contentUnits == "objectboundingbox"
        let contentViewport = isContentObjectBBox ? CGSize(width: 1, height: 1) : area.size
        context.translateBy(x: area.minX - targetRect.minX, y: area.minY - targetRect.minY)
        if isContentObjectBBox {
            context.scaleBy(x: area.width, y: area.height)
        }

        let maskStyle = engine.sheet.style(for: maskElement, inheriting: box.style)
        let fragment = SVGBounds(
            maskElement,
            style: maskStyle,
            size: targetRect.size,
            contentSize: contentViewport,
            container: area.size,
            sheet: engine.sheet,
            fonts: engine.fonts,
            viewport: engine.viewport,
            rootFontSize: box.rootFontSize,
            image: { engine.images[$0] }
        )
        let resources = Resources(currentColor: box.textFill)
        resources.masks.insert(ObjectIdentifier(maskElement))
        let renderer = SVGRenderer(
            context: context,
            resources: resources,
            host: context.ctm,
            fragment: fragment,
            viewport: contentViewport
        )
        renderer.drawChildren(of: maskElement, style: maskStyle)

        let maskType = (maskStyle["mask-type"] ?? svgAttribute(maskElement, "mask-type") ?? "luminance")
            .lowercased()
        let usesAlpha = usesAlphaMode ?? (maskType == "alpha")
        if !usesAlpha {
            convertLuminanceToAlpha(in: context)
        }
        return context.makeImage().map { ($0, targetRect) }
    }

    private static func convertLuminanceToAlpha(in context: CGContext) {
        guard let data = context.data else { return }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        var rowOffset = 0
        for _ in 0..<context.height {
            var offset = rowOffset
            for _ in 0..<context.width {
                let a = bytes[offset + 3]
                if a == 0 {
                    bytes[offset] = 0
                    bytes[offset + 1] = 0
                    bytes[offset + 2] = 0
                } else {
                    let alpha = Double(a)
                    let r = linearize(Double(bytes[offset]) / alpha)
                    let g = linearize(Double(bytes[offset + 1]) / alpha)
                    let b = linearize(Double(bytes[offset + 2]) / alpha)
                    let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let masked = UInt8(min(255, max(0, (luminance * alpha).rounded())))
                    bytes[offset] = masked
                    bytes[offset + 1] = masked
                    bytes[offset + 2] = masked
                    bytes[offset + 3] = masked
                }
                offset += 4
            }
            rowOffset += context.bytesPerRow
        }
    }

    /// SVG 2 §8.4. The initial coordinate system uses CSS pixels. Only
    /// the bitmap allocation rounds up, never the viewport for viewBox.
    private static func makeContext(_ size: CGSize, scaleX: Double, scaleY: Double) -> CGContext? {
        guard let width = Int(exactly: (size.width * scaleX).rounded(.up)), width > 0,
            let height = Int(exactly: (size.height * scaleY).rounded(.up)), height > 0
        else { return nil }
        return makeContext(pixelWidth: width, pixelHeight: height, scaleX: scaleX, scaleY: scaleY)
    }

    private static func makeContext(
        pixelWidth width: Int,
        pixelHeight height: Int,
        scaleX: Double,
        scaleY: Double
    ) -> CGContext? {
        guard width > 0, height > 0,
            width <= Int.max / 4 / height,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scaleX, y: -scaleY)
        return context
    }

    // MARK: Structure

    private func render(
        _ node: Node,
        style: ComputedStyle,
        preAppliedTransform: SVGAnimationState.TransformOverride? = nil
    ) {
        guard stack.hasSpace, node.passesSVGConditions else { return }
        var effectiveStyle = style
        let animatedTransform: SVGAnimationState.TransformOverride
        if let preAppliedTransform {
            animatedTransform = preAppliedTransform
        } else {
            animatedTransform = resources.animations.apply(
                to: node,
                style: &effectiveStyle,
                currentColor: resources.currentColor
            )
        }
        guard !effectiveStyle.displayKind.isNone else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let baseTransform = fragment.elementTransform(of: node, style: effectiveStyle, viewport: viewport)
        let transform = animatedTransform.resolve(against: baseTransform)
        if !transform.isIdentity { context.concatenate(transform) }
        let filterValue = effectiveStyle["filter"] ?? svgAttribute(node, "filter")
        let clipValue = effectiveStyle["clip-path"] ?? svgAttribute(node, "clip-path")
        let maskValue = effectiveStyle["mask-image"] ?? effectiveStyle["mask"] ?? svgAttribute(node, "mask")
        let blendMode = Self.cgBlendMode(from: effectiveStyle["mix-blend-mode"])
        let isolated = effectiveStyle.isolationKind == .isolate
        // SVG 2 / Filter Effects / CSS Masking order:
        // element -> filter -> clip-path -> mask -> opacity + mix-blend-mode.
        composite(svgOpacity(effectiveStyle["opacity"]), blendMode: blendMode, isolated: isolated) {
            applySVGMask(maskValue, on: node, style: effectiveStyle) {
                applySVGClipPath(clipValue, on: node, style: effectiveStyle) {
                    if let filterValue, !filterValue.isEmpty, filterValue.lowercased() != "none" {
                        drawFiltered(node, style: effectiveStyle, filterValue: filterValue)
                    } else {
                        drawContents(of: node, style: effectiveStyle)
                    }
                }
            }
        }
    }

    static func cgBlendMode(from raw: String?) -> CGBlendMode {
        guard let raw, !raw.isEmpty else { return .normal }
        switch MixBlendMode(raw) {
        case .normal, .plusDarker: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        case .overlay: return .overlay
        case .darken: return .darken
        case .lighten: return .lighten
        case .colorDodge: return .colorDodge
        case .colorBurn: return .colorBurn
        case .hardLight: return .hardLight
        case .softLight: return .softLight
        case .difference: return .difference
        case .exclusion: return .exclusion
        case .hue: return .hue
        case .saturation: return .saturation
        case .color: return .color
        case .luminosity: return .luminosity
        case .plusLighter: return .plusLighter
        }
    }

    private func applySVGClipPath(
        _ raw: String?,
        on node: Node,
        style: ComputedStyle,
        _ draw: () -> Void
    ) {
        guard let raw, !raw.isEmpty, raw.lowercased() != "none",
            let parsed = CSSClipPath(raw)
        else {
            draw()
            return
        }
        let clipResult: (path: CGPath, evenOdd: Bool)?
        switch parsed.shape {
        case .url(let reference):
            guard
                let clipElement = fragment.element(reference)
                    ?? svgFragmentElement(reference, tag: "clippath", from: node),
                clipElement.tag.lowercased() == "clippath"
            else {
                draw()
                return
            }
            let clipID = ObjectIdentifier(clipElement)
            guard resources.clips.insert(clipID).inserted else {
                draw()
                return
            }
            defer { resources.clips.remove(clipID) }
            clipResult = resolveSVGClipPath(clipElement, for: node, style: style)
        default:
            let reference =
                objectBoundingBox(of: node, style: style) ?? CGRect(origin: .zero, size: viewport)
            clipResult = basicClipShapePath(
                parsed.shape,
                reference: reference,
                lengths: fragment.lengths(style)
            )
        }
        guard let (path, evenOdd) = clipResult else {
            draw()
            return
        }
        guard !path.isEmpty else { return }
        context.saveGState()
        context.addPath(path)
        context.clip(using: evenOdd ? .evenOdd : .winding)
        draw()
        context.restoreGState()
    }

    private func resolveSVGClipPath(
        _ clipElement: Node,
        for node: Node,
        style: ComputedStyle
    ) -> (path: CGPath, evenOdd: Bool)? {
        let units = (svgAttribute(clipElement, "clipPathUnits") ?? "userSpaceOnUse").lowercased()
        let isObjectBBox = units == "objectboundingbox"
        var rootTransform = SVGImage.transform(of: clipElement)
        let lengthViewport: CGSize
        if isObjectBBox {
            guard let bbox = objectBoundingBox(of: node, style: style),
                bbox.width > 0, bbox.height > 0
            else { return (CGMutablePath(), false) }
            rootTransform = rootTransform.concatenating(
                CGAffineTransform(translationX: bbox.minX, y: bbox.minY)
                    .scaledBy(x: bbox.width, y: bbox.height)
            )
            lengthViewport = CGSize(width: 1, height: 1)
        } else {
            lengthViewport = viewport
        }
        let baseLengths = SVGLengthContext(viewport: lengthViewport, lengths: fragment.lengths(style))
        let combined = CGMutablePath()
        var evenOdd = false

        func isEvenOdd(_ element: Node) -> Bool {
            let clipStyle = fragment.styleOfReference(element)
            let value = clipStyle?["clip-rule"] ?? svgAttribute(element, "clip-rule")
            if let value, value.lowercased() == "evenodd" { return true }
            if let inline = element["style"], inline.lowercased().contains("clip-rule") {
                for part in inline.split(separator: ";") {
                    let pair = part.split(separator: ":", maxSplits: 1)
                    if pair.count == 2,
                        pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "clip-rule",
                        pair[1].trimmingCharacters(in: .whitespaces).lowercased() == "evenodd"
                    {
                        return true
                    }
                }
            }
            return false
        }

        func appendShape(_ element: Node, transform: CGAffineTransform) {
            let elStyle = fragment.styleOfReference(element) ?? style
            if elStyle.displayKind.isNone || !isVisible(elStyle) { return }
            if element.tag.lowercased() == "text" {
                let textLayout = SVGTextLayout(element, style: elStyle, in: fragment)
                let content = textLayout.content
                var visibleUnits = [Bool](repeating: false, count: content.units.count)
                for run in content.runs where isVisible(run.style) {
                    for index in run.range where index < visibleUnits.count {
                        visibleUnits[index] = true
                    }
                }
                let renderedGlyphs = textLayout.glyphs.filter { glyph in
                    let index = glyph.character
                    return index < visibleUnits.count && visibleUnits[index]
                        && textLayout.characters[index].isRendered
                }
                guard !renderedGlyphs.isEmpty else { return }
                let outline = textLayout.outline(of: renderedGlyphs)
                guard !outline.isEmpty else { return }
                if isEvenOdd(element) { evenOdd = true }
                combined.addPath(outline, transform: transform)
                return
            }
            guard
                let path = SVGImage.path(
                    for: element,
                    number: { attr, axis in
                        element[attr].flatMap { baseLengths.value($0, axis) }
                    }
                ), !path.isEmpty
            else { return }
            if isEvenOdd(element) { evenOdd = true }
            combined.addPath(path, transform: transform)
        }

        func collect(from element: Node, transform: CGAffineTransform) {
            for child in element.renderedSVGChildren {
                let tag = child.tag.lowercased()
                let childTransform = SVGImage.transform(of: child).concatenating(transform)
                if tag == "g" || tag == "switch" {
                    let id = ObjectIdentifier(child)
                    guard resources.clips.insert(id).inserted else { continue }
                    defer { resources.clips.remove(id) }
                    collect(from: child, transform: childTransform)
                } else if tag == "use" {
                    guard let href = child.svgReference ?? child["xlink:href"],
                        let target = fragment.element(href)
                            ?? svgFragmentElement(href, tag: nil, from: child),
                        target.passesSVGConditions
                    else { continue }
                    let id = ObjectIdentifier(target)
                    guard resources.clips.insert(id).inserted else { continue }
                    defer { resources.clips.remove(id) }
                    let dx = child["x"].flatMap { baseLengths.value($0, .horizontal) } ?? 0
                    let dy = child["y"].flatMap { baseLengths.value($0, .vertical) } ?? 0
                    let useTransform = CGAffineTransform(translationX: dx, y: dy).concatenating(
                        childTransform
                    )
                    let targetTag = target.tag.lowercased()
                    if targetTag == "g" || targetTag == "switch" {
                        collect(from: target, transform: useTransform)
                    } else {
                        appendShape(target, transform: useTransform)
                    }
                } else {
                    appendShape(child, transform: childTransform)
                }
            }
        }

        collect(from: clipElement, transform: rootTransform)
        return (combined, evenOdd)
    }

    private func basicClipShapePath(
        _ shape: CSSClipPath.Shape,
        reference: CGRect,
        lengths: CSSLength
    ) -> (path: CGPath, evenOdd: Bool)? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()
        func point(_ p: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(p.x, basis: reference.width),
                let y = lengths.resolve(p.y, basis: reference.height)
            else { return nil }
            return CGPoint(x: reference.minX + x, y: reference.minY + y)
        }
        func radius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
            switch value {
            case "closest-side": distances.min()
            case "farthest-side": distances.max()
            default: lengths.resolve(value, basis: basis).map { max(0, $0) }
            }
        }
        switch shape {
        case .box:
            return (CGPath(rect: reference, transform: nil), false)
        case .inset(let inset):
            let edges = inset.edges.enumerated().compactMap { index, edge in
                lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
            }
            guard edges.count == 4 else { return nil }
            let extentX = edges[3] + edges[1]
            let extentY = edges[0] + edges[2]
            let x = extentX > reference.width ? edges[3] * reference.width / extentX : edges[3]
            let y = extentY > reference.height ? edges[0] * reference.height / extentY : edges[0]
            let w = max(0, reference.width - extentX)
            let h = max(0, reference.height - extentY)
            let rect = CGRect(x: reference.minX + x, y: reference.minY + y, width: w, height: h)
            guard let radii = inset.radii else {
                return (CGPath(rect: rect, transform: nil), false)
            }
            let horizontal = radii.x.compactMap { lengths.resolve($0, basis: w).map { max(0, $0) } }
            let vertical = radii.y.compactMap { lengths.resolve($0, basis: h).map { max(0, $0) } }
            guard horizontal.count == 4, vertical.count == 4 else { return nil }
            let corners = zip(horizontal, vertical).map { CGSize(width: $0, height: $1) }
            let fitted = CornerRadii(
                topLeft: corners[0],
                topRight: corners[1],
                bottomRight: corners[2],
                bottomLeft: corners[3]
            ).fitted(to: rect.size)
            return (fitted.path(in: rect), false)
        case .ellipse(let ellipse):
            guard let center = point(ellipse.center) else { return nil }
            let horizontal: [Double] = [abs(center.x - reference.minX), abs(reference.maxX - center.x)]
            let vertical: [Double] = [abs(center.y - reference.minY), abs(reference.maxY - center.y)]
            let rx: Double
            let ry: Double
            if ellipse.isCircle {
                guard let r = radius(ellipse.radii[0], horizontal + vertical, basis: diagonal) else {
                    return nil
                }
                rx = r
                ry = r
            } else {
                guard let x = radius(ellipse.radii[0], horizontal, basis: reference.width),
                    let y = radius(ellipse.radii[1], vertical, basis: reference.height)
                else { return nil }
                rx = x
                ry = y
            }
            let rect = CGRect(x: center.x - rx, y: center.y - ry, width: rx * 2, height: ry * 2)
            return (CGPath(ellipseIn: rect, transform: nil), false)
        case .polygon(let points, let evenOdd):
            let vertices = points.compactMap(point)
            guard vertices.count == points.count else { return nil }
            let path = CGMutablePath()
            path.addLines(between: vertices)
            path.closeSubpath()
            return (path, evenOdd)
        case .path(let segments, let evenOdd):
            var origin = CGAffineTransform(translationX: reference.minX, y: reference.minY)
            guard let path = svgPathData(segments.text)?.copy(using: &origin) else { return nil }
            return (path, evenOdd)
        case .commands(let commands, let start, let evenOdd):
            guard
                let path = shapeCommandPath(
                    from: start,
                    commands: commands,
                    reference: reference,
                    lengths: lengths
                )
            else { return nil }
            return (path, evenOdd)
        case .url:
            return nil
        }
    }

    /// CSS Shapes 2 §3.4 `shape()` command list resolved against an SVG reference box.
    private func shapeCommandPath(
        from start: CSSClipPath.Point,
        commands: [CSSClipPath.Command],
        reference: CGRect,
        lengths: CSSLength
    ) -> CGPath? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()
        func offset(_ p: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(p.x, basis: reference.width),
                let y = lengths.resolve(p.y, basis: reference.height),
                x.isFinite, y.isFinite
            else { return nil }
            return CGPoint(x: x, y: y)
        }
        func point(_ p: CSSClipPath.Point) -> CGPoint? {
            offset(p).map { CGPoint(x: reference.minX + $0.x, y: reference.minY + $0.y) }
        }
        guard var current = point(start) else { return nil }
        let path = CGMutablePath()
        path.move(to: current)
        var subpath = current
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
        func reflected(_ p: CGPoint?) -> CGPoint {
            p.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        }

        for command in commands {
            var next = current
            var nextQuadratic: CGPoint?
            var nextCubic: CGPoint?
            switch command {
            case .move(let target):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                subpath = targetPoint
                path.move(to: targetPoint)
            case .line(let target):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                path.addLine(to: targetPoint)
            case .horizontal(let value, let isAbsolute, _):
                guard let x = lengths.resolve(value, basis: reference.width), x.isFinite else { return nil }
                next.x = (isAbsolute ? reference.minX : current.x) + x
                path.addLine(to: next)
            case .vertical(let value, let isAbsolute, _):
                guard let y = lengths.resolve(value, basis: reference.height), y.isFinite else { return nil }
                next.y = (isAbsolute ? reference.minY : current.y) + y
                path.addLine(to: next)
            case .curve(let target, let first, let second):
                guard let targetPoint = end(target), let startCtrl = control(first, end: targetPoint) else {
                    return nil
                }
                next = targetPoint
                if let second {
                    guard let lastCtrl = control(second, end: targetPoint) else { return nil }
                    path.addCurve(to: targetPoint, control1: startCtrl, control2: lastCtrl)
                    nextCubic = lastCtrl
                } else {
                    path.addQuadCurve(to: targetPoint, control: startCtrl)
                    nextQuadratic = startCtrl
                }
            case .smooth(let target, let last):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                if let last {
                    guard let lastCtrl = control(last, end: targetPoint) else { return nil }
                    path.addCurve(to: targetPoint, control1: reflected(cubic), control2: lastCtrl)
                    nextCubic = lastCtrl
                } else {
                    let middle = reflected(quadratic)
                    path.addQuadCurve(to: targetPoint, control: middle)
                    nextQuadratic = middle
                }
            case .arc(let target, let arc):
                let isUniform = arc.radii.count == 1
                guard let targetPoint = end(target),
                    let rx = lengths.resolve(arc.radii[0], basis: isUniform ? diagonal : reference.width),
                    let ry = isUniform ? rx : lengths.resolve(arc.radii[1], basis: reference.height),
                    rx.isFinite, ry.isFinite
                else { return nil }
                next = targetPoint
                addSVGArc(
                    from: current,
                    to: targetPoint,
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

    private func applySVGMask(
        _ raw: String?,
        on node: Node,
        style: ComputedStyle,
        _ draw: () -> Void
    ) {
        guard let raw, !raw.isEmpty, raw.lowercased() != "none" else {
            draw()
            return
        }
        var reference: String?
        var explicitAlpha: Bool?
        for token in splitWhitespace(raw) {
            let lower = token.lowercased()
            if lower == "alpha" {
                explicitAlpha = true
            } else if lower == "luminance" {
                explicitAlpha = false
            } else if reference == nil, case .url(let url, _)? = CSSPaintValue(token) {
                reference = url
            }
        }
        guard let reference,
            let maskElement = fragment.element(reference)
                ?? svgFragmentElement(reference, tag: "mask", from: node),
            maskElement.tag.lowercased() == "mask"
        else {
            draw()
            return
        }
        let maskID = ObjectIdentifier(maskElement)
        guard resources.masks.insert(maskID).inserted else {
            draw()
            return
        }
        defer { resources.masks.remove(maskID) }

        let maskUnits = (svgAttribute(maskElement, "maskUnits") ?? "objectBoundingBox").lowercased()
        let isUnitsObjectBBox = maskUnits == "objectboundingbox"
        let cssLengths = fragment.lengths(style)
        let area: CGRect
        if isUnitsObjectBBox {
            guard let bbox = objectBoundingBox(of: node, style: style), bbox.width > 0, bbox.height > 0
            else { return }
            area = bbox
        } else {
            area = CGRect(origin: .zero, size: viewport)
        }
        let unitsLengths = SVGLengthContext(
            viewport: isUnitsObjectBBox ? CGSize(width: 1, height: 1) : area.size,
            lengths: cssLengths
        )
        let rx = unitsLengths.value(svgAttribute(maskElement, "x") ?? "-10%", .horizontal) ?? -0.1
        let ry = unitsLengths.value(svgAttribute(maskElement, "y") ?? "-10%", .vertical) ?? -0.1
        let rw = unitsLengths.value(svgAttribute(maskElement, "width") ?? "120%", .horizontal) ?? 1.2
        let rh = unitsLengths.value(svgAttribute(maskElement, "height") ?? "120%", .vertical) ?? 1.2
        let maskRegion =
            isUnitsObjectBBox
            ? CGRect(
                x: area.minX + rx * area.width,
                y: area.minY + ry * area.height,
                width: rw * area.width,
                height: rh * area.height
            )
            : CGRect(x: area.minX + rx, y: area.minY + ry, width: rw, height: rh)
        let clipBounds = context.boundingBoxOfClipPath
        let targetRect = clipBounds.isInfinite ? maskRegion : maskRegion.intersection(clipBounds)
        guard !targetRect.isNull, targetRect.width > 0, targetRect.height > 0 else { return }

        let ctm = context.ctm
        let scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        guard scale > 0, scale.isFinite,
            let maskContext = Self.makeContext(targetRect.size, scaleX: scale, scaleY: scale)
        else {
            draw()
            return
        }
        maskContext.translateBy(x: -targetRect.minX, y: -targetRect.minY)
        let contentUnits = (svgAttribute(maskElement, "maskContentUnits") ?? "userSpaceOnUse").lowercased()
        let isContentObjectBBox = contentUnits == "objectboundingbox"
        let contentViewport: CGSize
        if isContentObjectBBox {
            guard let bbox = objectBoundingBox(of: node, style: style), bbox.width > 0, bbox.height > 0
            else { return }
            maskContext.translateBy(x: bbox.minX, y: bbox.minY)
            maskContext.scaleBy(x: bbox.width, y: bbox.height)
            contentViewport = CGSize(width: 1, height: 1)
        } else {
            contentViewport = viewport
        }

        let maskStyle = fragment.styleOfReference(maskElement) ?? style
        let maskFragment = SVGBounds(
            maskElement,
            style: maskStyle,
            size: contentViewport,
            in: fragment
        )
        let maskRenderer = SVGRenderer(
            context: maskContext,
            resources: resources,
            host: host,
            fragment: maskFragment,
            viewport: contentViewport
        )
        maskRenderer.drawChildren(of: maskElement, style: maskStyle)

        let maskMode = style["mask-mode"].map(MaskMode.init) ?? .matchSource
        let maskType = (maskStyle["mask-type"] ?? svgAttribute(maskElement, "mask-type") ?? "luminance")
            .lowercased()
        let usesAlpha =
            explicitAlpha
            ?? (maskMode == .alpha ? true : maskMode == .luminance ? false : maskType == "alpha")
        if !usesAlpha {
            Self.convertLuminanceToAlpha(in: maskContext)
        }
        guard let maskBitmap = maskContext.makeImage() else { return }

        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        context.clip(
            to: CGRect(
                x: targetRect.minX,
                y: -targetRect.maxY,
                width: targetRect.width,
                height: targetRect.height
            ),
            mask: maskBitmap
        )
        context.scaleBy(x: 1, y: -1)
        draw()
        context.restoreGState()
    }

    private func drawFiltered(_ node: Node, style: ComputedStyle, filterValue: String) {
        guard let parsed = CSSColorFilter.parse(filterValue), !parsed.isEmpty else {
            drawContents(of: node, style: style)
            return
        }
        let currentColor = style["color"].flatMap(parseColor) ?? resources.currentColor
        let cssLengths = fragment.lengths(style)
        let ctm = context.ctm
        let determinant = ctm.a * ctm.d - ctm.b * ctm.c
        let width = context.width
        let height = context.height
        let scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        func toBufferPixel(_ point: CGPoint) -> CGPoint {
            let device = point.applying(ctm)
            return CGPoint(x: device.x, y: Double(height) - device.y)
        }
        let userOrigin = toBufferPixel(.zero)
        let surfaceInUserSpace =
            scale > 0 && scale.isFinite
            ? CGRect(
                x: -userOrigin.x / scale,
                y: -userOrigin.y / scale,
                width: Double(width) / scale,
                height: Double(height) / scale
            ) : .zero
        var graphs: [SVGFilterGraph] = []
        var activeFilterIDs: [ObjectIdentifier] = []
        defer {
            for id in activeFilterIDs { resources.filters.remove(id) }
        }
        for function in parsed {
            switch function {
            case .url(let reference):
                guard let filterElement = fragment.element(reference),
                    filterElement.tag.lowercased() == "filter"
                else {
                    continue
                }
                let id = ObjectIdentifier(filterElement)
                guard !resources.filters.contains(id) else { continue }
                resources.filters.insert(id)
                activeFilterIDs.append(id)
                let resolveFilterStyle: (Node) -> ComputedStyle = { node in
                    if let resolved = fragment.styleOfReference(node) { return resolved }
                    var cascaded: ComputedStyle = [:]
                    for ancestor in node.elementAncestors.reversed() {
                        cascaded = fragment.style(of: ancestor, inheriting: cascaded)
                    }
                    return cascaded
                }
                let filterStyle = resolveFilterStyle(filterElement)
                var cachedOwner: (node: Node, style: ComputedStyle) = (filterElement, filterStyle)
                if let graph = svgFilterGraph(
                    from: filterElement,
                    viewport: viewport,
                    lengths: cssLengths,
                    currentColor: currentColor,
                    styleOf: { target in
                        if target === filterElement { return filterStyle }
                        if let parent = target.parent, parent.tag.lowercased() == "filter" {
                            if parent !== cachedOwner.node {
                                cachedOwner = (parent, resolveFilterStyle(parent))
                            }
                            return fragment.style(of: target, inheriting: cachedOwner.style)
                        }
                        return fragment.style(of: target, inheriting: filterStyle)
                    },
                    resolveReference: { fragment.element($0) }
                ) {
                    graphs.append(graph)
                }
            default:
                if let op = singleSVGFilterGraph(
                    function,
                    lengths: cssLengths,
                    currentColor: currentColor,
                    region: surfaceInUserSpace
                ) {
                    graphs.append(op)
                }
            }
        }
        guard !graphs.isEmpty else {
            drawContents(of: node, style: style)
            return
        }
        guard determinant != 0, determinant.isFinite, width > 0, height > 0,
            width <= Int.max / 4 / height,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let offscreen = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let rawData = offscreen.data
        else {
            drawContents(of: node, style: style)
            return
        }
        offscreen.concatenate(ctm)
        let childRenderer = SVGRenderer(
            context: offscreen,
            resources: resources,
            host: host,
            fragment: fragment,
            viewport: viewport
        )
        childRenderer.drawContents(of: node, style: style)
        offscreen.flush()

        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
        let userBBox = objectBoundingBox(of: node, style: style)
        let referenceBox: CGRect
        if let userBBox, !userBBox.isNull, !userBBox.isEmpty {
            let corners = [
                toBufferPixel(CGPoint(x: userBBox.minX, y: userBBox.minY)),
                toBufferPixel(CGPoint(x: userBBox.maxX, y: userBBox.minY)),
                toBufferPixel(CGPoint(x: userBBox.maxX, y: userBBox.maxY)),
                toBufferPixel(CGPoint(x: userBBox.minX, y: userBBox.maxY)),
            ]
            let minX = corners.map(\.x).min() ?? 0
            let minY = corners.map(\.y).min() ?? 0
            let maxX = corners.map(\.x).max() ?? 0
            let maxY = corners.map(\.y).max() ?? 0
            referenceBox = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            referenceBox = nonTransparentPixelBounds(
                bytes: bytes,
                bytesPerRow: offscreen.bytesPerRow,
                width: width,
                height: height
            )
        }
        let paintBounds: CGRect
        if let userBBox, !userBBox.isNull {
            paintBounds = userBBox
        } else if !referenceBox.isNull, !referenceBox.isEmpty {
            let cgRect = CGRect(
                x: referenceBox.minX,
                y: Double(height) - referenceBox.maxY,
                width: referenceBox.width,
                height: referenceBox.height
            )
            paintBounds = cgRect.applying(ctm.inverted())
        } else {
            paintBounds = .zero
        }
        let surfaceBounds = CGRect(origin: .zero, size: CGSize(width: width, height: height))
        let images: (SVGFilterGraph.ImageRequest) -> [SIMD4<Float>]? = { request in
            filterImageLayer(
                request,
                ctm: ctm,
                width: width,
                height: height,
                userOrigin: userOrigin,
                scale: scale
            )
        }
        let paint: (SVGFilterGraph.PaintSource) -> [SIMD4<Float>]? = { source in
            filterPaintLayer(
                source,
                style: style,
                paintBounds: paintBounds,
                ctm: ctm,
                width: width,
                height: height
            )
        }

        for graph in graphs {
            graph.evaluate(
                rgbaBytes: bytes,
                bytesPerRow: offscreen.bytesPerRow,
                width: width,
                height: height,
                surfaceBounds: surfaceBounds,
                referenceBox: referenceBox,
                userOrigin: userOrigin,
                scale: scale,
                images: images,
                paint: paint
            )
        }
        guard let filteredImage = offscreen.makeImage() else { return }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.draw(filteredImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
    }

    /// Filter Effects 1 §9.16. Rasterizes what an `feImage` primitive shows over the whole
    /// filter surface as premultiplied sRGB. An element renders as `use` would, in the user
    /// space of the filtered element; any other resource fits its picture into the subregion.
    private func filterImageLayer(
        _ request: SVGFilterGraph.ImageRequest,
        ctm: CGAffineTransform,
        width: Int,
        height: Int,
        userOrigin: CGPoint,
        scale: Double
    ) -> [SIMD4<Float>]? {
        guard stack.hasSpace, !request.source.isEmpty,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let layer = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let rawData = layer.data
        else { return nil }
        if request.source.hasPrefix("#") {
            guard let target = fragment.element(request.source), target.namespace == .svg,
                let targetStyle = fragment.styleOfReference(target), !targetStyle.displayKind.isNone
            else { return nil }
            layer.concatenate(ctm)
            // A stated origin offsets the element, as the `x` and `y` of a `use` element do.
            layer.translateBy(
                x: request.hasX ? (request.subregion.minX - userOrigin.x) / scale : 0,
                y: request.hasY ? (request.subregion.minY - userOrigin.y) / scale : 0
            )
            SVGRenderer(
                context: layer,
                resources: resources,
                host: host,
                fragment: fragment,
                viewport: viewport
            )
            .render(target, style: targetStyle)
        } else {
            resources.hasImages = true
            let area = request.subregion
            guard let image = fragment.image(request.source), area.width > 0, area.height > 0,
                image.naturalSize.width > 0, image.naturalSize.height > 0
            else { return nil }
            let natural = CGRect(origin: .zero, size: image.naturalSize)
            let fitted = natural.applying(
                SVGImage.viewportTransform(
                    SVGViewBox(x: 0, y: 0, width: natural.width, height: natural.height),
                    to: area.size,
                    preserveAspectRatio: request.preserveAspectRatio
                )
            ).offsetBy(dx: area.minX, dy: area.minY)
            // Surface pixels run downwards from the top row, as the rows of the bitmap do.
            layer.translateBy(x: 0, y: Double(height))
            layer.scaleBy(x: 1, y: -1)
            layer.clip(to: area)
            layer.interpolationQuality = .high
            layer.scaleBy(x: 1, y: -1)
            layer.draw(
                image.bitmap(for: fitted.size, scale: 1),
                in: CGRect(x: fitted.minX, y: -fitted.maxY, width: fitted.width, height: fitted.height)
            )
        }
        layer.flush()
        return Self.sRGBPixels(from: layer, rawData: rawData, width: width, height: height)
    }

    /// Filter Effects 1 §9.1. Rasterizes the filtered element's `fill` or `stroke` paint
    /// across the filter surface as premultiplied sRGB for `FillPaint` / `StrokePaint` inputs.
    private func filterPaintLayer(
        _ source: SVGFilterGraph.PaintSource,
        style: ComputedStyle,
        paintBounds: CGRect,
        ctm: CGAffineTransform,
        width: Int,
        height: Int
    ) -> [SIMD4<Float>]? {
        guard width > 0, height > 0, width <= Int.max / 4 / height else { return nil }
        let property = source == .fill ? "fill" : "stroke"
        let opacity = svgOpacity(style[source == .fill ? "fill-opacity" : "stroke-opacity"])
        guard opacity > 0 else { return nil }
        let resolvedBrush = brush(property, style: style, bounds: paintBounds)
        switch resolvedBrush {
        case .none:
            return nil
        case .color(let color):
            let tinted = color.multiplied(by: opacity)
            let a = min(Float(1), max(Float(0), tinted.w))
            let r = min(Float(1), max(Float(0), tinted.x))
            let g = min(Float(1), max(Float(0), tinted.y))
            let b = min(Float(1), max(Float(0), tinted.z))
            let premul = SIMD4<Float>(r * a, g * a, b * a, a)
            return [SIMD4<Float>](repeating: premul, count: width * height)
        case .gradient, .pattern:
            guard stack.hasSpace,
                let space = CGColorSpace(name: CGColorSpace.sRGB),
                let layer = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ),
                let rawData = layer.data
            else { return nil }
            layer.concatenate(ctm)
            SVGRenderer(
                context: layer,
                resources: resources,
                host: host,
                fragment: fragment,
                viewport: viewport
            )
            .pour(resolvedBrush, opacity: opacity)
            layer.flush()
            return Self.sRGBPixels(from: layer, rawData: rawData, width: width, height: height)
        }
    }

    private static func sRGBPixels(
        from layer: CGContext,
        rawData: UnsafeMutableRawPointer,
        width: Int,
        height: Int
    ) -> [SIMD4<Float>] {
        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
        let inv255: Float = 1.0 / 255.0
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        for y in 0..<height {
            let row = bytes.advanced(by: y * layer.bytesPerRow)
            for x in 0..<width {
                pixels[y * width + x] =
                    SIMD4(
                        Float(row[x * 4]),
                        Float(row[x * 4 + 1]),
                        Float(row[x * 4 + 2]),
                        Float(row[x * 4 + 3])
                    )
                    * inv255
            }
        }
        return pixels
    }

    private func objectBoundingBox(of node: Node, style: ComputedStyle) -> CGRect? {
        switch node.tag {
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            return SVGImage.path(for: node, style: style, lengths: lengths(style))?.boundingBoxOfPath
        case "use":
            guard stack.hasSpace,
                let shown = fragment.instance(of: node, style: style, lengths: lengths(style)),
                let target = shown.instance?.target,
                !resources.masks.contains(ObjectIdentifier(target)),
                !resources.filters.contains(ObjectIdentifier(target))
            else { return nil }
            let targetStyle = shown.style(of: target, inheriting: style)
            var inner = self
            inner.fragment = shown
            guard let targetBox = inner.objectBoundingBox(of: target, style: targetStyle) else { return nil }
            let targetTransform = shown.elementTransform(of: target, style: targetStyle, viewport: viewport)
            let offset = fragment.offset(style, lengths(style))
            return targetBox.applying(targetTransform).applying(offset)
        case "image":
            return fragment.imageFrame(of: node, style: style, lengths: lengths(style))
        case "g", "svg", "symbol", "a", "switch":
            var union = CGRect.null
            for child in node.renderedSVGChildren {
                let childStyle = fragment.style(of: child, inheriting: style)
                guard !childStyle.displayKind.isNone,
                    let childBox = objectBoundingBox(of: child, style: childStyle),
                    !childBox.isNull, !childBox.isEmpty
                else { continue }
                let childTransform = fragment.elementTransform(
                    of: child,
                    style: childStyle,
                    viewport: viewport
                )
                union = union.union(childBox.applying(childTransform))
            }
            return union.isNull ? nil : union
        default:
            return nil
        }
    }

    private func nonTransparentPixelBounds(
        bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int
    ) -> CGRect {
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0..<height {
            let row = bytes.advanced(by: y * bytesPerRow)
            for x in 0..<width where row[x * 4 + 3] > 0 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private func singleSVGFilterGraph(
        _ function: CSSColorFilter,
        lengths: CSSLength,
        currentColor: Color,
        region: CGRect
    ) -> SVGFilterGraph? {
        let primitive: SVGFilterGraph.Primitive
        switch function {
        case .url:
            return nil
        case .blur(let length):
            guard let radius = lengths.resolve(length, basis: 0) else { return nil }
            let sigma = max(0, radius)
            primitive = .gaussianBlur(
                input: .sourceGraphic,
                stdDeviationX: sigma,
                stdDeviationY: sigma,
                edgeMode: .none,
                subregion: nil,
                result: nil
            )
        case .dropShadow(let offsetX, let offsetY, let blur, let colorToken):
            guard let dx = lengths.resolve(offsetX, basis: 0),
                let dy = lengths.resolve(offsetY, basis: 0)
            else { return nil }
            let sigma = blur.flatMap { lengths.resolve($0, basis: 0) }.map { max(0, $0) } ?? 0
            let color = colorToken.flatMap { parseColor($0, currentColor: currentColor) } ?? currentColor
            primitive = .dropShadow(
                input: .sourceGraphic,
                dx: dx,
                dy: dy,
                stdDeviationX: sigma,
                stdDeviationY: sigma,
                floodColor: color,
                subregion: nil,
                result: nil
            )
        case .opacity(let amount):
            let a = min(Float(1), max(Float(0), amount))
            let matrix: [Float] = [
                1, 0, 0, 0, 0,
                0, 1, 0, 0, 0,
                0, 0, 1, 0, 0,
                0, 0, 0, a, 0,
            ]
            primitive = .colorMatrix(input: .sourceGraphic, matrix: matrix, subregion: nil, result: nil)
        default:
            let cssText: String
            switch function {
            case .brightness(let v): cssText = "brightness(\(v))"
            case .contrast(let v): cssText = "contrast(\(v))"
            case .grayscale(let v): cssText = "grayscale(\(v))"
            case .hueRotate(let d): cssText = "hue-rotate(\(d)deg)"
            case .invert(let v): cssText = "invert(\(v))"
            case .saturate(let v): cssText = "saturate(\(v))"
            case .sepia(let v): cssText = "sepia(\(v))"
            default: return nil
            }
            guard let ops = filterOperations(cssText, lengths: lengths, currentColor: currentColor),
                case .colorMatrix(let m)? = ops.first
            else { return nil }
            let matrix: [Float] = [
                m[0][0], m[1][0], m[2][0], 0, m[3][0],
                m[0][1], m[1][1], m[2][1], 0, m[3][1],
                m[0][2], m[1][2], m[2][2], 0, m[3][2],
                m[0][3], m[1][3], m[2][3], m[3][3], 0,
            ]
            primitive = .colorMatrix(input: .sourceGraphic, matrix: matrix, subregion: nil, result: nil)
        }
        // CSS filter shorthand functions always operate in sRGB (Filter Effects 1 §5).
        return SVGFilterGraph(
            regionUnits: .userSpaceOnUse,
            primitiveUnits: .userSpaceOnUse,
            region: region,
            steps: [.init(primitive, colorSpace: .sRGB)]
        )
    }

    /// The contents of an element with an opacity, blend mode, or isolation blend as one image.
    func composite(
        _ opacity: Float,
        blendMode: CGBlendMode = .normal,
        isolated: Bool = false,
        _ draw: () -> Void
    ) {
        guard opacity > 0 else { return }
        guard opacity < 1 || blendMode != .normal || isolated else { return draw() }
        context.saveGState()
        context.setBlendMode(blendMode)
        context.setAlpha(CGFloat(opacity))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func drawContents(of node: Node, style: ComputedStyle) {
        switch node.tag {
        case "svg" where node !== fragment.root: drawViewport(node, style: style)
        case "symbol": if fragment.instance?.target === node { drawViewport(node, style: style) }
        case "svg", "g", "a", "switch": drawChildren(of: node, style: style)
        case "use": drawUse(node, style: style)
        case "image": drawImage(node, style: style)
        case "text": drawText(node, style: style)
        case "foreignObject", "foreignobject": drawForeignObject(node, style: style)
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            drawShape(node, style: style)
        default: break
        }
    }

    private func drawChildren(of node: Node, style: ComputedStyle) {
        for child in node.renderedSVGChildren {
            render(child, style: fragment.style(of: child, inheriting: style))
        }
    }

    /// SVG 2 §8.2. A nested viewport clips its contents unless they may overflow.
    private func drawViewport(_ node: Node, style: ComputedStyle) {
        let viewBoxRaw = style["viewBox"] ?? node["viewBox"]
        guard !SVGViewBox.disablesRendering(viewBoxRaw) else { return }
        let nested = fragment.viewport(of: node, style: style, in: viewport)
        guard nested.frame.width > 0, nested.frame.height > 0 else { return }
        if clipsOverflow(node, style: style) {
            context.clip(to: nested.frame)
        }
        let contentTransform: CGAffineTransform
        let contentSize: CGSize
        if let animatedRaw = style["viewBox"] {
            let viewBox = SVGViewBox(animatedRaw)
            let contents =
                viewBox.map {
                    SVGImage.viewportTransform(
                        $0,
                        to: nested.frame.size,
                        preserveAspectRatio: style["preserveAspectRatio"] ?? node["preserveAspectRatio"]
                    )
                } ?? .identity
            contentTransform = contents.concatenating(
                CGAffineTransform(translationX: nested.frame.minX, y: nested.frame.minY)
            )
            contentSize = viewBox?.size ?? nested.frame.size
        } else {
            contentTransform = fragment.contentTransform(of: node, in: nested)
            contentSize = nested.contentSize
        }
        context.concatenate(contentTransform)
        var inner = self
        inner.viewport = contentSize
        inner.drawChildren(of: node, style: style)
    }

    private func clipsOverflow(_ node: Node, style: ComputedStyle) -> Bool {
        let mode =
            style["overflow-x"].map { OverflowMode($0, default: .hidden) }
            ?? OverflowMode(node["overflow"] ?? "hidden", default: .hidden)
        return mode != .visible && mode != .auto
    }

    private func drawUse(_ node: Node, style: ComputedStyle) {
        let lengths = lengths(style)
        guard let shown = fragment.instance(of: node, style: style, lengths: lengths),
            let target = shown.instance?.target,
            !resources.masks.contains(ObjectIdentifier(target)),
            !resources.filters.contains(ObjectIdentifier(target))
        else { return }
        context.concatenate(fragment.offset(style, lengths))
        let targetStyle = shown.style(of: target, inheriting: style)
        let contextBounds =
            shown.box(of: target, style: targetStyle)
            .map {
                $0.applying(shown.elementTransform(of: target, style: targetStyle, viewport: viewport))
            } ?? .zero
        // SVG 2 §13.2: `<use>` establishes the context paint element for its shadow tree.
        let useFill = brush("fill", style: style, bounds: contextBounds)
        let useStroke = brush("stroke", style: style, bounds: contextBounds)
        let previousContextPaint = resources.contextPaint
        resources.contextPaint = (fill: useFill, stroke: useStroke)
        defer { resources.contextPaint = previousContextPaint }

        var inner = self
        inner.fragment = shown
        inner.render(target, style: targetStyle)
    }

    private func drawForeignObject(_ node: Node, style: ComputedStyle) {
        guard isVisible(style),
            let frame = fragment.box(of: node, style: style),
            frame.width > 0, frame.height > 0,
            let painter = resources.foreignObjectPainter
        else { return }
        let id = ObjectIdentifier(node)
        guard resources.foreignObjects.insert(id).inserted else { return }
        defer { resources.foreignObjects.remove(id) }
        // SVG 2 §11.2: clip to the foreignObject viewport unless overflow is visible.
        let fallback = OverflowMode(node["overflow"] ?? "hidden", default: .hidden)
        let overflowX = style["overflow-x"].map { OverflowMode($0, default: fallback) } ?? fallback
        let overflowY = style["overflow-y"].map { OverflowMode($0, default: fallback) } ?? fallback
        let clips = overflowX != .visible || overflowY != .visible
        if clips { context.clip(to: frame) }
        painter(node, style, frame, clips, context, resources)
    }

    private func drawImage(_ node: Node, style: ComputedStyle) {
        guard let source = node.svgImageSource else { return }
        resources.hasImages = true
        guard isVisible(style), let image = fragment.image(source),
            let frame = fragment.imageFrame(of: node, style: style, lengths: lengths(style)),
            frame.width > 0, frame.height > 0, image.naturalSize.width > 0, image.naturalSize.height > 0
        else { return }
        let natural = CGRect(origin: .zero, size: image.naturalSize)
        let destination = natural.applying(
            SVGImage.viewportTransform(
                SVGViewBox(x: 0, y: 0, width: natural.width, height: natural.height),
                to: frame.size,
                preserveAspectRatio: node["preserveAspectRatio"]
            )
        )
        context.translateBy(x: frame.minX, y: frame.minY)
        if clipsOverflow(node, style: style) { context.clip(to: CGRect(origin: .zero, size: frame.size)) }
        let scale = max(hypot(context.ctm.a, context.ctm.b), hypot(context.ctm.c, context.ctm.d))
        context.interpolationQuality =
            style.imageRenderingKind == .pixelated || style.imageRenderingKind == .crispEdges
            ? .none : .high
        draw(image.bitmap(for: destination.size, scale: scale), in: destination)
    }

    /// Core Graphics draws images upside down in a coordinate system that points down.
    private func draw(_ bitmap: CGImage, in frame: CGRect, tiled: Bool = false) {
        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        context.draw(
            bitmap,
            in: CGRect(x: frame.minX, y: -frame.maxY, width: frame.width, height: frame.height),
            byTiling: tiled
        )
        context.restoreGState()
    }

    // MARK: Shapes

    func isVisible(_ style: ComputedStyle) -> Bool { style.visibilityKind == .visible }

    func lengths(_ style: ComputedStyle) -> SVGLengthContext {
        fragment.lengths(style, in: viewport)
    }

    private func drawShape(_ node: Node, style: ComputedStyle) {
        guard isVisible(style) else { return }
        // Only a dash pattern depends on where the outline starts.
        let isDashed = (style["stroke-dasharray"] ?? "none") != "none"
        let lengths = lengths(style)
        let path =
            isDashed
            ? SVGImage.measurablePath(for: node, style: style, lengths: lengths)
            : SVGImage.path(for: node, style: style, lengths: lengths)
        guard let path, !path.isEmpty else { return }
        let bounds = path.boundingBoxOfPath
        // SVG 2 §10. A zero dimension disables the rendering of these shapes, including a stroke.
        if ["rect", "circle", "ellipse"].contains(node.tag), bounds.width == 0 || bounds.height == 0 {
            return
        }
        paint(style) {
            fill(path, style: style, bounds: bounds)
        } stroke: {
            stroke(path, of: node, style: style, bounds: bounds)
        } markers: {
            drawMarkers(on: path, of: node, style: style, bounds: bounds, lengths: lengths)
        }
    }

    /// SVG 2 §13.8. Layers paint in `fill stroke markers` order unless `paint-order` reorders them.
    func paint(
        _ style: ComputedStyle,
        fill: () -> Void,
        stroke: () -> Void,
        markers: () -> Void = {}
    ) {
        let defaults = ["fill", "stroke", "markers"]
        let specified = splitWhitespace(style["paint-order"] ?? "").filter(defaults.contains)
        let order = specified + defaults.filter { !specified.contains($0) }
        for layer in order {
            switch layer {
            case "fill": fill()
            case "stroke": stroke()
            case "markers": markers()
            default: break
            }
        }
    }

    private func marker(for property: String, style: ComputedStyle) -> SVGMarker? {
        guard let reference = SVGMarker.reference(from: style[property]),
            let element = fragment.element(reference)
        else { return nil }
        return SVGMarker(element, in: fragment)
    }

    private func drawMarkers(
        on path: CGPath,
        of node: Node,
        style: ComputedStyle,
        bounds: CGRect,
        lengths: SVGLengthContext
    ) {
        guard stack.hasSpace, SVGMarker.markableShapes.contains(node.tag) else { return }
        let startMarker = marker(for: "marker-start", style: style)
        let midMarker = marker(for: "marker-mid", style: style)
        let endMarker = marker(for: "marker-end", style: style)
        guard startMarker != nil || midMarker != nil || endMarker != nil else { return }
        let vertices = SVGMarker.vertices(of: path)
        guard !vertices.isEmpty else { return }

        let strokeWidth = style["stroke-width"].flatMap { svgUserUnits($0) ?? lengths.value($0, .other) } ?? 1
        let hostFill = brush("fill", style: style, bounds: bounds)
        let hostStroke = brush("stroke", style: style, bounds: bounds)
        let previousContextPaint = resources.contextPaint
        resources.contextPaint = (fill: hostFill, stroke: hostStroke)
        defer { resources.contextPaint = previousContextPaint }

        for vertex in vertices {
            let marker: SVGMarker?
            switch vertex.position {
            case .start: marker = startMarker
            case .mid: marker = midMarker
            case .end: marker = endMarker
            }
            guard let marker,
                !resources.markers.contains(where: { $0 === marker.element }),
                let placement = marker.placement(at: vertex, strokeWidth: strokeWidth)
            else { continue }
            draw(marker, placement: placement)
        }
    }

    private func draw(_ marker: SVGMarker, placement: CGAffineTransform) {
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(placement)
        if marker.clipsOverflow {
            context.clip(to: CGRect(origin: .zero, size: marker.size))
        }
        if !marker.contentsTransform.isIdentity {
            context.concatenate(marker.contentsTransform)
        }
        resources.markers.append(marker.element)
        defer { resources.markers.removeLast() }
        let renderer = SVGRenderer(
            context: context,
            resources: resources,
            host: host,
            fragment: SVGBounds(
                marker.element,
                style: marker.style,
                size: marker.contentViewport,
                in: fragment
            ),
            viewport: marker.contentViewport
        )
        renderer.composite(svgOpacity(marker.style["opacity"])) {
            renderer.drawChildren(of: marker.element, style: marker.style)
        }
    }

    private func shouldAntialiasShapes(_ style: ComputedStyle) -> Bool {
        guard let value = style["shape-rendering"]?.lowercased() else { return true }
        return value != "crispedges" && value != "optimizespeed"
    }

    func fill(_ path: CGPath, style: ComputedStyle, bounds: CGRect) {
        let rule: CGPathFillRule = style.fillRuleKind == .evenodd ? .evenOdd : .winding
        let opacity = svgOpacity(style["fill-opacity"])
        let antialias = shouldAntialiasShapes(style)
        switch brush("fill", style: style, bounds: bounds) {
        case .none: return
        case .color(let color):
            context.saveGState()
            context.setShouldAntialias(antialias)
            context.addPath(path)
            context.setFillColor(color.multiplied(by: opacity).cgColor)
            context.drawPath(using: rule == .evenOdd ? .eoFill : .fill)
            context.restoreGState()
        case let brush:
            context.saveGState()
            context.setShouldAntialias(antialias)
            context.addPath(path)
            context.clip(using: rule)
            pour(brush, opacity: opacity)
            context.restoreGState()
        }
    }

    func stroke(_ path: CGPath, of node: Node?, style: ComputedStyle, bounds: CGRect) {
        guard let paint = style["stroke"], paint != "none",
            let stroke = SVGStroke(style, lengths: lengths(style))
        else { return }
        let brush = brush("stroke", style: style, bounds: bounds)
        if case .none = brush { return }
        let opacity = svgOpacity(style["stroke-opacity"])
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(shouldAntialiasShapes(style))
        var path = path
        // Maps user units to the units of the line width.
        var space = CGAffineTransform.identity
        if style.vectorEffectKind == .nonScalingStroke {
            // SVG 2 §8.11. The outline is stroked in the coordinate system of the host.
            let current = context.ctm
            guard current.a * current.d - current.b * current.c != 0 else { return }
            space = current.concatenating(host.inverted())
            path = path.copy(using: &space) ?? path
            context.concatenate(space.inverted())
        }
        if stroke.requiresCustomOutline {
            let outline = stroke.outline(of: path, node: node)
            context.addPath(outline)
            if case .color(let color) = brush {
                context.setFillColor(color.multiplied(by: opacity).cgColor)
                context.fillPath()
            } else {
                context.clip()
                context.concatenate(space)
                pour(brush, opacity: opacity)
            }
            return
        }
        stroke.apply(to: context, for: path, of: node)
        context.addPath(path)
        if case .color(let color) = brush {
            context.setStrokeColor(color.multiplied(by: opacity).cgColor)
            context.strokePath()
        } else {
            context.replacePathWithStrokedPath()
            context.clip()
            context.concatenate(space)
            pour(brush, opacity: opacity)
        }
    }

    // MARK: Paint

    /// The paint of `fill` or `stroke` over the bounding box of an element.
    func brush(_ property: String, style: ComputedStyle, bounds: CGRect) -> SVGBrush {
        guard let text = style[property] else {
            return property == "fill" ? .color(Color(0, 0, 0, 1)) : .none
        }
        guard case .url(let reference, let fallback)? = CSSPaintValue(text) else {
            return color(text, style: style)
        }
        if let server = server(reference) {
            if resources.patterns.contains(where: { $0 === server.element }) { return .none }
            if let brush = server.brush(for: bounds, viewport: viewport, in: fragment) { return brush }
        }
        return fallback.map { color($0, style: style) } ?? .none
    }

    private func color(_ text: String, style: ComputedStyle) -> SVGBrush {
        switch CSSPaintValue(text) {
        case .color(let color): return .color(color)
        case .dependentColor(let text):
            let ink = style["color"].flatMap(parseColor) ?? resources.currentColor
            return .color(parseColor(text, currentColor: ink) ?? ink)
        case .contextFill: return resources.contextPaint?.fill ?? .none
        case .contextStroke: return resources.contextPaint?.stroke ?? .none
        default: return .none
        }
    }

    private func server(_ reference: String) -> SVGPaintServer? {
        guard let element = fragment.element(reference) else { return nil }
        let id = ObjectIdentifier(element)
        if let known = resources.servers[id] { return known }
        let server = SVGPaintServer(element, in: fragment, currentColor: resources.currentColor)
        resources.servers[id] = .some(server)
        return server
    }

    /// Covers the clipped area.
    private func pour(_ brush: SVGBrush, opacity: Float) {
        switch brush {
        case .none: return
        case .color(let color):
            context.setFillColor(color.multiplied(by: opacity).cgColor)
            context.fill(context.boundingBoxOfClipPath)
        case .gradient(let gradient): gradient.draw(in: context, opacity: opacity)
        case .pattern(let pattern): pour(pattern, opacity: opacity)
        }
    }

    private func pour(_ pattern: SVGPattern, opacity: Float) {
        let transform = pattern.transform
        guard transform.a * transform.d - transform.b * transform.c != 0 else { return }
        context.concatenate(transform)
        let area = context.boundingBoxOfClipPath
        let tile = pattern.tile
        guard !area.isNull, !area.isEmpty, area.width.isFinite, area.height.isFinite else { return }
        let columns = ((area.minX - tile.minX) / tile.width).rounded(.down)
        let rows = ((area.minY - tile.minY) / tile.height).rounded(.down)
        let across = ((area.maxX - tile.minX) / tile.width).rounded(.up) - columns
        let down = ((area.maxY - tile.minY) / tile.height).rounded(.up) - rows

        resources.patterns.append(pattern.server.element)
        defer { resources.patterns.removeLast() }
        let matrix = context.ctm
        let isUpright = matrix.b == 0 && matrix.c == 0
        let count = across * down
        let scale = CGSize(width: hypot(matrix.a, matrix.b), height: hypot(matrix.c, matrix.d))
        let pixels = tile.width * scale.width * tile.height * scale.height
        // One tile, or a few upright ones, are painted in place. Others repeat one bitmap, which
        // also joins them at a slanted edge, unless it would be larger than the whole image.
        if count > 4 || (count > 1 && !isUpright && pixels <= Double(context.width * context.height)) {
            guard let bitmap = bitmap(of: pattern, scale: scale) else { return }
            context.setAlpha(CGFloat(opacity))
            draw(bitmap, in: tile, tiled: true)
            return
        }
        context.setAlpha(CGFloat(opacity))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        for row in 0..<Int(down) {
            for column in 0..<Int(across) {
                context.saveGState()
                let frame = CGRect(
                    x: tile.minX + (columns + Double(column)) * tile.width,
                    y: tile.minY + (rows + Double(row)) * tile.height,
                    width: tile.width,
                    height: tile.height
                )
                if count > 1 { join(frame, isUpright: isUpright) }
                context.translateBy(x: frame.minX, y: frame.minY)
                context.clip(to: CGRect(origin: .zero, size: tile.size))
                context.setShouldAntialias(true)
                drawTile(of: pattern, in: context)
                context.restoreGState()
            }
        }
        context.endTransparencyLayer()
    }

    /// Two tiles that each cover part of a pixel would leave a gap between them. Upright tiles
    /// extend to whole pixels. The edge of any other tile gives each pixel to one side.
    private func join(_ frame: CGRect, isUpright: Bool) {
        context.setShouldAntialias(false)
        guard isUpright else { return }
        let pixels = context.convertToDeviceSpace(frame)
        // Neighbors compute their common edge differently, so remove the last digits first.
        func edge(_ value: CGFloat) -> Double { Double(value).layoutUnit().rounded() }
        let (left, top) = (edge(pixels.minX), edge(pixels.minY))
        let edges = CGRect(
            x: left,
            y: top,
            width: edge(pixels.maxX) - left,
            height: edge(pixels.maxY) - top
        )
        guard edges.width > 0, edges.height > 0 else { return }
        let snapped = context.convertToUserSpace(edges)
        context.translateBy(x: snapped.minX, y: snapped.minY)
        context.scaleBy(x: snapped.width / frame.width, y: snapped.height / frame.height)
        context.translateBy(x: -frame.minX, y: -frame.minY)
    }

    private func bitmap(of pattern: SVGPattern, scale: CGSize) -> CGImage? {
        let size = CGSize(
            width: max(1, (pattern.tile.width * scale.width).rounded(.up)),
            height: max(1, (pattern.tile.height * scale.height).rounded(.up))
        )
        guard let context = Self.makeContext(size, scaleX: 1, scaleY: 1) else { return nil }
        context.scaleBy(x: size.width / pattern.tile.width, y: size.height / pattern.tile.height)
        drawTile(of: pattern, in: context)
        return context.makeImage()
    }

    private func drawTile(of pattern: SVGPattern, in context: CGContext) {
        context.concatenate(pattern.contents)
        let content = pattern.server.content
        guard
            let style = content === pattern.server.element
                ? pattern.server.style : fragment.styleOfReference(content)
        else { return }
        let renderer = SVGRenderer(
            context: context,
            resources: resources,
            host: host,
            fragment: SVGBounds(content, style: style, size: viewport, in: fragment),
            viewport: viewport
        )
        renderer.drawChildren(of: content, style: style)
    }
}

extension Engine {
    /// Draws the contents of an `svg` box, which keeps the bitmap until its size changes.
    func rasterizeSVG(_ box: Box, size: CGSize, scale: Double) {
        let fragment = SVGBounds(box, size: size, in: nil, engine: self)
        let result = SVGRenderer.rasterize(
            fragment,
            scale: scale,
            currentColor: box.color,
            allowsOverflow: true,
            foreignObjectPainter: { [weak self] node, style, frame, clips, context, resources in
                self?.paintForeignObject(
                    node,
                    style: style,
                    frame: frame,
                    clipsOverflow: clips,
                    in: context,
                    resources: resources,
                    rootFontSize: box.rootFontSize,
                    scale: scale
                )
            }
        )
        SVGRenderer.recordOverflowOrigin(result?.originOffset ?? .zero, for: box)
        box.image = result.map { DecodedImage(bitmap: $0.bitmap, naturalSize: size) }
        box.dependsOnSVGImages = result?.hasImages == true
        box.dependsOnViewport = fragment.dependencies.usesViewport
        box.dependsOnOtherSVG = fragment.dependencies.usesOtherElements
        if box.dependsOnOtherSVG { sharesSVGElements = true }
        // Text inside an SVG fragment takes no part in layout, which requests other fonts.
        requestPendingFonts()
    }
}
