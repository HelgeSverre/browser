import Foundation

/// A Unicode property resolved once when the regular expression is compiled.
struct JSRegExpProperty: Sendable {
    private let test: @Sendable (Unicode.Scalar) -> Bool

    func contains(_ value: UInt32) -> Bool {
        guard let scalar = Unicode.Scalar(value) else { return false }
        return test(scalar)
    }

    private typealias Category = Unicode.GeneralCategory

    private static let categories: [String: [Category]] = {
        let single: [(String, String, Category)] = [
            ("Lu", "Uppercase_Letter", .uppercaseLetter), ("Ll", "Lowercase_Letter", .lowercaseLetter),
            ("Lt", "Titlecase_Letter", .titlecaseLetter), ("Lm", "Modifier_Letter", .modifierLetter),
            ("Lo", "Other_Letter", .otherLetter), ("Mn", "Nonspacing_Mark", .nonspacingMark),
            ("Mc", "Spacing_Mark", .spacingMark), ("Me", "Enclosing_Mark", .enclosingMark),
            ("Nd", "Decimal_Number", .decimalNumber), ("Nl", "Letter_Number", .letterNumber),
            ("No", "Other_Number", .otherNumber), ("Pc", "Connector_Punctuation", .connectorPunctuation),
            ("Pd", "Dash_Punctuation", .dashPunctuation), ("Ps", "Open_Punctuation", .openPunctuation),
            ("Pe", "Close_Punctuation", .closePunctuation),
            ("Pi", "Initial_Punctuation", .initialPunctuation),
            ("Pf", "Final_Punctuation", .finalPunctuation), ("Po", "Other_Punctuation", .otherPunctuation),
            ("Sm", "Math_Symbol", .mathSymbol), ("Sc", "Currency_Symbol", .currencySymbol),
            ("Sk", "Modifier_Symbol", .modifierSymbol), ("So", "Other_Symbol", .otherSymbol),
            ("Zs", "Space_Separator", .spaceSeparator), ("Zl", "Line_Separator", .lineSeparator),
            ("Zp", "Paragraph_Separator", .paragraphSeparator), ("Cc", "Control", .control),
            ("Cf", "Format", .format), ("Cs", "Surrogate", .surrogate), ("Co", "Private_Use", .privateUse),
            ("Cn", "Unassigned", .unassigned),
        ]
        var table: [String: [Category]] = [:]
        for (short, long, category) in single {
            table[short] = [category]
            table[long] = [category]
        }
        table["digit"] = [.decimalNumber]
        table["cntrl"] = [.control]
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
        let cased: [Category] = [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter]
        table["LC"] = cased
        table["Cased_Letter"] = cased
        return table
    }()

