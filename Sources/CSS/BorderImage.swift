import CoreGraphics
import Foundation

/// Parsed `border-image-slice` (CSS Backgrounds 3 §6.2).
package struct BorderImageSlice: Equatable, Sendable {
    package enum Value: Equatable, Sendable {
        case number(Double)
        case percentage(Double)

        func resolve(against extent: Double) -> Double {
            switch self {
            case .number(let n): return max(0, min(extent, n))
            case .percentage(let p): return max(0, min(extent, extent * p))
            }
        }
    }

    package let top: Value
    package let right: Value
    package let bottom: Value
    package let left: Value
    package let fill: Bool

    package static let initial = BorderImageSlice(
        top: .percentage(1),
        right: .percentage(1),
        bottom: .percentage(1),
        left: .percentage(1),
        fill: false
    )

    package init(top: Value, right: Value, bottom: Value, left: Value, fill: Bool = false) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
        self.fill = fill
    }

    package static func parse(_ raw: String) -> BorderImageSlice? {
        let tokens = splitWhitespace(raw)
        guard !tokens.isEmpty else { return nil }
        var fill = false
        var values: [Value] = []
        for (index, token) in tokens.enumerated() {
            let lower = token.lowercased()
            if lower == "fill" {
                // CSS Backgrounds 3 §6.2: `fill` is only valid before or after all slice values.
                guard !fill, index == 0 || index == tokens.count - 1 else { return nil }
                fill = true
            } else if lower.hasSuffix("%") {
                guard let number = cssNumber(String(lower.dropLast())), number.isFinite, number >= 0 else {
                    return nil
                }
                values.append(.percentage(number / 100))
            } else {
                guard let number = cssNumber(lower), number.isFinite, number >= 0 else { return nil }
                values.append(.number(number))
            }
        }
        guard (1...4).contains(values.count) else { return nil }
        let (t, r, b, l) = expandFourSides(values)
        return BorderImageSlice(top: t, right: r, bottom: b, left: l, fill: fill)
    }

    /// Resolves slice offsets in source image coordinates, clamped to `[0, imageSize]`.
    package func resolve(in size: CGSize) -> (top: Double, right: Double, bottom: Double, left: Double) {
        (
            top: top.resolve(against: Double(size.height)),
            right: right.resolve(against: Double(size.width)),
            bottom: bottom.resolve(against: Double(size.height)),
            left: left.resolve(against: Double(size.width))
        )
    }
}

/// Parsed `border-image-width` (CSS Backgrounds 3 §6.4).
package struct BorderImageWidth: Equatable, Sendable {
    package enum Value: Equatable, Sendable {
        case number(Double)
        case percentage(Double)
        case length(String)
        case auto
    }

    package let top: Value
    package let right: Value
    package let bottom: Value
    package let left: Value

    package static let initial = BorderImageWidth(
        top: .number(1),
        right: .number(1),
        bottom: .number(1),
        left: .number(1)
    )

    package init(top: Value, right: Value, bottom: Value, left: Value) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    package static func parse(_ raw: String) -> BorderImageWidth? {
        let tokens = splitWhitespace(raw)
        guard (1...4).contains(tokens.count) else { return nil }
        var values: [Value] = []
        for token in tokens {
            let lower = token.lowercased()
            if lower == "auto" {
                values.append(.auto)
            } else if lower.hasSuffix("%") {
                guard let number = cssNumber(String(lower.dropLast())), number.isFinite, number >= 0 else {
                    return nil
                }
                values.append(.percentage(number / 100))
            } else if let number = cssNumber(lower) {
                guard number.isFinite, number >= 0 else { return nil }
                values.append(.number(number))
            } else if !lower.hasPrefix("-"), isLengthOrPercentage(lower) {
                values.append(.length(token))
            } else {
                return nil
            }
        }
        let (t, r, b, l) = expandFourSides(values)
        return BorderImageWidth(top: t, right: r, bottom: b, left: l)
    }

    /// Resolves border image widths and proportionally clamps opposing sides per
    /// CSS Backgrounds 3 §6.4 when `left + right > area.width` or `top + bottom > area.height`.
    package func resolve(
        in area: CGSize,
        borderWidths: (top: Double, right: Double, bottom: Double, left: Double),
        slices: (top: Double, right: Double, bottom: Double, left: Double),
        resolveLength: (String, Double) -> Double?
    ) -> (top: Double, right: Double, bottom: Double, left: Double) {
        func side(_ value: Value, border: Double, slice: Double, extent: Double) -> Double {
            switch value {
            case .number(let n): return max(0, n * border)
            case .percentage(let p): return max(0, extent * p)
            case .length(let raw): return max(0, resolveLength(raw, extent) ?? 0)
            case .auto: return slice > 0 ? slice : border
            }
        }
        var t = side(top, border: borderWidths.top, slice: slices.top, extent: Double(area.height))
        var r = side(right, border: borderWidths.right, slice: slices.right, extent: Double(area.width))
        var b = side(bottom, border: borderWidths.bottom, slice: slices.bottom, extent: Double(area.height))
        var l = side(left, border: borderWidths.left, slice: slices.left, extent: Double(area.width))
        let sumX = l + r
        let sumY = t + b
        let fx = (sumX > Double(area.width) && sumX > 0) ? Double(area.width) / sumX : 1
        let fy = (sumY > Double(area.height) && sumY > 0) ? Double(area.height) / sumY : 1
        let factor = min(fx, fy)
        if factor < 1 {
            t *= factor
            r *= factor
            b *= factor
            l *= factor
        }
        return (t, r, b, l)
    }
}

