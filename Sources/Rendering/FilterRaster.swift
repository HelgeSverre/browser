import CoreGraphics
import Foundation
import Graphics
import simd

/// Clamp a CSS blur radius (scaled to device pixels) to a finite sigma relative
/// to the surface dimensions so neither box-blur integer math nor
/// `MPSImageGaussianBlur` can overflow or receive a non-finite `Float`.
func clampedBlurSigma(radius: Double, scale: Double, width: Int, height: Int) -> Double {
    guard radius > 0, !radius.isNaN, scale.isFinite, scale > 0, width > 0, height > 0 else {
        return 0
    }
    let maxSigma = min(Double(max(width, height)) * 2, RenderLimits.maximumDimension * 2)
    let scaled = radius * scale
    guard !scaled.isNaN else { return 0 }
    return min(scaled, maxSigma)
}

extension Raster {
    /// A blur reads transparent pixels beyond the edges, or a mirror image of the raster.
    mutating func applyFilters(
        _ filters: [FilterOperation],
        scale: Double,
        mirrorsEdges: Bool = false,
        surfaceBounds: CGRect? = nil,
        referenceBox: CGRect? = nil
    ) {
        let count = width * height
        guard count > 0, !filters.isEmpty else { return }

        let resolvedSurface =
            surfaceBounds ?? CGRect(origin: .zero, size: CGSize(width: width, height: height))
        let resolvedReference = referenceBox ?? resolvedSurface

        var buffer = [SIMD4<Float>](repeating: .zero, count: count)
        pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let samples = bytes.bindMemory(to: Pixel.self)
            let inv255: Float = 1.0 / 255.0
            for i in 0..<count {
                buffer[i] = SIMD4<Float>(samples[i]) * inv255
            }
        }

        var scratch = [SIMD4<Float>](repeating: .zero, count: count)

        for operation in filters {
            switch operation {
            case .colorMatrix(let matrix):
                for i in 0..<count where buffer[i].w > 0 {
                    let result = matrix * buffer[i]
                    let alpha = min(Float(1), max(Float(0), result.w))
                    buffer[i] = simd_clamp(result, .zero, SIMD4(repeating: alpha))
                }

            case .blur(let radius) where radius > 0:
                let sigma = clampedBlurSigma(radius: radius, scale: scale, width: width, height: height)
                if sigma > 0 {
                    blurRGBA(
                        source: &buffer,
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
                // Every shadow in one operation is cast by the same input alpha.
                let caster = buffer.map(\.w)
                if case .shadows = operation {
                    for i in 0..<count { buffer[i] = .zero }
                }
                for shadow in operation.castShadows {
                    compositeShadow(shadow, castBy: caster, under: &buffer, scratch: &scratch, scale: scale)
                }

            case .svgFilter(let graph):
                let surfaceWidth = width
                let surfaceHeight = height
                graph.evaluate(
                    buffer: &buffer,
                    width: surfaceWidth,
                    height: surfaceHeight,
                    surfaceBounds: resolvedSurface,
                    referenceBox: resolvedReference,
                    userOrigin: resolvedReference.origin,
                    scale: scale,
                    images: {
                        graph.embeddedImageLayer(for: $0, width: surfaceWidth, height: surfaceHeight)
                    },
                    paint: { graph.embeddedPaintLayer(for: $0, count: count) }
                )
            }
        }

        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let samples = bytes.bindMemory(to: Pixel.self)
            for i in 0..<count {
                let scaled = simd_clamp(buffer[i] * 255, .zero, SIMD4(repeating: 255))
                samples[i] = Pixel(scaled.rounded(.toNearestOrAwayFromZero))
            }
        }
    }

