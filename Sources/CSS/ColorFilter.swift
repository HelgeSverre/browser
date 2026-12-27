import Foundation

/// Functions of the CSS `filter` property, in declaration order.
/// Lengths and drop-shadow colors stay as validated CSS strings until the
/// element's length context and `currentcolor` are available during layout.
package enum CSSColorFilter: Equatable, Sendable {
    case brightness(Float)
    case contrast(Float)
    case grayscale(Float)
    case hueRotate(Double)
    case invert(Float)
    case opacity(Float)
    case saturate(Float)
    case sepia(Float)
    case blur(String)
    case dropShadow(offsetX: String, offsetY: String, blur: String?, color: String?)
    case url(String)

    package static func parse(_ source: String) -> [Self]? {
        let input = CSSMathReduction.reducingArguments(source).trimmingCharacters(in: .cssWhitespace)
        if input.lowercased() == "none" { return [] }
        var index = input.startIndex
        var result: [Self] = []
        while index < input.endIndex {
            while index < input.endIndex, isCSSWhitespace(input[index]) {
                index = input.index(after: index)
            }
            if index >= input.endIndex { break }
            let nameStart = index
            while index < input.endIndex,
                input[index].isLetter || input[index].isNumber || input[index] == "-"
            {
                index = input.index(after: index)
            }
            guard index > nameStart, index < input.endIndex, input[index] == "(" else { return nil }
            let name = input[nameStart..<index].lowercased()
            if name == "url" {
                guard let parsed = parseURLFunction(input, from: nameStart), !parsed.value.isEmpty else {
                    return nil
                }
                result.append(.url(parsed.value))
                index = parsed.end
                continue
            }
            guard let close = matchingParen(in: input, from: index) else { return nil }
            let argument = input[input.index(after: index)..<close].trimmingCharacters(in: .cssWhitespace)
            guard let filter = Self(name: name, argument: argument) else { return nil }
            result.append(filter)
            index = input.index(after: close)
        }
        return result.isEmpty ? nil : result
    }

    private init?(name: String, argument: String) {
        switch name {
        case "blur":
            if argument.isEmpty {
                self = .blur("0px")
                return
            }
            let tokens = splitWhitespace(argument)
            guard tokens.count == 1, Self.isFilterLength(tokens[0], allowNegative: false) else {
                return nil
            }
            self = .blur(tokens[0])
            return
        case "drop-shadow":
            guard let parsed = Self.parseDropShadow(argument) else { return nil }
            self = parsed
            return
        case "hue-rotate":
            guard let angle = argument.isEmpty ? 0 : cssRawAngle(argument) else { return nil }
            self = .hueRotate(angle)
            return
        default:
            break
        }

        let amount: Float
        if argument.isEmpty {
            amount = 1
        } else {
            let lower = argument.lowercased()
            let percentage = lower.hasSuffix("%")
            guard let number = cssNumber(percentage ? String(lower.dropLast()) : lower),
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

    /// Filter Effects 1 `<length>` (percentages are never allowed).
    private static func isFilterLength(_ token: String, allowNegative: Bool) -> Bool {
        if let parsed = lengthComponent(token) {
            guard parsed.unit != "%" else { return false }
            return allowNegative || parsed.number >= 0
        }
        guard !token.contains("%") else { return false }
        return CSSLength.acceptsCalculation(token)
    }

    /// Filter Effects 1 §9.5: `drop-shadow( [ <color>? && <length>{2,3} ] )`.
    /// No spread radius and no `inset` keyword; color may appear before or after
    /// the contiguous length run, never between lengths.
    private static func parseDropShadow(_ argument: String) -> Self? {
        let tokens = splitWhitespace(argument)
        guard (2...4).contains(tokens.count) else { return nil }

        let color: String?
        let lengths: ArraySlice<String>
        if tokens.count <= 3, isFilterLength(tokens[0], allowNegative: true),
            isFilterLength(tokens[1], allowNegative: true),
            tokens.count == 2 || isFilterLength(tokens[2], allowNegative: false)
        {
            color = nil
            lengths = tokens[...]
        } else if isCSSColor(tokens[0]) {
            color = tokens[0]
            lengths = tokens.dropFirst()
        } else if isCSSColor(tokens[tokens.count - 1]) {
            color = tokens[tokens.count - 1]
            lengths = tokens.dropLast()
        } else {
            return nil
        }

        guard (2...3).contains(lengths.count) else { return nil }
        let start = lengths.startIndex
        let offsetX = lengths[start]
        let offsetY = lengths[lengths.index(after: start)]
        let blur = lengths.count == 3 ? lengths[lengths.index(start, offsetBy: 2)] : nil
        guard isFilterLength(offsetX, allowNegative: true),
            isFilterLength(offsetY, allowNegative: true),
            blur.map({ isFilterLength($0, allowNegative: false) }) ?? true
        else { return nil }

        return .dropShadow(offsetX: offsetX, offsetY: offsetY, blur: blur, color: color)
    }
}
