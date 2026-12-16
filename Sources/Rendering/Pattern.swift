import Foundation
import Graphics
import simd

/// A repeating layer occupies an integral number of texels per tile, even when
/// its CSS period is fractional. Interpolate across the wrap boundary and include
/// partial coverage at the start of a space between tiles.
struct PatternSampler {
    private let size: SIMD2<Double>
    private let step: SIMD2<Double>
    private let samples: SIMD2<Double>
    private let texel: SIMD2<Double>
    private let coverageExtent: SIMD2<Double>
    let needsFiltering: Bool

    init(_ pattern: TilePattern, scale: Double) {
        size = SIMD2(pattern.size.width, pattern.size.height)
        step = SIMD2(pattern.step.width, pattern.step.height)
        let period = step * scale
        samples = ceil(period)
        needsFiltering = samples != period
        texel = step / samples
        coverageExtent = size / texel
    }

    func color(at point: SIMD2<Double>, sample: (SIMD2<Double>) -> Color) -> Color {
        let local = point - floor(point / step) * step
        if !needsFiltering {
            guard local.x < size.x, local.y < size.y else { return .zero }
            return sample(local)
        }
        let position = local / texel - 0.5
        let base = floor(position)
        let t = SIMD2<Float>(position - base)

        func read(_ location: SIMD2<Double>) -> Color {
            let index = location - floor(location / samples) * samples
            let coverage = simd_clamp(coverageExtent - index, .zero, SIMD2(repeating: 1))
            let alpha = Float(coverage.x * coverage.y)
            guard alpha > 0 else { return .zero }
            return sample((index + 0.5) * texel) * alpha
        }
        let a = read(base)
        let b = read(base + SIMD2(1, 0))
        let c = read(base + SIMD2(0, 1))
        let d = read(base + 1)
        let top = a + (b - a) * t.x
        let bottom = c + (d - c) * t.x
        return top + (bottom - top) * t.y
    }
}
