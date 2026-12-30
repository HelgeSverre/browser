import CSS
import CoreGraphics
import Foundation
import Graphics
import Platform

extension Box {
    func cornerRadii(in size: CGSize, slice: InlineSlice = .whole) -> CornerRadii {
        guard hasBorderRadius, size.width > 0, size.height > 0 else { return .zero }
        // Corners describe a curve inside the resolved box. Keep fractional radii
        // through fitting and paint, including values smaller than a layout unit.
        let lengths = self.lengths
        func corner(_ key: String) -> CGSize {
            guard let value = style[key] else { return .zero }
            let pair = splitWhitespace(value)
            guard let horizontal = pair.first, let vertical = pair.last,
                let x = lengths.resolve(horizontal, basis: size.width),
                let y = lengths.resolve(vertical, basis: size.height)
            else { return .zero }
            return CGSize(width: max(0, x), height: max(0, y))
        }
        return CornerRadii(
            topLeft: slice.start ? corner("border-top-left-radius") : .zero,
            topRight: slice.end ? corner("border-top-right-radius") : .zero,
            bottomRight: slice.end ? corner("border-bottom-right-radius") : .zero,
            bottomLeft: slice.start ? corner("border-bottom-left-radius") : .zero
        ).fitted(to: size)
    }

    /// Fast-path physical border width using typed `BorderStorage` (`0=top, 1=right, 2=bottom, 3=left`).
    func borderWidth(side: Int, scale: Double) -> Double {
        let typed = style.borderStyleAndWidth(side: side)
        if let lineStyle = typed.style {
            guard lineStyle.drawsBorder else { return 0 }
            let width: Double
            if let dim = typed.width {
                switch dim {
                case .thin: width = 1
                case .medium: width = 3
                case .thick: width = 5
                default: width = dim.pixelValue ?? lengths.resolve(dim, basis: 0) ?? 0
                }
            } else {
                let widthKey = Self.borderWidthKeys[side]
                let value = style[widthKey] ?? ""
                width = Self.resolveBorderWidthString(value) { self.lengths }
            }
            return width > 0 ? max(1, floor(width * scale)) / scale : 0
        }
        return borderWidth(
            styleKey: Self.borderStyleKeys[side],
            widthKey: Self.borderWidthKeys[side],
            scale: scale
        )
    }

    private static let borderStyleKeys = [
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
    ]
    private static let borderWidthKeys = [
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    ]

    private static func resolveBorderWidthString(_ value: String, lengths: () -> CSSLength) -> Double {
        switch value {
        case "", "medium": return 3
        case "thin": return 1
        case "thick": return 5
        default:
            if value.hasSuffix("px"), let pixels = Double(value.dropLast(2)), pixels.isFinite {
                return pixels
            }
            if value == "0" { return 0 }
            switch value.lowercased() {
            case "thin": return 1
            case "medium": return 3
            case "thick": return 5
            default: return lengths().resolve(value, basis: 0) ?? 0
            }
        }
    }

    /// CSS Values §6 snaps positive widths to at least one device pixel.
    func borderWidth(styleKey: String, widthKey: String, scale: Double) -> Double {
        guard let rawStyle = style[styleKey], !rawStyle.isEmpty,
            rawStyle != "none", rawStyle != "hidden"
        else { return 0 }
        let borderStyle = rawStyle.lowercased()
        guard borderStyle != "none", borderStyle != "hidden" else { return 0 }
        let width = Self.resolveBorderWidthString(style[widthKey] ?? "") { self.lengths }
        return width > 0 ? max(1, floor(width * scale)) / scale : 0
    }

    /// CSS Values §6 snaps positive widths to at least one device pixel.
    func borderWidth(_ prefix: String, scale: Double) -> Double {
        if prefix == "outline" {
            return borderWidth(styleKey: "outline-style", widthKey: "outline-width", scale: scale)
        }
        return borderWidth(styleKey: prefix + "-style", widthKey: prefix + "-width", scale: scale)
    }

    func paintBorder(
        in rect: CGRect,
        radii: CornerRadii,
        slice: InlineSlice = .whole,
        viewport: CGRect,
        scale: Double,
        images: [String: DecodedImage] = [:],
        commands: inout [DrawCommand]
    ) {
        if paintBorderImage(
            in: rect,
            slice: slice,
            viewport: viewport,
            scale: scale,
            images: images,
            commands: &commands
        ) {
            return
        }
        let border = slice.edges(self.border)
        guard border.horizontal + border.vertical > 0 else { return }
        func side(styleKey: String, colorKey: String, width: Double) -> BorderSide {
            BorderSide(
                width: width,
                style: self[styleKey].lowercased(),
                color: resolvedColor(colorKey) ?? color
            )
        }
        let top = side(styleKey: "border-top-style", colorKey: "border-top-color", width: border.top)
        let right = side(styleKey: "border-right-style", colorKey: "border-right-color", width: border.right)
        let bottom = side(
            styleKey: "border-bottom-style",
            colorKey: "border-bottom-color",
            width: border.bottom
        )
        let left = side(styleKey: "border-left-style", colorKey: "border-left-color", width: border.left)
        paintBorderFrame(
            in: rect,
            top: top,
            right: right,
            bottom: bottom,
            left: left,
            radii: radii,
            viewport: viewport,
            scale: scale,
            commands: &commands
        )
    }