    /// Composite `buffer` over one shadow of the `caster` alpha mask.
    private func compositeShadow(
        _ shadow: CastShadow,
        castBy caster: [Float],
        under buffer: inout [SIMD4<Float>],
        scratch: inout [SIMD4<Float>],
        scale: Double
    ) {
        let count = width * height
        let clampedColor = simd_clamp(shadow.color, .zero, SIMD4(repeating: 1))
        guard clampedColor.w > 0 else { return }
        let dx = shadow.offset.width * scale
        let dy = shadow.offset.height * scale
        guard dx.isFinite, dy.isFinite,
            abs(dx) <= Double(width) + 1, abs(dy) <= Double(height) + 1
        else { return }
        var alpha = caster
        let sigma = clampedBlurSigma(radius: shadow.blur, scale: scale, width: width, height: height)
        if sigma > 0 {
            var alphaScratch = [Float](repeating: 0, count: count)
            blurAlpha(
                source: &alpha,
                scratch: &alphaScratch,
                width: width,
                height: height,
                sigma: sigma
            )
        }
        let premulShadow = SIMD4<Float>(
            clampedColor.x * clampedColor.w,
            clampedColor.y * clampedColor.w,
            clampedColor.z * clampedColor.w,
            clampedColor.w
        )
        for y in 0..<height {
            let rowOffset = y * width
            let srcY = Double(y) - dy
            guard srcY.isFinite, srcY >= -1, srcY < Double(height) else {
                for x in 0..<width { scratch[rowOffset + x] = buffer[rowOffset + x] }
                continue
            }
            let y0 = Int(floor(srcY))
            let fy = Float(srcY - Double(y0))
            let wy0 = 1 - fy
            let wy1 = fy
            for x in 0..<width {
                let src = buffer[rowOffset + x]
                let srcX = Double(x) - dx
                guard srcX.isFinite, srcX >= -1, srcX < Double(width) else {
                    scratch[rowOffset + x] = src
                    continue
                }
                let x0 = Int(floor(srcX))
                let fx = Float(srcX - Double(x0))
                let wx0 = 1 - fx
                let wx1 = fx
                var shadowAlpha: Float = 0
                if y0 >= 0 && y0 < height {
                    let r0 = y0 * width
                    if x0 >= 0 && x0 < width { shadowAlpha += alpha[r0 + x0] * (wx0 * wy0) }
                    if x0 + 1 >= 0 && x0 + 1 < width {
                        shadowAlpha += alpha[r0 + x0 + 1] * (wx1 * wy0)
                    }
                }
                if y0 + 1 >= 0 && y0 + 1 < height {
                    let r1 = (y0 + 1) * width
                    if x0 >= 0 && x0 < width { shadowAlpha += alpha[r1 + x0] * (wx0 * wy1) }
                    if x0 + 1 >= 0 && x0 + 1 < width {
                        shadowAlpha += alpha[r1 + x0 + 1] * (wx1 * wy1)
                    }
                }
                let shadow = premulShadow * shadowAlpha
                scratch[rowOffset + x] = src + shadow * (1 - src.w)
            }
        }
        swap(&buffer, &scratch)
    }

    func cropped(from source: CGRect, to target: CGRect) -> Raster {
        guard target.width.isFinite, target.height.isFinite,
            target.minX.isFinite, target.minY.isFinite,
            let targetWidth = Int(exactly: target.width.rounded(.down)),
            let targetHeight = Int(exactly: target.height.rounded(.down)),
            targetWidth > 0, targetHeight > 0,
            DecodedImage.canRepresentRGBA(width: targetWidth, height: targetHeight)
        else {
            return Raster(width: 0, height: 0, pixels: Data())
        }
        var output = Data(count: targetWidth * targetHeight * RenderLimits.bytesPerPixel)
        guard source.minX.isFinite, source.minY.isFinite,
            let offsetX = Int(exactly: (target.minX - source.minX).rounded(.towardZero)),
            let offsetY = Int(exactly: (target.minY - source.minY).rounded(.towardZero)),
            offsetX > -targetWidth, offsetX < width,
            offsetY > -targetHeight, offsetY < height
        else {
            return Raster(width: targetWidth, height: targetHeight, pixels: output)
        }
        output.withUnsafeMutableBytes { dstBytes in
            pixels.withUnsafeBytes { srcBytes in
                let dst = dstBytes.bindMemory(to: Pixel.self)
                let src = srcBytes.bindMemory(to: Pixel.self)
                for y in 0..<targetHeight {
                    let sy = y + offsetY
                    guard sy >= 0 && sy < height else { continue }
                    let xStart = max(0, -offsetX)
                    let xEnd = min(targetWidth, width - offsetX)
                    guard xStart < xEnd else { continue }
                    let dstRow = y * targetWidth + xStart
                    let srcRow = sy * width + (xStart + offsetX)
                    for i in 0..<(xEnd - xStart) {
                        dst[dstRow + i] = src[srcRow + i]
                    }
                }
            }
        }
        return Raster(width: targetWidth, height: targetHeight, pixels: output)
    }
}

