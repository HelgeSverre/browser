import CSS
import CoreGraphics
import Foundation
import Graphics
import ImageIO
import Platform
import simd

/// CSS Shapes 1 float exclusion geometry for `shape-outside`, `shape-margin`, and `shape-image-threshold`.
///
/// All coordinates are stored relative to the float's `marginBox.origin` so shifting the float
/// during margin collapse keeps the shape aligned automatically. The effective exclusion contour
/// is always clipped to the float's `marginBox` (CSS Shapes 1 §6.1, §6.3).
struct FloatShapeExclusion {
    private struct AlphaRowMask {
        struct Row {
            let minX: Double
            let maxX: Double
            let minY: Double
            let maxY: Double
        }

        let rows: [Row]
        let margin: Double
    }

    private enum AlphaSource {
        case uniform(Float)
        case grid([Float])
    }

    private enum Geometry {
        case empty
        case roundedRect(CGRect, CornerRadii)
        case ellipse(center: CGPoint, rx: Double, ry: Double)
        case polygon([CGPoint], margin: Double)
        case alphaRows(AlphaRowMask)
    }

    /// Technical memory cap per offscreen alpha-mask surface for very large floats.
    private static let maximumRasterDimension = 2048

    private static let rgbaBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    private let geometry: Geometry
    /// Maximum vertical offset of the exclusion contour within `marginBox` (`[0, marginBox.height]`).
    let maxLocalY: Double

    /// Returns `nil` when `shape-outside` is `none` / unset, or when an `<image>` shape is unavailable
    /// (CSS Shapes 1 §5 falls back to normal rectangular `marginBox`).
    /// Returns an `.empty` exclusion when a valid shape has zero area (excluding nothing from lines).
    init?(
        box: Box,
        marginBox: CGRect,
        containingWidth: Double,
        images: [String: DecodedImage] = [:],
        scale: Double = 1
    ) {
        guard let parsed = box.style["shape-outside"].flatMap(CSSShapeOutside.init) else { return nil }
        guard marginBox.width > 0, marginBox.height > 0 else {
            self.geometry = .empty
            self.maxLocalY = 0
            return
        }

        let shapeMargin: Double
        if let rawMargin = box.style["shape-margin"], !rawMargin.isEmpty {
            shapeMargin = max(0, box.lengths.resolve(rawMargin, basis: containingWidth) ?? 0)
        } else {
            shapeMargin = 0
        }

        let localMarginBox = CGRect(origin: .zero, size: marginBox.size)
        let localBorderBox = CGRect(
            x: box.margin.left,
            y: box.margin.top,
            width: box.frame.width,
            height: box.frame.height
        )
        let localPaddingBox = localBorderBox.inset(by: box.border)
        let localContentBox = localPaddingBox.inset(by: box.padding)

        let reference: CGRect
        switch parsed.reference {
        case .marginBox: reference = localMarginBox
        case .borderBox: reference = localBorderBox
        case .paddingBox: reference = localPaddingBox
        case .contentBox: reference = localContentBox
        }

        let resolved: Geometry
        switch parsed.shape {
        case .box:
            resolved = Self.resolveShapeBox(
                parsed.reference,
                reference: reference,
                borderBox: localBorderBox,
                borderRadii: box.cornerRadii(in: localBorderBox.size),
                margin: box.margin,
                shapeMargin: shapeMargin
            )
        case .inset(let inset):
            resolved = Self.resolveInset(
                inset,
                reference: reference,
                lengths: box.lengths,
                shapeMargin: shapeMargin
            )
        case .ellipse(let ellipse):
            resolved = Self.resolveEllipse(
                ellipse,
                reference: reference,
                lengths: box.lengths,
                shapeMargin: shapeMargin
            )
        case .polygon(let points, _):
            resolved = Self.resolvePolygon(
                points,
                reference: reference,
                lengths: box.lengths,
                shapeMargin: shapeMargin
            )
        case .image(let imageValue):
            let threshold = Self.resolveImageThreshold(box: box)
            guard
                let imageGeometry = Self.resolveImage(
                    imageValue,
                    contentBox: localContentBox,
                    box: box,
                    images: images,
                    scale: scale,
                    threshold: threshold,
                    shapeMargin: shapeMargin
                )
            else { return nil }
            resolved = imageGeometry
        }

        self.geometry = resolved
        self.maxLocalY = Self.computeMaxY(resolved, limit: marginBox.height)
    }

