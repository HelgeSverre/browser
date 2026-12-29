import Darwin

/// A Unicode property resolved once when the regular expression is compiled.
/// All General_Category, binary, Script, Script_Extensions, and sequence tables come from
/// SpecGen-generated Unicode 17.0.0 data (zero dependency on host OS Unicode tables).
struct JSRegExpProperty: Sendable {
    private let test: @Sendable (UInt32) -> Bool
    let asciiLow: UInt64
    let asciiHigh: UInt64
    let latin1Low: UInt64
    let latin1High: UInt64

    private init(test: @escaping @Sendable (UInt32) -> Bool) {
        self.test = test
        var aLow: UInt64 = 0
        var aHigh: UInt64 = 0
        var lLow: UInt64 = 0
        var lHigh: UInt64 = 0
        for value in 0..<UInt32(64) {
            if test(value) { aLow |= 1 << UInt64(value) }
            if test(value + 64) { aHigh |= 1 << UInt64(value) }
            if test(value + 128) { lLow |= 1 << UInt64(value) }
            if test(value + 192) { lHigh |= 1 << UInt64(value) }
        }
        self.asciiLow = aLow
        self.asciiHigh = aHigh
        self.latin1Low = lLow
        self.latin1High = lHigh
    }

    @inline(__always)
    func containsASCII(_ value: UInt32) -> Bool {
        (value < 64 ? asciiLow : asciiHigh) &>> UInt64(value) & 1 != 0
    }

    @inline(__always)
    func containsLatin1(_ value: UInt32) -> Bool {
        (value < 192 ? latin1Low : latin1High) &>> UInt64(value &- 128) & 1 != 0
    }

    func contains(_ value: UInt32) -> Bool {
        if value < 128 { return containsASCII(value) }
        if value < 256 { return containsLatin1(value) }
        guard value <= 0x10FFFF else { return false }
        return test(value)
    }

    nonisolated(unsafe) private static var cache: [String: JSRegExpProperty] = [:]
    nonisolated(unsafe) private static var cacheLock = os_unfair_lock()

    private static let categories: [String: [String]] = {
        let single: [(String, String, String)] = [
            ("Lu", "Uppercase_Letter", "Lu"), ("Ll", "Lowercase_Letter", "Ll"),
            ("Lt", "Titlecase_Letter", "Lt"), ("Lm", "Modifier_Letter", "Lm"),
            ("Lo", "Other_Letter", "Lo"), ("Mn", "Nonspacing_Mark", "Mn"),
            ("Mc", "Spacing_Mark", "Mc"), ("Me", "Enclosing_Mark", "Me"),
            ("Nd", "Decimal_Number", "Nd"), ("Nl", "Letter_Number", "Nl"),
            ("No", "Other_Number", "No"), ("Pc", "Connector_Punctuation", "Pc"),
            ("Pd", "Dash_Punctuation", "Pd"), ("Ps", "Open_Punctuation", "Ps"),
            ("Pe", "Close_Punctuation", "Pe"), ("Pi", "Initial_Punctuation", "Pi"),
            ("Pf", "Final_Punctuation", "Pf"), ("Po", "Other_Punctuation", "Po"),
            ("Sm", "Math_Symbol", "Sm"), ("Sc", "Currency_Symbol", "Sc"),
            ("Sk", "Modifier_Symbol", "Sk"), ("So", "Other_Symbol", "So"),
            ("Zs", "Space_Separator", "Zs"), ("Zl", "Line_Separator", "Zl"),
            ("Zp", "Paragraph_Separator", "Zp"), ("Cc", "Control", "Cc"),
            ("Cf", "Format", "Cf"), ("Cs", "Surrogate", "Cs"), ("Co", "Private_Use", "Co"),
            ("Cn", "Unassigned", "Cn"),
        ]
        var table: [String: [String]] = [:]
        for (short, long, key) in single {
            table[short] = [key]
            table[long] = [key]
        }
        table["digit"] = ["Nd"]
        table["cntrl"] = ["Cc"]
        let groups: [(String, String, String)] = [
            ("L", "Letter", "L"), ("M", "Mark", "M"), ("N", "Number", "N"), ("P", "Punctuation", "P"),
            ("S", "Symbol", "S"), ("Z", "Separator", "Z"), ("C", "Other", "C"),
        ]
        for (short, long, prefix) in groups {
            let members = single.filter { $0.0.hasPrefix(prefix) }.map(\.2)
            table[short] = members
            table[long] = members
        }
        table["punct"] = table["P"]
        table["Combining_Mark"] = table["M"]
        let cased = ["Lu", "Ll", "Lt"]
        table["LC"] = cased
        table["Cased_Letter"] = cased
        return table
    }()

