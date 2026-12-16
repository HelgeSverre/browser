import Foundation
import simd

/// Parses the pointwise filter functions that can be evaluated in a single
/// premultiplied sRGB color transform. Spatial filters are handled separately.
func colorFilters(_ source: String) -> [simd_float4x4]? {
    let input = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !input.isEmpty, input.utf8.count <= 65_536 else { return nil }
    if input == "none" { return [] }

    var scanner = FilterScanner(input)
    var transforms: [simd_float4x4] = []
    while let function = scanner.next() {
        guard transforms.count < 32, let transform = filterTransform(function) else { return nil }
        transforms.append(transform)
    }
    return scanner.isValid && !transforms.isEmpty ? transforms : nil
}

private struct FilterFunction {
    let name: String
    let argument: String
}

private struct FilterScanner {
    private let input: String
    private var index: String.Index
    private(set) var isValid = true

    init(_ input: String) {
        self.input = input
        index = input.startIndex
    }

    mutating func next() -> FilterFunction? {
        skipWhitespace()
        guard index < input.endIndex else { return nil }
        let nameStart = index
        while index < input.endIndex, input[index].isLetter || input[index] == "-" {
            index = input.index(after: index)
        }
        guard nameStart < index, index < input.endIndex, input[index] == "(" else {
            isValid = false
            return nil
        }
        let name = String(input[nameStart..<index])
        index = input.index(after: index)
        let argumentStart = index
        var depth = 1
        while index < input.endIndex, depth > 0 {
            switch input[index] {
            case "(": depth += 1
            case ")": depth -= 1
            default: break
            }
            index = input.index(after: index)
        }
        guard depth == 0 else {
            isValid = false
            return nil
        }
        let closing = input.index(before: index)
        return FilterFunction(
            name: name,
            argument: String(input[argumentStart..<closing]).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private mutating func skipWhitespace() {
        while index < input.endIndex, input[index].isWhitespace { index = input.index(after: index) }
    }
}

private func filterTransform(_ function: FilterFunction) -> simd_float4x4? {
    let transform: simd_float4x4?
    switch function.name {
    case "brightness": transform = brightness(tryAmount(function.argument, default: 1))
    case "contrast": transform = contrast(tryAmount(function.argument, default: 1))
    case "grayscale": transform = grayscale(tryAmount(function.argument, default: 1))
    case "hue-rotate": transform = hueRotate(function.argument.isEmpty ? 0 : cssAngle(function.argument))
    case "invert": transform = invert(tryAmount(function.argument, default: 1))
    case "opacity": transform = opacity(tryAmount(function.argument, default: 1))
    case "saturate": transform = saturate(tryAmount(function.argument, default: 1))
    case "sepia": transform = sepia(tryAmount(function.argument, default: 1))
    default: return nil
    }
    guard let transform, matrixIsFinite(transform) else { return nil }
    return transform
}

private func matrixIsFinite(_ matrix: simd_float4x4) -> Bool {
    (0..<4).allSatisfy {
        let column = matrix[$0]
        return column.x.isFinite && column.y.isFinite && column.z.isFinite && column.w.isFinite
    }
}

private func tryAmount(_ text: String, default fallback: Float) -> Float? {
    if text.isEmpty { return fallback }
    let percentage = text.hasSuffix("%")
    let number = percentage ? String(text.dropLast()) : text
    guard let value = Float(number), value.isFinite, value >= 0 else { return nil }
    let amount = percentage ? value / 100 : value
    return amount.isFinite ? amount : nil
}

private func brightness(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    return diagonal(amount, amount, amount, 1)
}

private func contrast(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    let offset = 0.5 * (1 - amount)
    return matrix(
        SIMD4(amount, 0, 0, offset),
        SIMD4(0, amount, 0, offset),
        SIMD4(0, 0, amount, offset),
        SIMD4(0, 0, 0, 1)
    )
}

private func grayscale(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    let inverse = 1 - amount
    return matrix(
        SIMD4(0.2126 * amount + inverse, 0.7152 * amount, 0.0722 * amount, 0),
        SIMD4(0.2126 * amount, 0.7152 * amount + inverse, 0.0722 * amount, 0),
        SIMD4(0.2126 * amount, 0.7152 * amount, 0.0722 * amount + inverse, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func hueRotate(_ degrees: Double?) -> simd_float4x4? {
    guard let degrees else { return nil }
    let radians = Float(degrees * .pi / 180)
    let cosine = cos(radians)
    let sine = sin(radians)
    return matrix(
        SIMD4(
            0.213 + cosine * 0.787 - sine * 0.213, 0.715 - cosine * 0.715 - sine * 0.715,
            0.072 - cosine * 0.072 + sine * 0.928, 0),
        SIMD4(
            0.213 - cosine * 0.213 + sine * 0.143, 0.715 + cosine * 0.285 + sine * 0.140,
            0.072 - cosine * 0.072 - sine * 0.283, 0),
        SIMD4(
            0.213 - cosine * 0.213 - sine * 0.787, 0.715 - cosine * 0.715 + sine * 0.715,
            0.072 + cosine * 0.928 + sine * 0.072, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func invert(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    let scale = 1 - 2 * amount
    return matrix(
        SIMD4(scale, 0, 0, amount),
        SIMD4(0, scale, 0, amount),
        SIMD4(0, 0, scale, amount),
        SIMD4(0, 0, 0, 1)
    )
}

private func opacity(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    return diagonal(amount, amount, amount, amount)
}

private func saturate(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
    return matrix(
        SIMD4(0.213 + 0.787 * amount, 0.715 - 0.715 * amount, 0.072 - 0.072 * amount, 0),
        SIMD4(0.213 - 0.213 * amount, 0.715 + 0.285 * amount, 0.072 - 0.072 * amount, 0),
        SIMD4(0.213 - 0.213 * amount, 0.715 - 0.715 * amount, 0.072 + 0.928 * amount, 0),
        SIMD4(0, 0, 0, 1)
    )
}

private func sepia(_ amount: Float?) -> simd_float4x4? {
    guard let amount else { return nil }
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
    _ red: SIMD4<Float>, _ green: SIMD4<Float>, _ blue: SIMD4<Float>, _ alpha: SIMD4<Float>
) -> simd_float4x4 {
    simd_float4x4(
        columns: (
            SIMD4(red.x, green.x, blue.x, alpha.x),
            SIMD4(red.y, green.y, blue.y, alpha.y),
            SIMD4(red.z, green.z, blue.z, alpha.z),
            SIMD4(red.w, green.w, blue.w, alpha.w)
        ))
}