    /// Horizontal exclusion interval `[minX, maxX]` across the vertical band `[yMin, yMax]`
    /// in formatting-context coordinates, clipped to `marginBox`. Returns `nil` when the shape
    /// does not intersect the band.
    func horizontalExtent(yMin: Double, yMax: Double, in marginBox: CGRect) -> ClosedRange<Double>? {
        let localYMin = max(0, yMin - marginBox.minY)
        let localYMax = min(marginBox.height, yMax - marginBox.minY)
        guard localYMax > localYMin, marginBox.width > 0 else { return nil }

        let raw: (minX: Double, maxX: Double)?
        switch geometry {
        case .empty:
            return nil
        case .roundedRect(let rect, let radii):
            raw = Self.roundedRectExtent(rect, radii: radii, yMin: localYMin, yMax: localYMax)
        case .ellipse(let center, let rx, let ry):
            raw = Self.ellipseExtent(center: center, rx: rx, ry: ry, yMin: localYMin, yMax: localYMax)
        case .polygon(let vertices, let margin):
            raw = Self.polygonExtent(vertices, margin: margin, yMin: localYMin, yMax: localYMax)
        case .alphaRows(let mask):
            raw = Self.alphaRowsExtent(mask, yMin: localYMin, yMax: localYMax)
        }

        guard let (minX, maxX) = raw else { return nil }
        let clampedMin = max(0, minX)
        let clampedMax = min(marginBox.width, maxX)
        guard clampedMax > clampedMin else { return nil }
        return (marginBox.minX + clampedMin)...(marginBox.minX + clampedMax)
    }

    // MARK: - Shape Resolution

    private static func resolveShapeBox(
        _ kind: CSSShapeOutside.ShapeBox,
        reference: CGRect,
        borderBox: CGRect,
        borderRadii: CornerRadii,
        margin: Edges,
        shapeMargin: Double
    ) -> Geometry {
        guard reference.width > 0, reference.height > 0 else { return .empty }
        let radii: CornerRadii
        switch kind {
        case .borderBox:
            radii = borderRadii.fitted(to: reference.size)
        case .paddingBox, .contentBox:
            radii = borderRadii.inset(from: borderBox, to: reference).fitted(to: reference.size)
        case .marginBox:
            radii = expandBorderRadiiToMarginBox(borderRadii, margin: margin).fitted(to: reference.size)
        }
        return expandRoundedRect(reference, radii: radii, by: shapeMargin)
    }

    /// CSS Shapes 1 §4.1: margin-box corner radius expansion from border-box radii.
    private static func expandBorderRadiiToMarginBox(_ radii: CornerRadii, margin: Edges) -> CornerRadii {
        func axis(_ r: Double, _ m: Double) -> Double {
            guard r > 0 else { return 0 }
            if m < 0 { return max(0, r + m) }
            if r >= m { return r + m }
            let ratio = r / m - 1
            return r + m * (1 + ratio * ratio * ratio)
        }
        return CornerRadii(
            topLeft: CGSize(
                width: axis(Double(radii.x[0]), margin.left),
                height: axis(Double(radii.y[0]), margin.top)
            ),
            topRight: CGSize(
                width: axis(Double(radii.x[1]), margin.right),
                height: axis(Double(radii.y[1]), margin.top)
            ),
            bottomRight: CGSize(
                width: axis(Double(radii.x[2]), margin.right),
                height: axis(Double(radii.y[2]), margin.bottom)
            ),
            bottomLeft: CGSize(
                width: axis(Double(radii.x[3]), margin.left),
                height: axis(Double(radii.y[3]), margin.bottom)
            )
        )
    }

