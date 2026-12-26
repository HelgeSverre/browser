import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform

/// Per-thread guard preventing re-entrant `<svg>` → `<foreignObject>` → `<svg>`
/// cycles across nested `Engine` instances and bounding recursion depth.
private final class ActiveForeignObjects {
    private static let threadKey = "org.browser.svgForeignObjects.active"
    /// Technical guard against pathological deeply nested `<foreignObject>` trees.
    private static let maximumDepth = 16

    var nodes: Set<ObjectIdentifier> = []
    var depth = 0

    static func withGuard<R>(for node: Node, _ body: () -> R) -> R? {
        let dictionary = Thread.current.threadDictionary
        let state = (dictionary[threadKey] as? ActiveForeignObjects) ?? ActiveForeignObjects()
        let id = ObjectIdentifier(node)
        guard state.depth < maximumDepth, state.nodes.insert(id).inserted else { return nil }
        let wasEmpty = state.depth == 0
        if wasEmpty { dictionary[threadKey] = state }
        state.depth += 1
        defer {
            state.depth -= 1
            state.nodes.remove(id)
            if state.depth == 0 { dictionary.removeObject(forKey: threadKey) }
        }
        return body()
    }
}

extension Engine {
    /// Lays out and paints a `<foreignObject>` HTML child subtree into `context`
    /// at `frame.origin` (the caller handles clipping, SVG transforms, opacity,
    /// clip-path, mask, and filters).
    func paintForeignObject(
        _ node: Node,
        style: ComputedStyle,
        frame: CGRect,
        clipsOverflow: Bool,
        in context: CGContext,
        resources: SVGRenderer.Resources,
        rootFontSize: Double,
        scale: Double
    ) {
        guard frame.width > 0, frame.height > 0,
            frame.width.isFinite, frame.height.isFinite,
            scale > 0, scale.isFinite,
            NativeStackLimit().hasSpace
        else { return }

        ActiveForeignObjects.withGuard(for: node) {
            let subEngine = Engine(
                viewport: frame.size,
                sheet: sheet,
                images: images,
                fonts: fonts,
                scale: scale
            )

            // Keep inherited properties (color, font-*, direction, etc.) from
            // the `<foreignObject>` element while resetting its box model so
            // SVG presentation/effect properties are not applied twice.
            var containerStyle = style
            containerStyle["display"] = "block"
            containerStyle["position"] = "static"
            containerStyle["width"] = "\(frame.width)px"
            containerStyle["height"] = "\(frame.height)px"
            for side in ["top", "right", "bottom", "left"] {
                containerStyle["margin-\(side)"] = "0px"
                containerStyle["padding-\(side)"] = "0px"
                containerStyle["border-\(side)-width"] = "0px"
                containerStyle["border-\(side)-style"] = "none"
            }
            containerStyle["background-color"] = "transparent"
            containerStyle["background-image"] = "none"
            containerStyle["overflow-x"] = "visible"
            containerStyle["overflow-y"] = "visible"
            containerStyle["opacity"] = "1"
            containerStyle["transform"] = "none"
            containerStyle["clip-path"] = "none"
            containerStyle["filter"] = "none"
            containerStyle["mask"] = "none"
            containerStyle["mask-image"] = "none"

            let fontParent =
                rootFontSize == 16
                ? nil
                : Box(
                    node: Node(tag: "html"),
                    style: ["font-size": "\(rootFontSize)px"],
                    parent: nil,
                    engine: subEngine
                )
            let rootBox = Box(node: node, style: containerStyle, parent: fontParent, engine: subEngine)
            let skippedTags: Set<String> = [
                "#comment", "head", "meta", "link", "style", "script", "template", "title", "base",
            ]
            let children = node.flatTreeChildren
            let siblings = children.count > 1 ? SiblingStyles() : nil
            for child in children where !skippedTags.contains(child.tag) {
                let childBox = subEngine.build(child, parent: rootBox, siblings: siblings)
                if !childBox.displayKind.isNone {
                    rootBox.children.append(childBox)
                }
            }

            subEngine.layout(rootBox, width: frame.width, height: frame.height)
            let canvasHeight =
                clipsOverflow
                ? frame.height
                : max(frame.height, rootBox.frame.height + max(0, rootBox.overflowExtent.height))
            let painted = subEngine.paint(
                rootBox,
                scroll: 0,
                canvasHeight: canvasHeight,
                scale: scale,
                candidates: [],
                embeddedContentProvider: nil,
                transparent: true
            )
            subEngine.requestPendingFonts()

            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.minY)
            SVGDisplayListPlayer.draw(
                painted.displayList.commands,
                in: context,
                hasImages: &resources.hasImages
            )
            context.restoreGState()
        }
    }
}