    /// CSS Backgrounds 3 §6 & CSS Images 4: 9-slice `border-image` painting for raster images,
    /// CSS gradients, `image()`, `image-set()`, and `cross-fade()`. Returns `false` when
    /// `border-image-source` is `none`, invalid, or unloaded so the caller falls back to normal
    /// border painting.
    private func paintBorderImage(
        in rect: CGRect,
        slice: InlineSlice,
        viewport: CGRect,
        scale: Double,
        images: [String: DecodedImage],
        commands: inout [DrawCommand]
    ) -> Bool {
        let rawSource = self["border-image-source"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSource.isEmpty, rawSource.caseInsensitiveCompare("none") != .orderedSame else {
            return false
        }
        let border = slice.edges(self.border)
        let borderWidths = (top: border.top, right: border.right, bottom: border.bottom, left: border.left)
        let outsetSpec = BorderImageOutset.parse(self["border-image-outset"]) ?? .initial
        let outset = outsetSpec.resolve(borderWidths: borderWidths) { lengths.resolve($0, basis: 0) }
        let area = CGRect(
            x: rect.minX - outset.left,
            y: rect.minY - outset.top,
            width: max(0, rect.width + outset.left + outset.right),
            height: max(0, rect.height + outset.top + outset.bottom)
        )
        guard area.width > 0, area.height > 0 else { return false }

        let stack = NativeStackLimit()
        guard
            let source = resolveBorderImageSource(
                rawSource,
                areaSize: area.size,
                scale: scale,
                images: images,
                stack: stack
            )
        else {
            return false
        }

        let sliceSpec = BorderImageSlice.parse(self["border-image-slice"]) ?? .initial
        let widthSpec = BorderImageWidth.parse(self["border-image-width"]) ?? .initial
        let repeatSpec = BorderImageRepeat.parse(self["border-image-repeat"]) ?? .initial

        let imageSize = source.size
        let slices = sliceSpec.resolve(in: imageSize)
        let widths = widthSpec.resolve(
            in: area.size,
            borderWidths: borderWidths,
            slices: slices
        ) { raw, basis in lengths.resolve(raw, basis: basis) }

        let srcMidW = max(0, Double(imageSize.width) - slices.left - slices.right)
        let srcMidH = max(0, Double(imageSize.height) - slices.top - slices.bottom)
        let dstMidW = max(0, Double(area.width) - widths.left - widths.right)
        let dstMidH = max(0, Double(area.height) - widths.top - widths.bottom)

        let srcXs = (0.0, slices.left, Double(imageSize.width) - slices.right)
        let srcYs = (0.0, slices.top, Double(imageSize.height) - slices.bottom)
        let dstXs = (Double(area.minX), Double(area.minX) + widths.left, Double(area.maxX) - widths.right)
        let dstYs = (Double(area.minY), Double(area.minY) + widths.top, Double(area.maxY) - widths.bottom)

        func emitCorner(
            sx: Double,
            sy: Double,
            sw: Double,
            sh: Double,
            dx: Double,
            dy: Double,
            dw: Double,
            dh: Double
        ) {
            guard sw > 0, sh > 0, dw > 0, dh > 0 else { return }
            let dst = CGRect(x: dx, y: dy, width: dw, height: dh)
            guard dst.intersects(viewport) else { return }
            source.draw(
                from: CGRect(x: sx, y: sy, width: sw, height: sh),
                into: dst,
                commands: &commands
            )
        }

        // Four corners (always stretched into their corner boxes).
        emitCorner(
            sx: srcXs.0,
            sy: srcYs.0,
            sw: slices.left,
            sh: slices.top,
            dx: dstXs.0,
            dy: dstYs.0,
            dw: widths.left,
            dh: widths.top
        )
        emitCorner(
            sx: srcXs.2,
            sy: srcYs.0,
            sw: slices.right,
            sh: slices.top,
            dx: dstXs.2,
            dy: dstYs.0,
            dw: widths.right,
            dh: widths.top
        )
        emitCorner(
            sx: srcXs.0,
            sy: srcYs.2,
            sw: slices.left,
            sh: slices.bottom,
            dx: dstXs.0,
            dy: dstYs.2,
            dw: widths.left,
            dh: widths.bottom
        )
        emitCorner(
            sx: srcXs.2,
            sy: srcYs.2,
            sw: slices.right,
            sh: slices.bottom,
            dx: dstXs.2,
            dy: dstYs.2,
            dw: widths.right,
            dh: widths.bottom
        )

        // Four edges honoring border-image-repeat (stretch / repeat / round / space).
        source.drawEdge(
            from: CGRect(x: srcXs.1, y: srcYs.0, width: srcMidW, height: slices.top),
            into: CGRect(x: dstXs.1, y: dstYs.0, width: dstMidW, height: widths.top),
            horizontal: repeatSpec.horizontal,
            vertical: .stretch,
            viewport: viewport,
            commands: &commands
        )
        source.drawEdge(
            from: CGRect(x: srcXs.1, y: srcYs.2, width: srcMidW, height: slices.bottom),
            into: CGRect(x: dstXs.1, y: dstYs.2, width: dstMidW, height: widths.bottom),
            horizontal: repeatSpec.horizontal,
            vertical: .stretch,
            viewport: viewport,
            commands: &commands
        )
        source.drawEdge(
            from: CGRect(x: srcXs.0, y: srcYs.1, width: slices.left, height: srcMidH),
            into: CGRect(x: dstXs.0, y: dstYs.1, width: widths.left, height: dstMidH),
            horizontal: .stretch,
            vertical: repeatSpec.vertical,
            viewport: viewport,
            commands: &commands
        )
        source.drawEdge(
            from: CGRect(x: srcXs.2, y: srcYs.1, width: slices.right, height: srcMidH),
            into: CGRect(x: dstXs.2, y: dstYs.1, width: widths.right, height: dstMidH),
            horizontal: .stretch,
            vertical: repeatSpec.vertical,
            viewport: viewport,
            commands: &commands
        )

        // Optional center slice when `fill` is specified.
        if sliceSpec.fill {
            source.drawEdge(
                from: CGRect(x: srcXs.1, y: srcYs.1, width: srcMidW, height: srcMidH),
                into: CGRect(x: dstXs.1, y: dstYs.1, width: dstMidW, height: dstMidH),
                horizontal: repeatSpec.horizontal,
                vertical: repeatSpec.vertical,
                viewport: viewport,
                commands: &commands
            )
        }
        return true
    }

    private func resolveBorderImageSource(
        _ raw: String,
        areaSize: CGSize,
        scale: Double,
        images: [String: DecodedImage],
        stack: NativeStackLimit
    ) -> BorderImageSource? {
        guard stack.hasSpace else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("none") != .orderedSame else {
            return nil
        }

        func rasterSource(_ decoded: DecodedImage) -> BorderImageSource? {
            let bitmap =
                decoded.rasterize != nil
                ? decoded.bitmap(for: areaSize, scale: scale)
                : decoded.bitmap
            let size = CGSize(width: bitmap.width, height: bitmap.height)
            guard size.width > 0, size.height > 0 else { return nil }
            return .raster(bitmap, size: size, sampling: imageSampling)
        }

        func gradientSource(_ text: String) -> BorderImageSource? {
            guard
                let geometry = BackgroundGeometry(
                    box: self,
                    area: CGRect(origin: .zero, size: areaSize),
                    visible: CGRect(origin: .zero, size: areaSize),
                    intrinsic: nil,
                    scale: scale,
                    size: "100% 100%",
                    positionX: "0%",
                    positionY: "0%",
                    repeatValue: "no-repeat"
                ),
                let gradient = Gradient(text.asciiLowercased, box: self, geometry: geometry)
            else { return nil }
            return .gradient(gradient, size: areaSize)
        }

        if let crossFade = CSSCrossFade.parse(trimmed) {
            let weights = crossFade.normalizedWeights()
            var resolvedItems: [(source: BorderImageSource, weight: Double)] = []
            var allHaveIntrinsicSize = true
            var weightedWidth = 0.0
            var weightedHeight = 0.0
            var totalWeight = 0.0
            for (item, weight) in zip(crossFade.items, weights) where weight > 0 {
                let itemSource: BorderImageSource?
                if item.isColor {
                    itemSource = parseColor(item.value, currentColor: color).map {
                        .solidColor($0, size: areaSize)
                    }
                } else {
                    itemSource = resolveBorderImageSource(
                        item.value,
                        areaSize: areaSize,
                        scale: scale,
                        images: images,
                        stack: stack
                    )
                }
                guard let itemSource else { continue }
                resolvedItems.append((itemSource, weight))
                if itemSource.hasIntrinsicSize {
                    weightedWidth += Double(itemSource.size.width) * weight
                    weightedHeight += Double(itemSource.size.height) * weight
                    totalWeight += weight
                } else {
                    allHaveIntrinsicSize = false
                }
            }
            guard !resolvedItems.isEmpty else { return nil }
            let concreteSize: CGSize
            if allHaveIntrinsicSize, totalWeight > 0 {
                concreteSize = CGSize(
                    width: weightedWidth / totalWeight,
                    height: weightedHeight / totalWeight
                )
            } else {
                concreteSize = areaSize
            }
            return .crossFade(
                items: resolvedItems,
                size: concreteSize,
                hasIntrinsicSize: allHaveIntrinsicSize
            )
        }

        if let imageFunction = CSSImageFunction.parse(trimmed) {
            let resolved = resolveCSSImageFunction(imageFunction, box: self, images: images)
            if let decoded = resolved.image {
                return rasterSource(decoded)
            }
            if let fillColor = resolved.color {
                return .solidColor(fillColor, size: areaSize)
            }
            return nil
        }

        switch resolveImageLayer(trimmed, box: self, images: images, scale: scale) {
        case .image(let decoded):
            return rasterSource(decoded)
        case .gradient(let gradientCSS):
            return gradientSource(gradientCSS)
        case nil:
            return gradientSource(trimmed)
        case .empty:
            return nil
        }
    }
}

private indirect enum BorderImageSource {
    case raster(CGImage, size: CGSize, sampling: BitmapSampling)
    case solidColor(Color, size: CGSize)
    case gradient(Gradient, size: CGSize)
    case crossFade(
        items: [(source: BorderImageSource, weight: Double)],
        size: CGSize,
        hasIntrinsicSize: Bool
    )

    var size: CGSize {
        switch self {
        case .raster(_, let size, _),
            .solidColor(_, let size),
            .gradient(_, let size),
            .crossFade(_, let size, _):
            return size
        }
    }

    var hasIntrinsicSize: Bool {
        switch self {
        case .raster: return true
        case .solidColor, .gradient: return false
        case .crossFade(_, _, let intrinsic): return intrinsic
        }
    }

    func draw(from src: CGRect, into dst: CGRect, commands: inout [DrawCommand]) {
        guard src.width > 0, src.height > 0, dst.width > 0, dst.height > 0 else { return }
        switch self {
        case .raster(let image, _, let sampling):
            guard let cropped = crop(image, to: src) else { return }
            commands.append(.image(cropped, dst, sampling: sampling))
        case .solidColor(let color, _):
            guard color.w > 0 else { return }
            commands.append(.fill(dst, color, radius: 0))
        case .gradient(let gradient, let fullSize):
            let sx = dst.width / src.width
            let sy = dst.height / src.height
            let tx = dst.minX - src.minX * sx
            let ty = dst.minY - src.minY * sy
            var effects = GroupEffects(opacity: 1)
            effects.transform = Transform3D(CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty))
            commands.append(.clip(dst, radii: .zero))
            commands.append(
                .group(
                    bounds: dst,
                    effects: effects,
                    commands: [.gradient(gradient, CGRect(origin: .zero, size: fullSize))]
                )
            )
            commands.append(.restore)
        case .crossFade(let items, let fullSize, _):
            guard fullSize.width > 0, fullSize.height > 0 else { return }
            var combined: [DrawCommand] = []
            for (child, weight) in items where weight > 0 {
                let childSize = child.size
                guard childSize.width > 0, childSize.height > 0 else { continue }
                let childSrc = CGRect(
                    x: src.minX * (childSize.width / fullSize.width),
                    y: src.minY * (childSize.height / fullSize.height),
                    width: src.width * (childSize.width / fullSize.width),
                    height: src.height * (childSize.height / fullSize.height)
                )
                var itemCommands: [DrawCommand] = []
                child.draw(from: childSrc, into: dst, commands: &itemCommands)
                guard !itemCommands.isEmpty else { continue }
                var effects = GroupEffects(opacity: min(1, weight))
                effects.blendMode = .plusLighter
                itemCommands.isolate(effects, from: 0)
                combined.append(contentsOf: itemCommands)
            }
            guard !combined.isEmpty else { return }
            combined.isolate(GroupEffects(opacity: 1), from: 0)
            commands.append(contentsOf: combined)
        }
    }

