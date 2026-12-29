import DOM
import Platform

/// The attributes of HTML elements that map to CSS (HTML §15.3).
func htmlPresentation(_ node: Node) -> [Declaration] {
    switch node.tag {
    case "body": bodyPresentation(node)
    case "img": imagePresentation(node)
    case "ol", "ul", "li": listPresentation(node)
    case "br": breakPresentation(node)
    case "hr": rulePresentation(node)
    case "table": tablePresentation(node)
    case "thead", "tbody", "tfoot", "colgroup", "col", "tr", "td", "th": tablePartPresentation(node)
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

/// HTML §15.3.2.
private func bodyPresentation(_ node: Node) -> [Declaration] {
    guard !node.attributeList.entries.isEmpty else { return [] }
    var result: [Declaration] = []
    if let color = node["bgcolor"].flatMap(legacyHTMLColor) {
        result.append(hint("background-color", color))
    }
    if let color = node["text"].flatMap(legacyHTMLColor) {
        result.append(hint("color", color))
    }
    func margin(_ primary: String, fallback: String) -> Int? {
        if let value = node.htmlInteger(primary), value >= 0 { return value }
        if let value = node.htmlInteger(fallback), value >= 0 { return value }
        return nil
    }
    if let left = margin("leftmargin", fallback: "marginwidth") {
        result.append(hint("margin-left", "\(left)px"))
    }
    if let right = margin("rightmargin", fallback: "marginwidth") {
        result.append(hint("margin-right", "\(right)px"))
    }
    if let top = margin("topmargin", fallback: "marginheight") {
        result.append(hint("margin-top", "\(top)px"))
    }
    if let bottom = margin("bottommargin", fallback: "marginheight") {
        result.append(hint("margin-bottom", "\(bottom)px"))
    }
    return result
}

/// HTML §15.4.1.
private func imagePresentation(_ node: Node) -> [Declaration] {
    guard !node.attributeList.entries.isEmpty else { return [] }
    var result: [Declaration] = []
    switch node["align"]?.asciiLowercased {
    case "left": result.append(hint("float", "left"))
    case "right": result.append(hint("float", "right"))
    case "top", "middle", "bottom", "baseline":
        result.append(hint("vertical-align", node["align"]!.asciiLowercased))
    case "texttop": result.append(hint("vertical-align", "text-top"))
    case "absmiddle", "abscenter": result.append(hint("vertical-align", "middle"))
    case "absbottom": result.append(hint("vertical-align", "bottom"))
    default: break
    }
    if let hspace = nonNegativeDimension(node["hspace"]) {
        result.append(hint("margin-left", hspace))
        result.append(hint("margin-right", hspace))
    }
    if let vspace = nonNegativeDimension(node["vspace"]) {
        result.append(hint("margin-top", vspace))
        result.append(hint("margin-bottom", vspace))
    }
    if let border = node.htmlInteger("border"), border >= 0 {
        for side in ["top", "right", "bottom", "left"] {
            result.append(hint("border-\(side)-width", "\(border)px"))
            if border > 0 { result.append(hint("border-\(side)-style", "solid")) }
        }
    }
    return result
}

/// HTML §15.3.10.
private func tablePresentation(_ node: Node) -> [Declaration] {
    guard !node.attributeList.entries.isEmpty else { return [] }
    var result: [Declaration] = []
    if let spacing = node.htmlInteger("cellspacing"), spacing >= 0 {
        result.append(hint("border-spacing", "\(spacing)px"))
    }
    if let color = node["bgcolor"].flatMap(legacyHTMLColor) {
        result.append(hint("background-color", color))
    }
    if let width = tableDimension(node["width"]) {
        result.append(hint("width", width))
    }
    if let height = tableDimension(node["height"]) {
        result.append(hint("height", height))
    }
    let sides = ["top", "right", "bottom", "left"]
    let borderWidth = tableBorderWidth(node)
    let hasRules = tableRules(node) != nil
    let frameStyles = tableFrameStyles(node["frame"])
    if hasRules {
        result.append(hint("border-collapse", "collapse"))
    }
    if borderWidth != nil || hasRules || frameStyles != nil {
        let widthHint = borderWidth.map { "\($0)px" } ?? (hasRules ? "1px" : nil)
        for (index, side) in sides.enumerated() {
            if let widthHint {
                result.append(hint("border-\(side)-width", widthHint))
            }
            if let style = frameStyles?[index]
                ?? (hasRules ? "hidden" : (borderWidth != nil ? "outset" : nil))
            {
                result.append(hint("border-\(side)-style", style))
            }
        }
    }
    switch node["align"]?.asciiLowercased {
    case "left": result.append(hint("float", "left"))
    case "right": result.append(hint("float", "right"))
    case "center", "abscenter", "absmiddle", "middle":
        result += [hint("margin-left", "auto"), hint("margin-right", "auto")]
    default: break
    }
    return result
}

private func tablePartPresentation(_ node: Node) -> [Declaration] {
    var result: [Declaration] = []
    let table = owningTable(of: node)
    let rules = table.flatMap(tableRules)
    if node.tag == "colgroup" || node.tag == "col" {
        if (node.tag == "colgroup" && rules == "groups") || (node.tag == "col" && rules == "cols") {
            result += [
                hint("border-left-width", "1px"),
                hint("border-left-style", "solid"),
                hint("border-right-width", "1px"),
                hint("border-right-style", "solid"),
            ]
        }
        return result
    }
    if rules == "groups", node.tag == "thead" || node.tag == "tbody" || node.tag == "tfoot" {
        result += [
            hint("border-top-width", "1px"),
            hint("border-top-style", "solid"),
            hint("border-bottom-width", "1px"),
            hint("border-bottom-style", "solid"),
        ]
    }
    if rules == "rows", node.tag == "tr" {
        result += [
            hint("border-top-width", "1px"),
            hint("border-top-style", "solid"),
            hint("border-bottom-width", "1px"),
            hint("border-bottom-style", "solid"),
        ]
    }
    if let alignment = node["valign"]?.asciiLowercased,
        ["top", "middle", "bottom", "baseline"].contains(alignment)
    {
        result.append(hint("vertical-align", alignment))
    }
    if let color = node["bgcolor"].flatMap(legacyHTMLColor) {
        result.append(hint("background-color", color))
    }
    switch node["align"]?.asciiLowercased {
    case "left": result.append(hint("text-align", "-webkit-left"))
    case "right": result.append(hint("text-align", "-webkit-right"))
    case "center", "middle": result.append(hint("text-align", "-webkit-center"))
    case "justify": result.append(hint("text-align", "justify"))
    default: break
    }
    let isCell = node.tag == "td" || node.tag == "th"
    if node.tag == "tr" || isCell {
        if let height = tableDimension(node["height"]) {
            result.append(hint("height", height))
        }
    }
    guard isCell else { return result }
    if let width = tableDimension(node["width"]) {
        result.append(hint("width", width))
    }
    if node["nowrap"] != nil {
        result += [
            hint("white-space-collapse", "collapse"),
            hint("text-wrap-mode", "nowrap"),
            hint("white-space-trim", "none"),
        ]
    }
    if let table {
        if let padding = table.htmlInteger("cellpadding"), padding >= 0 {
            let value = "\(padding)px"
            for side in ["top", "right", "bottom", "left"] {
                result.append(hint("padding-\(side)", value))
            }
        }
        if let rules {
            switch rules {
            case "all":
                for side in ["top", "right", "bottom", "left"] {
                    result.append(hint("border-\(side)-width", "1px"))
                    result.append(hint("border-\(side)-style", "solid"))
                }
            case "cols":
                for side in ["left", "right"] {
                    result.append(hint("border-\(side)-width", "1px"))
                    result.append(hint("border-\(side)-style", "solid"))
                }
            default:
                break
            }
        } else if tableBorderWidth(table) != nil {
            for side in ["top", "right", "bottom", "left"] {
                result.append(hint("border-\(side)-width", "1px"))
                result.append(hint("border-\(side)-style", "inset"))
            }
        }
    }
    return result
}

private func owningTable(of cell: Node) -> Node? {
    var current = cell.parent
    while let node = current {
        switch node.tag {
        case "table": return node
        case "tr", "thead", "tbody", "tfoot", "colgroup": current = node.parent
        default: return nil
        }
    }
    return nil
}

private func tableBorderWidth(_ table: Node) -> Int? {
    guard let raw = table["border"] else { return nil }
    if raw.isEmpty { return 1 }
    guard let width = table.htmlInteger("border"), width > 0 else { return nil }
    return width
}

private func tableFrameStyles(_ raw: String?) -> [String]? {
    switch raw?.asciiLowercased {
    case "void": return ["hidden", "hidden", "hidden", "hidden"]
    case "above": return ["solid", "hidden", "hidden", "hidden"]
    case "below": return ["hidden", "hidden", "solid", "hidden"]
    case "hsides": return ["solid", "hidden", "solid", "hidden"]
    case "lhs": return ["hidden", "hidden", "hidden", "solid"]
    case "rhs": return ["hidden", "solid", "hidden", "hidden"]
    case "vsides": return ["hidden", "solid", "hidden", "solid"]
    case "box", "border": return ["solid", "solid", "solid", "solid"]
    default: return nil
    }
}

private func tableRules(_ table: Node) -> String? {
    switch table["rules"]?.asciiLowercased {
    case "none", "groups", "rows", "cols", "all": table["rules"]?.asciiLowercased
    default: nil
    }
}

private func nonNegativeDimension(_ raw: String?) -> String? {
    guard let raw else { return nil }
    switch DimensionHint(html: raw) {
    case .length(let value)?: return CSSPropertyValue.serialize(value) + "px"
    case .percentage(let value)?: return CSSPropertyValue.serialize(value) + "%"
    case nil: return nil
    }
}

private func tableDimension(_ raw: String?) -> String? {
    guard let raw, !raw.hasSuffix("*") else { return nil }
    switch DimensionHint(html: raw) {
    case .length(let value)? where value > 0: return CSSPropertyValue.serialize(value) + "px"
    case .percentage(let value)? where value > 0: return CSSPropertyValue.serialize(value) + "%"
    default: return nil
    }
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
