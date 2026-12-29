import Foundation

func renderScalarRanges(_ ranges: [ClosedRange<UInt32>]) -> String {
    stride(from: 0, to: ranges.count, by: 4).map { start in
        let values = ranges[start...].prefix(4).flatMap { [$0.lowerBound, $0.upperBound] }
        return "        "
            + values.map { "0x" + String($0, radix: 16, uppercase: true) }
            .joined(separator: ", ") + ","
    }.joined(separator: "\n")
}

struct UnicodeProperties {
    typealias Ranges = [String: [ClosedRange<UInt32>]]
    let directory: URL

    private func records(in name: String, read: ([String]) throws -> Void) throws {
        let file = "\(name)-17.0.0.txt"
        let source = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
        let validHeader =
            name.hasPrefix("emoji-")
            ? source.hasPrefix("# \(name).txt\n") && source.contains("\n# Version: 17.0\n")
            : source.hasPrefix("# \(file)\n")
        guard validHeader else { throw SpecGenError.invalidUnicodeData(file) }
        for line in source.split(whereSeparator: \.isNewline) {
            let data = line.prefix { $0 != "#" }
            guard !data.isEmpty else { continue }
            let fields = data.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2 else { throw SpecGenError.invalidUnicodeData(file) }
            try read(fields)
        }
    }

    func ranges(
        in name: String,
        including selected: Set<String>? = nil,
        sequence: ((String, [UInt32]) -> Void)? = nil
    ) throws -> Ranges {
        var properties: Ranges = [:]
        try records(in: name) { fields in
            let property = fields[1]
            if let selected, !selected.contains(property) { return }
            if let sequence, fields[0].contains(" ") {
                let values = try fields[0].split(separator: " ").map { text -> UInt32 in
                    guard let value = UInt32(text, radix: 16), Unicode.Scalar(value) != nil else {
                        throw SpecGenError.invalidUnicodeRange(fields[0])
                    }
                    return value
                }
                sequence(property, values)
                return
            }
            let bounds = fields[0].components(separatedBy: "..")
            guard bounds.count <= 2, let first = UInt32(bounds[0], radix: 16),
                let last = UInt32(bounds[bounds.count - 1], radix: 16), first <= last, last <= 0x10FFFF
            else { throw SpecGenError.invalidUnicodeRange(fields[0]) }

            // UCD lines separate categories even when adjacent scalars share this property.
            var range = first...last
            if let previous = properties[property]?.last {
                guard previous.upperBound < first else {
                    throw SpecGenError.overlappingUnicodeRanges(property)
                }
                if previous.upperBound + 1 == first {
                    range = previous.lowerBound...last
                    properties[property]?.removeLast()
                }
            }
            properties[property, default: []].append(range)
        }
        return properties
    }

    private func coalesce(_ ranges: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<UInt32>] = []
        for range in sorted {
            if let last = merged.last, last.upperBound < .max, range.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func bidiMirroredRanges() throws -> [ClosedRange<UInt32>] {
        let file = "UnicodeData-17.0.0.txt"
        let source = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
        var values: [ClosedRange<UInt32>] = []
        for line in source.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count >= 10, fields[9] == "Y",
                let scalar = UInt32(fields[0], radix: 16), scalar <= 0x10FFFF
            else { continue }
            values.append(scalar...scalar)
        }
        return coalesce(values)
    }