    func drawEdge(
        from src: CGRect,
        into dst: CGRect,
        horizontal: BorderImageRepeat.Mode,
        vertical: BorderImageRepeat.Mode,
        viewport: CGRect,
        commands: inout [DrawCommand]
    ) {
        guard src.width > 0, src.height > 0, dst.width > 0, dst.height > 0, dst.intersects(viewport) else {
            return
        }
        if horizontal == .stretch && vertical == .stretch {
            draw(from: src, into: dst, commands: &commands)
            return
        }
        // Derive the natural tile size preserving aspect ratio when one axis stretches.
        let naturalWidth: Double
        let naturalHeight: Double
        if vertical == .stretch {
            let ratio = Double(dst.height) / Double(src.height)
            naturalWidth = Double(src.width) * ratio
            naturalHeight = Double(dst.height)
        } else if horizontal == .stretch {
            let ratio = Double(dst.width) / Double(src.width)
            naturalWidth = Double(dst.width)
            naturalHeight = Double(src.height) * ratio
        } else {
            naturalWidth = Double(src.width)
            naturalHeight = Double(src.height)
        }

        let xLayout = Self.tileAxis(
            mode: horizontal,
            start: Double(dst.minX),
            extent: Double(dst.width),
            tile: naturalWidth
        )
        let yLayout = Self.tileAxis(
            mode: vertical,
            start: Double(dst.minY),
            extent: Double(dst.height),
            tile: naturalHeight
        )

        if case .raster(let image, _, let sampling) = self {
            guard let cropped = crop(image, to: src) else { return }
            let tileSize = CGSize(width: xLayout.tileSize, height: yLayout.tileSize)
            let spacing = CGSize(width: xLayout.gap, height: yLayout.gap)
            let pattern = TilePattern(size: tileSize, spacing: spacing)
            guard pattern.isValid else {
                commands.append(.image(cropped, dst, sampling: sampling))
                return
            }
            let tileRect = CGRect(
                x: xLayout.origin,
                y: yLayout.origin,
                width: xLayout.span,
                height: yLayout.span
            )
            commands.append(.clip(dst, radii: .zero))
            commands.append(.tile(cropped, tileRect, pattern: pattern, sampling: sampling))
            commands.append(.restore)
            return
        }

        // Non-raster sources (gradient, solid-color image(), cross-fade()): cull tiles to
        // `dst.intersection(viewport)` so unbounded edges only emit visible tiles.
        let visible = dst.intersection(viewport)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return }
        let cols = xLayout.visibleRange(min: Double(visible.minX), max: Double(visible.maxX))
        let rows = yLayout.visibleRange(min: Double(visible.minY), max: Double(visible.maxY))
        guard !cols.isEmpty, !rows.isEmpty else { return }

