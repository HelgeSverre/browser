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
    private static func parseFamilyEntries(_ input: String) -> [(serialized: String, name: String)]? {
        let trimmed = CSSComponentScanner.strippingComments(CSSInput.preprocess(input))
            .trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let items = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var normalized: [(serialized: String, name: String)] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let entry = item.trimmingCSSWhitespace()
            guard !entry.isEmpty else { return nil }
            if entry.first == "\"" || entry.first == "'" {
                guard let string = quotedString(in: entry, from: entry.startIndex),
                    string.end == entry.endIndex
                else { return nil }
                normalized.append((serializedCSSString(string.value), string.value))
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
                    normalized.append((ident, ident))
                } else {
                    let joined = identifiers.joined(separator: " ")
                    normalized.append((serializedCSSString(joined), joined))
                }
            }
        }
        return normalized
    }

    package var familyNames: [String] {
        Self.parseFamilyEntries(fontFamily)?.map(\.name) ?? []
    }

    /// Parses and canonically serializes `<family-name>#`, rejecting generic family keywords.
    package static func parseFamilyList(_ input: String) -> String? {
        parseFamilyEntries(input)?.map(\.serialized).joined(separator: ", ")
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

/// A parsed `@font-feature-values` rule paired with its enclosing `@media` condition.
package struct FontFeatureValuesRule: Sendable {
    package var value: CSSFontFeatureValuesRuleValue
    package var media: MediaQuery?

    package init(value: CSSFontFeatureValuesRuleValue, media: MediaQuery? = nil) {
        self.value = value
        self.media = media
    }
}

/// CSS Fonts 4 §6.10. One component value of `font-variant-alternates`.
package enum CSSFontVariantAlternate: Hashable, Sendable {
    case stylistic(String)
    case historicalForms
    case styleset([String])
    case characterVariant([String])
    case swash(String)
    case ornaments(String)
    case annotation(String)

    var slotIndex: Int {
        switch self {
        case .stylistic: 0
        case .historicalForms: 1
        case .styleset: 2
        case .characterVariant: 3
        case .swash: 4
        case .ornaments: 5
        case .annotation: 6
        }
    }

    package var cssText: String {
        switch self {
        case .stylistic(let name): "stylistic(\(name))"
        case .historicalForms: "historical-forms"
        case .styleset(let names): "styleset(\(names.joined(separator: ", ")))"
        case .characterVariant(let names): "character-variant(\(names.joined(separator: ", ")))"
        case .swash(let name): "swash(\(name))"
        case .ornaments(let name): "ornaments(\(name))"
        case .annotation(let name): "annotation(\(name))"
        }
    }

    private static func validFeatureValueName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCSSWhitespace()
        guard !trimmed.isEmpty, let ident = cssIdentifier(trimmed) else { return nil }
        let lower = ident.asciiLowercased
        guard lower != "default", !CSSPropertyValue.cssWideKeywords.contains(lower) else { return nil }
        return ident
    }

    static func parseSingle(_ token: String) -> CSSFontVariantAlternate? {
        if token.asciiLowercased == "historical-forms" { return .historicalForms }
        guard let open = token.firstIndex(of: "("), token.hasSuffix(")") else { return nil }
        let function = String(token[..<open]).asciiLowercased
        let close = token.index(before: token.endIndex)
        let inner = String(token[token.index(after: open)..<close])
        switch function {
        case "stylistic", "swash", "ornaments", "annotation":
            guard let name = validFeatureValueName(inner) else { return nil }
            switch function {
            case "stylistic": return .stylistic(name)
            case "swash": return .swash(name)
            case "ornaments": return .ornaments(name)
            default: return .annotation(name)
            }
        case "styleset", "character-variant":
            let parts = CSSComponentScanner.splitTopLevel(inner, separator: ",", keepEmptyLast: true)
            guard !parts.isEmpty else { return nil }
            var names: [String] = []
            names.reserveCapacity(parts.count)
            for part in parts {
                guard let name = validFeatureValueName(part) else { return nil }
                names.append(name)
            }
            return function == "styleset" ? .styleset(names) : .characterVariant(names)
        default:
            return nil
        }
    }

    /// Parses `font-variant-alternates` longhand text into canonical-order entries.
    /// Returns `[]` for `normal`, or `nil` for invalid syntax or duplicate components.
    package static func parseList(_ text: String) -> [CSSFontVariantAlternate]? {
        let tokens = splitWhitespace(text)
        guard !tokens.isEmpty else { return nil }
        if tokens.count == 1, tokens[0].asciiLowercased == "normal" { return [] }
        var seen = Set<Int>()
        var result: [CSSFontVariantAlternate] = []
        result.reserveCapacity(tokens.count)
        for token in tokens {
            guard let item = parseSingle(token), seen.insert(item.slotIndex).inserted else { return nil }
            result.append(item)
        }
        return result.sorted { $0.slotIndex < $1.slotIndex }
    }

    package static func serialize(_ list: [CSSFontVariantAlternate]) -> String {
        list.isEmpty ? "normal" : list.map(\.cssText).joined(separator: " ")
    }
}

