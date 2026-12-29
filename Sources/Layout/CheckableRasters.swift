import CoreGraphics
import Foundation
import Graphics

/// One image per distinct, pixel-aligned native hairline in this paint pass.
/// Leave wide strokes, fractional placement and oversized surfaces as vectors.
final class CheckableRasters {
    private var availablePixels: Double
    private var images: [CheckableOutline: CGImage] = [:]

    init(canvas: CGSize) {
        // The display list retains every distinct image. Bound their combined
        // storage to one canvas, even for many overlapping, differently sized inputs.
        availablePixels = canvas.width * canvas.height
    }

    func image(in rect: CGRect, corner: Double, inset: Double, ink: Color, paper: Color, surface: Color?)
        -> CGImage?
    {
        guard ink.x == ink.y, ink.y == ink.z, ink.w == 1,
            paper.x == paper.y, paper.y == paper.z, paper.w == 1,
            rect == rect.integral, rect.width >= 2,
            rect.width <= Double(DecodedImage.maximumTextureDimension)
        else { return nil }
        let background = surface.flatMap { $0.w == 1 ? $0 : nil } ?? Color(repeating: 1)
        func byte(_ value: Float) -> UInt8 { UInt8((max(0, min(1, value)) * 255).rounded()) }
        let outline = CheckableOutline(
            side: Int(rect.width),
            corner: corner,
            inset: inset,
            ink: Int(byte(ink.x)),
            paper: Int(byte(paper.x)),
            surface: SIMD4(byte(background.x), byte(background.y), byte(background.z), 0)
        )
        if let image = images[outline] { return image }
        let area = rect.width * rect.height
        guard area <= availablePixels, let image = outline.rasterize() else { return nil }
        availablePixels -= area
        images[outline] = image
        return image
    }
}

/// At one device pixel, stroking the boundary and filling a ring give different
/// coverage. Scan the inset field, then composite the connected hairline over it.
/// Both renderers can draw the resulting premultiplied image on any surface.
/// Coverage follows the scan conversion conventions of Skia's analytic
/// path and antialiased hairline rasterizers (SkScan_AAAPath and SkScan_Antihair).
private struct CheckableOutline: Hashable {
    let side: Int
    let corner: Double
    let inset: Double
    let ink: Int
    let paper: Int
    let surface: Pixel

    typealias Point = SIMD2<Double>
    typealias Pixel = SIMD4<UInt8>