    private static let binary: [String: @Sendable (Unicode.Scalar) -> Bool] = {
        var table: [String: @Sendable (Unicode.Scalar) -> Bool] = [:]
        func add(_ names: [String], _ test: @escaping @Sendable (Unicode.Scalar) -> Bool) {
            for name in names { table[name] = test }
        }
        func add(_ names: [String], _ pairs: [UInt32]) {
            let members = JSRegExpClass.pairs(pairs)
            add(names) { members.contains($0.value) }
        }
        add(["ASCII"]) { $0.value < 128 }
        add(["Any"]) { _ in true }
        add(["Assigned"]) { $0.properties.generalCategory != .unassigned }
        add(["ASCII_Hex_Digit", "AHex"]) { $0.properties.isASCIIHexDigit }
        add(["Alphabetic", "Alpha"]) { $0.properties.isAlphabetic }
        add(["Bidi_Control", "Bidi_C"]) { $0.properties.isBidiControl }
        add(["Bidi_Mirrored", "Bidi_M"]) { $0.properties.isBidiMirrored }
        add(["Case_Ignorable", "CI"]) { $0.properties.isCaseIgnorable }
        add(["Cased"]) { $0.properties.isCased }
        add(["Changes_When_Casefolded", "CWCF"], UnicodeRegExpData.Changes_When_Casefolded)
        add(["Changes_When_Casemapped", "CWCM"], UnicodeRegExpData.Changes_When_Casemapped)
        add(["Changes_When_Lowercased", "CWL"]) { $0.properties.changesWhenLowercased }
        add(["Changes_When_NFKC_Casefolded", "CWKCF"]) { $0.properties.changesWhenNFKCCaseFolded }
        add(["Changes_When_Titlecased", "CWT"]) { $0.properties.changesWhenTitlecased }
        add(["Changes_When_Uppercased", "CWU"]) { $0.properties.changesWhenUppercased }
        add(["Dash"]) { $0.properties.isDash }
        add(["Default_Ignorable_Code_Point", "DI"]) { $0.properties.isDefaultIgnorableCodePoint }
        add(["Deprecated", "Dep"]) { $0.properties.isDeprecated }
        add(["Diacritic", "Dia"]) { $0.properties.isDiacritic }
        add(["Emoji"], UnicodeRegExpData.Emoji)
        add(["Emoji_Component", "EComp"], UnicodeRegExpData.Emoji_Component)
        add(["Emoji_Modifier", "EMod"], UnicodeRegExpData.Emoji_Modifier)
        add(["Emoji_Modifier_Base", "EBase"], UnicodeRegExpData.Emoji_Modifier_Base)
        add(["Emoji_Presentation", "EPres"], UnicodeRegExpData.Emoji_Presentation)
        add(["Extended_Pictographic", "ExtPict"], UnicodeRegExpData.Extended_Pictographic)
        add(["Extender", "Ext"]) { $0.properties.isExtender }
        add(["Grapheme_Base", "Gr_Base"]) { $0.properties.isGraphemeBase }
        add(["Grapheme_Extend", "Gr_Ext"]) { $0.properties.isGraphemeExtend }
        add(["Hex_Digit", "Hex"]) { $0.properties.isHexDigit }
        add(["IDS_Binary_Operator", "IDSB"]) { $0.properties.isIDSBinaryOperator }
        add(["IDS_Trinary_Operator", "IDST"]) { $0.properties.isIDSTrinaryOperator }
        add(["ID_Continue", "IDC"]) { $0.properties.isIDContinue }
        add(["ID_Start", "IDS"]) { $0.properties.isIDStart }
        add(["Ideographic", "Ideo"]) { $0.properties.isIdeographic }
        add(["Join_Control", "Join_C"]) { $0.properties.isJoinControl }
        add(["Logical_Order_Exception", "LOE"]) { $0.properties.isLogicalOrderException }
        add(["Lowercase", "Lower"]) { $0.properties.isLowercase }
        add(["Math"]) { $0.properties.isMath }
        add(["Noncharacter_Code_Point", "NChar"]) { $0.properties.isNoncharacterCodePoint }
        add(["Pattern_Syntax", "Pat_Syn"]) { $0.properties.isPatternSyntax }
        add(["Pattern_White_Space", "Pat_WS"]) { $0.properties.isPatternWhitespace }
        add(["Quotation_Mark", "QMark"]) { $0.properties.isQuotationMark }
        add(["Radical"]) { $0.properties.isRadical }
        add(["Regional_Indicator", "RI"]) { (0x1F1E6...0x1F1FF).contains($0.value) }
        add(["Sentence_Terminal", "STerm"]) { $0.properties.isSentenceTerminal }
        add(["Soft_Dotted", "SD"]) { $0.properties.isSoftDotted }
        add(["Terminal_Punctuation", "Term"]) { $0.properties.isTerminalPunctuation }
        add(["Unified_Ideograph", "UIdeo"]) { $0.properties.isUnifiedIdeograph }
        add(["Uppercase", "Upper"]) { $0.properties.isUppercase }
        add(["Variation_Selector", "VS"]) { $0.properties.isVariationSelector }
        add(["White_Space", "space"]) { $0.properties.isWhitespace }
        add(["XID_Continue", "XIDC"]) { $0.properties.isXIDContinue }
        add(["XID_Start", "XIDS"]) { $0.properties.isXIDStart }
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
                    UnicodeScriptData.matches($0.value, script, extensions: extensions)
                }
            }
            guard parts[0] == "General_Category" || parts[0] == "gc", let members = categories[parts[1]]
            else {
                throw JSSyntaxFailure("invalid regular expression: unknown Unicode property '\(text)'")
            }
            return JSRegExpProperty { members.contains($0.properties.generalCategory) }
        }
        if let members = categories[text] {
            return JSRegExpProperty { members.contains($0.properties.generalCategory) }
        }
        if let test = binary[text] { return JSRegExpProperty(test: test) }
        throw JSSyntaxFailure("invalid regular expression: unknown Unicode property '\(text)'")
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
