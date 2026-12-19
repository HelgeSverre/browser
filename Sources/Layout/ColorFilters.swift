import CSS
import CoreGraphics
import Graphics
import simd

/// Convert CSS filter functions to ordered display-list operations.
func filterOperations(
    _ source: String,
    lengths: CSSLength = CSSLength(fontSize: 16, viewport: .zero),
    currentColor: Color = Color(0, 0, 0, 1)
) -> [FilterOperation]? {
    guard let parsed = CSSColorFilter.parse(source) else { return nil }
    var operations: [FilterOperation] = []
    operations.reserveCapacity(parsed.count)
    for filter in parsed {
        switch filter {
        case .brightness(let amount): operations.append(.colorMatrix(brightness(amount)))
        case .contrast(let amount): operations.append(.colorMatrix(contrast(amount)))
        case .grayscale(let amount): operations.append(.colorMatrix(grayscale(amount)))
        case .hueRotate(let degrees): operations.append(.colorMatrix(hueRotate(degrees)))
        case .invert(let amount): operations.append(.colorMatrix(invert(amount)))
        case .opacity(let amount): operations.append(.colorMatrix(opacity(amount)))
        case .saturate(let amount): operations.append(.colorMatrix(saturate(amount)))
        case .sepia(let amount): operations.append(.colorMatrix(sepia(amount)))
        case .blur(let lengthToken):
            guard let radius = lengths.resolve(lengthToken, basis: 0) else { return nil }
            operations.append(.blur(max(0, radius)))
        case .dropShadow(let offsetXToken, let offsetYToken, let blurToken, let colorToken):
            guard let dx = lengths.resolve(offsetXToken, basis: 0),
                let dy = lengths.resolve(offsetYToken, basis: 0)
            else { return nil }
            let blur: Double
            if let blurToken {
                guard let resolved = lengths.resolve(blurToken, basis: 0) else { return nil }
                blur = max(0, resolved)
            } else {
                blur = 0
            }
            let color: Color
            if let colorToken {
                if colorToken.lowercased() == "currentcolor" {
                    color = currentColor
                } else if let resolved = parseColor(colorToken) {
                    color = resolved
                } else {
                    return nil
                }
            } else {
                color = currentColor
            }
            operations.append(.dropShadow(offset: CGSize(width: dx, height: dy), blur: blur, color: color))
        }
    }
    return operations
}

/// Convert color-only CSS filter functions to ordered transforms on premultiplied sRGB pixels.
func colorFilters(_ source: String) -> [simd_float4x4]? {
    guard let operations = filterOperations(source) else { return nil }
    var matrices: [simd_float4x4] = []
    matrices.reserveCapacity(operations.count)
    for operation in operations {
        guard case .colorMatrix(let matrix) = operation else { return nil }
        matrices.append(matrix)
    }
    return matrices
}

private func brightness(_ amount: Float) -> simd_float4x4 {
    return diagonal(amount, amount, amount, 1)
}

private func contrast(_ amount: Float) -> simd_float4x4 {
    let offset = 0.5 * (1 - amount)
    return matrix(
        SIMD4(amount, 0, 0, offset),
        SIMD4(0, amount, 0, offset),
        SIMD4(0, 0, amount, offset),
        SIMD4(0, 0, 0, 1)
    )
}

private func grayscale(_ amount: Float) -> simd_float4x4 {
    let inverse = 1 - amount
    return matrix(
        SIMD4(0.2126 * amount + inverse, 0.7152 * amount, 0.0722 * amount, 0),
        SIMD4(0.2126 * amount, 0.7152 * amount + inverse, 0.0722 * amount, 0),
        SIMD4(0.2126 * amount, 0.7152 * amount, 0.0722 * amount + inverse, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func hueRotate(_ degrees: Double) -> simd_float4x4 {
    let radians = Float(degrees * .pi / 180)
    let cosine = cos(radians)
    let sine = sin(radians)
    return matrix(
        SIMD4(
            0.213 + cosine * 0.787 - sine * 0.213,
            0.715 - cosine * 0.715 - sine * 0.715,
            0.072 - cosine * 0.072 + sine * 0.928,
            0
        ),
        SIMD4(
            0.213 - cosine * 0.213 + sine * 0.143,
            0.715 + cosine * 0.285 + sine * 0.140,
            0.072 - cosine * 0.072 - sine * 0.283,
            0
        ),
        SIMD4(
            0.213 - cosine * 0.213 - sine * 0.787,
            0.715 - cosine * 0.715 + sine * 0.715,
            0.072 + cosine * 0.928 + sine * 0.072,
            0
        ),
        SIMD4(0, 0, 0, 1)
    )
}

private func invert(_ amount: Float) -> simd_float4x4 {
    let scale = 1 - 2 * amount
    return matrix(
        SIMD4(scale, 0, 0, amount),
        SIMD4(0, scale, 0, amount),
        SIMD4(0, 0, scale, amount),
        SIMD4(0, 0, 0, 1)
    )
}

private func opacity(_ amount: Float) -> simd_float4x4 {
    return diagonal(amount, amount, amount, amount)
}

private func saturate(_ amount: Float) -> simd_float4x4 {
    return matrix(
        SIMD4(0.213 + 0.787 * amount, 0.715 - 0.715 * amount, 0.072 - 0.072 * amount, 0),
        SIMD4(0.213 - 0.213 * amount, 0.715 + 0.285 * amount, 0.072 - 0.072 * amount, 0),
        SIMD4(0.213 - 0.213 * amount, 0.715 - 0.715 * amount, 0.072 + 0.928 * amount, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func sepia(_ amount: Float) -> simd_float4x4 {
    let inverse = 1 - amount
    return matrix(
        SIMD4(0.393 * amount + inverse, 0.769 * amount, 0.189 * amount, 0),
        SIMD4(0.349 * amount, 0.686 * amount + inverse, 0.168 * amount, 0),
        SIMD4(0.272 * amount, 0.534 * amount, 0.131 * amount + inverse, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func diagonal(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float) -> simd_float4x4 {
    matrix(SIMD4(red, 0, 0, 0), SIMD4(0, green, 0, 0), SIMD4(0, 0, blue, 0), SIMD4(0, 0, 0, alpha))
}

/// The arguments are rows so the coefficients match the matrices in Filter Effects.
private func matrix(
    _ red: SIMD4<Float>,
    _ green: SIMD4<Float>,
    _ blue: SIMD4<Float>,
    _ alpha: SIMD4<Float>
) -> simd_float4x4 {
    simd_transpose(simd_float4x4(columns: (red, green, blue, alpha)))
}