    private static let categorySets: [String: [ClosedRange<UInt32>]] = {
        var result: [String: [ClosedRange<UInt32>]] = [:]
        for (alias, members) in categories {
            var combined: [ClosedRange<UInt32>] = []
            for key in members {
                guard let pairs = UnicodeRegExpData.generalCategories[key] else { continue }
                for index in stride(from: 0, to: pairs.count, by: 2) {
                    combined.append(pairs[index]...pairs[index + 1])
                }
            }
            combined.sort { $0.lowerBound < $1.lowerBound }
            var merged: [ClosedRange<UInt32>] = []
            for range in combined {
                if let last = merged.last, last.upperBound < .max, range.lowerBound <= last.upperBound + 1 {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
            }
            result[alias] = merged
        }
        return result
    }()

    private static let unassignedPairs: [UInt32] = UnicodeRegExpData.generalCategories["Cn"] ?? []

    private static let binary: [String: @Sendable (UInt32) -> Bool] = {
        var table: [String: @Sendable (UInt32) -> Bool] = [:]
        func add(_ names: [String], _ test: @escaping @Sendable (UInt32) -> Bool) {
            for name in names { table[name] = test }
        }
        func add(_ names: [String], _ pairs: [UInt32]) {
            add(names) { containsScalar($0, in: pairs) }
        }
        add(["ASCII"]) { $0 < 128 }
        add(["Any"]) { _ in true }
        add(["Assigned"]) { !containsScalar($0, in: unassignedPairs) }
        add(["ASCII_Hex_Digit", "AHex"], UnicodeRegExpData.ASCII_Hex_Digit)
        add(["Alphabetic", "Alpha"], UnicodeRegExpData.Alphabetic)
        add(["Bidi_Control", "Bidi_C"], UnicodeRegExpData.Bidi_Control)
        add(["Bidi_Mirrored", "Bidi_M"], UnicodeRegExpData.Bidi_Mirrored)
        add(["Case_Ignorable", "CI"], UnicodeRegExpData.Case_Ignorable)
        add(["Cased"], UnicodeRegExpData.Cased)
        add(["Changes_When_Casefolded", "CWCF"], UnicodeRegExpData.Changes_When_Casefolded)
        add(["Changes_When_Casemapped", "CWCM"], UnicodeRegExpData.Changes_When_Casemapped)
        add(["Changes_When_Lowercased", "CWL"], UnicodeRegExpData.Changes_When_Lowercased)
        add(["Changes_When_NFKC_Casefolded", "CWKCF"], UnicodeRegExpData.Changes_When_NFKC_Casefolded)
        add(["Changes_When_Titlecased", "CWT"], UnicodeRegExpData.Changes_When_Titlecased)
        add(["Changes_When_Uppercased", "CWU"], UnicodeRegExpData.Changes_When_Uppercased)
        add(["Dash"], UnicodeRegExpData.Dash)
        add(["Default_Ignorable_Code_Point", "DI"], UnicodeRegExpData.Default_Ignorable_Code_Point)
        add(["Deprecated", "Dep"], UnicodeRegExpData.Deprecated)
        add(["Diacritic", "Dia"], UnicodeRegExpData.Diacritic)
        add(["Emoji"], UnicodeRegExpData.Emoji)
        add(["Emoji_Component", "EComp"], UnicodeRegExpData.Emoji_Component)
        add(["Emoji_Modifier", "EMod"], UnicodeRegExpData.Emoji_Modifier)
        add(["Emoji_Modifier_Base", "EBase"], UnicodeRegExpData.Emoji_Modifier_Base)
        add(["Emoji_Presentation", "EPres"], UnicodeRegExpData.Emoji_Presentation)
        add(["Extended_Pictographic", "ExtPict"], UnicodeRegExpData.Extended_Pictographic)
        add(["Extender", "Ext"], UnicodeRegExpData.Extender)
        add(["Grapheme_Base", "Gr_Base"], UnicodeRegExpData.Grapheme_Base)
        add(["Grapheme_Extend", "Gr_Ext"], UnicodeRegExpData.Grapheme_Extend)
        add(["Hex_Digit", "Hex"], UnicodeRegExpData.Hex_Digit)
        add(["IDS_Binary_Operator", "IDSB"], UnicodeRegExpData.IDS_Binary_Operator)
        add(["IDS_Trinary_Operator", "IDST"], UnicodeRegExpData.IDS_Trinary_Operator)
        add(["ID_Continue", "IDC"], UnicodeRegExpData.ID_Continue)
        add(["ID_Start", "IDS"], UnicodeRegExpData.ID_Start)
        add(["Ideographic", "Ideo"], UnicodeRegExpData.Ideographic)
        add(["Join_Control", "Join_C"], UnicodeRegExpData.Join_Control)
        add(["Logical_Order_Exception", "LOE"], UnicodeRegExpData.Logical_Order_Exception)
        add(["Lowercase", "Lower"], UnicodeRegExpData.Lowercase)
        add(["Math"], UnicodeRegExpData.Math)
        add(["Noncharacter_Code_Point", "NChar"], UnicodeRegExpData.Noncharacter_Code_Point)
        add(["Pattern_Syntax", "Pat_Syn"], UnicodeRegExpData.Pattern_Syntax)
        add(["Pattern_White_Space", "Pat_WS"], UnicodeRegExpData.Pattern_White_Space)
        add(["Quotation_Mark", "QMark"], UnicodeRegExpData.Quotation_Mark)
        add(["Radical"], UnicodeRegExpData.Radical)
        add(["Regional_Indicator", "RI"], UnicodeRegExpData.Regional_Indicator)
        add(["Sentence_Terminal", "STerm"], UnicodeRegExpData.Sentence_Terminal)
        add(["Soft_Dotted", "SD"], UnicodeRegExpData.Soft_Dotted)
        add(["Terminal_Punctuation", "Term"], UnicodeRegExpData.Terminal_Punctuation)
        add(["Unified_Ideograph", "UIdeo"], UnicodeRegExpData.Unified_Ideograph)
        add(["Uppercase", "Upper"], UnicodeRegExpData.Uppercase)
        add(["Variation_Selector", "VS"], UnicodeRegExpData.Variation_Selector)
        add(["White_Space", "space"], UnicodeRegExpData.White_Space)
        add(["XID_Continue", "XIDC"], UnicodeRegExpData.XID_Continue)
        add(["XID_Start", "XIDS"], UnicodeRegExpData.XID_Start)
        return table
    }()

    /// UTS #51 defines RGI_Emoji as the union of the six emoji properties of strings.
    private static let stringProperties: [String: JSRegExpClassSet] = {
        let basic = JSRegExpClass.pairs(UnicodeRegExpData.Basic_Emoji)
        var properties: [String: JSRegExpClassSet] = [:]
        var all: Set<[UInt32]> = []
        for (name, source) in UnicodeRegExpData.sequences {
            let strings = Set(source.unicodeScalars.split(separator: "\n").map { $0.map(\.value) })
            properties[name] = JSRegExpClassSet(name == "Basic_Emoji" ? basic : .ranges([]), strings)
            all.formUnion(strings)
        }
        properties["RGI_Emoji"] = JSRegExpClassSet(basic, all)
        return properties
    }()

    private static let foldedStringProperties = stringProperties.mapValues { property in
        let folded = property.strings?.map { string in
            string.map { JSRegExpProgram.canonicalize($0, unicode: true) }
        }
        return JSRegExpClassSet(property.members, folded.map(Set.init))
    }

    static func stringProperty(_ name: String, ignoreCase: Bool) -> JSRegExpClassSet? {
        ignoreCase ? foldedStringProperties[name] : stringProperties[name]
    }

    /// Resolves the text between the braces of `\p{...}`.
    static func named(_ text: String) throws -> JSRegExpProperty {
        os_unfair_lock_lock(&cacheLock)
        if let cached = cache[text] {
            os_unfair_lock_unlock(&cacheLock)
            return cached
        }
        os_unfair_lock_unlock(&cacheLock)
        let resolved = try resolveNamed(text)
        os_unfair_lock_lock(&cacheLock)
        cache[text] = resolved
        os_unfair_lock_unlock(&cacheLock)
        return resolved
    }

    private static func resolveNamed(_ text: String) throws -> JSRegExpProperty {
        let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(
            String.init
        )
        if parts.count == 2 {
            let extensions = parts[0] == "Script_Extensions" || parts[0] == "scx"
            if extensions || parts[0] == "Script" || parts[0] == "sc" {
                guard let script = UnicodeScriptData.aliases[parts[1]]
                else {
                    throw JSSyntaxFailure("invalid regular expression: unknown Unicode property '\(text)'")
                }
                return JSRegExpProperty {
                    UnicodeScriptData.matches($0, script, extensions: extensions)
                }
            }
            guard parts[0] == "General_Category" || parts[0] == "gc", let ranges = categorySets[parts[1]]
            else {
                throw JSSyntaxFailure("invalid regular expression: unknown Unicode property '\(text)'")
            }
            return JSRegExpProperty { containsScalar($0, in: ranges) }
        }
        if let ranges = categorySets[text] {
            return JSRegExpProperty { containsScalar($0, in: ranges) }
        }
        if let test = binary[text] { return JSRegExpProperty(test: test) }
        throw JSSyntaxFailure("invalid regular expression: unknown Unicode property '\(text)'")
    }

    private static func containsScalar(_ scalar: UInt32, in pairs: [UInt32]) -> Bool {
        var lower = 0
        var upper = pairs.count / 2
        while lower < upper {
            let middle = (lower + upper) / 2
            let start = pairs[middle * 2]
            let end = pairs[middle * 2 + 1]
            if scalar < start {
                upper = middle
            } else if scalar > end {
                lower = middle + 1
            } else {
                return true
            }
        }
        return false
    }

    private static func containsScalar(_ scalar: UInt32, in ranges: [ClosedRange<UInt32>]) -> Bool {
        var lower = 0
        var upper = ranges.count
        while lower < upper {
            let middle = (lower + upper) / 2
            let range = ranges[middle]
            if scalar < range.lowerBound {
                upper = middle
            } else if scalar > range.upperBound {
                lower = middle + 1
            } else {
                return true
            }
        }
        return false
    }
}

extension JSRegExpClass {
    fileprivate static func pairs(_ pairs: [UInt32]) -> Self {
        .ranges(stride(from: 0, to: pairs.count, by: 2).map { pairs[$0]...pairs[$0 + 1] })
    }
}

extension UnicodeScriptData {
    fileprivate static func matches(_ scalar: UInt32, _ script: UInt32, extensions: Bool) -> Bool {
        // An explicit Script_Extensions set replaces the default singleton, even for Common
        // and Inherited. Unlisted code points have Script=Unknown.
        if extensions, let group = lookup(scalar, in: self.extensions) {
            return sets[Int(group)].contains(script)
        }
        return (lookup(scalar, in: scripts) ?? unknown) == script
    }

    private static func lookup(_ scalar: UInt32, in table: [UInt32]) -> UInt32? {
        var lower = 0
        var upper = table.count / 3
        while lower < upper {
            let middle = (lower + upper) / 2
            let offset = middle * 3
            if scalar < table[offset] {
                upper = middle
            } else if scalar > table[offset + 1] {
                lower = middle + 1
            } else {
                return table[offset + 2]
            }
        }
        return nil
    }
}
