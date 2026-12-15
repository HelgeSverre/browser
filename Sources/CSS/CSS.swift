import DOM
import Foundation

/// A deliberately small, deterministic CSS cascade for the browser's first rendering milestone.
/// Values are preserved as CSS text because parsing every CSS value belongs to the layout and paint layers.
public struct StyleSheet: Sendable {
  private let rulesByKey: [String: [SelectorRule]]
  private var viewportWidth: Double

  /// Media queries remain attached to the parsed rules and are evaluated when
  /// computing style, so changing the viewport never reparses the stylesheet.
  public func resized(to width: Double) -> StyleSheet {
    var updated = self
    updated.viewportWidth = width
    return updated
  }

  public init(_ css: String, viewportWidth: Double) {
    self.viewportWidth = viewportWidth
    self.rulesByKey = Self.index(CSSParser(css, viewportWidth: viewportWidth).parse())
  }

  /// Builds a sheet with an explicit user-agent origin. User-agent normal rules
  /// have lower cascade priority than author rules, so author `color: inherit`
  /// correctly replaces a default link color.
  public init(author css: String, userAgent userAgentCSS: String, viewportWidth: Double) {
    self.viewportWidth = viewportWidth
    let ua = CSSParser(userAgentCSS, viewportWidth: viewportWidth).parse(origin: .userAgent)
    let author = CSSParser(css, viewportWidth: viewportWidth).parse(origin: .author)
    self.rulesByKey = Self.index(ua + author)
  }

  /// Returns computed textual values. Custom properties are included so a caller can inherit them.
  public func style(for node: Node, inheriting parent: [String: String] = [:]) -> [String: String] {
    var candidates: [String: [Candidate]] = [:]
    var sourceOrder = 0
    for rule in matchingRules(for: node)
    where rule.mediaMatches(viewportWidth) && rule.selector.matches(node) {
      let specificity = rule.selector.specificity
      for declaration in rule.declarations {
        sourceOrder += 1
        candidates[declaration.name, default: []].append(
          Candidate(
            value: declaration.value, important: declaration.important,
            layer: rule.layer, origin: rule.origin, specificity: specificity, order: sourceOrder
          ))
      }
    }

    if let inline = node["style"] {
      for declaration in CSSParser.declarations(inline) {
        sourceOrder += 1
        candidates[declaration.name, default: []].append(
          Candidate(
            value: declaration.value, important: declaration.important,
            layer: Int.max, origin: .author, specificity: 1_000_000, order: sourceOrder
          ))
      }
    }

    var result: [String: String] = [:]
    for property in inheritedProperties {
      if let value = parent[property] { result[property] = value }
    }
    // Custom properties inherit universally, including properties unknown to this implementation.
    for (name, value) in parent where name.hasPrefix("--") {
      result[name] = value
    }
    for (name, choices) in candidates {
      guard let winner = choices.max(by: { $0.precedes($1) }) else { continue }
      switch winner.value.lowercased() {
      case "inherit":
        if let inherited = parent[name] {
          result[name] = inherited
        } else {
          result.removeValue(forKey: name)
        }
      case "initial":
        result.removeValue(forKey: name)
      case "unset":
        if name.hasPrefix("--") || inheritedProperties.contains(name), let inherited = parent[name]
        {
          result[name] = inherited
        } else {
          result.removeValue(forKey: name)
        }
      default:
        result[name] = winner.value
      }
    }
    return resolveVariables(in: result)
  }

  private static func index(_ parsed: [Rule]) -> [String: [SelectorRule]] {
    var index: [String: [SelectorRule]] = [:]
    var sourceOrder = 0
    for rule in parsed {
      for selector in rule.selectors {
        sourceOrder += 1
        index[selector.indexKey, default: []].append(
          SelectorRule(
            selector: selector, declarations: rule.declarations, layer: rule.layer,
            media: rule.media, origin: rule.origin, sourceOrder: sourceOrder))
      }
    }
    return index
  }

  private func matchingRules(for node: Node) -> [SelectorRule] {
    var keys = ["*"]
    if let id = node["id"], !id.isEmpty { keys.append("i:\(id)") }
    for `class` in (node["class"] ?? "").split(whereSeparator: { $0.isWhitespace }) {
      keys.append("c:\(`class`)")
    }
    keys.append("t:\(node.tag.lowercased())")
    return keys.flatMap { rulesByKey[$0] ?? [] }.sorted { $0.sourceOrder < $1.sourceOrder }
  }
}

