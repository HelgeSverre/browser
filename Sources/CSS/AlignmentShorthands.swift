let alignmentLonghands = [
    "place-content": ["align-content", "justify-content"],
    "place-items": ["align-items", "justify-items"],
    "place-self": ["align-self", "justify-self"],
]

/// CSS Box Alignment 3 §5.4, §6.4 and §7.4. Splits `place-content`, `place-items` or `place-self` into
/// its values for the block and the inline axis. Returns nil if the shorthand is invalid.
func alignmentValues(_ shorthand: String, _ value: String) -> (align: String, justify: String)? {
    let tokens = splitWhitespace(value.asciiLowercased)
    guard let align = alignmentValue(tokens[...], for: shorthand, inline: false) else { return nil }
    let rest = tokens.dropFirst(align.count)
    let blockValue = align.value
    if rest.isEmpty {
        // A baseline in the block axis has no counterpart that distributes the inline axis.
        let isContentBaseline = shorthand == "place-content" && blockValue.hasSuffix("baseline")
        return (blockValue, isContentBaseline ? "start" : blockValue)
    }
    guard let justify = alignmentValue(rest, for: shorthand, inline: true), justify.count == rest.count
    else { return nil }
    return (blockValue, justify.value)
}

/// Parse a single item alignment with the same grammar as its place-items axis.
func itemAlignment(_ value: String, inline: Bool) -> String? {
    let tokens = splitWhitespace(value.asciiLowercased)
    guard let parsed = alignmentValue(tokens[...], for: "place-items", inline: inline),
        parsed.count == tokens.count
    else { return nil }
    return inline && tokens == ["legacy"] ? "legacy" : parsed.value
}

private func alignmentValue(
    _ tokens: ArraySlice<String>,
    for shorthand: String,
    inline: Bool
) -> (value: String, count: Int)? {
    guard let first = tokens.first else { return nil }
    let second = tokens.dropFirst().first
    let isContent = shorthand == "place-content"

    let positions =
        ["center", "start", "end", "flex-start", "flex-end"]
        + (isContent ? [] : ["self-start", "self-end"])
        + (shorthand == "place-self" ? ["anchor-center"] : [])
        + (inline ? ["left", "right"] : [])
    if inline, shorthand == "place-items" {
        // `legacy` alone takes the value of the parent if that is a legacy value, else `normal`.
        let sides = ["left", "right", "center"]
        if first == "legacy" {
            guard let second else { return ("normal", 1) }
            return sides.contains(second) ? ("legacy \(second)", 2) : nil
        }
        if second == "legacy" { return sides.contains(first) ? ("legacy \(first)", 2) : nil }
    }
    if first == "safe" || first == "unsafe" {
        guard let second, positions.contains(second) else { return nil }
        return ("\(first) \(second)", 2)
    }
    if positions.contains(first) || first == "normal" || first == "stretch" { return (first, 1) }
    if first == "auto" { return shorthand == "place-self" ? (first, 1) : nil }
    if isContent, ["space-between", "space-around", "space-evenly"].contains(first) { return (first, 1) }

    if isContent, inline { return nil }
    if first == "baseline" { return (first, 1) }
    guard second == "baseline" else { return nil }
    if first == "first" { return ("baseline", 2) }
    return first == "last" ? ("last baseline", 2) : nil
}
