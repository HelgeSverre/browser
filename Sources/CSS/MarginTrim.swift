/// CSS Box 4 §3.1 `margin-trim`:
/// `none | [ block || inline ] | [ block-start || inline-start || block-end || inline-end ]`.
///
/// The two forms do not mix: `block` and `inline` name both sides of an axis, while the
/// other keywords name one side each. A keyword cannot repeat.
package struct CSSMarginTrim: OptionSet, Sendable, Equatable, Hashable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    package static let blockStart = CSSMarginTrim(rawValue: 1 << 0)
    package static let inlineStart = CSSMarginTrim(rawValue: 1 << 1)
    package static let blockEnd = CSSMarginTrim(rawValue: 1 << 2)
    package static let inlineEnd = CSSMarginTrim(rawValue: 1 << 3)
    package static let block: CSSMarginTrim = [.blockStart, .blockEnd]
    package static let inline: CSSMarginTrim = [.inlineStart, .inlineEnd]

    private static let sides: [(name: String, side: CSSMarginTrim)] = [
        ("block-start", .blockStart), ("inline-start", .inlineStart),
        ("block-end", .blockEnd), ("inline-end", .inlineEnd),
    ]

    package init?(cssValue raw: String) {
        let tokens = splitWhitespace(raw.asciiLowercased)
        guard !tokens.isEmpty else { return nil }
        if tokens == ["none"] {
            self = []
            return
        }
        let axes = ["block": CSSMarginTrim.block, "inline": CSSMarginTrim.inline]
        let singles = Dictionary(uniqueKeysWithValues: Self.sides.map { ($0.name, $0.side) })
        let table = tokens.allSatisfy { axes[$0] != nil } ? axes : singles
        var result: CSSMarginTrim = []
        for token in tokens {
            guard let side = table[token], result.isDisjoint(with: side) else { return nil }
            result.formUnion(side)
        }
        self = result
    }

    package static func normalized(_ input: String) -> String? {
        CSSMarginTrim(cssValue: input)?.cssText
    }

    package var cssText: String {
        if isEmpty { return "none" }
        switch self {
        case .block: return "block"
        case .inline: return "inline"
        case [.block, .inline]: return "block inline"
        default: return Self.sides.filter { contains($0.side) }.map(\.name).joined(separator: " ")
        }
    }
}
