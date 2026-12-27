import CoreGraphics

/// CSS Cascade 5 §4.4. Relative lengths are absolute in computed values. An inherited one keeps the
/// length it had on the element that declared it, whatever the font of the element that inherits it.
package func absolutizeInheritedLengths(
    in style: inout ComputedStyle,
    parentFontSize: String?,
    rootFontSize: String?,
    viewport: CGSize,
    containerWidth: Double? = nil,
    containerHeight: Double? = nil,
    resolveContainerUnits: Bool = false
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
        let context = CSSLength(
            fontSize: parentSize,
            viewport: viewport,
            rootFontSize: rootSize ?? 16,
            containerWidth: containerWidth,
            containerHeight: containerHeight
        )
        if resolveContainerUnits || !isContainerRelative(size),
            let length = context.resolve(size, basis: parentSize)
        {
            style["font-size"] = CSSPropertyValue.serialize(max(0, length)) + "px"
        }
    }
    let fontSize = pixels(style["font-size"]) ?? parentSize
    let context = CSSLength(
        fontSize: fontSize,
        viewport: viewport,
        rootFontSize: rootSize ?? fontSize,
        containerWidth: containerWidth,
        containerHeight: containerHeight
    )
    for property in ["line-height", "letter-spacing", "word-spacing", "text-indent"] {
        guard let value = style[property] else { continue }
        if property == "text-indent", resolveContainerUnits || !isContainerRelative(value) {
            style[property] = context.computedTextIndent(value)
        }
        guard let parsed = CSSPropertyValue.primitive(value),
            !parsed.unit.isEmpty, parsed.unit != "%", parsed.unit != "px",
            resolveContainerUnits || !isContainerRelative(value),
            let length = context.resolve(value, basis: fontSize)
        else { continue }
        style[property] = CSSPropertyValue.serialize(length) + "px"
    }
    if let spacing = style["border-spacing"], pixels(spacing) == nil,
        resolveContainerUnits || !isContainerRelative(spacing)
    {
        style["border-spacing"] = context.computedLengths(spacing)
    }
}

extension CSSLength {
    /// One or more lengths in pixels.
    package func computedLengths(_ value: String) -> String {
        splitWhitespace(value).map { token in
            resolve(token, basis: 0).map { CSSPropertyValue.serialize($0) + "px" } ?? token
        }.joined(separator: " ")
    }

    /// The length of `text-indent` in pixels, followed by its keywords. Layout resolves percentages,
    /// so an expression that contains them stays, with every other length in pixels.
    package func computedTextIndent(_ value: String) -> String {
        func pixels(_ value: String) -> String? {
            resolve(value, basis: 0).map { CSSPropertyValue.serialize($0) + "px" }
        }
        return splitWhitespace(value).map { token in
            guard token.contains("%") else { return pixels(token) ?? token }
            return token.replacing(/[0-9]*\.?[0-9]+(?:[eE][+-]?[0-9]+)?[a-zA-Z]+/) { match in
                pixels(String(match.output)) ?? String(match.output)
            }
        }.joined(separator: " ")
    }
}

/// Lengths that need the size of a container, which only layout knows.
package func isContainerRelative(_ value: String) -> Bool {
    ["cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax"].contains { value.asciiLowercased.contains($0) }
}
