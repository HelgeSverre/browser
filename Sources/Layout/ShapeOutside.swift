import CSS
import CoreGraphics
import Foundation
import Graphics

/// CSS Shapes 1 float exclusion geometry for `shape-outside` + `shape-margin`.
///
/// All coordinates are stored relative to the float's `marginBox.origin` so shifting the float
/// during margin collapse keeps the shape aligned automatically. The effective exclusion contour
/// is always clipped to the float's `marginBox` (CSS Shapes 1 §6.1, §6.3).
struct FloatShapeExclusion {
    private enum Geometry {
        case empty
        case roundedRect(CGRect, CornerRadii)
        case ellipse(center: CGPoint, rx: Double, ry: Double)
        case polygon([CGPoint], margin: Double)
    }

    private let geometry: Geometry
    /// Maximum vertical offset of the exclusion contour within `marginBox` (`[0, marginBox.height]`).
    let maxLocalY: Double

    /// Returns `nil` when `shape-outside` is `none` / unset (meaning normal rectangular `marginBox`).
    /// Returns an `.empty` exclusion when a valid shape has zero area (excluding nothing from lines).
    init?(box: Box, marginBox: CGRect, containingWidth: Double) {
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
        }
        return min(limit, max(0, raw))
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
}
