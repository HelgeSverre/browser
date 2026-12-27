private let gridTemplateLonghands = ["grid-template-rows", "grid-template-columns", "grid-template-areas"]
private let gridImplicitLonghands = ["grid-auto-flow", "grid-auto-rows", "grid-auto-columns"]

let gridShorthandLonghands = [
    "grid-template": gridTemplateLonghands,
    "grid": gridTemplateLonghands + gridImplicitLonghands,
]

/// CSS Grid 2 §7.4 and §7.8. Splits `grid-template` or `grid` into the values of the longhands above.
/// Returns nil if the shorthand is invalid.
func gridShorthandValues(_ shorthand: String, _ value: String) -> [String]? {
    guard let tokens = gridTokens(value) else { return nil }
    let sides = tokens.split(separator: .slash, omittingEmptySubsequences: false)
    guard shorthand == "grid", let auto = sides.firstIndex(where: { $0.contains(.word("auto-flow")) })
    else {
        guard let template = gridTemplate(sides) else { return nil }
        return shorthand == "grid" ? template + ["row", "auto", "auto"] : template
    }
    guard sides.count == 2, let implicit = gridImplicitTracks(sides[auto]),
        let explicit = gridExplicitTracks(sides[1 - auto], allowsSubgrid: false)
    else { return nil }
    let flow =
        auto == 0 ? (implicit.isDense ? "dense" : "row") : (implicit.isDense ? "column dense" : "column")
    return auto == 0
        ? ["none", explicit, "none", flow, implicit.sizes, "auto"]
        : [explicit, "none", "none", flow, "auto", implicit.sizes]
}

/// CSS Grid 2 §7.2 & §2.1: validates and normalizes `grid-template-columns` and `grid-template-rows`
/// (`none | <track-list> | <auto-track-list> | subgrid <line-name-list>?`).
func normalizedGridTemplateTracks(_ value: String) -> String? {
    guard let tokens = gridTokens(value), !tokens.isEmpty else { return nil }
    return gridExplicitTracks(tokens[...], allowsSubgrid: true)
}

private func isSubgridValue(_ value: String) -> Bool {
    value == "subgrid" || value.hasPrefix("subgrid ")
}

/// Combines the longhands of `grid-template` or `grid`. Returns an empty string for values that the
/// shorthand cannot express.
func serializedGridShorthand(_ shorthand: String, _ values: [String]) -> String {
    let (rows, columns, areas) = (values[0], values[1], values[2])
    if shorthand == "grid", Array(values[3...]) != ["row", "auto", "auto"] {
        let (flow, autoRows, autoColumns) = (values[3], values[4], values[5])
        guard areas == "none", !isSubgridValue(rows), !isSubgridValue(columns) else { return "" }
        func implicit(_ sizes: String) -> String {
            "auto-flow" + (flow.hasSuffix("dense") ? " dense" : "") + (sizes == "auto" ? "" : " " + sizes)
        }
        if flow.hasPrefix("column") {
            return columns == "none" && autoRows == "auto" ? rows + " / " + implicit(autoColumns) : ""
        }
        return rows == "none" && autoColumns == "auto" ? implicit(autoRows) + " / " + columns : ""
    }
    guard areas != "none" else {
        return rows == "none" && columns == "none" ? "none" : rows + " / " + columns
    }
    guard !isSubgridValue(rows), !isSubgridValue(columns),
        let tokens = gridTokens(rows), let columnTokens = gridTokens(columns),
        columns == "none" || gridTrackList(columnTokens[...], allowsRepeat: false) != nil,
        gridTrackList(tokens[...], allowsRepeat: false) != nil
    else { return "" }
    var strings = cssStrings(in: areas)[...]
    var parts: [String] = []
    for token in tokens {
        if case .word(let size) = token {
            guard let string = strings.popFirst() else { return "" }
            parts.append(serializedCSSString(string))
            if size == "auto" { continue }
        }
        parts.append(token.text)
    }
    guard strings.isEmpty else { return "" }
    return parts.joined(separator: " ") + (columns == "none" ? "" : " / " + columns)
}

private enum GridToken: Equatable {
    case string(String)
    /// The names between brackets.
    case names([String])
    /// A keyword, a size or a function.
    case word(String)
    case slash

    var text: String {
        switch self {
        case .string(let value): serializedCSSString(value)
        case .names(let names): "[" + names.joined(separator: " ") + "]"
        case .word(let word): word
        case .slash: "/"
        }
    }
}

