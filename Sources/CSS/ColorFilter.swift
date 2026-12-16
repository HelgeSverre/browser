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