/// Aggregated active `@font-feature-values` definitions indexed by lowercased font family.
package struct CSSFontFeatureValues: Hashable, Sendable {
    package static let empty = CSSFontFeatureValues()

    private var families: [String: [CSSFontFeatureValueBlock: [String: [UInt32]]]]

    package init(families: [String: [CSSFontFeatureValueBlock: [String: [UInt32]]]] = [:]) {
        self.families = families
    }

    package var isEmpty: Bool { families.isEmpty }

    package static func active(
        _ rules: [FontFeatureValuesRule],
        at width: Double,
        height: Double? = nil
    ) -> CSSFontFeatureValues {
        var families: [String: [CSSFontFeatureValueBlock: [String: [UInt32]]]] = [:]
        for rule in rules {
            guard rule.media?.matches(width, height: height) ?? true else { continue }
            for rawFamily in rule.value.familyNames {
                let key = rawFamily.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var blocks = families[key] ?? [:]
                for block in CSSFontFeatureValueBlock.allCases where block != .historicalForms {
                    let entries = rule.value.entries(in: block)
                    guard !entries.isEmpty else { continue }
                    var map = blocks[block] ?? [:]
                    for entry in entries {
                        map[entry.name] = entry.values
                    }
                    blocks[block] = map
                }
                if !blocks.isEmpty { families[key] = blocks }
            }
        }
        return CSSFontFeatureValues(families: families)
    }

    /// Resolves functional `font-variant-alternates` entries against this table for `family`.
    /// `historical-forms` is independent of `@font-feature-values` and handled separately as `hist`.
    package func settings(for alternates: [CSSFontVariantAlternate], family: String) -> [CSSFontSetting] {
        guard !alternates.isEmpty,
            let blocks = families[family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
        else { return [] }
        var result: [CSSFontSetting] = []
        for alternate in alternates {
            switch alternate {
            case .historicalForms:
                continue
            case .stylistic(let name):
                guard let value = blocks[.stylistic]?[name]?.first else { continue }
                result.append(CSSFontSetting(tag: "salt", value: Double(value)))
            case .styleset(let names):
                guard let map = blocks[.styleset] else { continue }
                for name in names {
                    guard let values = map[name] else { continue }
                    for value in values where (1...20).contains(value) {
                        result.append(CSSFontSetting(tag: Self.indexedTag("ss", value), value: 1))
                    }
                }
            case .characterVariant(let names):
                guard let map = blocks[.characterVariant] else { continue }
                for name in names {
                    guard let values = map[name], let index = values.first, (1...99).contains(index) else {
                        continue
                    }
                    let settingValue = values.count >= 2 ? Double(values[1]) : 1
                    result.append(CSSFontSetting(tag: Self.indexedTag("cv", index), value: settingValue))
                }
            case .swash(let name):
                guard let value = blocks[.swash]?[name]?.first else { continue }
                result.append(CSSFontSetting(tag: "swsh", value: Double(value)))
                result.append(CSSFontSetting(tag: "cswh", value: Double(value)))
            case .ornaments(let name):
                guard let value = blocks[.ornaments]?[name]?.first else { continue }
                result.append(CSSFontSetting(tag: "ornm", value: Double(value)))
            case .annotation(let name):
                guard let value = blocks[.annotation]?[name]?.first else { continue }
                result.append(CSSFontSetting(tag: "nalt", value: Double(value)))
            }
        }
        return result
    }

    private static func indexedTag(_ prefix: String, _ index: UInt32) -> String {
        index < 10 ? "\(prefix)0\(index)" : "\(prefix)\(index)"
    }
}