/// Splits a value into its components, which need no whitespace between them. Words come out in
/// lowercase, except for the names inside a function.
private func gridTokens(_ value: String) -> [GridToken]? {
    let source = CSSComponentScanner.strippingComments(value)
    var tokens: [GridToken] = []
    var index = source.startIndex
    while index < source.endIndex {
        let character = source[index]
        if isCSSWhitespace(character) {
            index = source.index(after: index)
        } else if character == "/" {
            tokens.append(.slash)
            index = source.index(after: index)
        } else if character == "\"" || character == "'" {
            guard let string = quotedString(in: source, from: index) else { return nil }
            tokens.append(.string(string.value))
            index = string.end
        } else if character == "[" {
            guard let end = source[index...].firstIndex(of: "]") else { return nil }
            let names = splitWhitespace(String(source[source.index(after: index)..<end]))
            guard names.allSatisfy(isGridLineName) else { return nil }
            tokens.append(.names(names))
            index = source.index(after: end)
        } else {
            let start = index
            var depth = 0
            while index < source.endIndex {
                let character = source[index]
                if depth == 0, isCSSWhitespace(character) || "/[\"'".contains(character) { break }
                index = source.index(after: index)
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                if depth < 0 { return nil }
                // A function or a percentage can touch the next component.
                if depth == 0, character == ")" || character == "%" { break }
            }
            guard depth == 0 else { return nil }
            let word = String(source[start..<index])
            tokens.append(.word(word.contains("[") ? word : word.asciiLowercased))
        }
    }
    return tokens
}

private func isGridLineName(_ name: String) -> Bool {
    guard let identifier = cssIdentifier(name)?.asciiLowercased else { return false }
    return identifier != "span" && identifier != "auto"
        && !CSSPropertyValue.cssWideKeywords.contains(identifier)
}

/// Grammar: `none | <rows> / <columns> | [ <line-names>? <string> <track-size>? <line-names>? ]+
/// [ / <explicit-track-list> ]?`. Returns rows, columns and areas.
private func gridTemplate(_ sides: [ArraySlice<GridToken>]) -> [String]? {
    let isNone = sides.count == 1 && Array(sides[0]) == [.word("none")]
    if isNone { return ["none", "none", "none"] }
    let hasAreas = sides[0].contains {
        if case .string = $0 { return true }
        return false
    }
    guard hasAreas else {
        guard sides.count == 2, let rows = gridExplicitTracks(sides[0], allowsSubgrid: true),
            let columns = gridExplicitTracks(sides[1], allowsSubgrid: true)
        else { return nil }
        return [rows, columns, "none"]
    }
    guard sides.count <= 2 else { return nil }
    var columns = "none"
    if sides.count == 2 {
        guard let list = gridTrackList(sides[1], allowsRepeat: false) else { return nil }
        columns = list
    }

    var areas: [[String]] = []
    var rows: [GridToken] = []
    var rest = sides[0]
    func takeNames() -> [String]? {
        guard case .names(let names)? = rest.first else { return nil }
        rest.removeFirst()
        return names
    }
    var names: [String] = []
    while !rest.isEmpty {
        names += takeNames() ?? []
        guard case .string(let string)? = rest.popFirst(), let cells = gridAreaCells(string) else {
            return nil
        }
        areas.append(cells)
        // The names after one row and before the next name the same line.
        if !names.isEmpty { rows.append(.names(names)) }
        names = []
        var size = "auto"
        if case .word(let word)? = rest.first {
            guard let valid = gridTrackSize(word) else { return nil }
            size = valid
            rest.removeFirst()
        }
        rows.append(.word(size))
        names = takeNames() ?? []
    }
    if !names.isEmpty { rows.append(.names(names)) }
    guard gridAreasAreRectangles(areas) else { return nil }
    return [
        rows.map(\.text).joined(separator: " "),
        columns,
        areas.map { serializedCSSString($0.joined(separator: " ")) }.joined(separator: " "),
    ]
}