private let inheritedProperties: Set<String> = [
  "color", "cursor", "direction", "font-family", "font-size", "font-style", "font-variant",
  "font-weight", "font-stretch", "letter-spacing", "line-height", "text-align", "text-indent",
  "text-transform", "visibility", "white-space", "word-spacing", "word-break", "overflow-wrap",
  "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes",
]

private struct Declaration: Sendable {
  let name: String
  let value: String
  let important: Bool
}
private struct Rule: Sendable {
  let selectors: [Selector]
  let declarations: [Declaration]
  let layer: Int
  let media: MediaQuery?
  let origin: Origin
  func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}
private struct SelectorRule: Sendable {
  let selector: Selector
  let declarations: [Declaration]
  let layer: Int
  let media: MediaQuery?
  let origin: Origin
  let sourceOrder: Int
  func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}

private enum Origin: Int, Sendable { case userAgent, author }
private struct Candidate {
  let value: String
  let important: Bool
  let layer: Int
  let origin: Origin
  let specificity: Int
  let order: Int
  func precedes(_ other: Candidate) -> Bool {
    if important != other.important { return !important && other.important }
    if origin != other.origin {
      return important
        ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
    }
    // Important declarations reverse layer precedence. Unlayered normal declarations come last.
    if layer != other.layer { return important ? layer > other.layer : layer < other.layer }
    if specificity != other.specificity { return specificity < other.specificity }
    return order < other.order
  }
}

private enum MediaQuery: Sendable {
  case maxWidth(Double)
  case minWidth(Double)
  case all([MediaQuery])
  case unsupported
  func matches(_ width: Double) -> Bool {
    switch self {
    case .maxWidth(let value): return width <= value
    case .minWidth(let value): return width >= value
    case .all(let values): return values.allSatisfy { $0.matches(width) }
    case .unsupported: return false
    }
  }
}

private struct CSSParser {
  let input: String
  let viewportWidth: Double
  private var characters: [Character] { Array(input) }

  init(_ input: String, viewportWidth: Double) {
    self.input = CSSParser.stripComments(input)
    self.viewportWidth = viewportWidth
  }

  func parse(origin: Origin = .author) -> [Rule] {
    parseRules(input, layer: Int.max, media: nil, layerNames: [:], origin: origin).rules
  }

  private func parseRules(
    _ source: String, layer: Int, media: MediaQuery?, layerNames: [String: Int], origin: Origin
  ) -> (rules: [Rule], names: [String: Int]) {
    var rules: [Rule] = []
    var names = layerNames
    var working = source
    // Statement-form layer ordering must be recorded before block rules. It is
    // removed so it cannot become part of the next selector prelude.
    if let expression = try? NSRegularExpression(pattern: #"@layer\s+([^;{}]+);"#) {
      let matches = expression.matches(
        in: working, range: NSRange(working.startIndex..., in: working))
      for match in matches {
        guard let range = Range(match.range(at: 1), in: working) else { continue }
        for name in working[range].split(separator: ",") {
          let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
          if names[normalized] == nil { names[normalized] = names.count }
        }
      }
      working = expression.stringByReplacingMatches(
        in: working, range: NSRange(working.startIndex..., in: working), withTemplate: "")
    }
    var index = working.startIndex
    while let open = working[index...].firstIndex(of: "{") {
      let prelude = working[index..<open].trimmingCharacters(in: .whitespacesAndNewlines)
      guard let close = matchingBrace(in: working, from: open) else { break }
      let body = String(working[working.index(after: open)..<close])
      index = working.index(after: close)
      if prelude.hasPrefix("@media") {
        guard let query = mediaQuery(String(prelude.dropFirst(6))) else { continue }
        let combined: MediaQuery = media.map { .all([$0, query]) } ?? query
        let nested = parseRules(
          body, layer: layer, media: combined, layerNames: names, origin: origin)
        rules += nested.rules
        names = nested.names
      } else if prelude.hasPrefix("@layer") {
        let rawName = prelude.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? "__anonymous_\(names.count)" : rawName
        let number = names[name] ?? names.count
        names[name] = number
        let nested = parseRules(
          body, layer: number, media: media, layerNames: names, origin: origin)
        rules += nested.rules
        names = nested.names
      } else if !prelude.hasPrefix("@") {
        let declarations = Self.declarations(body)
        let selectors = splitTopLevel(String(prelude), separator: ",").map(Selector.init)
        if !selectors.isEmpty && !declarations.isEmpty {
          rules.append(
            Rule(
              selectors: selectors, declarations: declarations, layer: layer, media: media,
              origin: origin))
        }
      }
    }
    return (rules, names)
  }

