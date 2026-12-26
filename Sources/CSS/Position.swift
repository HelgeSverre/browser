import CoreGraphics

/// A single axis component of `background-position-x/-y` or `-webkit-mask-position-x/-y`.
package struct CSSPositionAxis: Sendable, Equatable {
    package enum Axis: Sendable { case horizontal, vertical }

    package let edge: String?
    package let offset: String?

    init(edge: String?, offset: String?) {
        self.edge = edge
        self.offset = offset
    }

    package init?(_ value: String, axis: Axis) {
        let tokens = splitWhitespace(value)
        guard (1...2).contains(tokens.count) else { return nil }
        let first = tokens[0].asciiLowercased
        let edges: Set<String> = axis == .horizontal ? ["left", "right"] : ["top", "bottom"]
        if tokens.count == 1 {
            if first == "center" || edges.contains(first) {
                edge = first
                offset = nil
            } else if CSSLength.accepts(tokens[0]) {
                edge = nil
                offset = tokens[0]
            } else {
                return nil
            }
        } else {
            guard edges.contains(first), CSSLength.accepts(tokens[1]) else { return nil }
            edge = first
            offset = tokens[1]
        }
    }

    var horizontal: Bool { edge == "left" || edge == "right" }
    var vertical: Bool { edge == "top" || edge == "bottom" }
    package var text: String { [edge, offset].compactMap { $0 }.joined(separator: " ") }

    /// The distance from the left or top edge.
    package var length: String {
        let distance = offset.map { cssNumber($0) == 0 ? "0px" : $0 }
        switch edge {
        case "center": return "50%"
        case "right", "bottom": return distance.map { "calc(100% - \($0))" } ?? "100%"
        default: return distance ?? "0%"
        }
    }

    package func resolve(_ basis: Double, lengths: CSSLength) -> Double? {
        if edge == "center" { return basis / 2 }
        let distance: Double
        if let offset {
            guard let length = lengths.resolve(offset, basis: basis) else { return nil }
            distance = length
        } else {
            distance = 0
        }
        return edge == "right" || edge == "bottom" ? basis - distance : distance
    }

    package static func normalizedList(_ input: String, axis: Axis) -> String? {
        let layers = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !layers.isEmpty else { return nil }
        var result: [String] = []
        result.reserveCapacity(layers.count)
        for layer in layers {
            guard let parsed = Self(layer, axis: axis) else { return nil }
            result.append(parsed.text)
        }
        return result.joined(separator: ", ")
    }

    /// Combines `-x` and `-y` layer lists into a shorthand position list, preserving valid syntax.
    static func combine(x: String, y: String) -> String {
        let xs = CSSComponentScanner.splitTopLevel(x, separator: ",", keepEmptyLast: true)
            .map { $0.trimmingCSSWhitespace() }
        let ys = CSSComponentScanner.splitTopLevel(y, separator: ",", keepEmptyLast: true)
            .map { $0.trimmingCSSWhitespace() }
        let count = max(1, xs.count, ys.count)
        return (0..<count).map { index in
            let px = xs.isEmpty || xs[index % xs.count].isEmpty ? "0%" : xs[index % xs.count]
            let py = ys.isEmpty || ys[index % ys.count].isEmpty ? "0%" : ys[index % ys.count]
            let xOffset = splitWhitespace(px).count == 2
            let yOffset = splitWhitespace(py).count == 2
            let xKeyword = ["left", "center", "right"].contains(px.asciiLowercased)
            let yKeyword = ["top", "center", "bottom"].contains(py.asciiLowercased)
            if xOffset && !yOffset && !yKeyword { return "\(px) top \(py)" }
            if yOffset && !xOffset && !xKeyword { return "left \(px) \(py)" }
            return "\(px) \(py)"
        }.joined(separator: ", ")
    }
}

/// CSS Values §8.3. Keep the original units until the image has a concrete size.
package struct CSSPosition: Sendable, Equatable {
    private let x: CSSPositionAxis
    private let y: CSSPositionAxis

    package init?(_ components: [String], background: Bool = false) {
        guard (1...4).contains(components.count), components.count != 3 || background else { return nil }
        let edgeOffsets = components.count > 2
        var words = components[...]
        func coordinate() -> CSSPositionAxis? {
            guard let token = words.popFirst() else { return nil }
            let edge = token.lowercased()
            switch edge {
            case "left", "right", "top", "bottom":
                if edgeOffsets, let offset = words.first, CSSLength.accepts(offset) {
                    words.removeFirst()
                    return CSSPositionAxis(edge: edge, offset: offset)
                }
                return CSSPositionAxis(edge: edge, offset: nil)
            case "center":
                return CSSPositionAxis(edge: edge, offset: nil)
            default:
                guard !edgeOffsets, CSSLength.accepts(token) else { return nil }
                return CSSPositionAxis(edge: nil, offset: token)
            }
        }
        guard var first = coordinate() else { return nil }
        var second = CSSPositionAxis(edge: "center", offset: nil)
        if !words.isEmpty {
            guard let value = coordinate(), words.isEmpty else { return nil }
            second = value
        }
        // Only pairs of keywords or edge-offset groups may be reversed.
        if first.vertical || second.horizontal {
            guard first.edge != nil, second.edge != nil else { return nil }
            swap(&first, &second)
        }
        guard !first.vertical, !second.horizontal else { return nil }
        x = first
        y = second
    }

    var text: String { x.text + " " + y.text }

    var axisValues: (x: String, y: String) { (x.text, y.text) }

    var lengths: (x: String, y: String) { (x.length, y.length) }

    package func resolve(in space: CGSize, lengths: CSSLength) -> CGPoint? {
        guard let x = x.resolve(space.width, lengths: lengths),
            let y = y.resolve(space.height, lengths: lengths)
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    static func expandList(_ input: String) -> (x: [String], y: [String])? {
        let layers = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !layers.isEmpty else { return nil }
        var xs: [String] = []
        var ys: [String] = []
        xs.reserveCapacity(layers.count)
        ys.reserveCapacity(layers.count)
        for layer in layers {
            guard let parsed = Self(splitWhitespace(layer), background: true) else { return nil }
            xs.append(parsed.x.text)
            ys.append(parsed.y.text)
        }
        return (xs, ys)
    }
}

/// CSS Anchor Positioning 1 §2.1: `anchor-name: none | <dashed-ident>#`.
package enum CSSAnchorName {
    package static func isDashedIdent(_ text: String) -> Bool {
        text.hasPrefix("--") && PropertySyntax.isCustomIdent(text)
    }

    package static func parseList(_ input: String) -> [String] {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty, trimmed.asciiLowercased != "none" else { return [] }
        let parts = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        var names: [String] = []
        names.reserveCapacity(parts.count)
        for part in parts {
            let token = part.trimmingCSSWhitespace()
            guard isDashedIdent(token) else { return [] }
            names.append(token)
        }
        return names
    }

    package static func normalized(_ input: String) -> String? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.asciiLowercased == "none" { return "none" }
        let names = parseList(trimmed)
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }
}

