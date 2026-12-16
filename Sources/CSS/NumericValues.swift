import Foundation

/// CSS Syntax §4.3.12. Swift floating-point initializers also accept non-CSS spellings.
package func cssNumber(_ text: String) -> Double? {
    guard text.wholeMatch(of: /[+-]?(?:[0-9]*\.)?[0-9]+(?:[eE][+-]?[0-9]+)?/) != nil,
        let value = Double(text), value.isFinite
    else { return nil }
    return value
}

/// Return normalized degrees. Hue values also accept unitless numbers.
package func cssAngle(_ text: String, allowingUnitless: Bool = false) -> Double? {
    let lower = text.lowercased()
    let multipliers: [(String, Double)] = [("deg", 1), ("grad", 0.9), ("turn", 360), ("rad", 180 / .pi)]
    let degrees: Double
    if let (unit, multiplier) = multipliers.first(where: { lower.hasSuffix($0.0) }) {
        guard let value = cssNumber(String(lower.dropLast(unit.count))) else { return nil }
        degrees = value * multiplier
    } else {
        guard let value = cssNumber(lower), allowingUnitless || value == 0 else { return nil }
        degrees = value
    }
    guard degrees.isFinite else { return nil }
    let result = degrees.truncatingRemainder(dividingBy: 360)
    return result < 0 ? result + 360 : result
}

/// CSS Sizing 4 §4.1. A degenerate fraction is valid, but behaves like auto.
package enum CSSAspectRatio {
    case auto(fallback: Double? = nil)
    case ratio(Double)

    package init?(_ text: String) {
        var tokens = text.split(whereSeparator: \.isWhitespace)[...]
        let leadingAuto = tokens.first?.lowercased() == "auto"
        let automatic = leadingAuto || tokens.last?.lowercased() == "auto"
        if automatic {
            if leadingAuto { tokens.removeFirst() } else { tokens.removeLast() }
            if tokens.isEmpty {
                self = .auto()
                return
            }
        }
        guard !tokens.isEmpty else { return nil }
        let parts = tokens.joined(separator: " ").split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard let width = cssNumber(parts[0].trimmingCharacters(in: .whitespaces)), width >= 0,
            let height = parts.count == 2 ? cssNumber(parts[1].trimmingCharacters(in: .whitespaces)) : 1,
            height >= 0
        else { return nil }
        let ratio = width / height
        if !ratio.isFinite || ratio <= 0 {
            self = .auto()
        } else {
            self = automatic ? .auto(fallback: ratio) : .ratio(ratio)
        }
    }
}
