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

    static func rasterize(
        _ fragment: SVGBounds,
        scale: Double,
        currentColor: Color,
        contentSize: CGSize? = nil,
        stretches: Bool = false,
        appliesRootOpacity: Bool = false
    ) -> (bitmap: CGImage, hasImages: Bool)? {
        let node = fragment.root
        let size = fragment.rootSize
        guard node.tag == "svg", let context = makeContext(size, scaleX: scale, scaleY: scale) else {
            return nil
        }
        let resources = Resources(currentColor: currentColor)
        let host = context.ctm
        // Without a viewBox a standalone image is scaled from its declared dimensions.
        let content = contentSize ?? size
        let declared = SVGViewBox(node["viewBox"])
        let viewBox = declared ?? SVGViewBox(x: 0, y: 0, width: content.width, height: content.height)
        guard viewBox.width > 0, viewBox.height > 0 else { return nil }
        context.concatenate(
            SVGImage.viewportTransform(
                viewBox,
                to: size,
                preserveAspectRatio: declared == nil && stretches ? "none" : node["preserveAspectRatio"]
            )
        )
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
        return context.makeImage().map { ($0, resources.hasImages) }
    }

    /// SVG 2 §8.4. The initial coordinate system uses CSS pixels. Only
    /// the bitmap allocation rounds up, never the viewport for viewBox.
    private static func makeContext(_ size: CGSize, scaleX: Double, scaleY: Double) -> CGContext? {
        guard let width = Int(exactly: (size.width * scaleX).rounded(.up)), width > 0,
            let height = Int(exactly: (size.height * scaleY).rounded(.up)), height > 0,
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

    private func render(_ node: Node, style: [String: String]) {
        guard stack.hasSpace, style["display"] != "none" else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if node["transform"] != nil { context.concatenate(SVGImage.transform(of: node)) }
        composite(svgOpacity(style["opacity"])) { drawContents(of: node, style: style) }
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

    private func drawContents(of node: Node, style: [String: String]) {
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

    private func drawChildren(of node: Node, style: [String: String]) {
        for child in node.renderedSVGChildren {
            render(child, style: fragment.style(of: child, inheriting: style))
        }
    }

    /// SVG 2 §8.2. A nested viewport clips its contents unless they may overflow.
    private func drawViewport(_ node: Node, style: [String: String]) {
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

    private func clipsOverflow(_ node: Node, style: [String: String]) -> Bool {
        !["visible", "auto"].contains(style["overflow-x"] ?? node["overflow"] ?? "hidden")
    }

    private func drawUse(_ node: Node, style: [String: String]) {
        let lengths = lengths(style)
        guard let shown = fragment.instance(of: node, style: style, lengths: lengths),
            let target = shown.instance?.target
        else { return }
        context.concatenate(fragment.offset(style, lengths))
        var inner = self
        inner.fragment = shown
        inner.render(target, style: shown.style(of: target, inheriting: style))
    }

    private func drawImage(_ node: Node, style: [String: String]) {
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

    func isVisible(_ style: [String: String]) -> Bool { (style["visibility"] ?? "visible") == "visible" }

    func lengths(_ style: [String: String]) -> SVGLengthContext {
        SVGLengthContext(viewport: viewport, lengths: fragment.lengths(style))
    }

    private func drawShape(_ node: Node, style: [String: String]) {
        guard isVisible(style) else { return }
        // Only a dash pattern depends on where the outline starts.
        let isDashed = (style["stroke-dasharray"] ?? "none") != "none"
        let path =
            isDashed
            ? SVGImage.measurablePath(for: node, style: style, lengths: lengths(style))
            : SVGImage.path(for: node, style: style, lengths: lengths(style))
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
        }
    }

    /// SVG 2 §13.8. The stroke covers the fill unless `paint-order` puts it first.
    func paint(_ style: [String: String], fill: () -> Void, stroke: () -> Void) {
        let order = splitWhitespace(style["paint-order"] ?? "")
        let strokesFirst = order.firstIndex(of: "stroke").map { $0 < order.firstIndex(of: "fill") ?? .max }
        if strokesFirst == true {
            stroke()
            fill()
        } else {
            fill()
            stroke()
        }
    }

    func fill(_ path: CGPath, style: [String: String], bounds: CGRect) {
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

    func stroke(_ path: CGPath, of node: Node?, style: [String: String], bounds: CGRect) {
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
    func brush(_ property: String, style: [String: String], bounds: CGRect) -> SVGBrush {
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

    private func color(_ text: String, style: [String: String]) -> SVGBrush {
        switch CSSPaintValue(text) {
        case .color(let color): .color(color)
        case .currentColor: .color(style["color"].flatMap(parseColor) ?? resources.currentColor)
        default: .none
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
        // A few tiles are painted in place. More of them repeat one bitmap, which is then
        // smaller than the area.
        if across * down > 4 {
            let scale = CGSize(
                width: hypot(context.ctm.a, context.ctm.b),
                height: hypot(context.ctm.c, context.ctm.d)
            )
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
                context.translateBy(
                    x: tile.minX + (columns + Double(column)) * tile.width,
                    y: tile.minY + (rows + Double(row)) * tile.height
                )
                context.clip(to: CGRect(origin: .zero, size: tile.size))
                drawTile(of: pattern, in: context)
                context.restoreGState()
            }
        }
        context.endTransparencyLayer()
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
        let result = SVGRenderer.rasterize(
            SVGBounds(box, size: size, in: nil, engine: self),
            scale: scale,
            currentColor: box.color
        )
        box.image = result.map { DecodedImage(bitmap: $0.bitmap, naturalSize: size) }
        box.dependsOnSVGImages = result?.hasImages == true
        // Text inside an SVG fragment takes no part in layout, which requests other fonts.
        requestPendingFonts()
    }
}
