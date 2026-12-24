import Foundation
import simd

/// Threshold above which Gaussian blur switches from direct separable convolution
/// to O(W*H) box-blur / MPS approximation so arbitrarily large radii stay fast.
package let directGaussianMaxSigma = 32.0

/// Exact 1D Gaussian kernel half-weights for `k = 0...ceil(3 * sigma)`,
/// normalized so `weights[0] + 2 * sum(weights[1...]) == 1`.
/// Shared by canvas drawing, the software renderer and the Metal compute shader.
package func gaussianWeights(sigma: Double) -> [Float] {
    guard sigma.isFinite, sigma > 0 else { return [1] }
    let radius = max(1, Int(ceil(3 * min(sigma, directGaussianMaxSigma))))
    var weights = [Double](repeating: 0, count: radius + 1)
    let invTwoSigmaSq = 1.0 / (2.0 * sigma * sigma)
    weights[0] = 1.0
    var sum = 1.0
    for k in 1...radius {
        let weight = exp(-Double(k * k) * invTwoSigmaSq)
        weights[k] = weight
        sum += 2.0 * weight
    }
    let scale = 1.0 / sum
    return weights.map { Float($0 * scale) }
}

/// Convolves both axes of `source` directly. Samples outside the surface are transparent.
package func gaussianBlur(
    source: inout [SIMD4<Float>],
    scratch: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    sigma: Double
) {
    let weights = gaussianWeights(sigma: sigma)
    guard weights.count > 1 else { return }
    let radius = weights.count - 1
    let w0 = weights[0]

    // Horizontal pass: source -> scratch (zero-extended outside bounds).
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

    // Vertical pass: scratch -> source (zero-extended outside bounds).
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
}