/// CSS Anchor Positioning 1 §2.2: `position-anchor: auto | normal | <dashed-ident>`.
package enum CSSPositionAnchor {
    package static func normalized(_ input: String) -> String? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.asciiLowercased
        if lower == "auto" || lower == "normal" { return lower }
        return CSSAnchorName.isDashedIdent(trimmed) ? trimmed : nil
    }

    package static func name(from input: String) -> String? {
        let trimmed = input.trimmingCSSWhitespace()
        return CSSAnchorName.isDashedIdent(trimmed) ? trimmed : nil
    }
}

/// CSS Anchor Positioning 1 §5.1:
/// `anchor( <anchor-name>? && <anchor-side>, <length-percentage>? )`.
package struct CSSAnchorFunction: Sendable, Equatable {
    package enum Side: Sendable, Equatable {
        case inside
        case outside
        case top
        case left
        case right
        case bottom
        case start
        case end
        case selfStart
        case selfEnd
        case center
        case percentage(Double)

        fileprivate static func parse(_ token: String) -> Side? {
            switch token.asciiLowercased {
            case "inside": return .inside
            case "outside": return .outside
            case "top": return .top
            case "left": return .left
            case "right": return .right
            case "bottom": return .bottom
            case "start": return .start
            case "end": return .end
            case "self-start": return .selfStart
            case "self-end": return .selfEnd
            case "center": return .center
            default:
                guard let primitive = CSSPropertyValue.primitive(token),
                    primitive.unit == "%",
                    primitive.number.isFinite
                else { return nil }
                return .percentage(primitive.number)
            }
        }

        fileprivate var serialized: String {
            switch self {
            case .inside: "inside"
            case .outside: "outside"
            case .top: "top"
            case .left: "left"
            case .right: "right"
            case .bottom: "bottom"
            case .start: "start"
            case .end: "end"
            case .selfStart: "self-start"
            case .selfEnd: "self-end"
            case .center: "center"
            case .percentage(let value): CSSPropertyValue.serialize(value) + "%"
            }
        }
    }

    package let name: String?
    package let side: Side
    package let fallback: String?

    package init?(_ input: String) {
        let trimmed = input.trimmingCSSWhitespace()
        guard trimmed.count >= 9,
            trimmed.asciiLowercased.hasPrefix("anchor("),
            trimmed.utf8.last == 0x29
        else { return nil }
        let open = trimmed.utf8.index(trimmed.startIndex, offsetBy: 6)
        guard matchingParen(in: trimmed, from: open) == trimmed.utf8.index(before: trimmed.endIndex) else {
            return nil
        }
        let inner = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        let segments = CSSComponentScanner.splitTopLevel(inner, separator: ",", keepEmptyLast: true)
        guard (1...2).contains(segments.count) else { return nil }

        let targetTokens = splitWhitespace(segments[0])
        guard (1...2).contains(targetTokens.count) else { return nil }

        var parsedName: String?
        var parsedSide: Side?
        for token in targetTokens {
            if CSSAnchorName.isDashedIdent(token) {
                guard parsedName == nil else { return nil }
                parsedName = token
            } else if let side = Side.parse(token) {
                guard parsedSide == nil else { return nil }
                parsedSide = side
            } else {
                return nil
            }
        }
        guard let side = parsedSide else { return nil }

        var parsedFallback: String?
        if segments.count == 2 {
            let rawFallback = segments[1].trimmingCSSWhitespace()
            guard !rawFallback.isEmpty,
                let normalizedFallback = CSSPropertyValue.normalized(rawFallback, for: "top"),
                normalizedFallback != "auto",
                !CSSPropertyValue.cssWideKeywords.contains(normalizedFallback),
                !normalizedFallback.asciiLowercased.hasPrefix("anchor(")
            else { return nil }
            parsedFallback = normalizedFallback
        }

        self.name = parsedName
        self.side = side
        self.fallback = parsedFallback
    }

    package var serialized: String {
        var result = "anchor("
        if let name { result += "\(name) " }
        result += side.serialized
        if let fallback { result += ", \(fallback)" }
        result += ")"
        return result
    }

    package static func normalized(_ input: String) -> String? {
        CSSAnchorFunction(input)?.serialized
    }
}