  static func declarations(_ text: String) -> [Declaration] {
    var output: [Declaration] = []
    for item in splitTopLevel(text, separator: ";") {
      guard let colon = firstTopLevelColon(item) else { continue }
      let name = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      var value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      let important = value.range(of: #"\s*!important\s*$"#, options: .regularExpression) != nil
      if important {
        value = value.replacingOccurrences(
          of: #"\s*!important\s*$"#, with: "", options: .regularExpression)
      }
      output += expand(name: name, value: value, important: important)
    }
    return output
  }

  private static func expand(name: String, value: String, important: Bool) -> [Declaration] {
    func declaration(_ name: String, _ value: String) -> Declaration {
      Declaration(name: name, value: value, important: important)
    }
    let values = splitWhitespace(value)
    func quad(_ prefix: String) -> [Declaration] {
      guard !values.isEmpty else { return [] }
      let top = values[0]
      let right = values.count > 1 ? values[1] : top
      let bottom = values.count > 2 ? values[2] : top
      let left = values.count > 3 ? values[3] : right
      return [
        declaration("\(prefix)-top", top), declaration("\(prefix)-right", right),
        declaration("\(prefix)-bottom", bottom), declaration("\(prefix)-left", left),
      ]
    }
    switch name {
    case "margin", "padding": return quad(name)
    case "inset":
      return quad(name).map { declaration(String($0.name.dropFirst(6)), $0.value) }
    case "inline-size": return [declaration("width", value)]
    case "block-size": return [declaration("height", value)]
    case "min-inline-size": return [declaration("min-width", value)]
    case "max-inline-size": return [declaration("max-width", value)]
    case "min-block-size": return [declaration("min-height", value)]
    case "max-block-size": return [declaration("max-height", value)]
    case "margin-inline-start": return [declaration("margin-left", value)]
    case "margin-inline-end": return [declaration("margin-right", value)]
    case "margin-block-start": return [declaration("margin-top", value)]
    case "margin-block-end": return [declaration("margin-bottom", value)]
    case "margin-inline":
      return twoAxis(prefix: "margin", values: values, inline: true, make: declaration)
    case "margin-block":
      return twoAxis(prefix: "margin", values: values, inline: false, make: declaration)
    case "padding-inline":
      return twoAxis(prefix: "padding", values: values, inline: true, make: declaration)
    case "padding-block":
      return twoAxis(prefix: "padding", values: values, inline: false, make: declaration)
    case "padding-inline-start": return [declaration("padding-left", value)]
    case "padding-inline-end": return [declaration("padding-right", value)]
    case "padding-block-start": return [declaration("padding-top", value)]
    case "padding-block-end": return [declaration("padding-bottom", value)]
    case "inset-inline": return twoAxis(prefix: "", values: values, inline: true, make: declaration)
    case "inset-block": return twoAxis(prefix: "", values: values, inline: false, make: declaration)
    case "inset-inline-start": return [declaration("left", value)]
    case "inset-inline-end": return [declaration("right", value)]
    case "inset-block-start": return [declaration("top", value)]
    case "inset-block-end": return [declaration("bottom", value)]
    case "gap":
      let row = values.first ?? value
      let column = values.dropFirst().first ?? row
      return [declaration("row-gap", row), declaration("column-gap", column)]
    case "border":
      let allSides = border(prefix: "border", values: values, make: declaration)
      let sideValues = allSides.flatMap { item -> [Declaration] in
        guard let component = item.name.split(separator: "-", maxSplits: 1).last else { return [] }
        return ["top", "right", "bottom", "left"].map {
          declaration("border-\($0)-\(component)", item.value)
        }
      }
      return allSides + sideValues
    case "border-top", "border-right", "border-bottom", "border-left":
      return border(prefix: name, values: values, make: declaration)
    case "border-inline":
      return logicalBorder(sides: ["left", "right"], values: values, make: declaration)
    case "border-block":
      return logicalBorder(sides: ["top", "bottom"], values: values, make: declaration)
    case "border-inline-start":
      return border(prefix: "border-left", values: values, make: declaration)
    case "border-inline-end":
      return border(prefix: "border-right", values: values, make: declaration)
    case "border-block-start":
      return border(prefix: "border-top", values: values, make: declaration)
    case "border-block-end":
      return border(prefix: "border-bottom", values: values, make: declaration)
    case let property where property.hasPrefix("border-inline-start-"):
      return [declaration("border-left-\(property.dropFirst("border-inline-start-".count))", value)]
    case let property where property.hasPrefix("border-inline-end-"):
      return [declaration("border-right-\(property.dropFirst("border-inline-end-".count))", value)]
    case let property where property.hasPrefix("border-block-start-"):
      return [declaration("border-top-\(property.dropFirst("border-block-start-".count))", value)]
    case let property where property.hasPrefix("border-block-end-"):
      return [declaration("border-bottom-\(property.dropFirst("border-block-end-".count))", value)]
    case "border-width", "border-style", "border-color":
      return borderQuad(
        component: String(name.dropFirst("border-".count)), values: values, make: declaration)
    case "background":
      let backgroundColor =
        lastColor(in: value) ?? splitWhitespace(value).first(where: {
          $0.hasPrefix("var(") || $0 == "currentcolor"
        }) ?? "transparent"
      return [
        declaration("background-color", backgroundColor),
        declaration("background-image", image(in: value) ?? "none"),
      ]
    case "font" where ["inherit", "initial", "unset"].contains(value.lowercased()):
      return [
        "font-style", "font-variant", "font-weight", "font-stretch", "font-size", "line-height",
        "font-family",
      ].map {
        declaration($0, value)
      }
    case "font": return font(values: values, original: value, make: declaration)
    default: return [declaration(name, value)]
    }
  }
}

private func twoAxis(
  prefix: String, values: [String], inline: Bool, make: (String, String) -> Declaration
) -> [Declaration] {
  let first = values.first ?? "0"
  let second = values.dropFirst().first ?? first
  let before = prefix.isEmpty ? "" : "\(prefix)-"
  return inline
    ? [make("\(before)left", first), make("\(before)right", second)]
    : [make("\(before)top", first), make("\(before)bottom", second)]
}

private func border(prefix: String, values: [String], make: (String, String) -> Declaration)
  -> [Declaration]
{
  let styles: Set<String> = [
    "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset",
  ]
  var output: [Declaration] = []
  var hasWidth = false
  var hasStyle = false
  var hasColor = false
  for value in values {
    if styles.contains(value.lowercased()) {
      output.append(make("\(prefix)-style", value))
      hasStyle = true
    } else if value.hasSuffix("px") || value.hasSuffix("em") || value.hasSuffix("rem")
      || value == "thin" || value == "medium" || value == "thick" || isZero(value)
    {
      output.append(make("\(prefix)-width", value))
      hasWidth = true
    } else {
      output.append(make("\(prefix)-color", value))
      hasColor = true
    }
  }
  guard !output.isEmpty else { return [make(prefix, values.joined(separator: " "))] }
  if !hasWidth { output.append(make("\(prefix)-width", "medium")) }
  if !hasStyle { output.append(make("\(prefix)-style", "none")) }
  if !hasColor { output.append(make("\(prefix)-color", "currentcolor")) }
  return output
}

private func logicalBorder(sides: [String], values: [String], make: (String, String) -> Declaration)
  -> [Declaration]
{
  sides.flatMap { border(prefix: "border-\($0)", values: values, make: make) }
}

private func isZero(_ value: String) -> Bool {
  Double(value) == 0
    || value.range(of: #"^[+-]?0+(?:\.0+)?(?:[a-z%]+)?$"#, options: .regularExpression) != nil
}

private func borderQuad(component: String, values: [String], make: (String, String) -> Declaration)
  -> [Declaration]
{
  guard !values.isEmpty else { return [] }
  let top = values[0]
  let right = values.count > 1 ? values[1] : top
  let bottom = values.count > 2 ? values[2] : top
  let left = values.count > 3 ? values[3] : right
  return [
    make("border-top-\(component)", top), make("border-right-\(component)", right),
    make("border-bottom-\(component)", bottom), make("border-left-\(component)", left),
  ]
}

private func font(values: [String], original: String, make: (String, String) -> Declaration)
  -> [Declaration]
{
  guard
    let slash = values.firstIndex(where: {
      $0.contains("/") || $0.hasSuffix("px") || $0.hasSuffix("em") || $0.hasSuffix("rem")
        || $0.hasSuffix("%")
    })
  else { return [make("font", original)] }
  var output: [Declaration] = []
  for token in values[..<slash] {
    if token == "italic" || token == "oblique" || token == "normal" {
      output.append(make("font-style", token))
    } else if token == "bold" || Int(token) != nil {
      output.append(make("font-weight", token))
    }
  }
  let sizeLine = values[slash].split(separator: "/", maxSplits: 1).map(String.init)
  output.append(make("font-size", sizeLine[0]))
  if sizeLine.count > 1 { output.append(make("line-height", sizeLine[1])) }
  if slash + 1 < values.count {
    output.append(make("font-family", values[(slash + 1)...].joined(separator: " ")))
  }
  return output
}

private func lastColor(in value: String) -> String? {
  let tokens = splitWhitespace(value)
  return tokens.last(where: {
    $0.hasPrefix("#") || $0.lowercased() == "transparent" || $0.hasPrefix("rgb")
      || $0.hasPrefix("hsl")
      || ["black", "white", "red", "blue", "green", "gray"].contains($0.lowercased())
  })
}
private func image(in value: String) -> String? {
  guard let start = value.range(of: "url("),
    let end = value[start.lowerBound...].firstIndex(of: ")")
  else { return value.contains("gradient(") ? value : nil }
  return String(value[start.lowerBound...end])
}

private func resolveVariables(in values: [String: String]) -> [String: String] {
  var result = values
  var visiting: Set<String> = []
  var resolved: Set<String> = []
  func compute(_ key: String) -> String? {
    if resolved.contains(key) { return result[key] }
    guard let value = values[key], visiting.count < 32, visiting.insert(key).inserted else { return nil }
    defer { visiting.remove(key) }
    let replacement = resolveVariables(in: value) { name, fallback in
      compute(name) ?? fallback
    }
    result[key] = replacement
    resolved.insert(key)
    return replacement
  }
  for (key, value) in values where value.contains("var(") {
    _ = compute(key)
  }
  return result
}

private func resolveVariables(in value: String, lookup: (String, String?) -> String?) -> String? {
  var result = value
  var expansions = 0
  while let range = result.range(of: "var(") {
    expansions += 1
    guard expansions <= 128 else { return nil }
    guard let end = matchingParen(in: result, from: range.lowerBound) else { break }
    let start = result.index(range.lowerBound, offsetBy: 4)
    let arguments = splitTopLevel(String(result[start..<end]), separator: ",")
    let name = arguments.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let fallback = arguments.dropFirst().joined(separator: ",").trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard let replacement = lookup(name, fallback.isEmpty ? nil : fallback),
          result.utf8.count + replacement.utf8.count <= 131_072 else { return nil }
    result.replaceSubrange(range.lowerBound...end, with: replacement)
  }
  return result
}

private struct Selector: Sendable {
  let components: [(part: String, combinator: Character?)]
  let specificity: Int
  init(_ text: String) {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
    components = splitSelector(normalized)
    let weighted = normalized.replacingOccurrences(of: #":where\([^)]*\)"#, with:"",options:.regularExpression)
    let ids = weighted.filter { $0 == "#" }.count
    let classes =
      weighted.filter { $0 == "." }.count + weighted.filter { $0 == "[" }.count
      + weighted.filter { $0 == ":" }.count
    let types = components.filter { $0.part.first?.isLetter == true }.count
    specificity = ids * 10_000 + classes * 100 + types
  }
  var indexKey: String {
    guard let last = components.last?.part else { return "*" }
    let rightmost = String(last.prefix(while: { $0 != ":" && $0 != "[" }))
    if let id = captures(#"#([\w-]+)"#, in: rightmost).first { return "i:\(id)" }
    if let `class` = captures(#"\.([\w-]+)"#, in: rightmost).first { return "c:\(`class`)" }
    let tag = rightmost.prefix { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
    return tag.isEmpty ? "*" : "t:\(tag)"
  }
  func matches(_ node: Node) -> Bool {
    guard !components.isEmpty else { return false }
    return matches(components, index: components.count - 1, node: node)
  }
  private func matches(
    _ components: [(part: String, combinator: Character?)], index: Int, node: Node?
  ) -> Bool {
    guard let node, matchesCompound(components[index].part, node) else { return false }
    guard index > 0 else { return true }
    if components[index].combinator == ">" {
      return matches(components, index: index - 1, node: node.parent)
    }
    var ancestor = node.parent
    while let current = ancestor {
      if matches(components, index: index - 1, node: current) { return true }
      ancestor = current.parent
    }
    return false
  }
  private func matchesCompound(_ compound: String, _ node: Node) -> Bool {
    if compound.contains("::") { return false }
    if compound == "*" { return true }
    if !compound.contains(":") && !compound.contains("[") {
      let tag = compound.prefix { $0 != "." && $0 != "#" }
      if !tag.isEmpty && tag != "*" && tag.lowercased() != node.tag { return false }
      var rest = compound.dropFirst(tag.count)
      while let marker = rest.first {
        rest = rest.dropFirst()
        let part = rest.prefix { $0 != "." && $0 != "#" }
        if marker == "#" {
          if node["id"] != String(part) { return false }
        } else if !(node["class"] ?? "").split(whereSeparator:\.isWhitespace).contains(part) {
          return false
        }
        rest = rest.dropFirst(part.count)
      }
      return true
    }
    for group in captures(#":(?:where|is)\(([^()]*)\)"#, in:compound) {
      if !splitTopLevel(group, separator:",").contains(where: { Selector($0).matches(node) }) { return false }
    }
    // Dynamic user-interaction state has no matching node state in this first
    // renderer, so it must not leak into the resting screenshot.
    if compound.range(
      of: #":(hover|active|focus|focus-visible|visited|target|checked|disabled|enabled)\b"#,
      options: .regularExpression) != nil
    {
      return false
    }
    for negated in captures(#":not\(([^)]*)\)"#, in: compound) where Selector(negated).matches(node)
    {
      return false
    }
    if compound.contains(":first-child"), node.parent?.children.first !== node { return false }
    if compound.contains(":last-child"), node.parent?.children.last !== node { return false }
    if let nth = captures(#":nth-child\(-n\+([0-9]+)\)"#, in: compound).first,
      let limit = Int(nth), let parent = node.parent,
      let index = parent.children.firstIndex(where: { $0 === node }), index >= limit
    {
      return false
    }
    if compound.contains(":root"), node.parent?.tag != "#document" { return false }
    let base = compound.replacingOccurrences(
      of: #":[a-zA-Z-]+(?:\([^)]*\))?"#, with: "", options: .regularExpression)
    if base.isEmpty || base == "*" { return true }
    let tag = base.prefix { $0.isLetter || $0.isNumber || $0 == "-" }
    if !tag.isEmpty && node.tag.lowercased() != tag.lowercased() { return false }
    for id in captures(#"#([\w-]+)"#, in: base) where node["id"] != id { return false }
    let classes = Set(
      (node["class"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init))
    for name in captures(#"\.([\w-]+)"#, in: base) where !classes.contains(name) { return false }
    for content in captures(#"\[([^\]]+)\]"#, in: base) {
      let pieces = content.split(separator: "=", maxSplits: 1).map {
        String($0).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      guard let actual = node[pieces[0]] else { return false }
      if pieces.count == 2
        && actual != pieces[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
      {
        return false
      }
    }
    return true
  }
}

private func splitSelector(_ input: String) -> [(part: String, combinator: Character?)] {
  var output: [(String, Character?)] = []
  var token = ""
  var pending: Character? = nil
  var depth = 0
  for character in input {
    if character == "[" || character == "(" { depth += 1 }
    if character == "]" || character == ")" { depth -= 1 }
    if depth == 0 && (character == ">" || character.isWhitespace) {
      if !token.isEmpty {
        output.append((token, pending))
        token = ""
      }
      if character == ">" { pending = ">" } else if pending == nil { pending = " " }
    } else {
      token.append(character)
    }
  }
  if !token.isEmpty { output.append((token, pending)) }
  // The relation is attached to its right hand component above.
  return output
}

private func captures(_ pattern: String, in string: String) -> [String] {
  guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
  let range = NSRange(string.startIndex..., in: string)
  return expression.matches(in: string, range: range).compactMap { match in
    guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: string) else {
      return nil
    }
    return String(string[range])
  }
}

private func splitTopLevel(_ text: String, separator: Character) -> [String] {
  var result: [String] = []
  var token = ""
  var depth = 0
  var quote: Character? = nil
  for character in text {
    if character == "\"" || character == "'" {
      quote = quote == character ? nil : (quote ?? character)
    }
    if quote == nil {
      if character == "(" || character == "[" { depth += 1 }
      if character == ")" || character == "]" { depth -= 1 }
    }
    if character == separator && depth == 0 && quote == nil {
      result.append(token.trimmingCharacters(in: .whitespacesAndNewlines))
      token = ""
    } else {
      token.append(character)
    }
  }
  if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    result.append(token.trimmingCharacters(in: .whitespacesAndNewlines))
  }
  return result
}
private func splitWhitespace(_ value: String) -> [String] {
  var output: [String] = []
  var token = ""
  var depth = 0
  var quote: Character?
  var endedFunction = false
  for character in value {
    if character == "\"" || character == "'" {
      quote = quote == character ? nil : (quote ?? character)
    }
    if quote == nil {
      if character == "(" || character == "[" { depth += 1 }
      if character == ")" || character == "]" { depth -= 1 }
      // The input site has a few aggressively minified adjacent functional
      // values. Treat a new function after a complete function as a separator.
      if depth == 0 && endedFunction && character.isLetter {
        output.append(token)
        token = ""
        endedFunction = false
      }
      if character.isWhitespace && depth == 0 {
        if !token.isEmpty {
          output.append(token)
          token = ""
        }
        endedFunction = false
        continue
      }
    }
    token.append(character)
    endedFunction = quote == nil && depth == 0 && character == ")"
  }
  if !token.isEmpty { output.append(token) }
  return output
}
private func firstTopLevelColon(_ text: String) -> String.Index? {
  var depth = 0
  var quote: Character? = nil
  for index in text.indices {
    let c = text[index]
    if c == "\"" || c == "'" { quote = quote == c ? nil : (quote ?? c) }
    if quote == nil {
      if c == "(" { depth += 1 }
      if c == ")" { depth -= 1 }
      if c == ":" && depth == 0 { return index }
    }
  }
  return nil
}
private func matchingBrace(in source: String, from open: String.Index) -> String.Index? {
  matching(in: source, from: open, open: "{", close: "}")
}
private func matchingParen(in source: String, from open: String.Index) -> String.Index? {
  matching(in: source, from: open, open: "(", close: ")")
}
private func matching(
  in source: String, from open: String.Index, open openCharacter: Character,
  close closeCharacter: Character
) -> String.Index? {
  var depth = 0
  var quote: Character? = nil
  for index in source[open...].indices {
    let c = source[index]
    if c == "\"" || c == "'" { quote = quote == c ? nil : (quote ?? c) }
    guard quote == nil else { continue }
    if c == openCharacter { depth += 1 }
    if c == closeCharacter {
      depth -= 1
      if depth == 0 { return index }
    }
  }
  return nil
}
private func mediaQuery(_ text: String) -> MediaQuery? {
  let source = text.lowercased()
  var all: [MediaQuery] = []
  guard
    let expression = try? NSRegularExpression(
      pattern: #"\((min-width|max-width)\s*:\s*([0-9.]+)(px|rem|em)?\)"#)
  else { return .unsupported }
  let range = NSRange(source.startIndex..., in: source)
  for match in expression.matches(in: source, range: range) {
    guard let kindRange = Range(match.range(at: 1), in: source),
      let numberRange = Range(match.range(at: 2), in: source)
    else { continue }
    let kind = String(source[kindRange])
    let number = Double(source[numberRange]) ?? 0
    let unit = Range(match.range(at: 3), in: source).map { String(source[$0]) } ?? "px"
    let pixels = number * ((unit == "rem" || unit == "em") ? 16 : 1)
    all.append(kind == "min-width" ? .minWidth(pixels) : .maxWidth(pixels))
  }
  return all.isEmpty
    ? (source.contains("screen") || source == "" ? .all([]) : .unsupported) : .all(all)
}
extension CSSParser {
  fileprivate static func stripComments(_ source: String) -> String {
    source.replacingOccurrences(
      of: #"/\*[^*]*\*+(?:[^/*][^*]*\*+)*/"#, with: "", options: .regularExpression)
  }
}
