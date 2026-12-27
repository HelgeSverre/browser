/// CSS Counter Styles 3 §2 and §3: how a counter value becomes text.
package struct CounterStyle: Sendable {
    /// CSS Counter Styles 3 §3.1. Each system lists its symbols from the lowest value
    /// (except `.additive`, which stores symbols from highest weight to lowest).
    enum System: Sendable {
        case cyclic([String])
        case fixed([String], first: Int = 1)
        case symbolic([String])
        case alphabetic([String])
        case numeric([String])
        /// Symbols and the values that they add, from the highest value.
        case additive([(weight: Int, symbol: String)])
        /// CSS Counter Styles 3 §7 complex predefined algorithms.
        case complex(ComplexCounterStyle)
    }

    let system: System
    /// Inclusive value ranges that the style can represent. Nil uses the system's default range.
    var ranges: [ClosedRange<Int>]?
    var negative: (prefix: String, suffix: String) = ("-", "")
    package var prefix = ""
    /// What a marker puts after the counter.
    package fileprivate(set) var suffix = ". "
    var pad: (length: Int, symbol: String) = (0, "0")
    var fallback = "decimal"
    package fileprivate(set) var speakAs = "auto"

    /// Bounds runaway string allocation on extreme `symbolic` counter values (CSS Counter Styles 3 §3.1.3).
    private static let maximumSymbolicRepeat = 1024

    /// The predefined style with this name, in lowercase.
    package static func named(_ name: String) -> CounterStyle? { predefined[aliases[name] ?? name] }

    /// Looks up an author `@counter-style` rule (case-sensitive unless overriding a predefined name),
    /// then falls back to predefined counter styles.
    package static func resolve(_ name: String, custom: [String: CounterStyle] = [:]) -> CounterStyle? {
        if let style = custom[name] { return style }
        let lower = name.asciiLowercased
        if let style = custom[lower], named(lower) != nil { return style }
        return named(lower)
    }

    /// Returns the marker `prefix` and `suffix` from the initial style (CSS Counter Styles 3 §2).
    package static func affixes(
        for name: String,
        custom: [String: CounterStyle] = [:]
    ) -> (prefix: String, suffix: String) {
        let style = resolve(name, custom: custom) ?? decimal
        return (style.prefix, style.suffix)
    }

    /// Formats `value` using this style, falling back through `fallback` (and `custom`) when out of range.
    package func text(for value: Int, custom: [String: CounterStyle] = [:]) -> String {
        if let text = representation(of: value) { return text }
        return CounterStyle.text(for: value, in: fallback, custom: custom)
    }

    /// CSS Counter Styles 3 §2. A counter in an unknown style uses decimal numbers.
    /// Fallback chains stop on cycles and fall back to decimal.
    package static func text(
        for value: Int,
        in name: String,
        custom: [String: CounterStyle] = [:]
    ) -> String {
        var visited = Set<String>()
        var currentName = name
        var style = resolve(currentName, custom: custom) ?? decimal
        while true {
            if let text = style.representation(of: value) { return text }
            guard visited.insert(currentName).inserted else {
                return decimal.representation(of: value) ?? String(value)
            }
            currentName = style.fallback
            style = resolve(currentName, custom: custom) ?? decimal
        }
    }

    private var usesNegativeSign: Bool {
        switch system {
        case .cyclic, .fixed: false
        case .symbolic, .alphabetic, .numeric, .additive: true
        case .complex(let kind): kind.usesNegativeSign
        }
    }

    /// The representation of a value, or nil if the style cannot represent it.
    private func representation(of value: Int) -> String? {
        if let ranges {
            guard ranges.contains(where: { $0.contains(value) }) else { return nil }
        } else {
            // CSS Counter Styles 3 §3.2.5: default `auto` range by system.
            switch system {
            case .alphabetic, .symbolic:
                guard value >= 1 else { return nil }
            case .additive:
                guard value >= 0 else { return nil }
            case .complex(let kind):
                guard kind.defaultRange.contains(value) else { return nil }
            case .cyclic, .fixed, .numeric:
                break
            }
        }
        let magnitude = value.magnitude
        let isSigned = value < 0 && usesNegativeSign
        var text: String
        switch system {
        case .cyclic(let symbols):
            guard !symbols.isEmpty else { return nil }
            let index = (value - 1) % symbols.count
            text = symbols[index < 0 ? index + symbols.count : index]
        case .fixed(let symbols, let first):
            let index = value &- first
            guard value >= first, index >= 0, index < symbols.count else { return nil }
            text = symbols[index]
        case .symbolic(let symbols):
            guard !symbols.isEmpty, magnitude >= 1 else { return nil }
            let count = UInt(symbols.count)
            let zeroBased = magnitude - 1
            let repeats = zeroBased / count + 1
            guard repeats <= UInt(Self.maximumSymbolicRepeat) else { return nil }
            let index = Int(zeroBased % count)
            text = String(repeating: symbols[index], count: Int(repeats))
        case .alphabetic(let symbols):
            guard symbols.count >= 2, magnitude >= 1 else { return nil }
            text = Self.digits(of: magnitude, symbols: symbols, isBijective: true)
        case .numeric(let symbols):
            guard symbols.count >= 2 else { return nil }
            text = Self.digits(of: magnitude, symbols: symbols, isBijective: false)
        case .additive(let symbols):
            if magnitude == 0 {
                guard let zero = symbols.first(where: { $0.weight == 0 }) else { return nil }
                text = zero.symbol
            } else {
                text = ""
                var rest = magnitude
                for (weight, symbol) in symbols where weight > 0 {
                    let w = UInt(weight)
                    let count = rest / w
                    if count > 0 {
                        guard count <= UInt(Self.maximumSymbolicRepeat) else { return nil }
                        text += String(repeating: symbol, count: Int(count))
                        rest %= w
                    }
                }
                guard rest == 0 else { return nil }
            }
        case .complex(let kind):
            guard let formatted = kind.representation(of: value) else { return nil }
            text = formatted
        }
        // §2, steps 3–4: pad makes room for the negative sign affixes.
        let signLength = isSigned ? negative.prefix.count + negative.suffix.count : 0
        let padding = pad.length - text.count - signLength
        if padding > 0, !pad.symbol.isEmpty {
            text = String(repeating: pad.symbol, count: padding) + text
        }
        return isSigned ? negative.prefix + text + negative.suffix : text
    }

    /// A positional number. An alphabetic one has no zero, so "z" is followed by "aa".
    private static func digits(of value: UInt, symbols: [String], isBijective: Bool) -> String {
        let base = UInt(symbols.count)
        var rest = value
        var result: [String] = []
        repeat {
            if isBijective { rest -= 1 }
            result.append(symbols[Int(rest % base)])
            rest /= base
        } while rest > 0
        return result.reversed().joined()
    }

    /// §6.1–§6.4 & §7.1.1: names that extend another style without a change.
    private static let aliases = [
        "upper-armenian": "armenian", "khmer": "cambodian", "lower-latin": "lower-alpha",
        "upper-latin": "upper-alpha", "cjk-ideographic": "trad-chinese-informal",
    ]

    static let decimal = positional(from: "0")

    /// The numeric style whose ten digits are consecutive characters.
    private static func positional(from zero: Unicode.Scalar) -> CounterStyle {
        CounterStyle(
            system: .numeric((0..<10).compactMap { Unicode.Scalar(zero.value + $0).map(String.init) })
        )
    }

    /// The additive style whose letters stand for 1 to 9, 10 to 90, 100 to 900 and so on.
    private static func additive(_ letters: some Sequence<Character>, upTo limit: Int) -> CounterStyle {
        var symbols: [(weight: Int, symbol: String)] = []
        var unit = 1
        for letter in letters {
            let next = (symbols.last?.weight ?? 0) + unit
            if next == unit * 10 { unit = next }
            symbols.append((next, String(letter)))
        }
        return CounterStyle(system: .additive(symbols.reversed()), ranges: [1...limit])
    }

    private static func letters(_ range: ClosedRange<UInt32>) -> [String] {
        range.compactMap { Unicode.Scalar($0).map(String.init) }
    }

    private static func roman(_ symbols: [String]) -> CounterStyle {
        let weights = [1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1]
        return CounterStyle(
            system: .additive(zip(weights, symbols).map { (weight: $0, symbol: $1) }),
            ranges: [1...3999]
        )
    }

    private static func symbol(_ character: String) -> CounterStyle {
        CounterStyle(system: .cyclic([character]), suffix: " ")
    }

    // CSS Counter Styles 3 §6. The styles of §7 need algorithms of their own.
    private static let predefined: [String: CounterStyle] = {
        var styles: [String: CounterStyle] = [
            "decimal": decimal,
            "decimal-leading-zero": CounterStyle(system: decimal.system, pad: (2, "0")),
            "cjk-decimal": CounterStyle(
                system: .numeric("〇一二三四五六七八九".map(String.init)),
                ranges: [0...Int.max],
                suffix: "、"
            ),
            "lower-roman": roman(["m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i"]),
            "upper-roman": roman(["M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I"]),
            "armenian": additive(letters(0x531...0x554).compactMap(\.first), upTo: 9999),
            "lower-armenian": additive(letters(0x561...0x584).compactMap(\.first), upTo: 9999),
            "georgian": additive("აბგდევზჱთიკლმნჲოპჟრსტჳფქღყშჩცძწჭხჴჯჰჵ", upTo: 19999),
            "hebrew": hebrew,
            "lower-alpha": CounterStyle(system: .alphabetic(letters(0x61...0x7A))),
            "upper-alpha": CounterStyle(system: .alphabetic(letters(0x41...0x5A))),
            "lower-greek": CounterStyle(system: .alphabetic("αβγδεζηθικλμνξοπρστυφχψω".map(String.init))),
            "disc": symbol("\u{2022}"),
            "circle": symbol("\u{25E6}"),
            "square": symbol("\u{25AA}"),
            "disclosure-open": symbol("\u{25BE}"),
            "disclosure-closed": symbol("\u{25B8}"),
        ]
        let digits: [(String, Unicode.Scalar)] = [
            ("arabic-indic", "\u{660}"), ("bengali", "\u{9E6}"), ("cambodian", "\u{17E0}"),
            ("devanagari", "\u{966}"), ("gujarati", "\u{AE6}"), ("gurmukhi", "\u{A66}"),
            ("kannada", "\u{CE6}"), ("lao", "\u{ED0}"), ("malayalam", "\u{D66}"), ("mongolian", "\u{1810}"),
            ("myanmar", "\u{1040}"), ("oriya", "\u{B66}"), ("persian", "\u{6F0}"), ("tamil", "\u{BE6}"),
            ("telugu", "\u{C66}"), ("thai", "\u{E50}"), ("tibetan", "\u{F20}"),
        ]
        for (name, zero) in digits { styles[name] = positional(from: zero) }
        let syllabaries = [
            "hiragana": "あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわゐゑをん",
            "hiragana-iroha": "いろはにほへとちりぬるをわかよたれそつねならむうゐのおくやまけふこえてあさきゆめみしゑひもせす",
            "katakana": "アイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワヰヱヲン",
            "katakana-iroha": "イロハニホヘトチリヌルヲワカヨタレソツネナラムウヰノオクヤマケフコエテアサキユメミシヱヒモセス",
        ]
        for (name, symbols) in syllabaries {
            styles[name] = CounterStyle(system: .alphabetic(symbols.map(String.init)), suffix: "、")
        }
        for (name, symbols) in [
            ("cjk-earthly-branch", "子丑寅卯辰巳午未申酉戌亥"), ("cjk-heavenly-stem", "甲乙丙丁戊己庚辛壬癸"),
        ] {
            styles[name] = CounterStyle(
                system: .fixed(symbols.map(String.init)),
                suffix: "、",
                fallback: "cjk-decimal"
            )
        }
        for (name, style) in ComplexCounterStyle.predefinedStyles {
            styles[name] = style
        }
        return styles
    }()

    /// Letters stand for 1 to 400, and a geresh turns the first ten into thousands. The numbers from 15
    /// to 19 have symbols of their own, because 15 and 16 are not written as 10 + 5 and 10 + 6.
    private static let hebrew: CounterStyle = {
        let letters: [(weight: Int, symbol: String)] = [
            (400, "\u{5EA}"), (300, "\u{5E9}"), (200, "\u{5E8}"), (100, "\u{5E7}"), (90, "\u{5E6}"),
            (80, "\u{5E4}"), (70, "\u{5E2}"), (60, "\u{5E1}"), (50, "\u{5E0}"), (40, "\u{5DE}"),
            (30, "\u{5DC}"), (20, "\u{5DB}"), (19, "\u{5D9}\u{5D8}"), (18, "\u{5D9}\u{5D7}"),
            (17, "\u{5D9}\u{5D6}"), (16, "\u{5D8}\u{5D6}"), (15, "\u{5D8}\u{5D5}"), (10, "\u{5D9}"),
            (9, "\u{5D8}"), (8, "\u{5D7}"), (7, "\u{5D6}"), (6, "\u{5D5}"), (5, "\u{5D4}"), (4, "\u{5D3}"),
            (3, "\u{5D2}"), (2, "\u{5D1}"), (1, "\u{5D0}"),
        ]
        let thousands = letters.filter { $0.weight <= 10 }.map {
            (weight: $0.weight * 1000, symbol: $0.symbol + "\u{5F3}")
        }
        return CounterStyle(system: .additive(thousands + letters), ranges: [1...10999])
    }()
}