/// CSS Grid 2 §7.3. The cells of one row: names, and `.` for each run of dots.
private func gridAreaCells(_ row: String) -> [String]? {
    var cells: [String] = []
    var index = row.startIndex
    while index < row.endIndex {
        let start = index
        let character = row[index]
        if isCSSWhitespace(character) {
            index = row.index(after: index)
        } else if character == "." {
            while index < row.endIndex, row[index] == "." { index = row.index(after: index) }
            cells.append(".")
        } else {
            while index < row.endIndex,
                row[index] == "-" || row[index] == "_" || row[index].isLetter || row[index].isNumber
                    || !row[index].isASCII
            {
                index = row.index(after: index)
            }
            guard index > start else { return nil }
            cells.append(String(row[start..<index]))
        }
    }
    return cells.isEmpty ? nil : cells
}

/// Every row has the same number of cells, and the cells of each name fill a rectangle.
private func gridAreasAreRectangles(_ areas: [[String]]) -> Bool {
    guard let width = areas.first?.count, areas.allSatisfy({ $0.count == width }) else { return false }
    var bounds: [String: (rows: ClosedRange<Int>, columns: ClosedRange<Int>, count: Int)] = [:]
    for (row, cells) in areas.enumerated() {
        for (column, name) in cells.enumerated() where name != "." {
            let previous = bounds[name] ?? (row...row, column...column, 0)
            bounds[name] = (
                previous.rows.lowerBound...row,
                min(previous.columns.lowerBound, column)...max(previous.columns.upperBound, column),
                previous.count + 1
            )
        }
    }
    return bounds.values.allSatisfy { $0.count == $0.rows.count * $0.columns.count }
}

private func gridExplicitTracks(_ tokens: ArraySlice<GridToken>, allowsSubgrid: Bool) -> String? {
    if Array(tokens) == [.word("none")] { return "none" }
    if allowsSubgrid, tokens.first == .word("subgrid") {
        return gridSubgrid(tokens.dropFirst())
    }
    return gridTrackList(tokens, allowsRepeat: true)
}

/// CSS Grid 2 §2.1: `subgrid [ <line-names> | <name-repeat> ]*` with at most one `auto-fill` repeat.
private func gridSubgrid(_ tokens: ArraySlice<GridToken>) -> String? {
    var parts = ["subgrid"]
    var autoFillRepeats = 0
    for token in tokens {
        switch token {
        case .names:
            parts.append(token.text)
        case .word(let word):
            guard let content = functionContent(word, name: "repeat"),
                let repeated = gridNameRepeat(content)
            else { return nil }
            if repeated.isAutomatic {
                autoFillRepeats += 1
                guard autoFillRepeats <= 1 else { return nil }
            }
            parts.append(repeated.text)
        case .string, .slash:
            return nil
        }
    }
    return parts.joined(separator: " ")
}

/// CSS Grid 2 §2.1: `<name-repeat> = repeat( [ <integer [1,∞]> | auto-fill ], <line-names>+ )`.
private func gridNameRepeat(_ content: String) -> (text: String, isAutomatic: Bool)? {
    let arguments = CSSComponentScanner.splitTopLevel(content, separator: ",", keepEmptyLast: true)
    guard arguments.count == 2,
        let count = normalizedRepeatCount(arguments[0], allowsAutoFit: false),
        let tokens = gridTokens(arguments[1]),
        !tokens.isEmpty,
        tokens.allSatisfy({
            if case .names = $0 { return true }
            return false
        })
    else { return nil }
    let list = tokens.map(\.text).joined(separator: " ")
    return ("repeat(\(count.text), \(list))", count.isAutomatic)
}

private func normalizedRepeatCount(_ raw: String, allowsAutoFit: Bool) -> (text: String, isAutomatic: Bool)? {
    let trimmed = raw.trimmingCSSWhitespace()
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.asciiLowercased
    if lower == "auto-fill" || (allowsAutoFit && lower == "auto-fit") {
        return (lower, true)
    }
    if CSSPropertyValue.isASCIIInteger(trimmed), let count = Int(trimmed), count >= 1 {
        return (String(count), false)
    }
    if trimmed.utf8.contains(0x28), let math = CSSPropertyValue.mathFunction(trimmed) {
        if let evaluated = CSSMathContext().evaluate(trimmed) {
            guard evaluated.value(as: nil) != nil else { return nil }
        } else {
            guard CSSMathReduction.containsTreeCountingFunction(trimmed) else { return nil }
        }
        return (math, false)
    }
    return nil
}