    private static func resolveInset(
        _ inset: CSSClipPath.Inset,
        reference: CGRect,
        lengths: CSSLength,
        shapeMargin: Double
    ) -> Geometry {
        let edges = inset.edges.enumerated().compactMap { index, edge in
            lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
        }
        guard edges.count == 4 else { return .empty }
        func axis(_ size: Double, _ start: Double, _ end: Double) -> (offset: Double, size: Double) {
            let extent = start + end
            if extent > size { return (extent > 0 ? start * size / extent : 0, 0) }
            return (start, size - extent)
        }
        let x = axis(reference.width, edges[3], edges[1])
        let y = axis(reference.height, edges[0], edges[2])
        let rect = CGRect(
            x: reference.minX + x.offset,
            y: reference.minY + y.offset,
            width: x.size,
            height: y.size
        )
        guard rect.width > 0, rect.height > 0 else { return .empty }

        let radii: CornerRadii
        if let rawRadii = inset.radii {
            let hx = rawRadii.x.compactMap { lengths.resolve($0, basis: rect.width).map { max(0, $0) } }
            let hy = rawRadii.y.compactMap { lengths.resolve($0, basis: rect.height).map { max(0, $0) } }
            guard hx.count == 4, hy.count == 4 else { return .empty }
            radii = CornerRadii(
                topLeft: CGSize(width: hx[0], height: hy[0]),
                topRight: CGSize(width: hx[1], height: hy[1]),
                bottomRight: CGSize(width: hx[2], height: hy[2]),
                bottomLeft: CGSize(width: hx[3], height: hy[3])
            ).fitted(to: rect.size)
        } else {
            radii = .zero
        }
        return expandRoundedRect(rect, radii: radii, by: shapeMargin)
    }

    private static func expandRoundedRect(_ rect: CGRect, radii: CornerRadii, by margin: Double) -> Geometry {
        guard margin > 0 else { return .roundedRect(rect, radii) }
        let expanded = rect.insetBy(dx: -margin, dy: -margin)
        func corner(_ index: Int) -> CGSize {
            let rx = Double(radii.x[index])
            let ry = Double(radii.y[index])
            if rx <= 0 && ry <= 0 {
                return CGSize(width: margin, height: margin)
            }
            return CGSize(width: rx + margin, height: ry + margin)
        }
        let expandedRadii = CornerRadii(
            topLeft: corner(0),
            topRight: corner(1),
            bottomRight: corner(2),
            bottomLeft: corner(3)
        ).fitted(to: expanded.size)
        return .roundedRect(expanded, expandedRadii)
    }

    private static func resolveEllipse(
        _ ellipse: CSSClipPath.Ellipse,
        reference: CGRect,
        lengths: CSSLength,
        shapeMargin: Double
    ) -> Geometry {
        guard let cx = lengths.resolve(ellipse.center.x, basis: reference.width),
            let cy = lengths.resolve(ellipse.center.y, basis: reference.height)
        else { return .empty }
        let horizontal = [abs(cx), abs(reference.width - cx)]
        let vertical = [abs(cy), abs(reference.height - cy)]
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()

        func radius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
            switch value {
            case "closest-side": distances.min()
            case "farthest-side": distances.max()
            default: lengths.resolve(value, basis: basis).map { max(0, $0) }
            }
        }