        commands.append(.clip(dst, radii: .zero))
        let xStep = xLayout.tileSize + xLayout.gap
        let yStep = yLayout.tileSize + yLayout.gap
        for row in rows {
            let y = yLayout.origin + Double(row) * yStep
            for col in cols {
                let x = xLayout.origin + Double(col) * xStep
                draw(
                    from: src,
                    into: CGRect(x: x, y: y, width: xLayout.tileSize, height: yLayout.tileSize),
                    commands: &commands
                )
            }
        }
        commands.append(.restore)
    }

    private func crop(_ image: CGImage, to rect: CGRect) -> CGImage? {
        let clamped = rect.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return image.cropping(to: clamped)
    }

    private struct AxisTiling {
        let origin: Double
        let tileSize: Double
        let gap: Double
        let count: Int
        var span: Double {
            count <= 0 ? 0 : Double(count) * tileSize + Double(max(0, count - 1)) * gap
        }

        func visibleRange(min visMin: Double, max visMax: Double) -> Range<Int> {
            let step = tileSize + gap
            guard count > 0, tileSize > 0, step > 0, visMax > visMin else { return 0..<0 }
            let rawStart = floor((visMin - origin - tileSize) / step) + 1
            let rawEnd = ceil((visMax - origin) / step)
            guard rawStart.isFinite, rawEnd.isFinite else { return 0..<0 }
            let start = Int(Swift.max(0, Swift.min(Double(count), rawStart)))
            let end = Int(Swift.max(0, Swift.min(Double(count), rawEnd)))
            return start < end ? start..<end : 0..<0
        }
    }

    private static func tileAxis(
        mode: BorderImageRepeat.Mode,
        start: Double,
        extent: Double,
        tile: Double
    ) -> AxisTiling {
        guard tile > 0, extent > 0 else {
            return AxisTiling(origin: start, tileSize: extent, gap: 0, count: 1)
        }
        let ratio = extent / tile
        guard ratio.isFinite, ratio >= 0 else {
            return AxisTiling(origin: start, tileSize: extent, gap: 0, count: 1)
        }
        let safeMax = Double(Int32.max / 2)
        switch mode {
        case .stretch:
            return AxisTiling(origin: start, tileSize: extent, gap: 0, count: 1)
        case .round:
            let count = max(1, Int(min(ratio.rounded(), safeMax)))
            return AxisTiling(origin: start, tileSize: extent / Double(count), gap: 0, count: count)
        case .repeat:
            let clamped = min(floor(ratio), safeMax)
            let remainder = extent - clamped * tile
            let count = max(1, Int(clamped) + (remainder > 0 ? 2 : 0))
            let origin = remainder > 0 ? start + (remainder - tile) / 2 : start
            return AxisTiling(origin: origin, tileSize: tile, gap: 0, count: count)
        case .space:
            let count = Int(min(floor(ratio), safeMax))
            guard count >= 1 else {
                return AxisTiling(origin: start + (extent - tile) / 2, tileSize: tile, gap: 0, count: 1)
            }
            let gap = (extent - Double(count) * tile) / Double(count + 1)
            return AxisTiling(origin: start + gap, tileSize: tile, gap: gap, count: count)
        }
    }
}

