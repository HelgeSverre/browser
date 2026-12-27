/// CSS Counter Styles Level 3 §7 complex predefined counter styles:
/// §7.1.1 Longhand East Asian counter styles (Japanese, Korean, Chinese) and
/// §7.2 Ethiopic numeric counter style (`ethiopic-numeric`).
enum ComplexCounterStyle: String, CaseIterable, Sendable {
    case japaneseInformal = "japanese-informal"
    case japaneseFormal = "japanese-formal"
    case koreanHangulFormal = "korean-hangul-formal"
    case koreanHanjaInformal = "korean-hanja-informal"
    case koreanHanjaFormal = "korean-hanja-formal"
    case simpChineseInformal = "simp-chinese-informal"
    case simpChineseFormal = "simp-chinese-formal"
    case tradChineseInformal = "trad-chinese-informal"
    case tradChineseFormal = "trad-chinese-formal"
    case ethiopicNumeric = "ethiopic-numeric"

    private enum CJKOneDropRule {
        /// Never drop the digit `1` before a marker (`japanese-formal`, `korean-hangul-formal`,
        /// `korean-hanja-formal`, `simp-chinese-formal`, `trad-chinese-formal`).
        case never
        /// Drop `1` before `十` (10), `百` (100), and `千` (1000) (`japanese-informal`, `korean-hanja-informal`).
        case allMarkers
        /// Drop `1` before `十` ONLY when the magnitude is in `10...19` (`simp-chinese-informal`, `trad-chinese-informal`).
        case tensBetweenTenAndNineteen
    }

    private struct CJKTable: Sendable {
        /// Digits `0` through `9`.
        let digits: [String]
        /// Place-value markers for `[10, 100, 1000]`.
        let markers: [String]
        let oneDropRule: CJKOneDropRule
        /// Chinese styles keep a single collapsed internal zero between non-zero digits;
        /// Japanese and Korean styles drop all zero digits for non-zero values.
        let collapsesInternalZeros: Bool
        let negativePrefix: String
        let suffix: String
    }

    private var cjkTable: CJKTable? {
        switch self {
        case .japaneseInformal:
            CJKTable(
                digits: ["〇", "一", "二", "三", "四", "五", "六", "七", "八", "九"],
                markers: ["十", "百", "千"],
                oneDropRule: .allMarkers,
                collapsesInternalZeros: false,
                negativePrefix: "マイナス",
                suffix: "、"
            )
        case .japaneseFormal:
            CJKTable(
                digits: ["零", "壱", "弐", "参", "四", "伍", "六", "七", "八", "九"],
                markers: ["拾", "百", "阡"],
                oneDropRule: .never,
                collapsesInternalZeros: false,
                negativePrefix: "マイナス",
                suffix: "、"
            )
        case .koreanHangulFormal:
            CJKTable(
                digits: ["영", "일", "이", "삼", "사", "오", "육", "칠", "팔", "구"],
                markers: ["십", "백", "천"],
                oneDropRule: .never,
                collapsesInternalZeros: false,
                negativePrefix: "마이너스 ",
                suffix: ", "
            )
        case .koreanHanjaInformal:
            CJKTable(
                digits: ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"],
                markers: ["十", "百", "千"],
                oneDropRule: .allMarkers,
                collapsesInternalZeros: false,
                negativePrefix: "마이너스 ",
                suffix: ", "
            )
        case .koreanHanjaFormal:
            CJKTable(
                digits: ["零", "壹", "貳", "參", "四", "五", "六", "七", "八", "九"],
                markers: ["拾", "百", "仟"],
                oneDropRule: .never,
                collapsesInternalZeros: false,
                negativePrefix: "마이너스 ",
                suffix: ", "
            )
        case .simpChineseInformal:
            CJKTable(
                digits: ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"],
                markers: ["十", "百", "千"],
                oneDropRule: .tensBetweenTenAndNineteen,
                collapsesInternalZeros: true,
                negativePrefix: "负",
                suffix: "、"
            )
        case .simpChineseFormal:
            CJKTable(
                digits: ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"],
                markers: ["拾", "佰", "仟"],
                oneDropRule: .never,
                collapsesInternalZeros: true,
                negativePrefix: "负",
                suffix: "、"
            )
        case .tradChineseInformal:
            CJKTable(
                digits: ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"],
                markers: ["十", "百", "千"],
                oneDropRule: .tensBetweenTenAndNineteen,
                collapsesInternalZeros: true,
                negativePrefix: "負",
                suffix: "、"
            )
        case .tradChineseFormal:
            CJKTable(
                digits: ["零", "壹", "貳", "參", "肆", "伍", "陸", "柒", "捌", "玖"],
                markers: ["拾", "佰", "仟"],
                oneDropRule: .never,
                collapsesInternalZeros: true,
                negativePrefix: "負",
                suffix: "、"
            )
        case .ethiopicNumeric:
            nil
        }
    }

