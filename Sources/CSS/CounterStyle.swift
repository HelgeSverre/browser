/// CSS Counter Styles 3 §2 and §3: how a counter value becomes text.
///
/// The predefined styles are plain data, so a style defined by a page would be one more value to look up.
package struct CounterStyle: Sendable {
    /// CSS Counter Styles 3 §3.1. Each system lists its symbols from the lowest value.
    enum System: Sendable {
        case cyclic([Character])
        case fixed([Character])
        case alphabetic([Character])
        case numeric([Character])
        /// Symbols and the values that they add, from the highest value.
        case additive([(weight: Int, symbol: String)])
    }

    let system: System
    /// The values that the style can represent. Others use the fallback style.
    var range: ClosedRange<Int>?
    var minimumLength = 0
    /// What a marker puts after the counter.
    package fileprivate(set) var suffix = ". "
    var fallback = "decimal"

    /// The predefined style with this name, in lowercase.
    package static func named(_ name: String) -> CounterStyle? { predefined[aliases[name] ?? name] }

    /// CSS Counter Styles 3 §2. A counter in an unknown style uses decimal numbers.
    package static func text(for value: Int, in name: String) -> String {
        var style = named(name) ?? decimal
        while true {
            if let text = style.representation(of: value) { return text }
            style = named(style.fallback) ?? decimal
        }
    }

    /// The representation of a value, or nil if the style cannot represent it.
    private func representation(of value: Int) -> String? {
        if let range, !range.contains(value) { return nil }
        let magnitude = value.magnitude
        var text: String
        var isSigned = value < 0
        switch system {
        case .cyclic(let symbols):
            let index = (value - 1) % symbols.count
            text = String(symbols[index < 0 ? index + symbols.count : index])
            isSigned = false
        case .fixed(let symbols):
            guard value >= 1, value <= symbols.count else { return nil }
            text = String(symbols[value - 1])
        case .alphabetic(let symbols):
            guard value >= 1 else { return nil }
            text = Self.digits(of: magnitude, symbols: symbols, isBijective: true)
        case .numeric(let symbols):
            text = Self.digits(of: magnitude, symbols: symbols, isBijective: false)
        case .additive(let symbols):
            guard value >= 1 else { return nil }
            text = ""
            var rest = Int(magnitude)
            for (weight, symbol) in symbols {
                text += String(repeating: symbol, count: rest / weight)
                rest %= weight
            }
            guard rest == 0 else { return nil }
        }
        // §2, step 4: the padding makes room for a negative sign.
        let padding = minimumLength - text.count - (isSigned ? 1 : 0)
        if padding > 0 { text = String(repeating: "0", count: padding) + text }
        return isSigned ? "-" + text : text
    }

    /// A positional number. An alphabetic one has no zero, so "z" is followed by "aa".
    private static func digits(of value: UInt, symbols: [Character], isBijective: Bool) -> String {
        let base = UInt(symbols.count)
        var rest = value
        var result: [Character] = []
        repeat {
            if isBijective { rest -= 1 }
            result.append(symbols[Int(rest % base)])
            rest /= base
        } while rest > 0
        return String(result.reversed())
    }

    /// §6.1–§6.4: names that extend another style without a change.
    private static let aliases = [
        "upper-armenian": "armenian", "khmer": "cambodian", "lower-latin": "lower-alpha",
        "upper-latin": "upper-alpha",
    ]

    private static let decimal = positional(from: "0")

    /// The numeric style whose ten digits are consecutive characters.
    private static func positional(from zero: Unicode.Scalar) -> CounterStyle {
        CounterStyle(
            system: .numeric((0..<10).compactMap { Unicode.Scalar(zero.value + $0).map(Character.init) })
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
        return CounterStyle(system: .additive(symbols.reversed()), range: 1...limit)
    }

    private static func letters(_ range: ClosedRange<UInt32>) -> [Character] {
        range.compactMap { Unicode.Scalar($0).map(Character.init) }
    }

    private static func roman(_ symbols: [String]) -> CounterStyle {
        let weights = [1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1]
        return CounterStyle(
            system: .additive(zip(weights, symbols).map { (weight: $0, symbol: $1) }),
            range: 1...3999
        )
    }

    private static func symbol(_ character: Character) -> CounterStyle {
        CounterStyle(system: .cyclic([character]), suffix: " ")
    }

    // CSS Counter Styles 3 §6. The styles of §7 need algorithms of their own.
    private static let predefined: [String: CounterStyle] = {
        var styles: [String: CounterStyle] = [
            "decimal": decimal,
            "decimal-leading-zero": CounterStyle(system: decimal.system, minimumLength: 2),
            "cjk-decimal": CounterStyle(
                system: .numeric(Array("〇一二三四五六七八九")),
                range: 0...Int.max,
                suffix: "、"
            ),
            "lower-roman": roman(["m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i"]),
            "upper-roman": roman(["M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I"]),
            "armenian": additive(letters(0x531...0x554), upTo: 9999),
            "lower-armenian": additive(letters(0x561...0x584), upTo: 9999),
            "georgian": additive("აბგდევზჱთიკლმნჲოპჟრსტჳფქღყშჩცძწჭხჴჯჰჵ", upTo: 19999),
            "hebrew": hebrew,
            "lower-alpha": CounterStyle(system: .alphabetic(letters(0x61...0x7A))),
            "upper-alpha": CounterStyle(system: .alphabetic(letters(0x41...0x5A))),
            "lower-greek": CounterStyle(system: .alphabetic(Array("αβγδεζηθικλμνξοπρστυφχψω"))),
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
            styles[name] = CounterStyle(system: .alphabetic(Array(symbols)), suffix: "、")
        }
        for (name, symbols) in [
            ("cjk-earthly-branch", "子丑寅卯辰巳午未申酉戌亥"), ("cjk-heavenly-stem", "甲乙丙丁戊己庚辛壬癸"),
        ] {
            styles[name] = CounterStyle(
                system: .fixed(Array(symbols)),
                suffix: "、",
                fallback: "cjk-decimal"
            )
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
        return CounterStyle(system: .additive(thousands + letters), range: 1...10999)
    }()
}