/// Minimal `DisplayList` replayer into `SVGRenderer`'s Y-down sRGB `CGContext`.
private enum SVGDisplayListPlayer {
    static func draw(_ commands: [DrawCommand], in context: CGContext, hasImages: inout Bool) {
        var clipDepth = 0
        for command in commands {
            switch command {
            case .fill(let rect, let color, let radii):
                guard color.w > 0, !rect.isEmpty else { continue }
                context.saveGState()
                context.setFillColor(color.cgColor)
                context.addPath(radii.path(in: rect))
                context.fillPath()
                context.restoreGState()

            case .stroke(let rect, let color, let width, let radii):
                guard width > 0, color.w > 0, !rect.isEmpty else { continue }
                context.saveGState()
                context.addPath(radii.path(in: rect))
                if 2 * width < min(rect.width, rect.height) {
                    let inner = rect.insetBy(dx: width, dy: width)
                    context.addPath(radii.inset(from: rect, to: inner).path(in: inner))
                }
                context.setFillColor(color.cgColor)
                context.fillPath(using: .evenOdd)
                context.restoreGState()

            case .shadow:
                // Box shadows are rasterized by the full Rendering module; skipped here.
                continue

            case .text(let string, let font, let color, let origin, let spacing):
                guard color.w > 0, !string.isEmpty else { continue }
                drawText(string, font: font, color: color, origin: origin, spacing: spacing, in: context)

            case .strokedText(let string, let font, let color, let origin, let spacing, let stroke):
                guard !string.isEmpty else { continue }
                drawStrokedText(
                    string,
                    font: font,
                    color: color,
                    origin: origin,
                    spacing: spacing,
                    stroke: stroke,
                    in: context
                )

            case .image(let image, let rect, let sampling):
                guard !rect.isEmpty else { continue }
                hasImages = true
                drawImage(image, in: rect, sampling: sampling, tiled: false, in: context)

            case .tile(let image, let rect, let pattern, let sampling):
                guard !rect.isEmpty, pattern.isValid else { continue }
                hasImages = true
                context.saveGState()
                context.clip(to: rect)
                let tileRect = CGRect(origin: rect.origin, size: pattern.size)
                drawImage(image, in: tileRect, sampling: sampling, tiled: true, in: context)
                context.restoreGState()

            case .gradient(let gradient, let rect):
                guard !rect.isEmpty else { continue }
                drawGradient(gradient, in: rect, in: context)

            case .clip(let rect, let radii):
                context.saveGState()
                context.addPath(radii.path(in: rect))
                context.clip()
                clipDepth += 1

            case .clipOut(let rect, let radii):
                context.saveGState()
                let bounds = context.boundingBoxOfClipPath
                if !bounds.isNull, !bounds.isInfinite {
                    context.addRect(bounds)
                }
                context.addPath(radii.path(in: rect))
                context.clip(using: .evenOdd)
                clipDepth += 1

            case .restore:
                if clipDepth > 0 {
                    context.restoreGState()
                    clipDepth -= 1
                }

            case .group(_, let effects, let children):
                guard effects.opacity > 0 else { continue }
                context.saveGState()
                if let affine = effects.transform.affine {
                    guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else {
                        context.restoreGState()
                        continue
                    }
                    if !affine.isIdentity { context.concatenate(affine) }
                }
                if let clipShape = effects.clipShape {
                    context.addPath(clipShape.path)
                    context.clip(using: clipShape.evenOdd ? .evenOdd : .winding)
                }
                let blend = SVGRenderer.cgBlendMode(from: effects.blendMode.name)
                let needsLayer = effects.opacity < 1 || blend != .normal
                if needsLayer {
                    context.setBlendMode(blend)
                    context.setAlpha(CGFloat(effects.opacity))
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                draw(children, in: context, hasImages: &hasImages)
                if needsLayer {
                    context.endTransparencyLayer()
                }
                context.restoreGState()
            }
        }
        while clipDepth > 0 {
            context.restoreGState()
            clipDepth -= 1
        }
    }

    private static func drawText(
        _ string: String,
        font: CTFont,
        color: Color,
        origin: CGPoint,
        spacing: TextSpacing,
        in context: CGContext
    ) {
        let attributed = attributedText(string, font: font, spacing: spacing, color: color.cgColor)
        let line = CTLineCreateWithAttributedString(attributed)
        context.saveGState()
        context.setShouldSubpixelPositionFonts(true)
        context.setShouldSubpixelQuantizeFonts(false)
        context.setShouldSmoothFonts(false)
        // SVGRenderer's CTM points +y down; flip locally at the baseline for Core Text.
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func drawStrokedText(
        _ string: String,
        font: CTFont,
        color: Color,
        origin: CGPoint,
        spacing: TextSpacing,
        stroke: TextStroke,
        in context: CGContext
    ) {
        func paintFill() {
            guard color.w > 0 else { return }
            drawText(string, font: font, color: color, origin: origin, spacing: spacing, in: context)
        }
        func paintStroke() {
            guard stroke.width > 0, stroke.color.w > 0 else { return }
            let attributed = attributedText(string, font: font, spacing: spacing, color: stroke.color.cgColor)
            let line = CTLineCreateWithAttributedString(attributed)
            context.saveGState()
            context.translateBy(x: origin.x, y: origin.y)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = .zero
            context.setTextDrawingMode(.stroke)
            context.setLineWidth(stroke.width)
            context.setStrokeColor(stroke.color.cgColor)
            CTLineDraw(line, context)
            context.restoreGState()
        }
        if stroke.strokeFirst {
            paintStroke()
            paintFill()
        } else {
            paintFill()
            paintStroke()
        }
    }

    private static func drawImage(
        _ image: CGImage,
        in rect: CGRect,
        sampling: BitmapSampling,
        tiled: Bool,
        in context: CGContext
    ) {
        context.saveGState()
        switch sampling {
        case .pixelated, .crispEdges: context.interpolationQuality = .none
        case .linear: context.interpolationQuality = .low
        case .auto, .cropped, .video: context.interpolationQuality = .high
        }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size), byTiling: tiled)
        context.restoreGState()
    }