        let rx: Double
        let ry: Double
        if ellipse.isCircle {
            guard let r = radius(ellipse.radii[0], horizontal + vertical, basis: diagonal) else {
                return .empty
            }
            rx = r
            ry = r
        } else {
            guard let x = radius(ellipse.radii[0], horizontal, basis: reference.width),
                let y = radius(ellipse.radii[1], vertical, basis: reference.height)
            else { return .empty }
            rx = x
            ry = y
        }
        guard rx > 0, ry > 0 else { return .empty }
        return .ellipse(
            center: CGPoint(x: reference.minX + cx, y: reference.minY + cy),
            rx: rx + shapeMargin,
            ry: ry + shapeMargin
        )
    }

    private static func resolvePolygon(
        _ points: [CSSClipPath.Point],
        reference: CGRect,
        lengths: CSSLength,
        shapeMargin: Double
    ) -> Geometry {
        guard points.count >= 3 else { return .empty }
        var vertices: [CGPoint] = []
        vertices.reserveCapacity(points.count)
        for point in points {
            guard let x = lengths.resolve(point.x, basis: reference.width),
                let y = lengths.resolve(point.y, basis: reference.height)
            else { return .empty }
            vertices.append(CGPoint(x: reference.minX + x, y: reference.minY + y))
        }
        // Shoelace formula: zero-area polygons define an empty float area.
        var doubleArea = 0.0
        for index in vertices.indices {
            let a = vertices[index]
            let b = vertices[(index + 1) % vertices.count]
            doubleArea += a.x * b.y - b.x * a.y
        }
        guard abs(doubleArea) > 1e-9 else { return .empty }
        return .polygon(vertices, margin: shapeMargin)
    }

    private static func computeMaxY(_ geometry: Geometry, limit: Double) -> Double {
        let raw: Double
        switch geometry {
        case .empty: return 0
        case .roundedRect(let rect, _): raw = rect.maxY
        case .ellipse(let center, _, let ry): raw = center.y + ry
        case .polygon(let vertices, let margin):
            raw = (vertices.map(\.y).max() ?? 0) + margin
        case .alphaRows(let mask):
            raw = (mask.rows.last?.maxY ?? 0) + mask.margin
        }
        return min(limit, max(0, raw))
    }

    // MARK: - Image Shape Extraction (CSS Shapes 1 §5 & §6.2)

    private static func resolveImageThreshold(box: Box) -> Float {
        guard let raw = box.style["shape-image-threshold"] else { return 0 }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        if let component = normalizedComponent(trimmed) {
            return Float(component)
        }
        if trimmed.contains("("), case .number(let value)? = box.lengths.evaluate(trimmed, basis: 1),
            value.isFinite
        {
            return Float(min(1, max(0, value)))
        }
        return 0
    }

    private static func resolveImage(
        _ imageValue: String,
        contentBox: CGRect,
        box: Box,
        images: [String: DecodedImage],
        scale: Double,
        threshold: Float,
        shapeMargin: Double
    ) -> Geometry? {
        let sampleSize = CGSize(
            width: max(1, contentBox.width),
            height: max(1, contentBox.height)
        )
        let maxDim = max(sampleSize.width, sampleSize.height)
        let rasterScale =
            maxDim > Double(maximumRasterDimension) ? Double(maximumRasterDimension) / maxDim : 1.0
        let width = max(1, Int(ceil(sampleSize.width * rasterScale)))
        let height = max(1, Int(ceil(sampleSize.height * rasterScale)))

        guard
            let alphaSource = sampleImageAlpha(
                imageValue,
                width: width,
                height: height,
                contentSize: sampleSize,
                box: box,
                images: images,
                scale: scale
            )
        else { return nil }

        guard contentBox.width > 0, contentBox.height > 0 else { return .empty }

        switch alphaSource {
        case .uniform(let alpha):
            guard alpha > threshold else { return .empty }
            return expandRoundedRect(contentBox, radii: .zero, by: shapeMargin)
        case .grid(let alphas):
            let pixelWidth = contentBox.width / Double(width)
            let pixelHeight = contentBox.height / Double(height)
            var rows: [AlphaRowMask.Row] = []
            rows.reserveCapacity(height)
            for py in 0..<height {
                let rowOffset = py * width
                var firstPx: Int?
                var lastPx = -1
                for px in 0..<width where alphas[rowOffset + px] > threshold {
                    if firstPx == nil { firstPx = px }
                    lastPx = px
                }
                if let firstPx {
                    rows.append(
                        AlphaRowMask.Row(
                            minX: contentBox.minX + Double(firstPx) * pixelWidth,
                            maxX: contentBox.minX + Double(lastPx + 1) * pixelWidth,
                            minY: contentBox.minY + Double(py) * pixelHeight,
                            maxY: contentBox.minY + Double(py + 1) * pixelHeight
                        )
                    )
                }
            }
            guard !rows.isEmpty else { return .empty }
            return .alphaRows(AlphaRowMask(rows: rows, margin: shapeMargin))
        }
    }

    private static func sampleImageAlpha(
        _ value: String,
        width: Int,
        height: Int,
        contentSize: CGSize,
        box: Box,
        images: [String: DecodedImage],
        scale: Double
    ) -> AlphaSource? {
        guard NativeStackLimit().hasSpace else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let fade = CSSCrossFade.parse(trimmed) {
            return sampleCrossFadeAlpha(
                fade,
                width: width,
                height: height,
                contentSize: contentSize,
                box: box,
                images: images,
                scale: scale
            )
        }

        if let imageFunction = CSSImageFunction.parse(trimmed) {
            for source in imageFunction.sources {
                switch source {
                case .url(let url):
                    if let decoded = resolveDecodedImage(url: url, box: box, images: images),
                        let grid = sampleBitmapAlpha(
                            decoded,
                            width: width,
                            height: height,
                            contentSize: contentSize,
                            box: box,
                            scale: scale
                        )
                    {
                        return .grid(grid)
                    }
                case .color(let token):
                    if let color = parseColor(token, currentColor: box.color) {
                        return .uniform(min(1, max(0, color.w)))
                    }
                }
            }
            return nil
        }

        if let candidates = CSSImageSet.parse(trimmed) {
            guard let selected = CSSImageSet.select(from: candidates, scale: scale) else { return nil }
            switch selected.source {
            case .gradient(let gradient):
                return sampleGradientAlpha(
                    gradient,
                    width: width,
                    height: height,
                    contentSize: contentSize,
                    box: box,
                    scale: scale
                )
            case .url(let url):
                guard let decoded = resolveDecodedImage(url: url, box: box, images: images),
                    let grid = sampleBitmapAlpha(
                        decoded.scaledByResolution(selected.resolution),
                        width: width,
                        height: height,
                        contentSize: contentSize,
                        box: box,
                        scale: scale
                    )
                else { return nil }
                return .grid(grid)
            }
        }

        if trimmed.prefix(4).caseInsensitiveCompare("url(") == .orderedSame {
            guard let url = cssResourceURLs(in: trimmed).first?.value,
                let decoded = resolveDecodedImage(url: url, box: box, images: images),
                let grid = sampleBitmapAlpha(
                    decoded,
                    width: width,
                    height: height,
                    contentSize: contentSize,
                    box: box,
                    scale: scale
                )
            else { return nil }
            return .grid(grid)
        }

        return sampleGradientAlpha(
            trimmed,
            width: width,
            height: height,
            contentSize: contentSize,
            box: box,
            scale: scale
        )
    }

    private static func sampleCrossFadeAlpha(
        _ fade: CSSCrossFade,
        width: Int,
        height: Int,
        contentSize: CGSize,
        box: Box,
        images: [String: DecodedImage],
        scale: Double
    ) -> AlphaSource? {
        let weights = fade.normalizedWeights()
        var resolvedAny = false
        var uniformAccum: Float = 0
        var gridAccum: [Float]?

        for (item, rawWeight) in zip(fade.items, weights) {
            let weight = Float(min(1, max(0, rawWeight)))
            let itemSource: AlphaSource?
            if item.isColor {
                itemSource = parseColor(item.value, currentColor: box.color).map {
                    .uniform(min(1, max(0, $0.w)))
                }
            } else {
                itemSource = sampleImageAlpha(
                    item.value,
                    width: width,
                    height: height,
                    contentSize: contentSize,
                    box: box,
                    images: images,
                    scale: scale
                )
            }
            guard let itemSource else { continue }
            resolvedAny = true
            guard weight > 0 else { continue }
            switch itemSource {
            case .uniform(let alpha):
                let contribution = weight * alpha
                if var grid = gridAccum {
                    for index in grid.indices {
                        grid[index] += contribution
                    }
                    gridAccum = grid
                } else {
                    uniformAccum += contribution
                }
            case .grid(let itemGrid):
                var grid = gridAccum ?? [Float](repeating: uniformAccum, count: width * height)
                for index in grid.indices {
                    grid[index] += weight * itemGrid[index]
                }
                gridAccum = grid
            }
        }

        guard resolvedAny else { return nil }
        if var grid = gridAccum {
            for index in grid.indices {
                grid[index] = min(1, max(0, grid[index]))
            }
            return .grid(grid)
        }
        return .uniform(min(1, max(0, uniformAccum)))
    }

    private static func sampleGradientAlpha(
        _ layer: String,
        width: Int,
        height: Int,
        contentSize: CGSize,
        box: Box,
        scale: Double
    ) -> AlphaSource? {
        let area = CGRect(origin: .zero, size: contentSize)
        guard
            let geometry = BackgroundGeometry(
                box: box,
                area: area,
                visible: area,
                intrinsic: nil,
                scale: scale,
                size: "100% 100%",
                positionX: "0%",
                positionY: "0%",
                repeatValue: "no-repeat"
            ),
            let gradient = Gradient(layer.lowercased(), box: box, geometry: geometry),
            gradient.stops.count >= 2,
            let firstOffset = gradient.stops.first?.offset,
            let lastOffset = gradient.stops.last?.offset
        else { return nil }

        let stops = gradient.stops
        let period = lastOffset - firstOffset
        let axis = gradient.direction
        let startAngle = gradient.conicStartAngle
        let aspectRatio = gradient.aspectRatio
        let pixelWidth = contentSize.width / Double(width)
        let pixelHeight = contentSize.height / Double(height)

        var alphas = [Float](repeating: 0, count: width * height)
        for py in 0..<height {
            let row = py * width
            let ly = (Double(py) + 0.5) * pixelHeight
            let vy = ly - gradient.origin.y
            for px in 0..<width {
                let lx = (Double(px) + 0.5) * pixelWidth
                let vx = lx - gradient.origin.x
                var distance: Double
                if let startAngle {
                    distance = 0
                    if vx != 0 || vy != 0 {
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
                var alpha = last.color.w
                for next in stops.dropFirst() {
                    if distance < next.offset {
                        if distance > last.offset {
                            let t = Float((distance - last.offset) / (next.offset - last.offset))
                            alpha = last.color.w + (next.color.w - last.color.w) * t
                        }
                        break
                    }
                    last = next
                    alpha = next.color.w
                }
                alphas[row + px] = min(1, max(0, alpha))
            }
        }
        return .grid(alphas)
    }

    private static func resolveDecodedImage(
        url: String,
        box: Box,
        images: [String: DecodedImage]
    ) -> DecodedImage? {
        if let loaded = images[url]?.oriented(ignoringEXIF: box.imageOrientationKind == .none) {
            return loaded
        }
        return decodeDataURLImage(url)
    }

    private static func decodeDataURLImage(_ source: String) -> DecodedImage? {
        guard source.count > 5,
            source.prefix(5).caseInsensitiveCompare("data:") == .orderedSame,
            let comma = source.firstIndex(of: ",")
        else { return nil }
        let header = source[source.index(source.startIndex, offsetBy: 5)..<comma]
        let payload = String(source[source.index(after: comma)...])
        let isBase64 = header.split(separator: ";").dropFirst().contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("base64") == .orderedSame
        }
        let bytes: Data?
        if isBase64 {
            let decodedPayload =
                payload.contains("%") ? (payload.removingPercentEncoding ?? payload) : payload
            bytes = Data(base64Encoded: decodedPayload, options: .ignoreUnknownCharacters)
        } else {
            bytes = (payload.removingPercentEncoding ?? payload).data(using: .utf8)
        }
        guard let data = bytes, !data.isEmpty,
            let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(imageSource) > 0,
            let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil),
            cgImage.width > 0, cgImage.height > 0
        else { return nil }
        return DecodedImage(cgImage)
    }

    private static func sampleBitmapAlpha(
        _ image: DecodedImage,
        width: Int,
        height: Int,
        contentSize: CGSize,
        box: Box,
        scale: Double
    ) -> [Float]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmap = image.bitmap(for: contentSize, scale: scale)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drew = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard
                let context = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: rgbaBitmapInfo.rawValue
                )
            else { return false }
            switch box.imageSampling {
            case .pixelated, .crispEdges: context.interpolationQuality = .none
            case .linear: context.interpolationQuality = .low
            case .auto, .cropped, .video: context.interpolationQuality = .high
            }
            context.draw(bitmap, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
        let inv255: Float = 1.0 / 255.0
        var alphas = [Float](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            alphas[index] = Float(rgba[index * 4 + 3]) * inv255
        }
        return alphas
    }

    // MARK: - Analytical Horizontal Extents

    private static func roundedRectExtent(
        _ rect: CGRect,
        radii: CornerRadii,
        yMin: Double,
        yMax: Double
    ) -> (minX: Double, maxX: Double)? {
        let y0 = max(yMin, rect.minY)
        let y1 = min(yMax, rect.maxY)
        guard y1 > y0 else { return nil }

        let tlW = Double(radii.x[0])
        let tlH = Double(radii.y[0])
        let trW = Double(radii.x[1])
        let trH = Double(radii.y[1])
        let brW = Double(radii.x[2])
        let brH = Double(radii.y[2])
        let blW = Double(radii.x[3])
        let blH = Double(radii.y[3])

        // Left edge: minimum x over y in [y0, y1].
        var minX = Double.infinity
        let tlBottom = rect.minY + tlH
        let blTop = rect.maxY - blH
        if y1 > tlBottom && y0 < blTop {
            minX = rect.minX
        }
        if tlH > 0 && y0 < tlBottom {
            let yEval = min(y1, tlBottom)
            let dy = tlBottom - yEval
            let ratio = min(1, max(0, dy / tlH))
            let x = rect.minX + tlW * (1 - sqrt(max(0, 1 - ratio * ratio)))
            minX = min(minX, x)
        }
        if blH > 0 && y1 > blTop {
            let yEval = max(y0, blTop)
            let dy = yEval - blTop
            let ratio = min(1, max(0, dy / blH))
            let x = rect.minX + blW * (1 - sqrt(max(0, 1 - ratio * ratio)))
            minX = min(minX, x)
        }

        // Right edge: maximum x over y in [y0, y1].
        var maxX = -Double.infinity
        let trBottom = rect.minY + trH
        let brTop = rect.maxY - brH
        if y1 > trBottom && y0 < brTop {
            maxX = rect.maxX
        }
        if trH > 0 && y0 < trBottom {
            let yEval = min(y1, trBottom)
            let dy = trBottom - yEval
            let ratio = min(1, max(0, dy / trH))
            let x = rect.maxX - trW * (1 - sqrt(max(0, 1 - ratio * ratio)))
            maxX = max(maxX, x)
        }
        if brH > 0 && y1 > brTop {
            let yEval = max(y0, brTop)
            let dy = yEval - brTop
            let ratio = min(1, max(0, dy / brH))
            let x = rect.maxX - brW * (1 - sqrt(max(0, 1 - ratio * ratio)))
            maxX = max(maxX, x)
        }

        guard minX.isFinite, maxX.isFinite, maxX > minX else { return nil }
        return (minX, maxX)
    }

    private static func ellipseExtent(
        center: CGPoint,
        rx: Double,
        ry: Double,
        yMin: Double,
        yMax: Double
    ) -> (minX: Double, maxX: Double)? {
        let y0 = max(yMin, center.y - ry)
        let y1 = min(yMax, center.y + ry)
        guard y1 > y0 else { return nil }
        let dy: Double
        if center.y >= y0 && center.y <= y1 {
            dy = 0
        } else {
            dy = min(abs(y0 - center.y), abs(y1 - center.y))
        }
        let ratio = min(1, max(0, dy / ry))
        let dx = rx * sqrt(max(0, 1 - ratio * ratio))
        guard dx > 0 else { return nil }
        return (center.x - dx, center.x + dx)
    }

    /// Exact Minkowski sum extent of a polygon with disk radius `margin` across `[yMin, yMax]`:
    /// `P ⊕ D(m) = P ∪ (⋃_v D(v, m)) ∪ (⋃_e Rect(e, m))`.
    private static func polygonExtent(
        _ vertices: [CGPoint],
        margin: Double,
        yMin: Double,
        yMax: Double
    ) -> (minX: Double, maxX: Double)? {
        var minX = Double.infinity
        var maxX = -Double.infinity

        func includeSegment(_ a: CGPoint, _ b: CGPoint) {
            let segMinY = min(a.y, b.y)
            let segMaxY = max(a.y, b.y)
            guard segMaxY > yMin && segMinY < yMax else { return }
            let dy = b.y - a.y
            if abs(dy) < 1e-12 {
                // Horizontal segment strictly inside (yMin, yMax).
                minX = min(minX, min(a.x, b.x))
                maxX = max(maxX, max(a.x, b.x))
                return
            }
            let clampedA = max(yMin, min(yMax, a.y))
            let clampedB = max(yMin, min(yMax, b.y))
            let xA = a.x + (clampedA - a.y) * (b.x - a.x) / dy
            let xB = a.x + (clampedB - a.y) * (b.x - a.x) / dy
            minX = min(minX, min(xA, xB))
            maxX = max(maxX, max(xA, xB))
        }

        for index in vertices.indices {
            let a = vertices[index]
            let b = vertices[(index + 1) % vertices.count]
            includeSegment(a, b)

            if margin > 0 {
                // Disk at vertex `a`
                if let disk = ellipseExtent(center: a, rx: margin, ry: margin, yMin: yMin, yMax: yMax) {
                    minX = min(minX, disk.minX)
                    maxX = max(maxX, disk.maxX)
                }
                // Swept edge rectangle `Rect(a->b, margin)`
                let dx = b.x - a.x
                let dy = b.y - a.y
                let length = hypot(dx, dy)
                if length > 1e-12 {
                    let nx = -dy / length * margin
                    let ny = dx / length * margin
                    let p0 = CGPoint(x: a.x + nx, y: a.y + ny)
                    let p1 = CGPoint(x: b.x + nx, y: b.y + ny)
                    let p2 = CGPoint(x: b.x - nx, y: b.y - ny)
                    let p3 = CGPoint(x: a.x - nx, y: a.y - ny)
                    includeSegment(p0, p1)
                    includeSegment(p1, p2)
                    includeSegment(p2, p3)
                    includeSegment(p3, p0)
                }
            }
        }

        guard minX.isFinite, maxX.isFinite, maxX > minX else { return nil }
        return (minX, maxX)
    }

    private static func alphaRowsExtent(
        _ mask: AlphaRowMask,
        yMin: Double,
        yMax: Double
    ) -> (minX: Double, maxX: Double)? {
        let margin = mask.margin
        var minX = Double.infinity
        var maxX = -Double.infinity
        for row in mask.rows {
            if row.maxY + margin <= yMin { continue }
            if row.minY - margin >= yMax { break }
            let dx: Double
            if row.maxY > yMin && row.minY < yMax {
                dx = margin
            } else if margin > 0 {
                let dy = row.maxY <= yMin ? (yMin - row.maxY) : (row.minY - yMax)
                guard dy < margin else { continue }
                dx = sqrt(max(0, margin * margin - dy * dy))
            } else {
                continue
            }
            minX = min(minX, row.minX - dx)
            maxX = max(maxX, row.maxX + dx)
        }
        guard minX.isFinite, maxX.isFinite, maxX > minX else { return nil }
        return (minX, maxX)
    }
}
