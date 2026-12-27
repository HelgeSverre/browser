/// What a font size derives from. The generic family `monospace` has a smaller default size, which also
/// applies to the sizes that derive from the default.
package enum CSSFontSizeBasis: Equatable, Hashable, Sendable {
    /// A position in the table of absolute keywords.
    case keyword(Int)
    /// A multiple of a size that comes from a keyword.
    case relative
    case absolute
}

/// CSS Fonts 4 §2.5. The keywords of `font-size`.
enum CSSFontSize {
    private static let keywords = [
        "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large",
    ]
    /// The factor of `larger`. CSS suggests 1.2 to 1.5, and other engines use this one.
    private static let step = 1.2
    /// The factor of `smaller`, cut off just below the inverse of the step. Font metrics round to whole
    /// pixels, and other engines get a size a hair below the quotient too, so that halves round down.
    private static let inverseStep = 0.833333333333333
    /// CSS leaves the sizes to the browser. Other engines use these for a `medium` of 16px, and for one of
    /// 13px if `monospace` is the only family.
    private static let sizes = [9, 10, 13, 16, 18, 24, 32, 48]
    private static let monospaceSizes = [9, 10, 12, 13, 16, 20, 26, 39]
    private static let monospaceScale = 13.0 / 16
    static let mediumIndex = 3
    static let initial = "medium"

    static func isKeyword(_ lower: String) -> Bool {
        lower == "smaller" || lower == "larger" || keywords.contains(lower)
    }

    private static func isMonospace(_ family: String?) -> Bool {
        guard let family, family.utf8.count == 9 else { return false }
        return family.asciiLowercased == "monospace"
    }

    private static func pixels(_ index: Int, isMonospace: Bool) -> String {
        "\((isMonospace ? monospaceSizes : sizes)[index])px"
    }

    private static func index(of value: String) -> Int? {
        guard let first = value.utf8.first, first >= UInt8(ascii: "A") else { return nil }
        return keywords.firstIndex(of: value.asciiLowercased)
    }

    /// The length that a keyword stands for, or the value itself if it is not a keyword.
    static func length(_ value: String, family: String?) -> String {
        if let index = index(of: value) { return pixels(index, isMonospace: isMonospace(family)) }
        switch value.asciiLowercased {
        case "smaller": return "\(inverseStep)em"
        case "larger": return "\(step)em"
        default: return value
        }
    }

    /// Gives the style a length in place of a keyword. A size that derives from the default changes with
    /// the family. The declaration is the winner of the cascade, if there is one.
    static func compute(
        in style: inout ComputedStyle,
        inheriting parent: ComputedStyle,
        declaration: Declaration?
    ) {
        let declared: String?
        switch declaration?.wideKeyword {
        case .initial?: declared = initial
        case .some: declared = nil
        // A substitution can fail or leave a keyword, so it has set the declared size.
        case nil:
            declared = declaration?.hasSubstitution == true ? style.declaredFontSize : declaration?.value
        }
        let isMonospace = isMonospace(style["font-family"])
        let changesFamily = isMonospace != Self.isMonospace(parent["font-family"])
        let scale = !changesFamily ? 1 : isMonospace ? monospaceScale : 1 / monospaceScale
        guard let declared else {
            style.declaredFontSize = nil
            style.fontSizeBasis = parent.fontSizeBasis
            guard changesFamily else { return }
            switch parent.fontSizeBasis {
            case .keyword(let index): style["font-size"] = pixels(index, isMonospace: isMonospace)
            case .relative: style["font-size"] = "\(scale)em"
            case .absolute: break
            }
            return
        }
        let length = length(declared, family: style["font-family"])
        style.declaredFontSize = length
        style["font-size"] = length
        if let index = index(of: declared) {
            style.fontSizeBasis = .keyword(index)
            return
        }
        style.fontSizeBasis = .absolute
        guard parent.fontSizeBasis != .absolute, let factor = parentFactor(length) else { return }
        style.fontSizeBasis = .relative
        if changesFamily { style["font-size"] = "\(factor * scale)em" }
    }

    /// Whether a declared size changes with the font size of the parent. A calculation counts, because
    /// evaluating one again does no harm.
    static func dependsOnParent(_ value: String) -> Bool {
        guard let length = CSSPropertyValue.primitive(value) else { return true }
        return ["em", "%", "ex", "cap", "ch", "ic", "lh"].contains(length.unit)
    }

    /// The factor of a value that is a plain multiple of the font size of the parent.
    private static func parentFactor(_ value: String) -> Double? {
        guard let length = CSSPropertyValue.primitive(value) else { return nil }
        switch length.unit {
        case "em": return length.number
        case "%": return length.number / 100
        default: return nil
        }
    }
}

extension ComputedStyle {
    /// Whether an animation that changes the font size of the parent also changes this one.
    package var followsParentFontSize: Bool { declaredFontSize.map(CSSFontSize.dependsOnParent) ?? true }
}

extension CSSInterpolationContext {
    /// The pixels of `font-size` in a keyframe. Its relative values refer to the parent, not the element.
    func computedFontSize(_ value: String) -> String {
        let length = CSSFontSize.length(value, family: fontFamily)
        let lengths = CSSLength(fontSize: parentFontSize, viewport: viewport, rootFontSize: rootFontSize)
        guard let pixels = lengths.resolve(length, basis: parentFontSize) else { return length }
        return CSSPropertyValue.serialize(max(0, pixels)) + "px"
    }
}
