import CoreGraphics

/// The rectangular subset of CSS Masking's basic shapes. Keep offsets as CSS
/// values until the element's reference box and length context are available.
package struct CSSInsetClipPath {
    package enum ReferenceBox {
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

    private static let validationContext = CSSLength(fontSize: 16, viewport: CGSize(width: 1, height: 1))

    package let reference: ReferenceBox
    package let top: String
    package let right: String
    package let bottom: String
    package let left: String

    package init?(_ value: String) {
        let components = splitWhitespace(value)
        guard (1...2).contains(components.count),
            let shape = components.first(where: { $0.lowercased().hasPrefix("inset(") }),
            let open = shape.firstIndex(of: "("),
            matchingParen(in: shape, from: open) == shape.index(before: shape.endIndex)
        else { return nil }

        if components.count == 2 {
            guard let box = components.first(where: { $0 != shape }).flatMap(ReferenceBox.init) else {
                return nil
            }
            reference = box
        } else {
            reference = .border
        }
        let inner = shape[shape.index(after: open)..<shape.index(before: shape.endIndex)]
        let offsets = splitWhitespace(String(inner))
        guard (1...4).contains(offsets.count), offsets.allSatisfy(Self.isOffset) else {
            return nil
        }
        let sides = expandedQuad(offsets)
        top = sides[0]
        right = sides[1]
        bottom = sides[2]
        left = sides[3]
    }

    private static func isOffset(_ value: String) -> Bool {
        if lengthComponent(value) != nil { return true }
        guard isLengthOrPercentage(value), case .length = validationContext.evaluate(value, basis: 1) else {
            return false
        }
        return true
    }
}