/// Grammar: `[ auto-flow && dense? ] <track-size>*`.
private func gridImplicitTracks(_ tokens: ArraySlice<GridToken>) -> (isDense: Bool, sizes: String)? {
    let keywords = tokens.prefix { $0 == .word("auto-flow") || $0 == .word("dense") }
    guard keywords.count <= 2, keywords.count(where: { $0 == .word("auto-flow") }) == 1 else { return nil }
    var sizes: [String] = []
    for token in tokens.dropFirst(keywords.count) {
        guard case .word(let word) = token, let size = gridTrackSize(word) else { return nil }
        sizes.append(size)
    }
    return (keywords.count == 2, sizes.isEmpty ? "auto" : sizes.joined(separator: " "))
}

/// CSS Grid 2 §7.2. A list of sizes with at most one set of names between them.
private func gridTrackList(_ tokens: ArraySlice<GridToken>, allowsRepeat: Bool) -> String? {
    var parts: [String] = []
    var hasSize = false
    var hasOnlyFixedSizes = true
    var automaticRepeats = 0
    var followsNames = false
    for token in tokens {
        switch token {
        case .names:
            guard !followsNames else { return nil }
            followsNames = true
            parts.append(token.text)
            continue
        case .word(let word):
            if allowsRepeat, let content = functionContent(word, name: "repeat") {
                guard let value = gridRepeat(content) else { return nil }
                if value.isAutomatic { automaticRepeats += 1 }
                hasOnlyFixedSizes = hasOnlyFixedSizes && value.isFixed
                parts.append(value.text)
            } else {
                guard let size = gridTrackSize(word) else { return nil }
                hasOnlyFixedSizes = hasOnlyFixedSizes && isFixedGridSize(size)
                parts.append(size)
            }
            hasSize = true
        case .string, .slash: return nil
        }
        followsNames = false
    }
    guard hasSize, automaticRepeats == 0 || (automaticRepeats == 1 && hasOnlyFixedSizes) else { return nil }
    return parts.joined(separator: " ")
}

private func gridRepeat(_ content: String) -> (text: String, isAutomatic: Bool, isFixed: Bool)? {
    let arguments = CSSComponentScanner.splitTopLevel(content, separator: ",", keepEmptyLast: true)
    guard arguments.count == 2,
        let count = normalizedRepeatCount(arguments[0], allowsAutoFit: true),
        let tokens = gridTokens(arguments[1]),
        let list = gridTrackList(tokens[...], allowsRepeat: false)
    else { return nil }
    let isFixed = tokens.allSatisfy {
        guard case .word(let word) = $0 else { return true }
        return isFixedGridSize(word)
    }
    return ("repeat(\(count.text), \(list))", count.isAutomatic, isFixed)
}

/// Returns the arguments of a function, or nil if the word is something else.
private func functionContent(_ word: String, name: String) -> String? {
    guard word.count > name.count + 1, word.last == ")",
        String(word.prefix(name.count + 1)).asciiLowercased == name + "("
    else { return nil }
    return String(word.dropFirst(name.count + 1).dropLast())
}

private func gridTrackSize(_ word: String) -> String? {
    let word = word.asciiLowercased
    if let content = functionContent(word, name: "minmax") {
        let parts = splitTopLevel(content, separator: ",").map { $0.trimmingCSSWhitespace() }
        guard parts.count == 2, isGridBreadth(parts[0], allowsFlex: false),
            isGridBreadth(parts[1], allowsFlex: true)
        else { return nil }
        return "minmax(\(parts[0]), \(parts[1]))"
    }
    if let content = functionContent(word, name: "fit-content") {
        let limit = content.trimmingCSSWhitespace()
        return isLengthOrPercentage(limit, allowNegative: false) ? "fit-content(\(limit))" : nil
    }
    return isGridBreadth(word, allowsFlex: true) ? word : nil
}

private func isGridBreadth(_ word: String, allowsFlex: Bool) -> Bool {
    if ["auto", "min-content", "max-content"].contains(word) { return true }
    if allowsFlex, let value = CSSPropertyValue.primitive(word), value.unit == "fr" {
        return value.number.isFinite && value.number >= 0
    }
    return isLengthOrPercentage(word, allowNegative: false)
}

/// CSS Grid 2 §7.2.3.2. Automatic repetition needs a length on at least one side of each track.
private func isFixedGridSize(_ word: String) -> Bool {
    if let content = functionContent(word, name: "minmax") {
        return splitTopLevel(content, separator: ",").contains {
            isLengthOrPercentage($0.trimmingCSSWhitespace(), allowNegative: false)
        }
    }
    return isLengthOrPercentage(word, allowNegative: false)
}