    func rasterize() -> CGImage? {
        var pixels = [Pixel](repeating: surface, count: side * side)
        guard fill(&pixels) else { return nil }
        let arcs = corners(inset: 0.5)
        guard var previous = arcs.last?.end else { return nil }
        for arc in arcs {
            line(from: previous, to: arc.start, pixels: &pixels)
            previous = arc.start
            let error = (arc.start + arc.end) / 2 - arc.control
            let segments = subdivisions(error.rounded(.awayFromZero), hairline: true)
            for i in 1...segments {
                let next = arc.point(Double(i) / Double(segments))
                line(from: previous, to: next, pixels: &pixels)
                previous = next
            }
        }
        for i in pixels.indices where pixels[i].w < 255 {
            pixels[i] = premultiplied(pixels[i])
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: side,
            height: side,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private struct Arc {
        let start: Point
        let control: Point
        let end: Point

        func point(_ t: Double) -> Point {
            start * ((1 - t) * (1 - t)) + control * (2 * t * (1 - t)) + end * (t * t)
        }
    }

    // Approximate each quarter circle with tangent quadratics. Bisect until
    // the conic approximation error is at most a quarter of a device pixel.
    private func corners(inset: Double) -> [Arc] {
        let radius = min(Double(side) / 2 - inset, corner)
        let center = inset + radius
        let weight = sqrt(2.0) - 1
        var error = sqrt(2.0) * radius * weight * weight / 4
        var count = 1
        while error > 0.25 {
            count *= 2
            error /= 4
        }
        let step = Double.pi / (2 * Double(count))
        var result = [Arc]()
        for turn in 0..<4 {
            func point(_ index: Double, control: Bool = false) -> Point {
                let angle = step * index
                let distance = control ? radius / cos(step / 2) : radius
                var p = Point(center - distance * cos(angle), center - distance * sin(angle))
                if index <= 0.5 { p.x = inset }
                if index >= Double(count) - 0.5 { p.y = inset }
                if index == Double(count) { p.x = center }
                for _ in 0..<turn { p = Point(Double(side) - p.y, p.x) }
                return p
            }
            for i in 0..<count {
                let t = Double(i)
                result.append(Arc(start: point(t), control: point(t + 0.5, control: true), end: point(t + 1)))
            }
        }
        return result
    }

    // Bisecting a quadratic quarters its deviation from the chord. The
    // hairline error is in pixels and the field curvature is in 1/64 pixels.
    private func subdivisions(_ delta: Point, hairline: Bool) -> Int {
        let x = abs(Int(delta.x))
        let y = abs(Int(delta.y))
        let length = max(x, y) + min(x, y) / 2
        let units = hairline ? length * 2 : (length + 16) / 32
        return max(2, 1 << ((Int.bitWidth - units.leadingZeroBitCount) / 2))
    }

    // Compositing the paper and rim separately rounds each layer to 8 bits.
    // Use the parent's solid color as a rounding hint and subtract its share
    // again. Keep the real alpha even over an image or an overlapping sibling.
    private func premultiplied(_ pixel: Pixel) -> Pixel {
        let alpha = Int(pixel.w)
        func channel(_ value: UInt8, _ background: UInt8) -> UInt8 {
            let transmitted = ((255 - alpha) * Int(background) + 127) / 255
            return UInt8(min(alpha, max(0, Int(value) - transmitted)))
        }
        return Pixel(
            channel(pixel.x, surface.x),
            channel(pixel.y, surface.y),
            channel(pixel.z, surface.z),
            pixel.w
        )
    }

    private func over(_ pixel: Pixel, gray: Int, coverage: Int, clipped: Bool) -> Pixel {
        if coverage == 0 { return pixel }
        if coverage == 255 { return Pixel(UInt8(gray), UInt8(gray), UInt8(gray), 255) }
        func blend(_ d: Int, _ s: Int) -> Int {
            // Mask compositing rounds the two premultiplied contributions
            // separately. Interior line spans interpolate in a single step.
            if clipped {
                return d * (256 - coverage) / 256 + s * (coverage + 1) / 256
            }
            let alpha = coverage + (coverage >> 7)
            return (d * (256 - alpha) + s * alpha) >> 8
        }
        func channel(_ value: UInt8) -> UInt8 { UInt8(blend(Int(value), gray)) }
        let alpha = 255 - blend(255 - Int(pixel.w), 0)
        return Pixel(channel(pixel.x), channel(pixel.y), channel(pixel.z), UInt8(alpha))
    }

    // Wu's line algorithm. Walk the longer axis on a 1/64 pixel grid and
    // share the segment's length in each column between adjacent pixel centers.
    private func line(from start: Point, to end: Point, pixels: inout [Pixel]) {
        var x = Int(start.x * 64)
        var y = Int(start.y * 64)
        var u = Int(end.x * 64)
        var v = Int(end.y * 64)
        let steep = abs(u - x) <= abs(v - y)
        if steep {
            swap(&x, &y)
            swap(&u, &v)
        }
        if x > u {
            swap(&x, &u)
            swap(&y, &v)
        }
        guard x < u else { return }
        let clipped = min(x, y, v) < 64 || max(u, y, v) > (side - 1) * 64
        // Keep the slope and the sample center in 16.16 fixed point.
        let slope = ((v - y) << 16) / (u - x)
        for i in (x / 64)..<((u + 63) / 64) {
            let center = (y << 10) + ((slope * (i * 64 + 32 - x) + 32) >> 6) + 32768
            let j = center >> 16
            let fraction = (center >> 8) & 255
            let length = min(u, (i + 1) * 64) - max(x, i * 64)
            for row in (j - 1)...j where (0..<side).contains(row) {
                let index = steep ? i * side + row : row * side + i
                let alpha = (row == j ? fraction : 255 - fraction) * length / 64
                pixels[index] = over(pixels[index], gray: ink, coverage: alpha, clipped: clipped)
            }
        }
    }

    // Scan convert the two monotone sides of the inset field. Edges share a
    // quarter-pixel Y grid so that each row is a sum of disjoint trapezoids.
    private struct Edge {
        let x, top, slope, bottom: Double
        let smooth: Bool?

        func continues(into next: Edge) -> Bool {
            smooth ?? (abs(slope - next.slope) <= 1 && next.bottom - next.top >= 1)
        }
    }

    private func edges(_ arc: Arc) -> [Edge] {
        func fixed(_ p: Point) -> Point { (p * 256).rounded(.down) / 256 }
        func snap(_ y: Double) -> Double { (y * 4).rounded() / 4 }
        let start = fixed(arc.start.y < arc.end.y ? arc.start : arc.end)
        let end = fixed(arc.start.y < arc.end.y ? arc.end : arc.start)
        let curve = Arc(start: start, control: fixed(arc.control), end: end)
        let curvature = start - curve.control * 2 + end
        let segments = subdivisions((curvature * -64).rounded(.down), hairline: false)
        let delta = curvature * (2.0 / Double(segments * segments))
        var origin = Point(start.x, snap(start.y))
        var last = origin
        let bottom = snap(end.y)
        var result: [Edge] = []
        for i in 1...segments {
            var point = curve.point(Double(i) / Double(segments))
            point.y += snap(start.y) - start.y
            let step = point - last
            last = point
            let final = i == segments
            var y = final ? bottom : min(bottom, snap(point.y))
            guard y > origin.y else { continue }
            let dx = floor((point.x - origin.x) * 64)
            // For long edges, intersect the nearest scanline with the
            // original chord so snapping Y does not change its slope.
            let tall = !final && step.y >= 2
            let dy = tall ? floor((point.y - origin.y) * 64) : (y - origin.y) * 64
            let slope = (dx / dy * 65536).rounded(.towardZero) / 65536
            if tall {
                y = min(bottom, point.y.rounded())
                point.x -= slope * (point.y - y)
            }
            let smooth =
                bottom < snap(Double(side) - inset) && step.y >= 1
                && abs(step.x + delta.x) >= 2 * abs(delta.x) && abs(step.y + delta.y) >= 2 * abs(delta.y)
            result.append(
                Edge(x: origin.x, top: origin.y, slope: slope, bottom: y, smooth: final ? nil : smooth)
            )
            origin = Point(point.x, y)
        }
        return result
    }

    private func fill(_ pixels: inout [Pixel]) -> Bool {
        var left: [Edge] = []
        var right: [Edge] = []
        let center = Double(side) / 2
        for arc in corners(inset: inset) {
            if arc.control.x < center { left += edges(arc) } else { right += edges(arc) }
        }
        if corner + inset < center {
            let top = ((inset + corner) * 4).rounded() / 4
            let bottom = Double(side) - top
            left.append(Edge(x: inset, top: top, slope: 0, bottom: bottom, smooth: nil))
            right.append(Edge(x: Double(side) - inset, top: top, slope: 0, bottom: bottom, smooth: nil))
        }
        left.sort { $0.top < $1.top }
        right.sort { $0.top < $1.top }
        guard left.count == right.count else { return false }
        var row = [Int](repeating: 0, count: side)
        var y = left.first?.top ?? 0
        for i in left.indices {
            let a = left[i]
            let b = right[i]
            guard a.top == b.top && a.bottom == b.bottom else { return false }
            // A nearly straight continuation can finish the current row.
            let smooth =
                i + 1 < left.count && a.continues(into: left[i + 1]) && b.continues(into: right[i + 1])
            let bottom = smooth ? ceil(a.bottom) : a.bottom
            while y < bottom {
                let line = Int(y)
                let next = min(Double(line + 1), bottom)
                let weight = Int((255 * (next - y)).rounded())
                for x in row.indices { row[x] += weight }
                let vertical = a.slope == 0 && b.slope == 0
                trim(&row, edge: a, from: y, to: next, weight: weight, right: false, vertical: vertical)
                trim(&row, edge: b, from: y, to: next, weight: weight, right: true, vertical: vertical)
                if next == Double(line + 1) || i == left.count - 1 && next == bottom {
                    for x in row.indices {
                        pixels[line * side + x] = over(
                            surface,
                            gray: paper,
                            coverage: min(255, max(0, row[x])),
                            clipped: true
                        )
                        row[x] = 0
                    }
                }
                y = next
            }
        }
        return true
    }

    // Subtract the area outside an edge. Reflect the right edge so both sides
    // use the same triangle and trapezoid areas on a 1/16 pixel grid.
    private func trim(
        _ row: inout [Int],
        edge: Edge,
        from top: Double,
        to bottom: Double,
        weight: Int,
        right: Bool,
        vertical: Bool
    ) {
        func position(_ y: Double) -> Double {
            let x = edge.x + edge.slope * (y - edge.top)
            let snapped = min(Double(side), max(0, (x * 16).rounded() / 16))
            return right ? Double(side) - snapped : snapped
        }
        let x = position(top)
        let end = position(bottom)
        let a = min(x, end)
        let b = max(x, end)
        let first = floor(a)
        let last = ceil(b)
        let inverse = 64 / max(1, abs(floor(edge.slope * 64)))
        func triangle(_ width: Double) -> Int { Int(4 * width * width * floor(inverse * 32)) }
        for i in 0..<Int(last) {
            let x = Double(i)
            let outside: Int
            if x < first {
                outside = weight
            } else if vertical {
                outside = weight - Int((Double(weight) * (1 - inset)).rounded())
            } else if last - first == 1 {
                let area = Int((last - (a + b) / 2) * 256)
                outside = weight - (weight == 255 ? area : area * weight / 256)
            } else if x == first {
                outside = weight - triangle(first + 1 - a)
            } else if x == last - 1 {
                let width = b - x
                outside = last - first == 2 ? triangle(width) : Int(128 * width * width * inverse)
            } else {
                outside = Int(256 * (b - x - 0.5) * inverse)
            }
            row[right ? side - 1 - i : i] -= max(0, outside)
        }
    }
}
