import DOM

/// The attributes of HTML elements that map to CSS (HTML §15.3).
func htmlPresentation(_ node: Node) -> [Declaration] {
    switch node.tag {
    case "ol", "ul", "li": listPresentation(node)
    case "br": breakPresentation(node)
    case "hr": rulePresentation(node)
    case "table": tablePresentation(node)
    case "thead", "tbody", "tfoot", "tr", "td", "th": tablePartPresentation(node)
    case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6": textBlockPresentation(node)
    case "font": fontPresentation(node)
    default: []
    }
}

private func hint(_ name: String, _ value: String) -> Declaration {
    Declaration(name: name, value: value, important: false)
}

/// HTML §15.3.13.
private func breakPresentation(_ node: Node) -> [Declaration] {
    switch node["clear"]?.asciiLowercased {
    case "left": [hint("clear", "left")]
    case "right": [hint("clear", "right")]
    case "all", "both": [hint("clear", "both")]
    case "none": [hint("clear", "none")]
    default: []
    }
}

/// HTML §15.3.12. The size includes the border. The default style fills a rule that has a color.
private func rulePresentation(_ node: Node) -> [Declaration] {
    guard !node.attributeList.entries.isEmpty else { return [] }
    var result: [Declaration] = []
    switch node["align"]?.asciiLowercased {
    case "left": result += [hint("margin-left", "0px"), hint("margin-right", "auto")]
    case "right": result += [hint("margin-left", "auto"), hint("margin-right", "0px")]
    case "center": result += [hint("margin-left", "auto"), hint("margin-right", "auto")]
    default: break
    }
    if let color = node["color"].flatMap(legacyHTMLColor) { result.append(hint("color", color)) }
    if let size = node.htmlInteger("size"), size >= 0 {
        result.append(size > 1 ? hint("height", "\(size - 2)px") : hint("border-bottom-width", "0px"))
    }
    switch node["width"].flatMap(DimensionHint.init(html:)) {
    case .length(let width)?: result.append(hint("width", CSSPropertyValue.serialize(width) + "px"))
    case .percentage(let width)?: result.append(hint("width", CSSPropertyValue.serialize(width) + "%"))
    case nil: break
    }
    return result
}

/// HTML §15.3.10.
private func tablePresentation(_ node: Node) -> [Declaration] {
    guard let spacing = node.htmlInteger("cellspacing"), spacing >= 0 else { return [] }
    return [hint("border-spacing", "\(spacing)px")]
}

private func tablePartPresentation(_ node: Node) -> [Declaration] {
    guard let alignment = node["valign"]?.asciiLowercased,
        ["top", "middle", "bottom", "baseline"].contains(alignment)
    else { return [] }
    return [hint("vertical-align", alignment)]
}

/// HTML §15.3.4. `align` on text blocks maps to `text-align`.
private func textBlockPresentation(_ node: Node) -> [Declaration] {
    guard let alignment = node["align"]?.asciiLowercased else { return [] }
    switch alignment {
    case "left": return [hint("text-align", "-webkit-left")]
    case "right": return [hint("text-align", "-webkit-right")]
    case "center", "middle": return [hint("text-align", "-webkit-center")]
    case "justify": return [hint("text-align", "justify")]
    default: return []
    }
}

/// HTML §15.3.4. Legacy `<font color face size>` attributes.
private func fontPresentation(_ node: Node) -> [Declaration] {
    guard !node.attributeList.entries.isEmpty else { return [] }
    var result: [Declaration] = []
    if let color = node["color"].flatMap(legacyHTMLColor) { result.append(hint("color", color)) }
    if let face = node["face"].flatMap(CSSFontProperties.normalizedFontFamily) {
        result.append(hint("font-family", face))
    }
    if let size = node["size"].flatMap(legacyFontSize) { result.append(hint("font-size", size)) }
    return result
}

/// HTML §15.3.4 / §2.4.4. Legacy font sizes `1..7` and relative `±n` (from 3), clamped to `1..7`.
private func legacyFontSize(_ raw: String) -> String? {
    let trimmed = raw.trimmingCSSWhitespace()
    guard !trimmed.isEmpty else { return nil }
    var index = trimmed.startIndex
    var relative = 0
    if trimmed[index] == "+" {
        relative = 1
        index = trimmed.index(after: index)
    } else if trimmed[index] == "-" {
        relative = -1
        index = trimmed.index(after: index)
    }
    let digitsStart = index
    while index < trimmed.endIndex, trimmed[index].isASCII, trimmed[index].isNumber {
        index = trimmed.index(after: index)
    }
    guard index > digitsStart, let number = Int(trimmed[digitsStart..<index]) else { return nil }
    let value = relative == 0 ? number : 3 + relative * number
    let clamped = min(7, max(1, value))
    return [
        "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large",
    ][clamped - 1]
}

/// HTML §2.4.6. The rules for parsing a legacy color value give almost any text a color.
func legacyHTMLColor(_ text: String) -> String? {
    guard !text.isEmpty else { return nil }
    let color = text.trimmingCSSWhitespace().asciiLowercased
    if color == "transparent" { return nil }
    if CSSNamedColors.rgb[color] != nil { return color }
    func digit(_ byte: UInt8) -> Int { hexDigit(byte) ?? 0 }
    func serialized(_ components: [Int]) -> String {
        "rgb(\(components[0]), \(components[1]), \(components[2]))"
    }
    let short = color.utf8.dropFirst().compactMap(hexDigit)
    if color.utf8.count == 4, color.hasPrefix("#"), short.count == 3 {
        return serialized(short.map { $0 * 17 })
    }
    // A character outside of the Basic Multilingual Plane counts as two zeros.
    var characters: [UInt8] = color.unicodeScalars.prefix(128).flatMap { scalar in
        scalar.isASCII
            ? [UInt8(scalar.value)]
            : [UInt8](repeating: UInt8(ascii: "0"), count: scalar.value > 0xFFFF ? 2 : 1)
    }
    characters = Array(characters.prefix(128))
    if characters.first == UInt8(ascii: "#") { characters.removeFirst() }
    while characters.isEmpty || characters.count % 3 != 0 { characters.append(UInt8(ascii: "0")) }
    let length = characters.count / 3
    var components = (0..<3).map { characters[$0 * length..<($0 + 1) * length].suffix(8).map(digit) }
    while components[0].count > 2, components.allSatisfy({ $0[0] == 0 }) {
        components = components.map { Array($0.dropFirst()) }
    }
    return serialized(components.map { $0.prefix(2).reduce(0) { $0 * 16 + $1 } })
}

private func hexDigit(_ byte: UInt8) -> Int? {
    switch byte {
    case 0x30...0x39: Int(byte) - 0x30
    case 0x61...0x66: Int(byte) - 0x61 + 10
    default: nil
    }
}
