import CoreGraphics

/// The rectangular subset of CSS Masking's basic shapes. Keep offsets and
/// optional corner radii as CSS values until the element's reference box and
/// length context are available.
package struct CSSInsetClipPath: Equatable, Sendable {
    package enum ReferenceBox: Equatable, Sendable {
        case margin, border, halfBorder, padding, content

        fileprivate init?(_ value: String) {
            switch value.lowercased() {
            case "margin-box": self = .margin
            case "border-box", "stroke-box", "view-box": self = .border
            case "half-border-box": self = .halfBorder
            case "padding-box": self = .padding
            case "content-box", "fill-box": self = .content
            default: return nil
            }
        }
    }

    package let reference: ReferenceBox
    /// Lowercased geometry-box keyword when explicitly set to a non-default box
    /// (i.e. anything other than `border-box`), preserved for interpolation.
    package let referenceBoxToken: String?
    package let top: String
    package let right: String
    package let bottom: String
    package let left: String
    /// Expanded 4-corner horizontal radii (TL, TR, BR, BL) when `round` is present.
    package let roundX: [String]?
    /// Expanded 4-corner vertical radii (TL, TR, BR, BL) when `round` is present.
    package let roundY: [String]?

    package init?(_ value: String) {
        let components = splitWhitespace(value)
        guard (1...2).contains(components.count),
            let shape = components.first(where: { $0.lowercased().hasPrefix("inset(") }),
            let open = shape.firstIndex(of: "("),
            matchingParen(in: shape, from: open) == shape.index(before: shape.endIndex)
        else { return nil }

        if components.count == 2 {
            guard let rawBox = components.first(where: { $0 != shape }),
                let box = ReferenceBox(rawBox)
            else {
                return nil
            }
            reference = box
            let lower = rawBox.lowercased()
            referenceBoxToken = lower == "border-box" ? nil : lower
        } else {
            reference = .border
            referenceBoxToken = nil
        }

        let inner = String(shape[shape.index(after: open)..<shape.index(before: shape.endIndex)])
        let tokens = splitWhitespace(inner)
        if let roundIndex = tokens.firstIndex(where: { $0.lowercased() == "round" }) {
            let offsets = Array(tokens[..<roundIndex])
            guard (1...4).contains(offsets.count), offsets.allSatisfy(CSSLength.accepts) else {
                return nil
            }
            let roundSource = tokens[(roundIndex + 1)...].joined(separator: " ")
            let axes = CSSComponentScanner.splitTopLevel(
                roundSource,
                separator: "/",
                keepEmptyLast: true
            ).map(splitWhitespace)
            guard (1...2).contains(axes.count),
                axes.allSatisfy({ axis in
                    (1...4).contains(axis.count)
                        && axis.allSatisfy { isLengthOrPercentage($0, allowNegative: false) }
                })
            else { return nil }
            let sides = expandedQuad(offsets)
            top = sides[0]
            right = sides[1]
            bottom = sides[2]
            left = sides[3]
            let x = expandedQuad(axes[0])
            roundX = x
            roundY = axes.count == 2 ? expandedQuad(axes[1]) : x
        } else {
            guard (1...4).contains(tokens.count), tokens.allSatisfy(CSSLength.accepts) else {
                return nil
            }
            let sides = expandedQuad(tokens)
            top = sides[0]
            right = sides[1]
            bottom = sides[2]
            left = sides[3]
            roundX = nil
            roundY = nil
        }
    }
}