    private static func drawGradient(_ gradient: Gradient, in rect: CGRect, in context: CGContext) {
        guard gradient.stops.count >= 2,
            let first = gradient.stops.first?.offset,
            let last = gradient.stops.last?.offset,
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }
        let span = last - first
        let colors =
            gradient.stops.map { stop -> CGColor in
                let c = stop.color
                // Gradient stops are stored premultiplied; CGGradient expects straight alpha.
                let straight = c.w > 0 && c.w < 1 ? Color(c.x / c.w, c.y / c.w, c.z / c.w, c.w) : c
                return straight.cgColor
            } as CFArray
        var locations = gradient.stops.map { span > 0 ? CGFloat(($0.offset - first) / span) : 0 }
        guard let cgGradient = CGGradient(colorsSpace: space, colors: colors, locations: &locations) else {
            return
        }
        context.saveGState()
        context.clip(to: rect)
        let origin = CGPoint(x: rect.minX + gradient.origin.x, y: rect.minY + gradient.origin.y)
        if let direction = gradient.direction {
            let start =
                span > 0
                ? CGPoint(x: origin.x + direction.x * first, y: origin.y + direction.y * first)
                : origin
            let end =
                span > 0
                ? CGPoint(x: origin.x + direction.x * last, y: origin.y + direction.y * last)
                : CGPoint(x: origin.x + direction.x, y: origin.y + direction.y)
            context.drawLinearGradient(
                cgGradient,
                start: start,
                end: end,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else if gradient.conicStartAngle == nil {
            let startRadius = max(0, first)
            let endRadius = max(startRadius, last)
            if gradient.aspectRatio != 1 {
                context.translateBy(x: origin.x, y: origin.y)
                context.scaleBy(x: gradient.aspectRatio, y: 1)
                context.drawRadialGradient(
                    cgGradient,
                    startCenter: .zero,
                    startRadius: startRadius,
                    endCenter: .zero,
                    endRadius: endRadius,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            } else {
                context.drawRadialGradient(
                    cgGradient,
                    startCenter: origin,
                    startRadius: startRadius,
                    endCenter: origin,
                    endRadius: endRadius,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        }
        context.restoreGState()
    }
}