struct BorderSide: Equatable {
    let width: Double
    let style: String
    let color: Color

    var pattern: BorderPattern? { BorderPattern(rawValue: style) }
    var isDouble: Bool { style == "double" }
    var isBeveled: Bool { style == "groove" || style == "ridge" }
    var isSolidLike: Bool {
        style != "dotted" && style != "dashed" && style != "double" && style != "groove"
            && style != "ridge"
    }

    func shadedColor(isStartEdge: Bool) -> Color {
        guard style == "inset" || style == "outset" else { return color }
        let shades = borderShades(for: color)
        let dark = style == "inset" ? isStartEdge : !isStartEdge
        return dark ? shades.dark : shades.light
    }

    func splitColors(isStartEdge: Bool) -> (outer: Color, inner: Color) {
        let shades = borderShades(for: color)
        let outerDark = style == "groove" ? isStartEdge : !isStartEdge
        return outerDark ? (shades.dark, shades.light) : (shades.light, shades.dark)
    }
}

/// Derives distinct light and dark shades for `groove`, `ridge`, `inset`, and `outset`,
/// keeping black, white, and alpha channels visually distinguishable.
func borderShades(for color: Color) -> (light: Color, dark: Color) {
    let maxChannel = max(color.x, max(color.y, color.z))
    if maxChannel <= 0.1 {
        return (Color(0.5, 0.5, 0.5, color.w), color)
    }
    let rgb = SIMD3(color.x, color.y, color.z)
    let dark = rgb * 0.5
    let light = rgb + (SIMD3<Float>(repeating: 1) - rgb) * 0.5
    return (Color(light.x, light.y, light.z, color.w), Color(dark.x, dark.y, dark.z, color.w))
}

