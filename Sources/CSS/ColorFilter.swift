import Foundation

/// The color-only functions of the CSS filter property, in declaration order.
package enum CSSColorFilter: Sendable {
    case brightness(Float)
    case contrast(Float)
    case grayscale(Float)
    case hueRotate(Double)
    case invert(Float)
    case opacity(Float)
    case saturate(Float)
    case sepia(Float)

    package static func parse(_ source: String) -> [Self]? {
        guard !source.isEmpty, source.utf8.count <= 65_536 else { return nil }
        let input = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if input == "none" { return [] }
        var rest = input[...]
        var result: [Self] = []
        while !rest.isEmpty {
            guard result.count < 32, let open = rest.firstIndex(of: "("),
                let close = rest[open...].firstIndex(of: ")")
            else { return nil }
            let argument = rest[rest.index(after: open)..<close].trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard let filter = Self(name: rest[..<open], argument: argument) else { return nil }
            result.append(filter)
            rest = rest[rest.index(after: close)...].drop(while: \.isWhitespace)
        }
        return result.isEmpty ? nil : result
    }

    private init?(name: Substring, argument: String) {
        if name == "hue-rotate" {
            guard let angle = argument.isEmpty ? 0 : cssAngle(argument) else { return nil }
            self = .hueRotate(angle)
            return
        }
        let amount: Float
        if argument.isEmpty {
            amount = 1
        } else {
            let percentage = argument.hasSuffix("%")
            guard let number = cssNumber(percentage ? String(argument.dropLast()) : argument),
                number >= 0
            else { return nil }
            amount = Float(percentage ? number / 100 : number)
            guard amount.isFinite else { return nil }
        }
        switch name {
        case "brightness": self = .brightness(amount)
        case "contrast": self = .contrast(amount)
        case "grayscale": self = .grayscale(min(1, amount))
        case "invert": self = .invert(min(1, amount))
        case "opacity": self = .opacity(min(1, amount))
        case "saturate": self = .saturate(amount)
        case "sepia": self = .sepia(min(1, amount))
        default: return nil
        }
    }
}

/// CSS Syntax §4.3.12. Swift floating-point initializers also accept non-CSS spellings.
private func cssNumber(_ text: String) -> Double? {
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
