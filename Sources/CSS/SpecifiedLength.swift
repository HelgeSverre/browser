import Foundation

/// A `<length>` that keeps its specified units, so it can follow a font that changes later.
package struct CSSSpecifiedLength {
    package let serialized: String

    package init?(_ source: String) {
        let input = source.trimmingCharacters(in: .cssWhitespace)
        if let length = lengthComponent(input) {
            guard length.unit != "%" else { return nil }
            serialized =
                CSSPropertyValue.serialize(length.number) + (length.unit.isEmpty ? "px" : length.unit)
        } else if CSSLength.acceptsCalculation(input), !input.contains("%") {
            if case .length(let pixels)? = CSSLength.absoluteValue(input) {
                serialized = "calc(\(CSSPropertyValue.serialize(pixels))px)"
            } else {
                serialized = input
            }
        } else {
            return nil
        }
    }

    package func resolve(in lengths: CSSLength) -> Double {
        lengths.resolve(serialized, basis: 0) ?? 0
    }
}

extension CSSColorFilter {
    /// Whether the value depends on an element's font, color or viewport.
    package var isContextual: Bool {
        switch self {
        case .brightness, .contrast, .grayscale, .hueRotate, .invert, .opacity, .saturate, .sepia:
            return false
        case .blur(let length): return CSSLength.absoluteValue(length) == nil
        case .dropShadow(let offsetX, let offsetY, let blur, let color):
            return color.map { parseColor($0) == nil } ?? true
                || [offsetX, offsetY, blur ?? "0px"].contains { CSSLength.absoluteValue($0) == nil }
        case .url:
            return true
        }
    }
}