func paintBorderFrame(
    in rect: CGRect,
    top: BorderSide,
    right: BorderSide,
    bottom: BorderSide,
    left: BorderSide,
    radii: CornerRadii,
    viewport: CGRect,
    scale: Double,
    commands: inout [DrawCommand]
) {
    if top == right, top == bottom, top == left {
        switch top.style {
        case "double":
            let pixels = top.width * scale
            guard pixels >= 3 else {
                commands.append(.stroke(rect, top.color, width: top.width, radii: radii))
                return
            }
            let band = max(1, floor(pixels / 3)) / scale
            commands.append(.stroke(rect, top.color, width: band, radii: radii))
            let innerOffset = top.width - band
            let innerRect = rect.insetBy(dx: innerOffset, dy: innerOffset)
            if !innerRect.isEmpty {
                let innerRadii = radii.inset(from: rect, to: innerRect)
                commands.append(.stroke(innerRect, top.color, width: band, radii: innerRadii))
            }
            return
        case "groove", "ridge":
            let outerWidth = (top.width * scale / 2).rounded() / scale
            let innerWidth = top.width - outerWidth
            guard outerWidth > 0, innerWidth > 0 else {
                let single = BorderSide(
                    width: top.width,
                    style: top.style == "groove" ? "inset" : "outset",
                    color: top.color
                )
                paintBorderFrame(
                    in: rect,
                    top: single,
                    right: single,
                    bottom: single,
                    left: single,
                    radii: radii,
                    viewport: viewport,
                    scale: scale,
                    commands: &commands
                )
                return
            }
            let outerStyle = top.style == "groove" ? "inset" : "outset"
            let innerStyle = top.style == "groove" ? "outset" : "inset"
            let outerSide = BorderSide(width: outerWidth, style: outerStyle, color: top.color)
            paintBorderFrame(
                in: rect,
                top: outerSide,
                right: outerSide,
                bottom: outerSide,
                left: outerSide,
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            let innerRect = rect.insetBy(dx: outerWidth, dy: outerWidth)
            if !innerRect.isEmpty {
                let innerRadii = radii.inset(from: rect, to: innerRect)
                let innerSide = BorderSide(width: innerWidth, style: innerStyle, color: top.color)
                paintBorderFrame(
                    in: innerRect,
                    top: innerSide,
                    right: innerSide,
                    bottom: innerSide,
                    left: innerSide,
                    radii: innerRadii,
                    viewport: viewport,
                    scale: scale,
                    commands: &commands
                )
            }
            return
        case "inset", "outset":
            let (light, dark) = borderShades(for: top.color)
            let startColor = top.style == "inset" ? dark : light
            let endColor = top.style == "inset" ? light : dark
            paintBorderFrame(
                in: rect,
                top: BorderSide(width: top.width, style: "solid", color: startColor),
                right: BorderSide(width: top.width, style: "solid", color: endColor),
                bottom: BorderSide(width: top.width, style: "solid", color: endColor),
                left: BorderSide(width: top.width, style: "solid", color: startColor),
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            return
        case "dotted", "dashed":
            break
        default:
            commands.append(.stroke(rect, top.color, width: top.width, radii: radii))
            return
        }
    }

    let resolvedTop = BorderSide(
        width: top.width,
        style: top.style,
        color: top.shadedColor(isStartEdge: true)
    )
    let resolvedRight = BorderSide(
        width: right.width,
        style: right.style,
        color: right.shadedColor(isStartEdge: false)
    )
    let resolvedBottom = BorderSide(
        width: bottom.width,
        style: bottom.style,
        color: bottom.shadedColor(isStartEdge: false)
    )
    let resolvedLeft = BorderSide(
        width: left.width,
        style: left.style,
        color: left.shadedColor(isStartEdge: true)
    )

    if radii != .zero { commands.append(.clip(rect, radii: radii)) }
    let solid = [resolvedTop, resolvedRight, resolvedBottom, resolvedLeft].allSatisfy(\.isSolidLike)
    let border = Edges(
        top: resolvedTop.width,
        right: resolvedRight.width,
        bottom: resolvedBottom.width,
        left: resolvedLeft.width
    )
    let inner = solid ? rect.inset(by: border) : rect
    if solid {
        let innerRadii = radii.inset(from: rect, to: inner)
        // Continue the diagonal join through the curved area between
        // the two straight strips, without painting over the padding.
        for (index, sides) in [
            (resolvedTop, resolvedLeft), (resolvedTop, resolvedRight),
            (resolvedBottom, resolvedRight), (resolvedBottom, resolvedLeft),
        ].enumerated() {
            let (horizontal, vertical) = sides
            guard horizontal.width > 0 || vertical.width > 0 else { continue }
            let isLeft = index == 0 || index == 3
            let isTop = index < 2
            func join(_ corner: CGRect) {
                guard !corner.isEmpty, corner.intersects(viewport) else { return }
                if horizontal.color == vertical.color || horizontal.width == 0 || vertical.width == 0 {
                    let color = horizontal.width == 0 ? vertical.color : horizontal.color
                    if color.w > 0 { commands.append(.fill(corner, color, radius: 0)) }
                    return
                }
                // An upward normal gives the upper side a pixel-center
                // tie, matching half-pixel snapping toward increasing y.
                let above = isTop ? horizontal.color : vertical.color
                let below = isTop ? vertical.color : horizontal.color
                if let gradient = Gradient(
                    origin: SIMD2(
                        (isLeft ? inner.minX : inner.maxX) - corner.minX,
                        (isTop ? inner.minY : inner.maxY) - corner.minY
                    ),
                    direction: SIMD2(
                        isLeft == isTop ? horizontal.width : -horizontal.width,
                        -vertical.width
                    ),
                    repeating: false,
                    stops: [(0, below.premultiplied), (0, above.premultiplied)]
                ) {
                    commands.append(.gradient(gradient, corner))
                }
            }
            join(
                CGRect(
                    x: isLeft ? rect.minX : inner.maxX,
                    y: isTop ? rect.minY : inner.maxY,
                    width: vertical.width,
                    height: horizontal.width
                )
            )
            let rx = CGFloat(innerRadii.x[index])
            let ry = CGFloat(innerRadii.y[index])
            guard rx > 0, ry > 0 else { continue }
            let area = CGRect(
                x: isLeft ? inner.minX : inner.maxX - rx,
                y: isTop ? inner.minY : inner.maxY - ry,
                width: rx,
                height: ry
            )
            guard area.intersects(viewport) else { continue }
            commands.append(.clipOut(inner, radii: innerRadii.only(index)))
            join(area)
            commands.append(.restore)
        }
    }
    let cornerPairs = [
        (resolvedTop, resolvedLeft), (resolvedTop, resolvedRight),
        (resolvedBottom, resolvedRight), (resolvedBottom, resolvedLeft),
    ]
    let innerBox = rect.inset(by: border)
    let cornerInnerRadii =
        radii != .zero && !innerBox.isEmpty ? radii.inset(from: rect, to: innerBox) : .zero
    var cornerArcs = [false, false, false, false]
    if !solid, radii != .zero, !innerBox.isEmpty {
        for (index, sides) in cornerPairs.enumerated() {
            let (horizontal, vertical) = sides
            let rx = Double(radii.x[index])
            let ry = Double(radii.y[index])
            guard rx > vertical.width, ry > horizontal.width,
                horizontal.width > 0, vertical.width > 0,
                horizontal.color.w > 0,
                let pattern = horizontal.pattern,
                horizontal.style == vertical.style,
                horizontal.color == vertical.color
            else { continue }
            cornerArcs[index] = true
            paintPatternedCornerArc(
                index: index,
                rect: rect,
                innerRect: innerBox,
                radii: radii,
                innerRadii: cornerInnerRadii,
                horizontalWidth: horizontal.width,
                verticalWidth: vertical.width,
                color: horizontal.color,
                pattern: pattern,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
    }
    for (edge, side) in [
        (CGRectEdge.minYEdge, resolvedTop), (.maxXEdge, resolvedRight),
        (.maxYEdge, resolvedBottom), (.minXEdge, resolvedLeft),
    ] {
        guard side.width > 0, side.color.w > 0 else { continue }
        let horizontal = edge == .minYEdge || edge == .maxYEdge
        let edgeBox: CGRect
        if horizontal {
            let startCorner = edge == .minYEdge ? 0 : 3
            let endCorner = edge == .minYEdge ? 1 : 2
            let startTrim = cornerArcs[startCorner] ? CGFloat(radii.x[startCorner]) : 0
            let endTrim = cornerArcs[endCorner] ? CGFloat(radii.x[endCorner]) : 0
            edgeBox = CGRect(
                x: inner.minX + startTrim,
                y: rect.minY,
                width: max(0, inner.width - startTrim - endTrim),
                height: rect.height
            )
        } else {
            let startCorner = edge == .minXEdge ? 0 : 1
            let endCorner = edge == .minXEdge ? 3 : 2
            let startTrim = cornerArcs[startCorner] ? CGFloat(radii.y[startCorner]) : 0
            let endTrim = cornerArcs[endCorner] ? CGFloat(radii.y[endCorner]) : 0
            edgeBox = CGRect(
                x: rect.minX,
                y: inner.minY + startTrim,
                width: rect.width,
                height: max(0, inner.height - startTrim - endTrim)
            )
        }
        guard !edgeBox.isEmpty else { continue }
        let strip = edgeBox.divided(atDistance: side.width, from: edge).slice
        if side.isDouble, side.width * scale >= 3 {
            let band = max(1, floor(side.width * scale / 3)) / scale
            let outerStrip = strip.divided(atDistance: band, from: edge).slice
            let opposite: CGRectEdge =
                switch edge {
                case .minYEdge: .maxYEdge
                case .maxYEdge: .minYEdge
                case .minXEdge: .maxXEdge
                case .maxXEdge: .minXEdge
                }
            let innerStrip = strip.divided(atDistance: band, from: opposite).slice
            commands.append(.fill(outerStrip, side.color, radius: 0))
            commands.append(.fill(innerStrip, side.color, radius: 0))
        } else if side.isBeveled {
            let outerWidth = (side.width * scale / 2).rounded() / scale
            let isStart = edge == .minYEdge || edge == .minXEdge
            let (outerColor, innerColor) = side.splitColors(isStartEdge: isStart)
            let split = strip.divided(atDistance: outerWidth, from: edge)
            if !split.slice.isEmpty { commands.append(.fill(split.slice, outerColor, radius: 0)) }
            if !split.remainder.isEmpty { commands.append(.fill(split.remainder, innerColor, radius: 0)) }
        } else {
            commands.appendBorder(
                strip,
                color: side.color,
                pattern: side.pattern,
                isHorizontal: horizontal,
                viewport: viewport,
                scale: scale
            )
        }
    }
    if radii != .zero { commands.append(.restore) }
}

/// Paints dotted or dashed marks spaced evenly by arc length along one rounded corner quadrant.
/// Emits `.fill` dots and `.group`-transformed dashes clipped between the outer and inner curves,
/// keeping Software and Metal rendering identical without new draw commands.
private func paintPatternedCornerArc(
    index: Int,
    rect: CGRect,
    innerRect: CGRect,
    radii: CornerRadii,
    innerRadii: CornerRadii,
    horizontalWidth: Double,
    verticalWidth: Double,
    color: Color,
    pattern: BorderPattern,
    viewport: CGRect,
    scale: Double,
    commands: inout [DrawCommand]
) {
    let rx = Double(radii.x[index])
    let ry = Double(radii.y[index])
    let isLeft = index == 0 || index == 3
    let isTop = index < 2
    let cornerRect = CGRect(
        x: isLeft ? rect.minX : rect.maxX - rx,
        y: isTop ? rect.minY : rect.maxY - ry,
        width: rx,
        height: ry
    )
    guard cornerRect.intersects(viewport) else { return }

    // Centerline quarter-ellipse midpoint between outer (rx, ry) and inner (rx - wV, ry - wH).
    let semiX = rx - verticalWidth / 2
    let semiY = ry - horizontalWidth / 2
    guard semiX > 0, semiY > 0 else { return }

    let sampleCount = 32
    var arcLengths = [Double](repeating: 0, count: sampleCount + 1)
    var prevX = 0.0
    var prevY = semiY
    for step in 1...sampleCount {
        let t = (Double(step) / Double(sampleCount)) * (.pi / 2)
        let px = semiX * sin(t)
        let py = semiY * cos(t)
        arcLengths[step] = arcLengths[step - 1] + hypot(px - prevX, py - prevY)
        prevX = px
        prevY = py
    }
    let totalLength = arcLengths[sampleCount]
    guard totalLength > 0 else { return }

    func angle(forArcLength s: Double) -> Double {
        let clamped = min(max(s, 0), totalLength)
        for i in 1...sampleCount where arcLengths[i] >= clamped {
            let span = arcLengths[i] - arcLengths[i - 1]
            let fraction = span > 0 ? (clamped - arcLengths[i - 1]) / span : 0
            return ((Double(i - 1) + fraction) / Double(sampleCount)) * (.pi / 2)
        }
        return .pi / 2
    }

    let nominalThickness = (horizontalWidth + verticalWidth) / 2
    let pixels = nominalThickness * scale
    let thinDash = pattern == .dashed && pixels <= 2
    let nominalMark = pattern == .dotted ? nominalThickness : nominalThickness * (thinDash ? 3 : 2)
    let nominalGap = thinDash ? 2 * nominalThickness : nominalThickness
    let pitch = nominalMark + nominalGap
    let count = max(1, Int(((totalLength - nominalGap) / pitch).rounded()))
    let rawGap = (totalLength - Double(count) * nominalMark) / Double(count + 1)
    let markLength = rawGap >= 0 ? nominalMark : totalLength / Double(count)
    let gapLength = max(0, rawGap)

    let centerX = isLeft ? Double(rect.minX) + rx : Double(rect.maxX) - rx
    let centerY = isTop ? Double(rect.minY) + ry : Double(rect.maxY) - ry
    let sx = isLeft ? -1.0 : 1.0
    let sy = isTop ? -1.0 : 1.0

    commands.append(.clip(cornerRect, radius: 0))
    commands.append(.clipOut(innerRect, radii: innerRadii.only(index)))
    for i in 0..<count {
        let s = gapLength + markLength / 2 + Double(i) * (markLength + gapLength)
        let t = angle(forArcLength: s)
        let sinT = sin(t)
        let cosT = cos(t)
        let cx = centerX + sx * semiX * sinT
        let cy = centerY + sy * semiY * cosT
        let localThickness = hypot(horizontalWidth * cosT, verticalWidth * sinT)
        if pattern == .dotted {
            let radius = localThickness * scale > 3 ? localThickness / 2 : 0
            let dotRect = CGRect(
                x: cx - localThickness / 2,
                y: cy - localThickness / 2,
                width: localThickness,
                height: localThickness
            )
            commands.append(.fill(dotRect, color, radius: radius))
        } else {
            let tangentAngle = atan2(-sy * semiY * sinT, sx * semiX * cosT)
            let c = cos(tangentAngle)
            let sn = sin(tangentAngle)
            let dashHeight = max(horizontalWidth, verticalWidth)
            let localDash = CGRect(
                x: -markLength / 2,
                y: -dashHeight / 2,
                width: markLength,
                height: dashHeight
            )
            let affine = CGAffineTransform(a: c, b: sn, c: -sn, d: c, tx: cx, ty: cy)
            let halfW = (markLength * abs(c) + dashHeight * abs(sn)) / 2
            let halfH = (markLength * abs(sn) + dashHeight * abs(c)) / 2
            let worldBounds = CGRect(
                x: cx - halfW,
                y: cy - halfH,
                width: halfW * 2,
                height: halfH * 2
            ).insetBy(dx: -1, dy: -1)
            var effects = GroupEffects(opacity: 1)
            effects.transform = Transform3D(affine)
            effects.localBounds = localDash
            commands.append(
                .group(
                    bounds: worldBounds,
                    effects: effects,
                    commands: [.fill(localDash, color, radius: 0)]
                )
            )
        }
    }
    commands.append(.restore)
    commands.append(.restore)
}

extension [DrawCommand] {
    /// Fills one straight strip of a border, solid or in its pattern.
    mutating func appendBorder(
        _ strip: CGRect,
        color: Color,
        pattern: BorderPattern?,
        isHorizontal: Bool,
        viewport: CGRect,
        scale: Double
    ) {
        let visible = strip.intersection(viewport)
        guard !visible.isEmpty else { return }
        guard let pattern else {
            append(.fill(strip, color, radius: 0))
            return
        }
        let start = isHorizontal ? strip.minX : strip.minY
        let lower = (isHorizontal ? visible.minX : visible.minY) - start
        let upper = (isHorizontal ? visible.maxX : visible.maxY) - start
        pattern.segments(
            length: isHorizontal ? strip.width : strip.height,
            thickness: isHorizontal ? strip.height : strip.width,
            scale: scale,
            visible: lower...upper
        ) { offset, length, radius in
            let segment =
                isHorizontal
                ? CGRect(x: start + offset, y: strip.minY, width: length, height: strip.height)
                : CGRect(x: strip.minX, y: start + offset, width: strip.width, height: length)
            append(.fill(segment, color, radius: radius))
        }
    }
}

/// CSS Backgrounds §3.2 leaves spacing to the renderer. Keep both ends
/// painted, distributing the remaining length over the gaps.
enum BorderPattern: String {
    case dotted, dashed

    func segments(
        length: Double,
        thickness: Double,
        scale: Double,
        visible: ClosedRange<Double>,
        emit: (Double, Double, Double) -> Void
    ) {
        let pixels = thickness * scale
        let thinDash = self == .dashed && pixels <= 2
        let mark = self == .dotted ? thickness : thickness * (thinDash ? 3 : 2)
        let gap = thinDash ? 2 * thickness : thickness
        // On hairlines a round cap would leave no fully covered center pixel.
        let radius = self == .dotted && pixels > 3 ? thickness / 2 : 0
        guard length >= 2 * mark else {
            emit(0, radius > 0 ? min(length, mark) : length, radius)
            return
        }

        let squareDots = self == .dotted && radius == 0
        let idealStep = mark + gap
        let remaining = length - mark
        let intervals: Double
        if squareDots {
            // Leave a whole number of device pixels in each gap. Keep the
            // interior pitch constant and divide the remainder between the ends.
            intervals = floor((remaining + 2 * floor(pixels / 2) / scale) / idealStep)
        } else if self == .dashed {
            intervals = (remaining / idealStep).rounded()
        } else {
            // Choose the number of intervals that distorts the nominal gap least.
            let fewer = max(1, floor(remaining / idealStep))
            let more = fewer + 1
            intervals = remaining / fewer - idealStep < idealStep - remaining / more ? fewer : more
        }
        guard intervals > 0, intervals.isFinite else {
            emit(0, length, 0)
            return
        }

        let size = self == .dotted ? mark : min(mark, length / (2 + gap / mark))
        let step = squareDots ? idealStep : (length - size) / intervals
        let offset = squareDots ? ((remaining - intervals * step) * scale / 2).rounded() / scale : 0
        // Skip offscreen cells without walking the hidden part of a long edge.
        guard step > 0, step.isFinite else { return }
        let first = max(0, floor((visible.lowerBound - offset) / step) - 1)
        let last = min(intervals, ceil((visible.upperBound - offset) / step) + 1)
        guard first <= last else { return }
        guard let count = Int(exactly: last - first + 1) else { return }
        for index in 0..<count {
            let cell = first + Double(index)
            if cell == 0 {
                let extra = squareDots ? max(0, offset - floor(pixels / 2) / scale) : 0
                emit(0, size + extra, radius)
            } else if cell == intervals {
                emit(length - size, size, radius)
            } else {
                emit(cell * step + offset, size, radius)
            }
        }
    }
}
