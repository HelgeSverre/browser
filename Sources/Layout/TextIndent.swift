import CSS
import Foundation

/// CSS Text 3 §7.1. The room before the first line of a block, or before all others with `hanging`.
struct TextIndent {
    enum LineStart {
        /// The first formatted line of the block.
        case first
        /// A line after a forced break.
        case forced
        case soft
    }

    private let length: Double
    private let hanging: Bool
    private let eachLine: Bool

    /// Returns nil without an indent. Percentages count as zero in intrinsic sizes, whose basis is zero.
    init?(_ box: Box, basis: Double) {
        let value = box["text-indent"]
        guard !value.isEmpty, value != "0px" else { return nil }
        let tokens = splitWhitespace(value)
        guard let length = tokens.lazy.compactMap({ box.length($0, basis) }).first, length != 0 else {
            return nil
        }
        self.length = length
        hanging = tokens.contains("hanging")
        eachLine = tokens.contains("each-line")
    }

    func advance(at start: LineStart) -> Double {
        let applies =
            switch start {
            case .first: true
            case .forced: eachLine
            case .soft: false
            }
        return applies != hanging ? length : 0
    }

    /// A descendant with a different font inherits the length it has here.
    static func computed(_ value: String, lengths: CSSLength) -> String {
        guard value.contains(where: { $0.isLetter }), !value.contains("%") else { return value }
        return splitWhitespace(value).map { token in
            let unit = token.drop { !$0.isLetter }
            guard ["em", "ex", "ch", "cap", "ic", "lh"].contains(unit),
                let pixels = lengths.resolve(token, basis: 0)
            else { return token }
            return "\(pixels)px"
        }.joined(separator: " ")
    }
}

extension Engine {
    /// The widest unbreakable part of a block's lines, each with the indent of its line.
    func minimumIndentedWidth(
        of box: Box,
        width: Double,
        indent: TextIndent,
        start: inout TextIndent.LineStart
    ) -> Double {
        var result = 0.0
        for child in box.children where !child.outOfFlow {
            if child.node.tag == "#text" {
                result = max(result, minimumTextWidth(child, indent: indent, start: &start))
            } else if child.node.tag == "br" {
                start = .forced
            } else if child.isInlineContainer, floatSide(of: child) == nil {
                prepare(child, width: width)
                let content = minimumIndentedWidth(of: child, width: width, indent: indent, start: &start)
                result = max(result, content + child.extras.width + child.margin.horizontal)
            } else {
                var advance = minimumIntrinsicWidth(of: child, width: width) + child.margin.horizontal
                if floatSide(of: child) == nil {
                    if child.display.hasPrefix("inline") { advance += indent.advance(at: start) }
                    start = .soft
                }
                result = max(result, advance)
            }
        }
        return result
    }
}