private func blurRGBA(
    source: inout [SIMD4<Float>],
    scratch: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    sigma: Double,
    mirrorsEdges: Bool
) {
    if sigma > directGaussianMaxSigma {
        boxBlur3PassRGBA(
            source: &source,
            scratch: &scratch,
            width: width,
            height: height,
            sigma: sigma,
            mirrorsEdges: mirrorsEdges
        )
        return
    }
    if mirrorsEdges {
        mirroredGaussianBlur(source: &source, scratch: &scratch, width: width, height: height, sigma: sigma)
        return
    }
    gaussianBlur(source: &source, scratch: &scratch, width: width, height: height, sigma: sigma)
}

private func blurAlpha(
    source: inout [Float],
    scratch: inout [Float],
    width: Int,
    height: Int,
    sigma: Double
) {
    if sigma > directGaussianMaxSigma {
        boxBlur3PassAlpha(source: &source, scratch: &scratch, width: width, height: height, sigma: sigma)
        return
    }
    let weights = gaussianWeights(sigma: sigma)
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
}

/// Filter Effects 1 §15.17 3-pass box blur windows approximating Gaussian `sigma`.
private func boxBlurWindows(sigma: Double) -> [(left: Int, right: Int)] {
    let safeSigma = min(max(0, sigma.isFinite ? sigma : 0), RenderLimits.maximumDimension * 2)
    let d = max(1, Int(floor(safeSigma * 3.0 * sqrt(2.0 * .pi) / 4.0 + 0.5)))
    let half = d / 2
    if d % 2 == 1 {
        return [(half, half), (half, half), (half, half)]
    }
    return [(half, half - 1), (half - 1, half), (half, half)]
}

private func boxBlur3PassRGBA(
    source: inout [SIMD4<Float>],
    scratch: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    sigma: Double,
    mirrorsEdges: Bool
) {
    let passes = boxBlurWindows(sigma: sigma)
    // Pad the 1D scratch line by the support of the last two passes so Pass 1 does
    // not truncate blurred energy outside 0..<count that Passes 2 and 3 diffuse back in.
    // Mirrored pixels need the support of all three.
    let pad =
        mirrorsEdges
        ? passes.reduce(0) { $0 + max($1.left, $1.right) }
        : min(passes[1].left + passes[2].left, max(width, height) * 2)
    var line = [SIMD4<Float>](repeating: .zero, count: max(width, height) + 2 * pad)
    var out = line

    func runLine(count: Int, left: Int, right: Int) {
        let invWidth = 1.0 / Double(left + right + 1)
        var sum = SIMD4<Double>.zero
        for j in 0...min(right, count - 1) {
            sum += SIMD4<Double>(line[j])
        }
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
        for i in 0..<pad { line[i] = mirrorsEdges ? source[row + mirrored(i - pad, count: width)] : .zero }
        for x in 0..<width { line[pad + x] = source[row + x] }
        for i in (pad + width)..<paddedW {
            line[i] = mirrorsEdges ? source[row + mirrored(i - pad, count: width)] : .zero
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
            line[i] = mirrorsEdges ? scratch[mirrored(i - pad, count: height) * width + x] : .zero
        }
        for y in 0..<height { line[pad + y] = scratch[y * width + x] }
        for i in (pad + height)..<paddedH {
            line[i] = mirrorsEdges ? scratch[mirrored(i - pad, count: height) * width + x] : .zero
        }
        for (left, right) in passes {
            runLine(count: paddedH, left: left, right: right)
            swap(&line, &out)
        }
        for y in 0..<height { source[y * width + x] = line[pad + y] }
    }
}

private func boxBlur3PassAlpha(
    source: inout [Float],
    scratch: inout [Float],
    width: Int,
    height: Int,
    sigma: Double
) {
    let passes = boxBlurWindows(sigma: sigma)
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
