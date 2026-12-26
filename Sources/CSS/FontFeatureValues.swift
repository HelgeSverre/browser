import Foundation

/// CSS Fonts 4 §6.9 feature value block types allowed inside `@font-feature-values`.
package enum CSSFontFeatureValueBlock: String, CaseIterable, Sendable {
    case stylistic = "stylistic"
    case historicalForms = "historical-forms"
    case styleset = "styleset"
    case characterVariant = "character-variant"
    case swash = "swash"
    case ornaments = "ornaments"
    case annotation = "annotation"

    package var atKeyword: String { "@\(rawValue)" }

    package var propertyName: String {
        switch self {
        case .stylistic: "stylistic"
        case .historicalForms: "historicalForms"
        case .styleset: "styleset"
        case .characterVariant: "characterVariant"
        case .swash: "swash"
        case .ornaments: "ornaments"
        case .annotation: "annotation"
        }
    }

    /// Maximum number of integers accepted per declaration, or `nil` when unbounded.
    package var maxValueCount: Int? {
        switch self {
        case .stylistic, .historicalForms, .swash, .ornaments, .annotation: 1
        case .characterVariant: 2
        case .styleset: nil
        }
    }

    package func acceptsValueCount(_ count: Int) -> Bool {
        guard count >= 1 else { return false }
        if let maxValueCount { return count <= maxValueCount }
        return true
    }

    package init?(atRulePrelude prelude: String) {
        let trimmed = prelude.trimmingCSSWhitespace().asciiLowercased
        guard trimmed.hasPrefix("@") else { return nil }
        self.init(rawValue: String(trimmed.dropFirst()))
    }
}

