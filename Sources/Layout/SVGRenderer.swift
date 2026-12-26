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
        /// The `<filter>` elements currently being evaluated, preventing reference cycles.
        fileprivate var filters: Set<ObjectIdentifier> = []
        /// The resolved fill and stroke brushes of the element currently painting a marker.
        fileprivate var contextPaint: (fill: SVGBrush, stroke: SVGBrush)?

        init(currentColor: Color) { self.currentColor = currentColor }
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
        let fallback = node["overflow"] ?? "hidden"
        let x = (style["overflow-x"] ?? fallback).lowercased()
        let y = (style["overflow-y"] ?? fallback).lowercased()
        return (x == "visible" || x == "auto", y == "visible" || y == "auto")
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
        allowsOverflow: Bool = false
    ) -> (bitmap: CGImage, hasImages: Bool, originOffset: CGPoint)? {
        let node = fragment.root
        let size = fragment.rootSize
        guard node.tag == "svg", scale > 0, scale.isFinite, size.width > 0, size.height > 0 else {
            return nil
        }
        if SVGViewBox.disablesRendering(node["viewBox"]) {
            guard let context = makeContext(size, scaleX: scale, scaleY: scale) else { return nil }
            return context.makeImage().map { ($0, false, .zero) }
        }
        // Without a viewBox a standalone image is scaled from its declared dimensions.
        let content = contentSize ?? size
        let declared = SVGViewBox(node["viewBox"])
        let viewBox = declared ?? SVGViewBox(x: 0, y: 0, width: content.width, height: content.height)
        guard viewBox.width > 0, viewBox.height > 0 else { return nil }
        let viewportTransform = SVGImage.viewportTransform(
            viewBox,
            to: size,
            preserveAspectRatio: declared == nil && stretches ? "none" : node["preserveAspectRatio"]
        )

        var originOffset = CGPoint.zero
        let context: CGContext?
        let overflow =
            allowsOverflow
            ? Self.overflowVisibility(of: node, style: fragment.rootStyle)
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
        let resources = Resources(currentColor: currentColor)
        let host = context.ctm
        context.concatenate(viewportTransform)
        let renderer = SVGRenderer(
            context: context,
            resources: resources,
            host: host,
            fragment: fragment,
            viewport: viewBox.size
        )
        var style = fragment.rootStyle
        if !appliesRootOpacity { style["opacity"] = nil }
        renderer.render(node, style: style)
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
        if !usesAlpha, let data = context.data {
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
        return context.makeImage().map { ($0, targetRect) }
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

    private func render(_ node: Node, style: ComputedStyle) {
        guard stack.hasSpace, style["display"] != "none" else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let transform = fragment.elementTransform(of: node, style: style, viewport: viewport)
        if !transform.isIdentity { context.concatenate(transform) }
        let filterValue = style["filter"] ?? svgAttribute(node, "filter")
        composite(svgOpacity(style["opacity"])) {
            if let filterValue, !filterValue.isEmpty, filterValue.lowercased() != "none" {
                drawFiltered(node, style: style, filterValue: filterValue)
            } else {
                drawContents(of: node, style: style)
            }
        }
    }

    private func drawFiltered(_ node: Node, style: ComputedStyle, filterValue: String) {
        guard let parsed = CSSColorFilter.parse(filterValue), !parsed.isEmpty else {
            drawContents(of: node, style: style)
            return
        }
        let currentColor = style["color"].flatMap(parseColor) ?? resources.currentColor
        let cssLengths = fragment.lengths(style)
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
                let filterStyle = fragment.styleOfReference(filterElement) ?? style
                if let graph = svgFilterGraph(
                    from: filterElement,
                    viewport: viewport,
                    lengths: cssLengths,
                    currentColor: currentColor,
                    styleOf: { fragment.style(of: $0, inheriting: filterStyle) }
                ) {
                    graphs.append(graph)
                }
            default:
                if let op = singleSVGFilterGraph(function, lengths: cssLengths, currentColor: currentColor) {
                    graphs.append(op)
                }
            }
        }
        guard !graphs.isEmpty else {
            drawContents(of: node, style: style)
            return
        }
        let ctm = context.ctm
        let determinant = ctm.a * ctm.d - ctm.b * ctm.c
        let width = context.width
        let height = context.height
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

        func toBufferPixel(_ point: CGPoint) -> CGPoint {
            let device = point.applying(ctm)
            return CGPoint(x: device.x, y: Double(height) - device.y)
        }

        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
        let referenceBox: CGRect
        if let userBBox = objectBoundingBox(of: node, style: style), !userBBox.isNull, !userBBox.isEmpty {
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
        let userOrigin = toBufferPixel(.zero)
        let scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        let surfaceBounds = CGRect(origin: .zero, size: CGSize(width: width, height: height))

        for graph in graphs {
            graph.evaluate(
                rgbaBytes: bytes,
                bytesPerRow: offscreen.bytesPerRow,
                width: width,
                height: height,
                surfaceBounds: surfaceBounds,
                referenceBox: referenceBox,
                userOrigin: userOrigin,
                scale: scale
            )
        }
        guard let filteredImage = offscreen.makeImage() else { return }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.draw(filteredImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
    }

    private func objectBoundingBox(of node: Node, style: ComputedStyle) -> CGRect? {
        switch node.tag {
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            return SVGImage.path(for: node, style: style, lengths: lengths(style))?.boundingBoxOfPath
        case "image":
            return fragment.imageFrame(of: node, style: style, lengths: lengths(style))
        case "g", "svg", "symbol", "a", "switch":
            var union = CGRect.null
            for child in node.renderedSVGChildren {
                let childStyle = fragment.style(of: child, inheriting: style)
                guard childStyle["display"] != "none",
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
        currentColor: Color
    ) -> SVGFilterGraph? {
        let region = CGRect(x: 0, y: 0, width: 1, height: 1)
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
                subregion: nil,
                result: nil
            )
            let pad = ceil(3 * sigma)
            return SVGFilterGraph(
                regionUnits: .userSpaceOnUse,
                primitiveUnits: .userSpaceOnUse,
                region: CGRect(
                    x: -pad,
                    y: -pad,
                    width: Double(context.width) + 2 * pad,
                    height: Double(context.height) + 2 * pad
                ),
                primitives: [primitive]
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
            let pad = ceil(3 * sigma) + ceil(max(abs(dx), abs(dy))) + 1
            return SVGFilterGraph(
                regionUnits: .userSpaceOnUse,
                primitiveUnits: .userSpaceOnUse,
                region: CGRect(
                    x: -pad,
                    y: -pad,
                    width: Double(context.width) + 2 * pad,
                    height: Double(context.height) + 2 * pad
                ),
                primitives: [primitive]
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
            return SVGFilterGraph(
                regionUnits: .objectBoundingBox,
                primitiveUnits: .userSpaceOnUse,
                region: region,
                primitives: [primitive]
            )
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
            return SVGFilterGraph(
                regionUnits: .objectBoundingBox,
                primitiveUnits: .userSpaceOnUse,
                region: region,
                primitives: [primitive]
            )
        }
    }

    /// The contents of an element with an opacity blend as one image.
    func composite(_ opacity: Float, _ draw: () -> Void) {
        guard opacity < 1 else { return draw() }
        guard opacity > 0 else { return }
        context.saveGState()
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
        guard !SVGViewBox.disablesRendering(node["viewBox"]) else { return }
        let nested = fragment.viewport(of: node, style: style, in: viewport)
        guard nested.frame.width > 0, nested.frame.height > 0 else { return }
        if clipsOverflow(node, style: style) {
            context.clip(to: nested.frame)
        }
        context.concatenate(fragment.contentTransform(of: node, in: nested))
        var inner = self
        inner.viewport = nested.contentSize
        inner.drawChildren(of: node, style: style)
    }

    private func clipsOverflow(_ node: Node, style: ComputedStyle) -> Bool {
        !["visible", "auto"].contains(style["overflow-x"] ?? node["overflow"] ?? "hidden")
    }

    private func drawUse(_ node: Node, style: ComputedStyle) {
        let lengths = lengths(style)
        guard let shown = fragment.instance(of: node, style: style, lengths: lengths),
            let target = shown.instance?.target,
            !resources.masks.contains(ObjectIdentifier(target)),
            !resources.filters.contains(ObjectIdentifier(target))
        else { return }
        context.concatenate(fragment.offset(style, lengths))
        var inner = self
        inner.fragment = shown
        inner.render(target, style: shown.style(of: target, inheriting: style))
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
            ["pixelated", "crisp-edges"].contains(style["image-rendering"]) ? .none : .high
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

    func isVisible(_ style: ComputedStyle) -> Bool { (style["visibility"] ?? "visible") == "visible" }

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

    func fill(_ path: CGPath, style: ComputedStyle, bounds: CGRect) {
        let rule: CGPathFillRule = style["fill-rule"] == "evenodd" ? .evenOdd : .winding
        let opacity = svgOpacity(style["fill-opacity"])
        switch brush("fill", style: style, bounds: bounds) {
        case .none: return
        case .color(let color):
            context.addPath(path)
            context.setFillColor(color.multiplied(by: opacity).cgColor)
            context.drawPath(using: rule == .evenOdd ? .eoFill : .fill)
        case let brush:
            context.saveGState()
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
        var path = path
        // Maps user units to the units of the line width.
        var space = CGAffineTransform.identity
        if style["vector-effect"] == "non-scaling-stroke" {
            // SVG 2 §8.11. The outline is stroked in the coordinate system of the host.
            let current = context.ctm
            guard current.a * current.d - current.b * current.c != 0 else { return }
            space = current.concatenating(host.inverted())
            path = path.copy(using: &space) ?? path
            context.concatenate(space.inverted())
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
            allowsOverflow: true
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
