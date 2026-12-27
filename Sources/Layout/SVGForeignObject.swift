import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform
import simd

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
            subEngine.positionOutOfFlowBoxes(in: rootBox)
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

            case .shadow(let shadow):
                drawShadow(shadow, in: context)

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
                drawTile(image, in: rect, pattern: pattern, sampling: sampling, in: context)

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

            case .group(let bounds, let effects, let children):
                drawGroup(children, bounds: bounds, effects: effects, in: context, hasImages: &hasImages)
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

    private static func drawGroup(
        _ children: [DrawCommand],
        bounds: CGRect,
        effects: GroupEffects,
        in context: CGContext,
        hasImages: inout Bool
    ) {
        guard effects.opacity > 0 else { return }
        if effects.preserves3D {
            let planes = Plane3D.depthSorted(Plane3D.collect(from: children, effects: effects))
            for plane in planes {
                var planeEffects = plane.effects
                planeEffects.transform = plane.transform
                drawGroup(
                    plane.commands,
                    bounds: plane.bounds,
                    effects: planeEffects,
                    in: context,
                    hasImages: &hasImages
                )
            }
            return
        }
        guard !effects.transform.isSingular else { return }
        if effects.hidesBackface, effects.transform.facesBackward { return }

        let blend = SVGRenderer.cgBlendMode(from: effects.blendMode.name)
        guard let affine = effects.transform.affine else {
            drawProjectiveGroup(
                children,
                groupBounds: bounds,
                effects: effects,
                blend: blend,
                in: context,
                hasImages: &hasImages
            )
            return
        }
        guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else { return }

        context.saveGState()
        defer { context.restoreGState() }
        if !affine.isIdentity { context.concatenate(affine) }
        let needsLayer = effects.opacity < 1 || blend != .normal
        let needsOffscreen =
            !effects.filters.isEmpty || effects.mask != nil || effects.backdrop != nil
            || (effects.readsBackdrop && needsLayer)
        if needsOffscreen {
            drawEffectGroup(
                children,
                effects: effects,
                blend: blend,
                in: context,
                hasImages: &hasImages
            )
        } else {
            if let clipShape = effects.clipShape {
                context.addPath(clipShape.path)
                context.clip(using: clipShape.evenOdd ? .evenOdd : .winding)
            }
            if needsLayer {
                context.setBlendMode(blend)
                context.setAlpha(CGFloat(effects.opacity))
                context.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            draw(children, in: context, hasImages: &hasImages)
            if needsLayer {
                context.endTransparencyLayer()
            }
        }
    }

    private static func drawProjectiveGroup(
        _ children: [DrawCommand],
        groupBounds: CGRect,
        effects: GroupEffects,
        blend: CGBlendMode,
        in context: CGContext,
        hasImages: inout Bool
    ) {
        let clipRect = context.boundingBoxOfClipPath
        var localBounds = DrawCommand.paintBounds(of: children) ?? effects.localBounds
        if let backdropArea = effects.backdrop?.area, isFiniteRect(backdropArea) {
            localBounds = localBounds.map { $0.union(backdropArea) } ?? backdropArea
        }
        guard var localRect = localBounds, isFiniteRect(localRect) else { return }
        localRect = effects.filterOutputBounds(for: localRect)
        if !effects.hasSpatialFilters {
            if let mask = effects.mask {
                localRect = localRect.intersection(mask.bounds).intersection(mask.clip)
                guard isFiniteRect(localRect) else { return }
            }
            if let clipShape = effects.clipShape {
                localRect = localRect.intersection(clipShape.path.boundingBoxOfPath)
                guard isFiniteRect(localRect) else { return }
            }
        }
        // Pad by 1 CSS pixel so bilinear edge antialiasing has transparent border samples.
        let paddedLocal = localRect.insetBy(dx: -1, dy: -1)

        var targetRect: CGRect
        if let projected = effects.transform.projectedBounds(of: paddedLocal), isFiniteRect(projected) {
            targetRect = projected
        } else if isFiniteRect(groupBounds) {
            targetRect = groupBounds
        } else if isFiniteRect(clipRect) {
            targetRect = clipRect
        } else {
            return
        }
        if isFiniteRect(clipRect) {
            targetRect = targetRect.intersection(clipRect)
        }
        guard isFiniteRect(targetRect) else { return }

        let targetScale = effectivePixelScale(in: context)
        let centerScale = effects.transform.scale(at: CGPoint(x: localRect.midX, y: localRect.midY))
        let sourceScale = min(
            8,
            max(targetScale, targetScale * min(4, max(1, centerScale.isFinite ? centerScale : 1)))
        )

        guard let targetGrid = rasterGrid(for: targetRect, preferredScale: targetScale),
            let sourceGrid = rasterGrid(for: paddedLocal, preferredScale: sourceScale),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }

        let srcW = sourceGrid.width
        let srcH = sourceGrid.height
        let srcCount = srcW * srcH
        var sourceBytes = [SIMD4<UInt8>](repeating: .zero, count: srcCount)
        let renderedSource = sourceBytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let offscreen = CGContext(
                    data: raw.baseAddress,
                    width: srcW,
                    height: srcH,
                    bitsPerComponent: 8,
                    bytesPerRow: srcW * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            offscreen.translateBy(x: 0, y: CGFloat(srcH))
            offscreen.scaleBy(x: 1, y: -1)
            offscreen.translateBy(x: -sourceGrid.pixelBounds.minX, y: -sourceGrid.pixelBounds.minY)
            offscreen.scaleBy(x: sourceGrid.scale, y: sourceGrid.scale)
            if !effects.filters.isEmpty || effects.mask != nil {
                var localEffects = GroupEffects(opacity: 1, filters: effects.filters)
                localEffects.mask = effects.mask
                localEffects.clipShape = effects.clipShape
                localEffects.localBounds = effects.localBounds
                drawEffectGroup(
                    children,
                    effects: localEffects,
                    blend: .normal,
                    in: offscreen,
                    hasImages: &hasImages
                )
            } else {
                if let clipShape = effects.clipShape {
                    offscreen.addPath(clipShape.path)
                    offscreen.clip(using: clipShape.evenOdd ? .evenOdd : .winding)
                }
                draw(children, in: offscreen, hasImages: &hasImages)
            }
            offscreen.flush()
            return true
        }
        guard renderedSource else { return }

        let h = effects.transform.homography
        guard abs(h.determinant) > 1e-12 else { return }
        let toCSS = simd_double3x3(diagonal: SIMD3(1 / targetGrid.scale, 1 / targetGrid.scale, 1))
        var toSource = simd_double3x3(diagonal: SIMD3(sourceGrid.scale, sourceGrid.scale, 1))
        toSource[2] = SIMD3(-sourceGrid.pixelBounds.minX - 0.5, -sourceGrid.pixelBounds.minY - 0.5, 1)
        let inverse = toSource * h.inverse * toCSS
        let stepX = inverse[0]
        let stepY = inverse[1]
        let start = inverse * SIMD3(targetGrid.pixelBounds.minX + 0.5, targetGrid.pixelBounds.minY + 0.5, 1)

        let dstW = targetGrid.width
        let dstH = targetGrid.height
        let maxX = Double(srcW)
        let maxY = Double(srcH)
        var targetData = Data(count: dstW * dstH * 4)
        targetData.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            var rowStart = start
            for row in 0..<dstH {
                var mapped = rowStart
                let rowOffset = row * dstW
                for column in 0..<dstW {
                    if mapped.z > 1e-12 {
                        let invZ = 1 / mapped.z
                        let u = mapped.x * invZ
                        let v = mapped.y * invZ
                        if u > -1 && v > -1 && u < maxX && v < maxY {
                            let x0 = Int(floor(u))
                            let y0 = Int(floor(v))
                            let fx = Float(u - Double(x0))
                            let fy = Float(v - Double(y0))
                            let x1 = x0 + 1
                            let y1 = y0 + 1
                            let tl =
                                (x0 >= 0 && y0 >= 0 && x0 < srcW && y0 < srcH)
                                ? SIMD4<Float>(sourceBytes[y0 * srcW + x0]) : .zero
                            let tr =
                                (x1 >= 0 && y0 >= 0 && x1 < srcW && y0 < srcH)
                                ? SIMD4<Float>(sourceBytes[y0 * srcW + x1]) : .zero
                            let bl =
                                (x0 >= 0 && y1 >= 0 && x0 < srcW && y1 < srcH)
                                ? SIMD4<Float>(sourceBytes[y1 * srcW + x0]) : .zero
                            let br =
                                (x1 >= 0 && y1 >= 0 && x1 < srcW && y1 < srcH)
                                ? SIMD4<Float>(sourceBytes[y1 * srcW + x1]) : .zero
                            let top = tl + (tr - tl) * fx
                            let bottom = bl + (br - bl) * fx
                            let color = top + (bottom - top) * fy
                            if color.w > 0 {
                                out[rowOffset + column] = SIMD4<UInt8>(
                                    simd_clamp(color, .zero, SIMD4(repeating: 255))
                                        .rounded(.toNearestOrAwayFromZero)
                                )
                            }
                        }
                    }
                    mapped += stepX
                }
                rowStart += stepY
            }
        }
        guard let warped = makeImage(bytes: targetData, width: dstW, height: dstH) else { return }
        context.saveGState()
        context.setBlendMode(blend)
        context.setAlpha(CGFloat(effects.opacity))
        drawImage(warped, in: targetGrid.cssBounds, sampling: .auto, tiled: false, in: context)
        context.restoreGState()
    }

    private static func drawTile(
        _ image: CGImage,
        in rect: CGRect,
        pattern: TilePattern,
        sampling: BitmapSampling,
        in context: CGContext
    ) {
        guard !rect.isEmpty, pattern.isValid, image.width > 0, image.height > 0 else { return }
        var area = rect
        let clipRect = context.boundingBoxOfClipPath
        if isFiniteRect(clipRect) {
            area = area.intersection(clipRect)
        }
        guard let grid = rasterGrid(for: area, preferredScale: effectivePixelScale(in: context)),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }

        let srcW = image.width
        let srcH = image.height
        let srcCount = srcW * srcH
        guard srcCount > 0, srcW <= maximumRasterDimension, srcH <= maximumRasterDimension else { return }
        var srcBytes = [SIMD4<UInt8>](repeating: .zero, count: srcCount)
        let decoded = srcBytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let srcCtx = CGContext(
                    data: raw.baseAddress,
                    width: srcW,
                    height: srcH,
                    bitsPerComponent: 8,
                    bytesPerRow: srcW * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            srcCtx.interpolationQuality = .none
            srcCtx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            srcCtx.flush()
            return true
        }
        guard decoded else { return }

        let useNearest: Bool
        switch sampling {
        case .pixelated, .crispEdges: useNearest = true
        case .auto, .cropped, .linear, .video: useNearest = false
        }
        let s = grid.scale
        let dstW = grid.width
        let dstH = grid.height
        var rgba = Data(count: dstW * dstH * 4)
        rgba.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            for py in 0..<dstH {
                let row = py * dstW
                let y = (grid.pixelBounds.minY + Double(py) + 0.5) / s
                let dy = y - rect.minY
                let ly = dy - floor(dy / pattern.step.height) * pattern.step.height
                if ly >= pattern.size.height { continue }
                let v = ly / pattern.size.height
                for px in 0..<dstW {
                    let x = (grid.pixelBounds.minX + Double(px) + 0.5) / s
                    let dx = x - rect.minX
                    let lx = dx - floor(dx / pattern.step.width) * pattern.step.width
                    if lx >= pattern.size.width { continue }
                    let u = lx / pattern.size.width
                    if useNearest {
                        let ix = min(srcW - 1, max(0, Int(floor(u * Double(srcW)))))
                        let iy = min(srcH - 1, max(0, Int(floor(v * Double(srcH)))))
                        out[row + px] = srcBytes[iy * srcW + ix]
                    } else {
                        let fx = u * Double(srcW) - 0.5
                        let fy = v * Double(srcH) - 0.5
                        let x0 = Int(floor(fx))
                        let y0 = Int(floor(fy))
                        let tx = Float(fx - Double(x0))
                        let ty = Float(fy - Double(y0))
                        let cx0 = min(max(x0, 0), srcW - 1)
                        let cx1 = min(max(x0 + 1, 0), srcW - 1)
                        let cy0 = min(max(y0, 0), srcH - 1)
                        let cy1 = min(max(y0 + 1, 0), srcH - 1)
                        let c00 = SIMD4<Float>(srcBytes[cy0 * srcW + cx0])
                        let c10 = SIMD4<Float>(srcBytes[cy0 * srcW + cx1])
                        let c01 = SIMD4<Float>(srcBytes[cy1 * srcW + cx0])
                        let c11 = SIMD4<Float>(srcBytes[cy1 * srcW + cx1])
                        let top = c00 + (c10 - c00) * tx
                        let bottom = c01 + (c11 - c01) * tx
                        let color = top + (bottom - top) * ty
                        out[row + px] = SIMD4<UInt8>(
                            simd_clamp(color, .zero, SIMD4(repeating: 255))
                                .rounded(.toNearestOrAwayFromZero)
                        )
                    }
                }
            }
        }
        guard let tiledImage = makeImage(bytes: rgba, width: dstW, height: dstH) else { return }
        context.saveGState()
        context.clip(to: rect)
        drawImage(tiledImage, in: grid.cssBounds, sampling: .auto, tiled: false, in: context)
        context.restoreGState()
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
            let firstStop = gradient.stops.first,
            let lastStop = gradient.stops.last,
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }
        if gradient.conicStartAngle != nil || gradient.repeating || gradient.pattern != nil
            || gradient.aspectRatio != 1
        {
            drawRasterizedGradient(gradient, in: rect, in: context)
            return
        }
        let first = firstStop.offset
        let last = lastStop.offset
        let span = last - first
        func straightCGColor(_ c: Color) -> CGColor {
            // Gradient stops are stored premultiplied; CGGradient expects straight alpha.
            let straight = c.w > 0 && c.w < 1 ? Color(c.x / c.w, c.y / c.w, c.z / c.w, c.w) : c
            return straight.cgColor
        }
        let colors: CFArray
        var locations: [CGFloat]
        if span > 0 {
            colors = gradient.stops.map { straightCGColor($0.color) } as CFArray
            locations = gradient.stops.map { CGFloat(($0.offset - first) / span) }
        } else {
            colors = [straightCGColor(firstStop.color), straightCGColor(lastStop.color)] as CFArray
            locations = [0, 1]
        }
        guard let cgGradient = CGGradient(colorsSpace: space, colors: colors, locations: &locations) else {
            return
        }
        context.saveGState()
        context.clip(to: rect)
        let origin = CGPoint(x: rect.minX + gradient.origin.x, y: rect.minY + gradient.origin.y)
        if let direction = gradient.direction {
            let start = CGPoint(x: origin.x + direction.x * first, y: origin.y + direction.y * first)
            let endOffset = span > 0 ? last : first + 1e-3
            let end = CGPoint(x: origin.x + direction.x * endOffset, y: origin.y + direction.y * endOffset)
            context.drawLinearGradient(
                cgGradient,
                start: start,
                end: end,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            let startRadius = max(0, first)
            let endRadius = span > 0 ? max(startRadius, last) : startRadius + 1e-3
            context.drawRadialGradient(
                cgGradient,
                startCenter: origin,
                startRadius: startRadius,
                endCenter: origin,
                endRadius: endRadius,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        context.restoreGState()
    }

    // MARK: - Rasterized effects (box-shadow, conic-gradient, CSS filter)

    /// Technical memory cap per offscreen effect surface inside `<foreignObject>`.
    private static let maximumRasterDimension = 4096

    private static let rgbaBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    private static func effectivePixelScale(in context: CGContext) -> Double {
        let ctm = context.ctm
        let sx = hypot(Double(ctm.a), Double(ctm.b))
        let sy = hypot(Double(ctm.c), Double(ctm.d))
        let raw = max(sx, sy)
        guard raw.isFinite, raw > 0 else { return 1 }
        return min(8, max(0.25, raw))
    }

    private static func isFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty
            && rect.minX.isFinite && rect.minY.isFinite
            && rect.width.isFinite && rect.height.isFinite
            && rect.maxX.isFinite && rect.maxY.isFinite
    }

    private static func rasterGrid(
        for cssRect: CGRect,
        preferredScale: Double
    ) -> (pixelBounds: CGRect, cssBounds: CGRect, width: Int, height: Int, scale: Double)? {
        guard isFiniteRect(cssRect), preferredScale.isFinite, preferredScale > 0 else { return nil }
        var scale = preferredScale
        let maxDim = Double(maximumRasterDimension)
        let scaledW = cssRect.width * scale
        let scaledH = cssRect.height * scale
        guard scaledW.isFinite, scaledH.isFinite else { return nil }
        if max(scaledW, scaledH) > maxDim {
            scale *= maxDim / max(scaledW, scaledH)
        }
        guard scale.isFinite, scale > 0 else { return nil }
        let minX = floor(cssRect.minX * scale)
        let minY = floor(cssRect.minY * scale)
        let maxX = ceil(cssRect.maxX * scale)
        let maxY = ceil(cssRect.maxY * scale)
        let width = Int(maxX - minX)
        let height = Int(maxY - minY)
        guard width > 0, height > 0,
            width <= maximumRasterDimension, height <= maximumRasterDimension
        else { return nil }
        let pixelBounds = CGRect(x: minX, y: minY, width: Double(width), height: Double(height))
        let cssBounds = CGRect(
            x: minX / scale,
            y: minY / scale,
            width: Double(width) / scale,
            height: Double(height) / scale
        )
        return (pixelBounds, cssBounds, width, height, scale)
    }

    private static func makeImage(bytes: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, bytes.count == width * height * 4,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: bytes as CFData)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: rgbaBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func drawShadow(_ shadow: BoxShadow, in context: CGContext) {
        let color = simd_clamp(shadow.color, .zero, SIMD4(repeating: 1))
        guard isFiniteRect(shadow.box), color.w > 0,
            shadow.blur.isFinite, shadow.blur >= 0,
            shadow.offset.width.isFinite, shadow.offset.height.isFinite,
            shadow.spread.isFinite
        else { return }

        let silhouette = shadow.silhouette
        guard shadow.inset || isFiniteRect(silhouette) else { return }

        // Fast exact vector path when blur is zero.
        if shadow.blur == 0 {
            context.saveGState()
            if shadow.inset {
                context.addPath(shadow.radii.path(in: shadow.box))
                context.clip()
                context.addPath(shadow.radii.path(in: shadow.box))
                if !silhouette.isEmpty {
                    context.addPath(shadow.silhouetteRadii.path(in: silhouette))
                }
                context.setFillColor(color.cgColor)
                context.fillPath(using: .evenOdd)
            } else {
                if !shadow.coveredByOpaqueBackground {
                    let clipRect = context.boundingBoxOfClipPath
                    let base = silhouette.union(shadow.box)
                    let outer =
                        isFiniteRect(clipRect)
                        ? clipRect.union(base).insetBy(dx: -2, dy: -2)
                        : base.insetBy(dx: -2, dy: -2)
                    context.addRect(outer)
                    context.addPath(shadow.radii.path(in: shadow.box))
                    context.clip(using: .evenOdd)
                }
                context.setFillColor(color.cgColor)
                context.addPath(shadow.silhouetteRadii.path(in: silhouette))
                context.fillPath()
            }
            context.restoreGState()
            return
        }

        // Blurred outer or inset shadow: Gaussian sigma = blur / 2 (CSS Backgrounds 3 §7.1).
        let scale0 = effectivePixelScale(in: context)
        let padding = ceil(1.5 * min(shadow.blur, Double(maximumRasterDimension))) + 1
        var area = shadow.inset ? shadow.box : silhouette.insetBy(dx: -padding, dy: -padding)
        let clipRect = context.boundingBoxOfClipPath
        if isFiniteRect(clipRect) {
            area = area.intersection(clipRect)
        }
        guard let grid = rasterGrid(for: area, preferredScale: scale0) else { return }
        let s = grid.scale
        let sigma = min(shadow.blur * s * 0.5, Double(max(grid.width, grid.height)) * 2)
        let blurPad = min(Int(ceil(3 * sigma)) + 1, max(grid.width, grid.height) * 2)

        func rasterizeAlphaMask(
            _ shape: CGRect,
            radii: CornerRadii,
            pixelBounds: CGRect,
            width: Int,
            height: Int
        ) -> [Float] {
            var bytes = [UInt8](repeating: 0, count: width * height)
            guard isFiniteRect(shape) else { return [Float](repeating: 0, count: width * height) }
            bytes.withUnsafeMutableBytes { raw in
                guard
                    let maskCtx = CGContext(
                        data: raw.baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                    )
                else { return }
                maskCtx.translateBy(x: 0, y: CGFloat(height))
                maskCtx.scaleBy(x: 1, y: -1)
                maskCtx.translateBy(x: -pixelBounds.minX, y: -pixelBounds.minY)
                maskCtx.scaleBy(x: s, y: s)
                maskCtx.setFillColor(gray: 1, alpha: 1)
                maskCtx.addPath(radii.path(in: shape))
                maskCtx.fillPath()
            }
            let inv255: Float = 1.0 / 255.0
            return bytes.map { Float($0) * inv255 }
        }

        let paddedBounds = grid.pixelBounds.insetBy(dx: -Double(blurPad), dy: -Double(blurPad))
        let paddedW = grid.width + 2 * blurPad
        let paddedH = grid.height + 2 * blurPad
        guard paddedW > 0, paddedH > 0, paddedW <= maximumRasterDimension * 2,
            paddedH <= maximumRasterDimension * 2
        else { return }

        var silhouetteMask = rasterizeAlphaMask(
            silhouette,
            radii: shadow.silhouetteRadii,
            pixelBounds: paddedBounds,
            width: paddedW,
            height: paddedH
        )
        if sigma > 0 {
            blurAlpha(&silhouetteMask, width: paddedW, height: paddedH, sigma: sigma)
        }

        let cutoutMask: [Float]? =
            (!shadow.inset && shadow.coveredByOpaqueBackground)
            ? nil
            : rasterizeAlphaMask(
                shadow.box,
                radii: shadow.radii,
                pixelBounds: grid.pixelBounds,
                width: grid.width,
                height: grid.height
            )

        let ink = SIMD4<Float>(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
        var rgba = Data(count: grid.width * grid.height * 4)
        rgba.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            for y in 0..<grid.height {
                let dstRow = y * grid.width
                let srcRow = (y + blurPad) * paddedW + blurPad
                for x in 0..<grid.width {
                    let amount = min(Float(1), max(Float(0), silhouetteMask[srcRow + x]))
                    let inside = cutoutMask?[dstRow + x] ?? 0
                    let opacity = shadow.inset ? inside * (1 - amount) : (1 - inside) * amount
                    let pixel = simd_clamp(ink * opacity * 255, .zero, SIMD4(repeating: 255))
                        .rounded(.toNearestOrAwayFromZero)
                    out[dstRow + x] = SIMD4<UInt8>(pixel)
                }
            }
        }
        guard let image = makeImage(bytes: rgba, width: grid.width, height: grid.height) else { return }
        drawImage(image, in: grid.cssBounds, sampling: .auto, tiled: false, in: context)
    }

    private static func drawRasterizedGradient(
        _ gradient: Gradient,
        in rect: CGRect,
        in context: CGContext
    ) {
        guard gradient.stops.count >= 2,
            let firstOffset = gradient.stops.first?.offset,
            let lastOffset = gradient.stops.last?.offset
        else { return }

        var area = rect
        let clipRect = context.boundingBoxOfClipPath
        if isFiniteRect(clipRect) {
            area = area.intersection(clipRect)
        }
        guard let grid = rasterGrid(for: area, preferredScale: effectivePixelScale(in: context)) else {
            return
        }
        let s = grid.scale
        let period = lastOffset - firstOffset
        let stops = gradient.stops
        let pattern = gradient.pattern
        let axis = gradient.direction
        let startAngle = gradient.conicStartAngle
        let aspectRatio = gradient.aspectRatio

        var rgba = Data(count: grid.width * grid.height * 4)
        rgba.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            for py in 0..<grid.height {
                let row = py * grid.width
                let y = (grid.pixelBounds.minY + Double(py) + 0.5) / s
                var ly = y - rect.minY
                if let pattern {
                    ly = ly - floor(ly / pattern.step.height) * pattern.step.height
                    if ly >= pattern.size.height { continue }
                }
                let vy = ly - gradient.origin.y
                for px in 0..<grid.width {
                    let x = (grid.pixelBounds.minX + Double(px) + 0.5) / s
                    var lx = x - rect.minX
                    if let pattern {
                        lx = lx - floor(lx / pattern.step.width) * pattern.step.width
                        if lx >= pattern.size.width { continue }
                    }
                    let vx = lx - gradient.origin.x
                    var distance: Double
                    if let startAngle {
                        distance = 0
                        if vx != 0 || vy != 0 {
                            // CSS Images 4: 0 turns is north (12 o'clock), increasing clockwise.
                            var turns = atan2(vx, -vy) * (0.5 / .pi) - startAngle
                            turns -= floor(turns)
                            distance = turns >= 1 ? 0 : turns
                        }
                    } else if let axis {
                        distance = vx * axis.x + vy * axis.y
                    } else {
                        distance = hypot(vx, vy * aspectRatio)
                    }
                    if gradient.repeating, period > 0 {
                        distance -= floor((distance - firstOffset) / period) * period
                    }
                    var last = stops[0]
                    var color = last.color
                    for next in stops.dropFirst() {
                        if distance < next.offset {
                            if distance > last.offset {
                                let t = Float((distance - last.offset) / (next.offset - last.offset))
                                color = last.color + (next.color - last.color) * t
                            }
                            break
                        }
                        last = next
                        color = next.color
                    }
                    let clamped = simd_clamp(color * 255, .zero, SIMD4(repeating: 255))
                        .rounded(.toNearestOrAwayFromZero)
                    out[row + px] = SIMD4<UInt8>(clamped)
                }
            }
        }
        guard let image = makeImage(bytes: rgba, width: grid.width, height: grid.height) else { return }
        context.saveGState()
        context.clip(to: rect)
        drawImage(image, in: grid.cssBounds, sampling: .auto, tiled: false, in: context)
        context.restoreGState()
    }

    private static func drawEffectGroup(
        _ children: [DrawCommand],
        effects: GroupEffects,
        blend: CGBlendMode,
        in context: CGContext,
        hasImages: inout Bool
    ) {
        let clipRect = context.boundingBoxOfClipPath
        var combinedBounds = DrawCommand.paintBounds(of: children) ?? effects.localBounds
        if let backdropArea = effects.backdrop?.area, isFiniteRect(backdropArea) {
            combinedBounds = combinedBounds.map { $0.union(backdropArea) } ?? backdropArea
        }
        let baseBounds: CGRect
        if let combinedBounds, isFiniteRect(combinedBounds) {
            baseBounds = combinedBounds
        } else if effects.generatesPixelsWithoutInput, isFiniteRect(clipRect) {
            baseBounds = clipRect
        } else {
            return
        }

        // Expand bounds conservatively across all spatial filters in local CSS coordinates.
        let extentCap = Double(maximumRasterDimension)
        var expanded = baseBounds
        for operation in effects.filters {
            switch operation {
            case .colorMatrix:
                break
            case .blur(let radius) where radius > 0 && radius.isFinite:
                let margin = ceil(3 * min(radius, extentCap))
                expanded = expanded.insetBy(dx: -margin, dy: -margin)
            case .blur:
                break
            case .dropShadow, .shadows:
                for shadow in operation.castShadows where shadow.color.w > 0 {
                    guard shadow.offset.width.isFinite, shadow.offset.height.isFinite,
                        shadow.blur.isFinite
                    else { continue }
                    let dx = min(max(shadow.offset.width, -extentCap), extentCap)
                    let dy = min(max(shadow.offset.height, -extentCap), extentCap)
                    let margin = ceil(3 * min(max(0, shadow.blur), extentCap)) + 1
                    let cast = expanded.offsetBy(dx: dx, dy: dy).insetBy(dx: -margin, dy: -margin)
                    if isFiniteRect(cast) { expanded = expanded.union(cast) }
                }
            case .svgFilter(let graph):
                let region = graph.resolvedRegion(
                    for: baseBounds,
                    userOrigin: baseBounds.origin,
                    scale: 1
                )
                if isFiniteRect(region) {
                    expanded = expanded.union(region)
                }
            }
        }
        if !effects.hasSpatialFilters {
            if let mask = effects.mask {
                expanded = expanded.intersection(mask.bounds).intersection(mask.clip)
                guard isFiniteRect(expanded) else { return }
            }
            if let clipShape = effects.clipShape {
                expanded = expanded.intersection(clipShape.path.boundingBoxOfPath)
                guard isFiniteRect(expanded) else { return }
            }
        }
        if isFiniteRect(clipRect) {
            let safeClip = clipRect.insetBy(dx: -min(expanded.width, 256), dy: -min(expanded.height, 256))
            if isFiniteRect(safeClip) {
                let clipped = expanded.intersection(safeClip)
                if isFiniteRect(clipped) { expanded = clipped }
            }
        }

        let preferredScale = effectivePixelScale(in: context)
        guard let grid = rasterGrid(for: expanded, preferredScale: preferredScale),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }
        let s = grid.scale
        let width = grid.width
        let height = grid.height
        let count = width * height

        // Filter Effects 2 §2: capture and filter the pixels behind `backdrop.area` before painting children.
        let filteredBackdrop: (image: CGImage, cssBounds: CGRect, area: CGRect, radii: CornerRadii)?
        if let backdrop = effects.backdrop, isFiniteRect(backdrop.area) {
            filteredBackdrop = rasterizeBackdrop(backdrop, in: context, preferredScale: preferredScale)
        } else {
            filteredBackdrop = nil
        }

        var bytes = [SIMD4<UInt8>](repeating: .zero, count: count)
        let drew = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let offscreen = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            offscreen.translateBy(x: 0, y: CGFloat(height))
            offscreen.scaleBy(x: 1, y: -1)
            offscreen.translateBy(x: -grid.pixelBounds.minX, y: -grid.pixelBounds.minY)
            offscreen.scaleBy(x: s, y: s)
            if let backdrop = filteredBackdrop {
                offscreen.saveGState()
                offscreen.addPath(backdrop.radii.path(in: backdrop.area))
                offscreen.clip()
                drawImage(
                    backdrop.image,
                    in: backdrop.cssBounds,
                    sampling: .auto,
                    tiled: false,
                    in: offscreen
                )
                offscreen.restoreGState()
            }
            draw(children, in: offscreen, hasImages: &hasImages)
            offscreen.flush()
            return true
        }
        guard drew else { return }

        let inv255: Float = 1.0 / 255.0
        var buffer = bytes.map { SIMD4<Float>($0) * inv255 }
        let referenceBox = CGRect(
            x: baseBounds.minX * s,
            y: baseBounds.minY * s,
            width: baseBounds.width * s,
            height: baseBounds.height * s
        )
        if !effects.filters.isEmpty {
            applyFilterOperations(
                effects.filters,
                to: &buffer,
                width: width,
                height: height,
                pixelBounds: grid.pixelBounds,
                referenceBox: referenceBox,
                scale: s,
                mirrorsEdges: false
            )
        }

        if let mask = effects.mask {
            let maskAlpha = rasterizeGroupMask(
                mask,
                pixelBounds: grid.pixelBounds,
                width: width,
                height: height,
                scale: s,
                hasImages: &hasImages
            )
            if maskAlpha.count == count {
                for i in 0..<count {
                    buffer[i] *= Float(maskAlpha[i]) * inv255
                }
            }
        }

        var outBytes = Data(count: count * 4)
        outBytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            for i in 0..<count {
                let scaled = simd_clamp(buffer[i] * 255, .zero, SIMD4(repeating: 255))
                    .rounded(.toNearestOrAwayFromZero)
                out[i] = SIMD4<UInt8>(scaled)
            }
        }
        guard let image = makeImage(bytes: outBytes, width: width, height: height) else { return }
        context.saveGState()
        if let clipShape = effects.clipShape {
            context.addPath(clipShape.path)
            context.clip(using: clipShape.evenOdd ? .evenOdd : .winding)
        }
        context.setBlendMode(blend)
        context.setAlpha(CGFloat(effects.opacity))
        drawImage(image, in: grid.cssBounds, sampling: .auto, tiled: false, in: context)
        context.restoreGState()
    }

    private static func applyFilterOperations(
        _ filters: [FilterOperation],
        to buffer: inout [SIMD4<Float>],
        width: Int,
        height: Int,
        pixelBounds: CGRect,
        referenceBox: CGRect,
        scale: Double,
        mirrorsEdges: Bool
    ) {
        let count = width * height
        guard count > 0, buffer.count == count else { return }
        var scratch = [SIMD4<Float>](repeating: .zero, count: count)
        for operation in filters {
            switch operation {
            case .colorMatrix(let matrix):
                for i in 0..<count where buffer[i].w > 0 {
                    let result = matrix * buffer[i]
                    let alpha = min(Float(1), max(Float(0), result.w))
                    buffer[i] = simd_clamp(result, .zero, SIMD4(repeating: alpha))
                }

            case .blur(let radius) where radius > 0 && radius.isFinite:
                let sigma = min(radius * scale, Double(max(width, height)) * 2)
                if sigma > 0 {
                    blurRGBA(
                        &buffer,
                        scratch: &scratch,
                        width: width,
                        height: height,
                        sigma: sigma,
                        mirrorsEdges: mirrorsEdges
                    )
                }

            case .blur:
                break

            case .dropShadow, .shadows:
                let caster = buffer.map(\.w)
                if case .shadows = operation {
                    for i in 0..<count { buffer[i] = .zero }
                }
                for shadow in operation.castShadows {
                    compositeCastShadow(
                        shadow,
                        castBy: caster,
                        under: &buffer,
                        scratch: &scratch,
                        width: width,
                        height: height,
                        scale: scale
                    )
                }

            case .svgFilter(let graph):
                graph.evaluate(
                    buffer: &buffer,
                    width: width,
                    height: height,
                    surfaceBounds: pixelBounds,
                    referenceBox: referenceBox,
                    userOrigin: referenceBox.origin,
                    scale: scale
                )
            }
        }
    }

    private static func rasterizeBackdrop(
        _ backdrop: BackdropFilter,
        in context: CGContext,
        preferredScale: Double
    ) -> (image: CGImage, cssBounds: CGRect, area: CGRect, radii: CornerRadii)? {
        let ctm = context.ctm
        let det = ctm.a * ctm.d - ctm.b * ctm.c
        guard abs(det) > 1e-12, det.isFinite,
            context.width > 0, context.height > 0,
            let grid = rasterGrid(for: backdrop.area, preferredScale: preferredScale),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let invCtm = ctm.inverted()
        guard invCtm.a.isFinite, invCtm.b.isFinite, invCtm.c.isFinite,
            invCtm.d.isFinite, invCtm.tx.isFinite, invCtm.ty.isFinite
        else { return nil }

        context.flush()
        guard let snapshot = context.makeImage() else { return nil }

        let s = grid.scale
        let width = grid.width
        let height = grid.height
        let count = width * height
        var bytes = [SIMD4<UInt8>](repeating: .zero, count: count)
        let sampled = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let offscreen = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            offscreen.translateBy(x: 0, y: CGFloat(height))
            offscreen.scaleBy(x: 1, y: -1)
            offscreen.translateBy(x: -grid.pixelBounds.minX, y: -grid.pixelBounds.minY)
            offscreen.scaleBy(x: s, y: s)
            offscreen.concatenate(invCtm)
            offscreen.interpolationQuality = .high
            offscreen.draw(
                snapshot,
                in: CGRect(x: 0, y: 0, width: context.width, height: context.height)
            )
            offscreen.flush()
            return true
        }
        guard sampled else { return nil }

        let inv255: Float = 1.0 / 255.0
        var buffer = bytes.map { SIMD4<Float>($0) * inv255 }
        let referenceBox = CGRect(
            x: backdrop.area.minX * s,
            y: backdrop.area.minY * s,
            width: backdrop.area.width * s,
            height: backdrop.area.height * s
        )
        applyFilterOperations(
            backdrop.filters,
            to: &buffer,
            width: width,
            height: height,
            pixelBounds: grid.pixelBounds,
            referenceBox: referenceBox,
            scale: s,
            mirrorsEdges: true
        )

        var outBytes = Data(count: count * 4)
        outBytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self)
            for i in 0..<count {
                let scaled = simd_clamp(buffer[i] * 255, .zero, SIMD4(repeating: 255))
                    .rounded(.toNearestOrAwayFromZero)
                out[i] = SIMD4<UInt8>(scaled)
            }
        }
        guard let image = makeImage(bytes: outBytes, width: width, height: height) else { return nil }
        return (image: image, cssBounds: grid.cssBounds, area: backdrop.area, radii: backdrop.radii)
    }

    private static func rasterizeGroupMask(
        _ mask: GroupMask,
        pixelBounds: CGRect,
        width: Int,
        height: Int,
        scale: Double,
        hasImages: inout Bool
    ) -> [UInt8] {
        let count = width * height
        guard count > 0 else { return [] }
        guard let layers = mask.layers, !layers.isEmpty else {
            guard !mask.clip.isNull, !mask.clip.isEmpty, !mask.commands.isEmpty else {
                return [UInt8](repeating: 0, count: count)
            }
            return rasterizeMaskAlpha(
                mask.clippedCommands,
                isLuminance: false,
                pixelBounds: pixelBounds,
                width: width,
                height: height,
                scale: scale,
                hasImages: &hasImages
            )
        }
        var accumulated = rasterizeMaskAlpha(
            layers[0].clippedCommands,
            isLuminance: layers[0].isLuminance,
            pixelBounds: pixelBounds,
            width: width,
            height: height,
            scale: scale,
            hasImages: &hasImages
        )
        for layer in layers.dropFirst() {
            let source = rasterizeMaskAlpha(
                layer.clippedCommands,
                isLuminance: layer.isLuminance,
                pixelBounds: pixelBounds,
                width: width,
                height: height,
                scale: scale,
                hasImages: &hasImages
            )
            // CSS Masking 1 §7.10 (`subtract` is Porter-Duff `source-out`).
            for i in 0..<count {
                let s = Float(source[i]) / 255
                let d = Float(accumulated[i]) / 255
                let out: Float
                switch layer.composite {
                case .add:
                    out = s + d * (1 - s)
                case .subtract:
                    out = s * (1 - d)
                case .intersect:
                    out = s * d
                case .exclude:
                    out = s * (1 - d) + d * (1 - s)
                }
                accumulated[i] = UInt8(min(255, max(0, (out * 255).rounded(.toNearestOrAwayFromZero))))
            }
        }
        return accumulated
    }

    private static func rasterizeMaskAlpha(
        _ commands: [DrawCommand],
        isLuminance: Bool,
        pixelBounds: CGRect,
        width: Int,
        height: Int,
        scale: Double,
        hasImages: inout Bool
    ) -> [UInt8] {
        let count = width * height
        guard !commands.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return [UInt8](repeating: 0, count: count)
        }
        var bytes = [SIMD4<UInt8>](repeating: .zero, count: count)
        let drew = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let offscreen = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            offscreen.translateBy(x: 0, y: CGFloat(height))
            offscreen.scaleBy(x: 1, y: -1)
            offscreen.translateBy(x: -pixelBounds.minX, y: -pixelBounds.minY)
            offscreen.scaleBy(x: scale, y: scale)
            draw(commands, in: offscreen, hasImages: &hasImages)
            offscreen.flush()
            return true
        }
        guard drew else { return [UInt8](repeating: 0, count: count) }
        if !isLuminance {
            return bytes.map(\.w)
        }
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return bytes.map { pixel in
            let a = pixel.w
            guard a > 0 else { return 0 }
            let alpha = Double(a)
            let r = linearize(Double(pixel.x) / alpha)
            let g = linearize(Double(pixel.y) / alpha)
            let b = linearize(Double(pixel.z) / alpha)
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            return UInt8(min(255, max(0, (luminance * alpha).rounded(.toNearestOrAwayFromZero))))
        }
    }

    private static func compositeCastShadow(
        _ shadow: CastShadow,
        castBy caster: [Float],
        under buffer: inout [SIMD4<Float>],
        scratch: inout [SIMD4<Float>],
        width: Int,
        height: Int,
        scale: Double
    ) {
        let color = simd_clamp(shadow.color, .zero, SIMD4(repeating: 1))
        guard color.w > 0, shadow.offset.width.isFinite, shadow.offset.height.isFinite else { return }
        let dx = shadow.offset.width * scale
        let dy = shadow.offset.height * scale
        guard dx.isFinite, dy.isFinite,
            abs(dx) <= Double(width) + 1, abs(dy) <= Double(height) + 1
        else { return }
        var alpha = caster
        if shadow.blur.isFinite, shadow.blur > 0 {
            let sigma = min(shadow.blur * scale, Double(max(width, height)) * 2)
            if sigma > 0 {
                blurAlpha(&alpha, width: width, height: height, sigma: sigma)
            }
        }
        let premul = SIMD4<Float>(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
        for y in 0..<height {
            let row = y * width
            let srcY = Double(y) - dy
            guard srcY >= -1, srcY < Double(height) else {
                for x in 0..<width { scratch[row + x] = buffer[row + x] }
                continue
            }
            let y0 = Int(floor(srcY))
            let fy = Float(srcY - Double(y0))
            let wy0 = 1 - fy
            for x in 0..<width {
                let src = buffer[row + x]
                let srcX = Double(x) - dx
                guard srcX >= -1, srcX < Double(width) else {
                    scratch[row + x] = src
                    continue
                }
                let x0 = Int(floor(srcX))
                let fx = Float(srcX - Double(x0))
                let wx0 = 1 - fx
                var a: Float = 0
                if y0 >= 0 && y0 < height {
                    let r0 = y0 * width
                    if x0 >= 0 && x0 < width { a += alpha[r0 + x0] * (wx0 * wy0) }
                    if x0 + 1 >= 0 && x0 + 1 < width { a += alpha[r0 + x0 + 1] * (fx * wy0) }
                }
                if y0 + 1 >= 0 && y0 + 1 < height {
                    let r1 = (y0 + 1) * width
                    if x0 >= 0 && x0 < width { a += alpha[r1 + x0] * (wx0 * fy) }
                    if x0 + 1 >= 0 && x0 + 1 < width { a += alpha[r1 + x0 + 1] * (fx * fy) }
                }
                scratch[row + x] = src + premul * a * (1 - src.w)
            }
        }
        swap(&buffer, &scratch)
    }

    private static func boxWindows(sigma: Double) -> [(left: Int, right: Int)] {
        let d = max(1, Int(floor(sigma * 3.0 * sqrt(2.0 * .pi) / 4.0 + 0.5)))
        let half = d / 2
        return d % 2 == 1
            ? [(half, half), (half, half), (half, half)]
            : [(half, half - 1), (half - 1, half), (half, half)]
    }

    private static func mirroredIndex(_ index: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let period = 2 * count
        var wrapped = index % period
        if wrapped < 0 { wrapped += period }
        return wrapped < count ? wrapped : period - 1 - wrapped
    }

    private static func blurRGBA(
        _ source: inout [SIMD4<Float>],
        scratch: inout [SIMD4<Float>],
        width: Int,
        height: Int,
        sigma: Double,
        mirrorsEdges: Bool = false
    ) {
        if sigma <= directGaussianMaxSigma {
            if !mirrorsEdges {
                gaussianBlur(source: &source, scratch: &scratch, width: width, height: height, sigma: sigma)
                return
            }
            let weights = gaussianWeights(sigma: sigma)
            guard weights.count > 1 else { return }
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = source[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        sum += source[row + mirroredIndex(x - k, count: width)] * w
                        sum += source[row + mirroredIndex(x + k, count: width)] * w
                    }
                    scratch[row + x] = sum
                }
            }
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = scratch[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        sum += scratch[mirroredIndex(y - k, count: height) * width + x] * w
                        sum += scratch[mirroredIndex(y + k, count: height) * width + x] * w
                    }
                    source[row + x] = sum
                }
            }
            return
        }
        let passes = boxWindows(sigma: sigma)
        let pad =
            mirrorsEdges
            ? passes.reduce(0) { $0 + max($1.left, $1.right) }
            : min(passes[1].left + passes[2].left, max(width, height) * 2)
        var line = [SIMD4<Float>](repeating: .zero, count: max(width, height) + 2 * pad)
        var out = line
        func runLine(count: Int, left: Int, right: Int) {
            let invWidth = 1.0 / Double(left + right + 1)
            var sum = SIMD4<Double>.zero
            for j in 0...min(right, count - 1) { sum += SIMD4<Double>(line[j]) }
            for i in 0..<count {
                out[i] = SIMD4<Float>(sum * invWidth)
                let leaving = i - left
                if leaving >= 0 && leaving < count { sum -= SIMD4<Double>(line[leaving]) }
                let entering = i + right + 1
                if entering >= 0 && entering < count { sum += SIMD4<Double>(line[entering]) }
            }
        }
        let paddedW = width + 2 * pad
        for y in 0..<height {
            let row = y * width
            for i in 0..<pad {
                line[i] = mirrorsEdges ? source[row + mirroredIndex(i - pad, count: width)] : .zero
            }
            for x in 0..<width { line[pad + x] = source[row + x] }
            for i in (pad + width)..<paddedW {
                line[i] = mirrorsEdges ? source[row + mirroredIndex(i - pad, count: width)] : .zero
            }
            for (left, right) in passes {
                runLine(count: paddedW, left: left, right: right)
                swap(&line, &out)
            }
            for x in 0..<width { scratch[row + x] = line[pad + x] }
        }
        let paddedH = height + 2 * pad
        for x in 0..<width {
            for i in 0..<pad {
                line[i] = mirrorsEdges ? scratch[mirroredIndex(i - pad, count: height) * width + x] : .zero
            }
            for y in 0..<height { line[pad + y] = scratch[y * width + x] }
            for i in (pad + height)..<paddedH {
                line[i] = mirrorsEdges ? scratch[mirroredIndex(i - pad, count: height) * width + x] : .zero
            }
            for (left, right) in passes {
                runLine(count: paddedH, left: left, right: right)
                swap(&line, &out)
            }
            for y in 0..<height { source[y * width + x] = line[pad + y] }
        }
    }

    private static func blurAlpha(_ source: inout [Float], width: Int, height: Int, sigma: Double) {
        var scratch = [Float](repeating: 0, count: source.count)
        if sigma <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigma)
            guard weights.count > 1 else { return }
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = source[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if x - k >= 0 { sum += source[row + x - k] * w }
                        if x + k < width { sum += source[row + x + k] * w }
                    }
                    scratch[row + x] = sum
                }
            }
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = scratch[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if y - k >= 0 { sum += scratch[(y - k) * width + x] * w }
                        if y + k < height { sum += scratch[(y + k) * width + x] * w }
                    }
                    source[row + x] = sum
                }
            }
            return
        }
        let passes = boxWindows(sigma: sigma)
        let pad = min(passes[1].left + passes[2].left, max(width, height) * 2)
        var line = [Float](repeating: 0, count: max(width, height) + 2 * pad)
        var out = line
        func runLine(count: Int, left: Int, right: Int) {
            let invWidth = 1.0 / Double(left + right + 1)
            var sum = 0.0
            for j in 0...min(right, count - 1) { sum += Double(line[j]) }
            for i in 0..<count {
                out[i] = Float(sum * invWidth)
                let leaving = i - left
                if leaving >= 0 && leaving < count { sum -= Double(line[leaving]) }
                let entering = i + right + 1
                if entering >= 0 && entering < count { sum += Double(line[entering]) }
            }
        }
        let paddedW = width + 2 * pad
        for y in 0..<height {
            let row = y * width
            for i in 0..<pad { line[i] = 0 }
            for x in 0..<width { line[pad + x] = source[row + x] }
            for i in (pad + width)..<paddedW { line[i] = 0 }
            for (left, right) in passes {
                runLine(count: paddedW, left: left, right: right)
                swap(&line, &out)
            }
            for x in 0..<width { scratch[row + x] = line[pad + x] }
        }
        let paddedH = height + 2 * pad
        for x in 0..<width {
            for i in 0..<pad { line[i] = 0 }
            for y in 0..<height { line[pad + y] = scratch[y * width + x] }
            for i in (pad + height)..<paddedH { line[i] = 0 }
            for (left, right) in passes {
                runLine(count: paddedH, left: left, right: right)
                swap(&line, &out)
            }
            for y in 0..<height { source[y * width + x] = line[pad + y] }
        }
    }
}