/// CSS Counter Styles 3 §5: anonymous counter style function
/// `symbols( [ cyclic | numeric | alphabetic | symbolic | fixed ]? <string>+ )`.
package struct CSSSymbolsFunction: Sendable, Equatable {
    package enum System: String, Sendable, Equatable {
        case cyclic
        case numeric
        case alphabetic
        case symbolic
        case fixed
    }

    package let system: System
    package let symbols: [String]

    package init?(rawValue: String) {
        let trimmed = rawValue.trimmingCSSWhitespace()
        guard trimmed.count >= 9,
            trimmed.asciiLowercased.hasPrefix("symbols("),
            trimmed.utf8.last == 0x29
        else { return nil }
        let open = trimmed.utf8.index(trimmed.startIndex, offsetBy: 7)
        guard matchingParen(in: trimmed, from: open) == trimmed.utf8.index(before: trimmed.endIndex) else {
            return nil
        }
        let inner = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        let tokens = splitWhitespace(inner)
        guard !tokens.isEmpty else { return nil }

        var index = 0
        let parsedSystem: System
        if let first = tokens[0].first, first == "\"" || first == "'" {
            parsedSystem = .symbolic
        } else if let keyword = System(rawValue: tokens[0].asciiLowercased) {
            parsedSystem = keyword
            index = 1
        } else {
            return nil
        }

        var parsedSymbols: [String] = []
        parsedSymbols.reserveCapacity(tokens.count - index)
        while index < tokens.count {
            let token = tokens[index]
            guard let first = token.first, first == "\"" || first == "'",
                let parsed = quotedString(in: token, from: token.startIndex),
                parsed.end == token.endIndex
            else { return nil }
            parsedSymbols.append(parsed.value)
            index += 1
        }
        guard !parsedSymbols.isEmpty else { return nil }
        if (parsedSystem == .alphabetic || parsedSystem == .numeric) && parsedSymbols.count < 2 {
            return nil
        }

        self.system = parsedSystem
        self.symbols = parsedSymbols
    }

    /// The anonymous `CounterStyle` defined by CSS Counter Styles 3 §5:
    /// suffix `" "`, negative `("-", "")`, range `auto`, pad `(0, "")`, fallback `"decimal"`.
    package var counterStyle: CounterStyle {
        let styleSystem: CounterStyle.System =
            switch system {
            case .cyclic: .cyclic(symbols)
            case .numeric: .numeric(symbols)
            case .alphabetic: .alphabetic(symbols)
            case .symbolic: .symbolic(symbols)
            case .fixed: .fixed(symbols, first: 1)
            }
        return CounterStyle(
            system: styleSystem,
            ranges: nil,
            negative: ("-", ""),
            prefix: "",
            suffix: " ",
            pad: (0, ""),
            fallback: "decimal"
        )
    }

    package var serialized: String {
        let quoted = symbols.map(serializedCSSString).joined(separator: " ")
        return system == .symbolic ? "symbols(\(quoted))" : "symbols(\(system.rawValue) \(quoted))"
    }
}

