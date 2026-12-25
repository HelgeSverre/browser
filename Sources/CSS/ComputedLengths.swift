import CoreGraphics

/// CSS Cascade 5 §4.4. Relative lengths are absolute in computed values. An inherited one keeps the
/// length it had on the element that declared it, whatever the font of the element that inherits it.
package func absolutizeInheritedLengths(
    in style: inout ComputedStyle,
    parentFontSize: String?,
    rootFontSize: String?,
    viewport: CGSize
) {
    func pixels(_ value: String?) -> Double? {
        guard let value, let parsed = CSSPropertyValue.primitive(value), parsed.unit == "px" else {
            return nil
        }
        return parsed.number
    }
    let parentSize = pixels(parentFontSize) ?? 16
    let rootSize = pixels(rootFontSize)
    if let size = style["font-size"], pixels(size) == nil {
        let context = CSSLength(fontSize: parentSize, viewport: viewport, rootFontSize: rootSize ?? 16)
        if !isContainerRelative(size), let length = context.resolve(size, basis: parentSize), length >= 0 {
            style["font-size"] = CSSPropertyValue.serialize(length) + "px"
        }
    }
    let fontSize = pixels(style["font-size"]) ?? parentSize
    let context = CSSLength(fontSize: fontSize, viewport: viewport, rootFontSize: rootSize ?? fontSize)
    for property in ["line-height", "letter-spacing", "word-spacing", "text-indent"] {
        guard let specified = style[property] else { continue }
        // The keywords of text-indent follow its length.
        let keywords = property == "text-indent" ? specified.firstIndex(of: " ") : nil
        let value = String(specified[..<(keywords ?? specified.endIndex)])
        guard let parsed = CSSPropertyValue.primitive(value),
            !parsed.unit.isEmpty, parsed.unit != "%", parsed.unit != "px", !isContainerRelative(value),
            let length = context.resolve(value, basis: fontSize)
        else { continue }
        let rest = keywords.map { specified[$0...] } ?? ""
        style[property] = CSSPropertyValue.serialize(length) + "px" + rest
    }
}

/// Lengths that need the size of a container, which only layout knows.
private func isContainerRelative(_ value: String) -> Bool {
    ["cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax"].contains { value.asciiLowercased.contains($0) }
}