    var usesNegativeSign: Bool {
        switch self {
        case .ethiopicNumeric: false
        default: true
        }
    }

    var defaultRange: ClosedRange<Int> {
        switch self {
        case .ethiopicNumeric: 1...Int.max
        default: -9999...9999
        }
    }

    var counterStyle: CounterStyle {
        if let table = cjkTable {
            return CounterStyle(
                system: .complex(self),
                ranges: [-9999...9999],
                negative: (table.negativePrefix, ""),
                prefix: "",
                suffix: table.suffix,
                pad: (0, "0"),
                fallback: "cjk-decimal",
                speakAs: "numbers"
            )
        }
        // CSS Counter Styles 3 §7.2 `ethiopic-numeric`
        return CounterStyle(
            system: .complex(.ethiopicNumeric),
            ranges: [1...Int.max],
            negative: ("-", ""),
            prefix: "",
            suffix: "/ ",
            pad: (0, "0"),
            fallback: "decimal",
            speakAs: "numbers"
        )
    }

    /// Formats the unsigned representation of `value` (`magnitude` for CJK, positive integer for Ethiopic),
    /// or returns `nil` when `value` is outside the algorithm's representable domain.
    func representation(of value: Int) -> String? {
        if let table = cjkTable {
            let magnitude = value.magnitude
            guard magnitude <= 9999 else { return nil }
            return Self.formatCJK(Int(magnitude), table: table)
        }
        guard value >= 1 else { return nil }
        return Self.formatEthiopic(value)
    }

    /// CSS Counter Styles 3 §7.1.1 longhand East Asian algorithm (`0...9999`).
    private static func formatCJK(_ magnitude: Int, table: CJKTable) -> String {
        if magnitude == 0 { return table.digits[0] }
        let placeDigits = [
            (magnitude / 1000) % 10,
            (magnitude / 100) % 10,
            (magnitude / 10) % 10,
            magnitude % 10,
        ]
        var result = ""
        var emittedNonZero = false
        var pendingZero = false
        for (index, digit) in placeDigits.enumerated() {
            let place = 3 - index  // 3=thousands, 2=hundreds, 1=tens, 0=ones
            if digit == 0 {
                if emittedNonZero, table.collapsesInternalZeros {
                    pendingZero = true
                }
                continue
            }
            if pendingZero {
                result += table.digits[0]
                pendingZero = false
            }
            let dropOne: Bool
            switch table.oneDropRule {
            case .never:
                dropOne = false
            case .allMarkers:
                dropOne = digit == 1 && place > 0
            case .tensBetweenTenAndNineteen:
                dropOne = digit == 1 && place == 1 && (10...19).contains(magnitude)
            }
            if !dropOne {
                result += table.digits[digit]
            }
            if place > 0 {
                result += table.markers[place - 1]
            }
            emittedNonZero = true
        }
        return result
    }

    private static let ethiopicOnes = ["", "፩", "፪", "፫", "፬", "፭", "፮", "፯", "፰", "፱"]
    private static let ethiopicTens = ["", "፲", "፳", "፴", "፵", "፶", "፷", "፸", "፹", "፺"]

    /// CSS Counter Styles 3 §7.2 `ethiopic-numeric` algorithm (`value >= 1`).
    private static func formatEthiopic(_ value: Int) -> String {
        if value == 1 { return "፩" }
        var groups: [Int] = []
        var rest = value
        while rest > 0 {
            groups.append(rest % 100)
            rest /= 100
        }
        var result = ""
        let mostSignificant = groups.count - 1
        for groupIndex in stride(from: mostSignificant, through: 0, by: -1) {
            let groupValue = groups[groupIndex]
            let isOdd = groupIndex % 2 == 1
            let suppressDigits =
                groupValue == 0
                || (groupIndex == mostSignificant && groupValue == 1)
                || (isOdd && groupValue == 1)
            if !suppressDigits {
                let tens = groupValue / 10
                let ones = groupValue % 10
                if tens > 0 { result += ethiopicTens[tens] }
                if ones > 0 { result += ethiopicOnes[ones] }
            }
            if isOdd {
                if groupValue != 0 { result += "፻" }
            } else if groupIndex > 0 {
                result += "፼"
            }
        }
        return result
    }

    static var predefinedStyles: [String: CounterStyle] {
        var result: [String: CounterStyle] = [:]
        result.reserveCapacity(allCases.count)
        for kind in allCases {
            result[kind.rawValue] = kind.counterStyle
        }
        return result
    }
}