/// Parsed CSS `@counter-style <name> { ... }` rule (CSS Counter Styles 3 §3).
package struct CounterStyleRule: Sendable {
    enum SystemDescriptor: Sendable {
        case cyclic
        case fixed(Int)
        case symbolic
        case alphabetic
        case numeric
        case additive
        case extends(String)
    }

    let name: String
    let system: SystemDescriptor
    let symbols: [String]?
    let additiveSymbols: [(weight: Int, symbol: String)]?
    let negative: (prefix: String, suffix: String)?
    let prefix: String?
    let suffix: String?
    let ranges: [ClosedRange<Int>]?
    let rangeIsAuto: Bool
    let pad: (length: Int, symbol: String)?
    let fallback: String?
    let speakAs: String?
    var media: MediaQuery?

    func mediaMatches(_ width: Double, height: Double?) -> Bool {
        media?.matches(width, height: height) ?? true
    }

    /// Resolves all active `@counter-style` rules for a viewport, including `extends` chains
    /// with cycle detection (falling back to `decimal` on cycles or unknown extended styles).
    package static func active(
        _ rules: [CounterStyleRule],
        at width: Double,
        height: Double?
    ) -> [String: CounterStyle] {
        var byName: [String: CounterStyleRule] = [:]
        for rule in rules where rule.mediaMatches(width, height: height) {
            byName[rule.name] = rule
        }
        guard !byName.isEmpty else { return [:] }
        var resolved: [String: CounterStyle] = [:]
        func resolve(_ name: String, visiting: inout Set<String>) -> CounterStyle {
            if let existing = resolved[name] { return existing }
            guard let rule = byName[name] else {
                return CounterStyle.named(name.asciiLowercased) ?? CounterStyle.decimal
            }
            guard visiting.insert(name).inserted else { return CounterStyle.decimal }
            defer { visiting.remove(name) }
            var style: CounterStyle
            switch rule.system {
            case .cyclic:
                style = CounterStyle(system: .cyclic(rule.symbols ?? []))
            case .fixed(let first):
                style = CounterStyle(system: .fixed(rule.symbols ?? [], first: first))
            case .symbolic:
                style = CounterStyle(system: .symbolic(rule.symbols ?? []))
            case .alphabetic:
                style = CounterStyle(system: .alphabetic(rule.symbols ?? []))
            case .numeric:
                style = CounterStyle(system: .numeric(rule.symbols ?? []))
            case .additive:
                style = CounterStyle(system: .additive(rule.additiveSymbols ?? []))
            case .extends(let baseName):
                style = resolve(baseName, visiting: &visiting)
            }
            if let negative = rule.negative { style.negative = negative }
            if let prefix = rule.prefix { style.prefix = prefix }
            if let suffix = rule.suffix { style.suffix = suffix }
            if rule.rangeIsAuto {
                style.ranges = nil
            } else if let ranges = rule.ranges {
                style.ranges = ranges
            }
            if let pad = rule.pad { style.pad = pad }
            if let fallback = rule.fallback { style.fallback = fallback }
            if let speakAs = rule.speakAs { style.speakAs = speakAs }
            resolved[name] = style
            return style
        }
        for name in byName.keys {
            var visiting = Set<String>()
            resolved[name] = resolve(name, visiting: &visiting)
        }
        return resolved
    }

    static func parse(prelude: String, body: Substring, media: MediaQuery?) -> CounterStyleRule? {
        let lowerPrelude = prelude.asciiLowercased
        guard lowerPrelude.hasPrefix("@counter-style") else { return nil }
        let rest = prelude.dropFirst("@counter-style".count)
        guard let first = rest.first, first.isWhitespace else { return nil }
        let rawName = rest.trimmingCSSWhitespace()
        guard let name = counterStyleName(rawName) else { return nil }

        var system: SystemDescriptor = .symbolic
        var symbols: [String]?
        var additiveSymbols: [(weight: Int, symbol: String)]?
        var negative: (prefix: String, suffix: String)?
        var prefix: String?
        var suffix: String?
        var ranges: [ClosedRange<Int>]?
        var rangeIsAuto = false
        var pad: (length: Int, symbol: String)?
        var fallback: String?
        var speakAs: String?

        let declarations = CSSComponentScanner.splitTopLevel(String(body), separator: ";")
        for declaration in declarations {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let descriptor = declaration[..<colon].trimmingCSSWhitespace().asciiLowercased
            let value = CSSComponentScanner.strippingComments(
                declaration[declaration.index(after: colon)...]
            ).trimmingCSSWhitespace()
            guard !value.isEmpty else { continue }
            switch descriptor {
            case "system":
                if let parsed = parseSystem(value) { system = parsed }
            case "symbols":
                if let parsed = parseSymbols(value) { symbols = parsed }
            case "additive-symbols":
                if let parsed = parseAdditiveSymbols(value) { additiveSymbols = parsed }
            case "negative":
                if let parsed = parseNegative(value) { negative = parsed }
            case "prefix":
                if let parsed = parseSingleSymbol(value) { prefix = parsed }
            case "suffix":
                if let parsed = parseSingleSymbol(value) { suffix = parsed }
            case "range":
                if let parsed = parseRange(value) {
                    ranges = parsed.ranges
                    rangeIsAuto = parsed.isAuto
                }
            case "pad":
                if let parsed = parsePad(value) { pad = parsed }
            case "fallback":
                if let parsed = counterStyleName(value) { fallback = parsed }
            case "speak-as":
                if let parsed = CSSCounterStyleRuleValue.parseSpeakAs(value) { speakAs = parsed }
            default:
                break
            }
        }

        // CSS Counter Styles 3 §3.1 validity requirements.
        switch system {
        case .cyclic, .fixed, .symbolic:
            guard let symbols, !symbols.isEmpty else { return nil }
        case .alphabetic, .numeric:
            guard let symbols, symbols.count >= 2 else { return nil }
        case .additive:
            guard let additiveSymbols, !additiveSymbols.isEmpty else { return nil }
        case .extends:
            guard symbols == nil, additiveSymbols == nil else { return nil }
        }

        return CounterStyleRule(
            name: name,
            system: system,
            symbols: symbols,
            additiveSymbols: additiveSymbols,
            negative: negative,
            prefix: prefix,
            suffix: suffix,
            ranges: ranges,
            rangeIsAuto: rangeIsAuto,
            pad: pad,
            fallback: fallback,
            speakAs: speakAs,
            media: media
        )
    }

    fileprivate static func parseSystem(_ value: String) -> SystemDescriptor? {
        let tokens = splitWhitespace(value)
        guard let first = tokens.first?.asciiLowercased else { return nil }
        switch first {
        case "cyclic" where tokens.count == 1: return .cyclic
        case "symbolic" where tokens.count == 1: return .symbolic
        case "alphabetic" where tokens.count == 1: return .alphabetic
        case "numeric" where tokens.count == 1: return .numeric
        case "additive" where tokens.count == 1: return .additive
        case "fixed" where tokens.count == 1: return .fixed(1)
        case "fixed" where tokens.count == 2:
            guard let start = parseInteger(tokens[1]) else { return nil }
            return .fixed(start)
        case "extends" where tokens.count == 2:
            guard let target = counterStyleName(tokens[1]) else { return nil }
            return .extends(target)
        default: return nil
        }
    }

    private static func parseSymbol(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }
        if token.first == "\"" || token.first == "'" {
            guard let string = quotedString(in: token, from: token.startIndex),
                string.end == token.endIndex
            else { return nil }
            return string.value
        }
        return cssIdentifier(token)
    }

    fileprivate static func parseSingleSymbol(_ value: String) -> String? {
        let tokens = splitWhitespace(value)
        guard tokens.count == 1 else { return nil }
        return parseSymbol(tokens[0])
    }

    fileprivate static func parseSymbols(_ value: String) -> [String]? {
        let tokens = splitWhitespace(value)
        guard !tokens.isEmpty else { return nil }
        var result: [String] = []
        result.reserveCapacity(tokens.count)
        for token in tokens {
            guard let symbol = parseSymbol(token) else { return nil }
            result.append(symbol)
        }
        return result
    }

    fileprivate static func parseAdditiveSymbols(_ value: String) -> [(weight: Int, symbol: String)]? {
        let entries = CSSComponentScanner.splitTopLevel(value, separator: ",", keepEmptyLast: true)
        guard !entries.isEmpty else { return nil }
        var result: [(weight: Int, symbol: String)] = []
        var previousWeight: Int?
        for entry in entries {
            let tokens = splitWhitespace(entry)
            guard tokens.count == 2 else { return nil }
            let weight: Int
            let symbol: String
            if let w = parseInteger(tokens[0]), w >= 0, let s = parseSymbol(tokens[1]) {
                weight = w
                symbol = s
            } else if let s = parseSymbol(tokens[0]), let w = parseInteger(tokens[1]), w >= 0 {
                weight = w
                symbol = s
            } else {
                return nil
            }
            if let prev = previousWeight, weight >= prev { return nil }
            previousWeight = weight
            result.append((weight: weight, symbol: symbol))
        }
        return result
    }

    fileprivate static func parseNegative(_ value: String) -> (prefix: String, suffix: String)? {
        let tokens = splitWhitespace(value)
        switch tokens.count {
        case 1:
            return parseSymbol(tokens[0]).map { ($0, "") }
        case 2:
            guard let pre = parseSymbol(tokens[0]), let suf = parseSymbol(tokens[1]) else { return nil }
            return (pre, suf)
        default:
            return nil
        }
    }

    fileprivate static func parseRange(_ value: String) -> (ranges: [ClosedRange<Int>]?, isAuto: Bool)? {
        if value.asciiLowercased == "auto" { return (nil, true) }
        let entries = CSSComponentScanner.splitTopLevel(value, separator: ",", keepEmptyLast: true)
        guard !entries.isEmpty else { return nil }
        var result: [ClosedRange<Int>] = []
        for entry in entries {
            let tokens = splitWhitespace(entry)
            guard tokens.count == 2 else { return nil }
            let lower: Int
            if tokens[0].asciiLowercased == "infinite" {
                lower = Int.min
            } else if let n = parseInteger(tokens[0]) {
                lower = n
            } else {
                return nil
            }
            let upper: Int
            if tokens[1].asciiLowercased == "infinite" {
                upper = Int.max
            } else if let n = parseInteger(tokens[1]) {
                upper = n
            } else {
                return nil
            }
            guard lower <= upper else { return nil }
            result.append(lower...upper)
        }
        return (result, false)
    }

    fileprivate static func parsePad(_ value: String) -> (length: Int, symbol: String)? {
        let tokens = splitWhitespace(value)
        guard tokens.count == 2 else { return nil }
        if let n = parseInteger(tokens[0]), n >= 0, let s = parseSymbol(tokens[1]) {
            return (n, s)
        }
        if let s = parseSymbol(tokens[0]), let n = parseInteger(tokens[1]), n >= 0 {
            return (n, s)
        }
        return nil
    }

    private static func parseInteger(_ token: String) -> Int? {
        guard CSSPropertyValue.isASCIIInteger(token), let value = Int(token) else { return nil }
        return value
    }
}