/// Parsed `border-image-outset` (CSS Backgrounds 3 §6.5).
package struct BorderImageOutset: Equatable, Sendable {
    package enum Value: Equatable, Sendable {
        case number(Double)
        case length(String)
    }

    package let top: Value
    package let right: Value
    package let bottom: Value
    package let left: Value

    package static let initial = BorderImageOutset(
        top: .number(0),
        right: .number(0),
        bottom: .number(0),
        left: .number(0)
    )

    package init(top: Value, right: Value, bottom: Value, left: Value) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    package static func parse(_ raw: String) -> BorderImageOutset? {
        let tokens = splitWhitespace(raw)
        guard (1...4).contains(tokens.count) else { return nil }
        var values: [Value] = []
        for token in tokens {
            let lower = token.lowercased()
            if let number = cssNumber(lower) {
                guard number.isFinite, number >= 0 else { return nil }
                values.append(.number(number))
            } else if !lower.hasPrefix("-"), !lower.hasSuffix("%"), isLengthOrPercentage(lower) {
                values.append(.length(token))
            } else {
                return nil
            }
        }
        let (t, r, b, l) = expandFourSides(values)
        return BorderImageOutset(top: t, right: r, bottom: b, left: l)
    }

    package func resolve(
        borderWidths: (top: Double, right: Double, bottom: Double, left: Double),
        resolveLength: (String) -> Double?
    ) -> (top: Double, right: Double, bottom: Double, left: Double) {
        func side(_ value: Value, border: Double) -> Double {
            switch value {
            case .number(let n): return max(0, n * border)
            case .length(let raw): return max(0, resolveLength(raw) ?? 0)
            }
        }
        return (
            top: side(top, border: borderWidths.top),
            right: side(right, border: borderWidths.right),
            bottom: side(bottom, border: borderWidths.bottom),
            left: side(left, border: borderWidths.left)
        )
    }
}

/// Parsed `border-image-repeat` (CSS Backgrounds 3 §6.6).
package struct BorderImageRepeat: Equatable, Sendable {
    package enum Mode: String, Equatable, Sendable {
        case stretch, `repeat`, round, space
    }

    package let horizontal: Mode
    package let vertical: Mode

    package static let initial = BorderImageRepeat(horizontal: .stretch, vertical: .stretch)

    package init(horizontal: Mode, vertical: Mode) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    package static func parse(_ raw: String) -> BorderImageRepeat? {
        let tokens = splitWhitespace(raw)
        guard (1...2).contains(tokens.count) else { return nil }
        guard let first = Mode(rawValue: tokens[0].lowercased()) else { return nil }
        let second = tokens.count == 2 ? Mode(rawValue: tokens[1].lowercased()) : first
        guard let second else { return nil }
        return BorderImageRepeat(horizontal: first, vertical: second)
    }
}

private func expandFourSides<T>(_ values: [T]) -> (T, T, T, T) {
    switch values.count {
    case 1: return (values[0], values[0], values[0], values[0])
    case 2: return (values[0], values[1], values[0], values[1])
    case 3: return (values[0], values[1], values[2], values[1])
    default: return (values[0], values[1], values[2], values[3])
    }
}
