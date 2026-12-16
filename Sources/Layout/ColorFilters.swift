import Foundation
import simd

/// Parses pointwise filter functions into premultiplied sRGB color transforms.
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
    case "brightness": transform = filterAmount(function.argument, default: 1).map(brightness)
    case "contrast": transform = filterAmount(function.argument, default: 1).map(contrast)
    case "grayscale": transform = filterAmount(function.argument, default: 1, maximum: 1).map(grayscale)
    case "hue-rotate":
        transform = (function.argument.isEmpty ? 0 : filterAngle(function.argument)).map(hueRotate)
    case "invert": transform = filterAmount(function.argument, default: 1, maximum: 1).map(invert)
    case "opacity": transform = filterAmount(function.argument, default: 1, maximum: 1).map(opacity)
    case "saturate": transform = filterAmount(function.argument, default: 1).map(saturate)
    case "sepia": transform = filterAmount(function.argument, default: 1, maximum: 1).map(sepia)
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

private func filterAmount(_ text: String, default fallback: Float, maximum: Float? = nil) -> Float? {
    if text.isEmpty { return fallback }
    let percentage = text.hasSuffix("%")
    guard let value = cssNumber(percentage ? String(text.dropLast()) : text), value >= 0 else { return nil }
    let amount = percentage ? value / 100 : value
    guard amount.isFinite else { return nil }
    return maximum.map { min(amount, $0) } ?? amount
}

private func cssNumber(_ text: String) -> Float? {
    let characters = Array(text.utf8)
    guard !characters.isEmpty else { return nil }
    func isDigit(_ character: UInt8) -> Bool { (48...57).contains(character) }
    var index = 0
    if characters[index] == 43 || characters[index] == 45 { index += 1 }
    let wholeStart = index
    while index < characters.count, isDigit(characters[index]) { index += 1 }
    let hasWhole = index > wholeStart
    var hasFraction = false
    var hasDecimal = false
    if index < characters.count, characters[index] == 46 {
        hasDecimal = true
        index += 1
        let fractionStart = index
        while index < characters.count, isDigit(characters[index]) { index += 1 }
        hasFraction = index > fractionStart
    }
    guard hasWhole || hasFraction, !hasDecimal || hasFraction else { return nil }
    if index < characters.count, characters[index] == 69 || characters[index] == 101 {
        index += 1
        if index < characters.count, characters[index] == 43 || characters[index] == 45 { index += 1 }
        let exponentStart = index
        while index < characters.count, isDigit(characters[index]) { index += 1 }
        guard index > exponentStart else { return nil }
    }
    guard index == characters.count, let value = Float(text), value.isFinite else { return nil }
    return value
}

private func filterAngle(_ text: String) -> Double? {
    let units: [(suffix: String, multiplier: Double)] = [
        ("grad", 0.9), ("turn", 360), ("deg", 1), ("rad", 180 / .pi),
    ]
    if let unit = units.first(where: { text.hasSuffix($0.suffix) }) {
        guard let value = cssNumber(String(text.dropLast(unit.suffix.count))) else { return nil }
        return Double(value * Float(unit.multiplier)).truncatingRemainder(dividingBy: 360)
    }
    guard let value = cssNumber(text), value == 0 else { return nil }
    return 0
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