    func renderRegExpData() throws -> String {
        var singles = try ranges(in: "emoji-data")
        let derivedCoreNames: Set<String> = [
            "Alphabetic", "Case_Ignorable", "Cased",
            "Changes_When_Casefolded", "Changes_When_Casemapped",
            "Changes_When_Lowercased", "Changes_When_Titlecased", "Changes_When_Uppercased",
            "Default_Ignorable_Code_Point", "Grapheme_Base", "Grapheme_Extend",
            "ID_Continue", "ID_Start", "Lowercase", "Math", "Uppercase",
            "XID_Continue", "XID_Start",
        ]
        let propListNames: Set<String> = [
            "ASCII_Hex_Digit", "Bidi_Control", "Dash", "Deprecated", "Diacritic",
            "Extender", "Hex_Digit", "IDS_Binary_Operator", "IDS_Trinary_Operator",
            "Ideographic", "Join_Control", "Logical_Order_Exception",
            "Noncharacter_Code_Point", "Pattern_Syntax", "Pattern_White_Space",
            "Quotation_Mark", "Radical", "Regional_Indicator", "Sentence_Terminal",
            "Soft_Dotted", "Terminal_Punctuation", "Unified_Ideograph",
            "Variation_Selector", "White_Space",
        ]
        let derivedCore = try ranges(in: "DerivedCoreProperties", including: derivedCoreNames)
        let normProps = try ranges(
            in: "DerivedNormalizationProps",
            including: ["Changes_When_NFKC_Casefolded"]
        )
        let propList = try ranges(in: "PropList", including: propListNames)
        for source in [derivedCore, normProps, propList] {
            singles.merge(source) { coalesce($0 + $1) }
        }
        singles["Bidi_Mirrored"] = try bidiMirroredRanges()
        let categories = try ranges(in: "DerivedGeneralCategory")
        var sequences: [String: [String]] = [:]
        for name in ["emoji-sequences", "emoji-zwj-sequences"] {
            let ranges = try ranges(in: name) { property, values in
                let escaped = values.map { "\\u{\(String($0, radix: 16, uppercase: true))}" }.joined()
                sequences[property, default: []].append(escaped)
            }
            singles.merge(ranges) { coalesce($0 + $1) }
        }
        let tables = singles.sorted(by: { $0.key < $1.key }).map { name, ranges in
            "    static let \(name): [UInt32] = [\n\(renderScalarRanges(coalesce(ranges)))\n    ]"
        }
        let categoryTables = categories.sorted(by: { $0.key < $1.key }).map { name, ranges in
            "        \"\(name)\": [\n\(renderScalarRanges(coalesce(ranges)))\n        ],"
        }
        let strings = sequences.sorted(by: { $0.key < $1.key }).map { name, rows in
            let body = rows.map { "            \($0)" }.joined(separator: "\n")
            return "        \"\(name)\": \"\"\"\n\(body)\n            \"\"\","
        }
        return """
            // Generated by SpecGen from Unicode 17.0.0 character and emoji properties. Do not edit.

            enum UnicodeRegExpData {
            \(tables.joined(separator: "\n"))

                static let generalCategories: [String: [UInt32]] = [
            \(categoryTables.joined(separator: "\n"))
                ]

                // One sequence per line. Single code points are stored in the ranges above.
                static let sequences: [String: String] = [
            \(strings.joined(separator: "\n"))
                ]
            }
            """
    }

    func renderScripts() throws -> String {
        var aliases: [String: Int] = [:]
        var rows: [String] = []
        try records(in: "PropertyValueAliases") { fields in
            guard fields[0] == "sc" else { return }
            let id = rows.count
            // Some short and long names are identical. Others have additional aliases.
            let names = Set(fields.dropFirst()).sorted()
            for name in names {
                guard aliases.updateValue(id, forKey: name) == nil else {
                    throw SpecGenError.invalidUnicodeData(name)
                }
            }
            rows.append("        " + names.map { "\"\($0)\": \(id)," }.joined(separator: " "))
        }
        func script(_ name: String) throws -> Int {
            guard let id = aliases[name] else { throw SpecGenError.invalidUnicodeData(name) }
            return id
        }

        var groups: [String] = []
        let scripts = try table("Scripts", value: script)
        let extensions = try table("ScriptExtensions") { names in
            let ids = try names.split(separator: " ").map { String(try script(String($0))) }
            if ids.count <= 16 {
                groups.append("        [\(ids.joined(separator: ", "))],")
            } else {
                let lines = stride(from: 0, to: ids.count, by: 16).map { start in
                    "            " + ids[start...].prefix(16).joined(separator: ", ") + ","
                }
                groups.append("        [\n\(lines.joined(separator: "\n"))\n        ],")
            }
            return groups.count - 1
        }
        return """
            // Generated by SpecGen from Unicode 17.0.0 script properties and aliases. Do not edit.

            enum UnicodeScriptData {
                static let aliases: [String: UInt32] = [
            \(rows.joined(separator: "\n"))
                ]
                static let unknown: UInt32 = \(try script("Unknown"))

                // Inclusive start, inclusive end, script ID or index into the extension sets.
                static let scripts: [UInt32] = [
            \(scripts)
                ]
                static let extensions: [UInt32] = [
            \(extensions)
                ]
                static let sets: [[UInt32]] = [
            \(groups.joined(separator: "\n"))
                ]
            }
            """
    }

    private func table(_ name: String, value: (String) throws -> Int) throws -> String {
        let properties = try ranges(in: name)
        var entries: [(range: ClosedRange<UInt32>, id: Int)] = []
        for (key, ranges) in properties.sorted(by: { $0.key < $1.key }) {
            let id = try value(key)
            for range in ranges { entries.append((range, id)) }
        }
        entries.sort { $0.range.lowerBound < $1.range.lowerBound }
        for (previous, next) in zip(entries, entries.dropFirst()) {
            guard previous.range.upperBound < next.range.lowerBound else {
                throw SpecGenError.overlappingUnicodeRanges(name)
            }
        }
        return stride(from: 0, to: entries.count, by: 3).map { start in
            let values = entries[start...].prefix(3).map { range, id in
                let first = String(range.lowerBound, radix: 16, uppercase: true)
                let last = String(range.upperBound, radix: 16, uppercase: true)
                return "0x\(first), 0x\(last), \(id),"
            }
            return "        " + values.joined(separator: " ")
        }.joined(separator: "\n")
    }
}