/// CSS Counter Styles 3 §5.1. CSSOM value backing `CSSCounterStyleRule`.
package struct CSSCounterStyleRuleValue: Sendable, Equatable {
    package enum Descriptor: String, CaseIterable, Sendable {
        case name
        case system
        case symbols
        case additiveSymbols
        case negative
        case prefix
        case suffix
        case range
        case pad
        case speakAs
        case fallback
    }

    package var name: String
    package var system: String = ""
    package var symbols: String = ""
    package var additiveSymbols: String = ""
    package var negative: String = ""
    package var prefix: String = ""
    package var suffix: String = ""
    package var range: String = ""
    package var pad: String = ""
    package var speakAs: String = ""
    package var fallback: String = ""

    package var cssText: String {
        var parts: [String] = []
        if !system.isEmpty { parts.append("system: \(system);") }
        if !symbols.isEmpty { parts.append("symbols: \(symbols);") }
        if !additiveSymbols.isEmpty { parts.append("additive-symbols: \(additiveSymbols);") }
        if !negative.isEmpty { parts.append("negative: \(negative);") }
        if !prefix.isEmpty { parts.append("prefix: \(prefix);") }
        if !suffix.isEmpty { parts.append("suffix: \(suffix);") }
        if !range.isEmpty { parts.append("range: \(range);") }
        if !pad.isEmpty { parts.append("pad: \(pad);") }
        if !speakAs.isEmpty { parts.append("speak-as: \(speakAs);") }
        if !fallback.isEmpty { parts.append("fallback: \(fallback);") }
        return parts.isEmpty
            ? "@counter-style \(name) { }"
            : "@counter-style \(name) { \(parts.joined(separator: " ")) }"
    }

    package subscript(_ descriptor: Descriptor) -> String {
        switch descriptor {
        case .name: name
        case .system: system
        case .symbols: symbols
        case .additiveSymbols: additiveSymbols
        case .negative: negative
        case .prefix: prefix
        case .suffix: suffix
        case .range: range
        case .pad: pad
        case .speakAs: speakAs
        case .fallback: fallback
        }
    }

    /// Validates and updates one descriptor per CSS Counter Styles 3 §5.1.
    @discardableResult
    package mutating func set(_ descriptor: Descriptor, to rawValue: String) -> Bool {
        let value = CSSComponentScanner.strippingComments(rawValue).trimmingCSSWhitespace()
        guard !value.isEmpty else { return false }
        switch descriptor {
        case .name:
            guard let parsed = counterStyleName(value) else { return false }
            name = parsed
        case .system:
            guard CounterStyleRule.parseSystem(value) != nil else { return false }
            system = value
        case .symbols:
            guard CounterStyleRule.parseSymbols(value) != nil else { return false }
            symbols = value
        case .additiveSymbols:
            guard CounterStyleRule.parseAdditiveSymbols(value) != nil else { return false }
            additiveSymbols = value
        case .negative:
            guard CounterStyleRule.parseNegative(value) != nil else { return false }
            negative = value
        case .prefix:
            guard CounterStyleRule.parseSingleSymbol(value) != nil else { return false }
            prefix = value
        case .suffix:
            guard CounterStyleRule.parseSingleSymbol(value) != nil else { return false }
            suffix = value
        case .range:
            guard CounterStyleRule.parseRange(value) != nil else { return false }
            range = value
        case .pad:
            guard CounterStyleRule.parsePad(value) != nil else { return false }
            pad = value
        case .speakAs:
            guard let parsed = Self.parseSpeakAs(value) else { return false }
            speakAs = parsed
        case .fallback:
            guard let parsed = counterStyleName(value) else { return false }
            fallback = parsed
        }
        return true
    }

    static func parse(prelude: String, body: String) -> CSSCounterStyleRuleValue? {
        guard CounterStyleRule.parse(prelude: prelude, body: body[...], media: nil) != nil else {
            return nil
        }
        let rest = prelude.dropFirst("@counter-style".count)
        guard let name = counterStyleName(rest.trimmingCSSWhitespace()) else { return nil }
        var rule = CSSCounterStyleRuleValue(name: name)
        for declaration in CSSComponentScanner.splitTopLevel(body, separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let key = declaration[..<colon].trimmingCSSWhitespace().asciiLowercased
            let value = String(declaration[declaration.index(after: colon)...])
            switch key {
            case "system": _ = rule.set(.system, to: value)
            case "symbols": _ = rule.set(.symbols, to: value)
            case "additive-symbols": _ = rule.set(.additiveSymbols, to: value)
            case "negative": _ = rule.set(.negative, to: value)
            case "prefix": _ = rule.set(.prefix, to: value)
            case "suffix": _ = rule.set(.suffix, to: value)
            case "range": _ = rule.set(.range, to: value)
            case "pad": _ = rule.set(.pad, to: value)
            case "speak-as": _ = rule.set(.speakAs, to: value)
            case "fallback": _ = rule.set(.fallback, to: value)
            default: break
            }
        }
        return rule
    }

    fileprivate static func parseSpeakAs(_ value: String) -> String? {
        let lower = value.asciiLowercased
        switch lower {
        case "auto", "bullets", "numbers", "words", "spell-out":
            return lower
        default:
            return counterStyleName(value)
        }
    }
}