/// CSS Fonts 4 §6.9 `@font-feature-values` rule payload.
package struct CSSFontFeatureValuesRuleValue: Sendable, Equatable {
    package struct Entry: Sendable, Equatable {
        package let name: String
        package var values: [UInt32]

        package init(name: String, values: [UInt32]) {
            self.name = name
            self.values = values
        }
    }

    package var fontFamily: String
    private var blocks: [CSSFontFeatureValueBlock: [Entry]] = [:]

    package init(fontFamily: String, blocks: [CSSFontFeatureValueBlock: [Entry]] = [:]) {
        self.fontFamily = fontFamily
        self.blocks = blocks
    }

    package func entries(in block: CSSFontFeatureValueBlock) -> [Entry] {
        blocks[block] ?? []
    }

    package func values(for name: String, in block: CSSFontFeatureValueBlock) -> [UInt32]? {
        blocks[block]?.first(where: { $0.name == name })?.values
    }

    package func contains(_ name: String, in block: CSSFontFeatureValueBlock) -> Bool {
        blocks[block]?.contains(where: { $0.name == name }) ?? false
    }

    package mutating func set(_ name: String, values: [UInt32], in block: CSSFontFeatureValueBlock) {
        var list = blocks[block] ?? []
        if let index = list.firstIndex(where: { $0.name == name }) {
            list[index].values = values
        } else {
            list.append(Entry(name: name, values: values))
        }
        blocks[block] = list
    }

    @discardableResult
    package mutating func delete(_ name: String, from block: CSSFontFeatureValueBlock) -> Bool {
        guard var list = blocks[block], let index = list.firstIndex(where: { $0.name == name }) else {
            return false
        }
        list.remove(at: index)
        blocks[block] = list.isEmpty ? nil : list
        return true
    }

    @discardableResult
    package mutating func clear(_ block: CSSFontFeatureValueBlock) -> Bool {
        blocks.removeValue(forKey: block) != nil
    }

    package var cssText: String {
        var lines: [String] = []
        for block in CSSFontFeatureValueBlock.allCases {
            guard let list = blocks[block], !list.isEmpty else { continue }
            let declarations = list.map { entry in
                let numbers = entry.values.map(String.init).joined(separator: " ")
                return "\(entry.name): \(numbers);"
            }.joined(separator: " ")
            lines.append("\(block.atKeyword) { \(declarations) }")
        }
        guard !lines.isEmpty else {
            return "@font-feature-values \(fontFamily) { }"
        }
        return "@font-feature-values \(fontFamily) {\n  \(lines.joined(separator: "\n  "))\n}"
    }

    private static let genericFamilies: Set<String> = [
        "serif", "sans-serif", "cursive", "fantasy", "monospace", "system-ui",
        "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji", "math", "fangsong",
    ]

    /// Parses and canonically serializes `<family-name>#`, rejecting generic family keywords.
    package static func parseFamilyList(_ input: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(CSSInput.preprocess(input))
            .trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let items = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var normalized: [String] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let entry = item.trimmingCSSWhitespace()
            guard !entry.isEmpty else { return nil }
            if entry.first == "\"" || entry.first == "'" {
                guard let string = quotedString(in: entry, from: entry.startIndex),
                    string.end == entry.endIndex
                else { return nil }
                normalized.append(serializedCSSString(string.value))
            } else {
                let tokens = CSSComponentScanner.splitWhitespace(entry)
                guard !tokens.isEmpty else { return nil }
                var identifiers: [String] = []
                identifiers.reserveCapacity(tokens.count)
                for token in tokens {
                    guard let ident = cssIdentifier(token) else { return nil }
                    identifiers.append(ident)
                }
                if identifiers.count == 1 {
                    let ident = identifiers[0]
                    let lower = ident.asciiLowercased
                    guard lower != "default",
                        !CSSPropertyValue.cssWideKeywords.contains(lower),
                        !genericFamilies.contains(lower)
                    else { return nil }
                    normalized.append(ident)
                } else {
                    normalized.append(serializedCSSString(identifiers.joined(separator: " ")))
                }
            }
        }
        return normalized.joined(separator: ", ")
    }

    static func parse(prelude: String, body: String) -> CSSFontFeatureValuesRuleValue? {
        let keyword = "@font-feature-values"
        guard prelude.count > keyword.count,
            String(prelude.prefix(keyword.count)).asciiLowercased == keyword
        else { return nil }
        let afterKeyword = prelude[prelude.index(prelude.startIndex, offsetBy: keyword.count)...]
        guard let first = afterKeyword.first,
            isCSSWhitespace(first) || first == "\"" || first == "'"
        else { return nil }
        guard let fontFamily = parseFamilyList(String(afterKeyword)) else { return nil }
        var value = CSSFontFeatureValuesRuleValue(fontFamily: fontFamily)
        for case .rule(let blockPrelude, let blockBody) in CSSComponentScanner.styleBlock(body) {
            guard let block = CSSFontFeatureValueBlock(atRulePrelude: blockPrelude) else { continue }
            for slice in CSSComponentScanner.declarationItems(in: blockBody) {
                guard let colon = CSSComponentScanner.firstTopLevelColon(in: slice) else { continue }
                let rawName = CSSComponentScanner.strippingComments(slice[..<colon])
                    .trimmingASCIIWhitespaceSlice()
                guard let name = cssIdentifier(String(rawName)) else { continue }
                let lower = name.asciiLowercased
                guard lower != "default", !CSSPropertyValue.cssWideKeywords.contains(lower) else {
                    continue
                }
                let rawValue = CSSComponentScanner.strippingComments(slice[slice.index(after: colon)...])
                    .trimmingASCIIWhitespaceSlice()
                let tokens = CSSComponentScanner.splitWhitespace(String(rawValue))
                guard block.acceptsValueCount(tokens.count) else { continue }
                var numbers: [UInt32] = []
                numbers.reserveCapacity(tokens.count)
                var valid = true
                for token in tokens {
                    guard let number = parseNonNegativeInteger(token) else {
                        valid = false
                        break
                    }
                    numbers.append(number)
                }
                guard valid else { continue }
                value.set(name, values: numbers, in: block)
            }
        }
        return value
    }

    private static func parseNonNegativeInteger(_ token: String) -> UInt32? {
        var bytes = token.utf8[...]
        if bytes.first == 0x2B { bytes = bytes.dropFirst() }
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return UInt32(String(decoding: bytes, as: UTF8.self))
    }
}
