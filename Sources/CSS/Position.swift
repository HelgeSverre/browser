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

/// CSS Anchor Positioning 1 §2.3: `anchor-scope: none | all | <dashed-ident>#`.
package enum CSSAnchorScope: Sendable, Equatable {
    case none
    case all
    case names([String])

    package static func parse(_ input: String) -> CSSAnchorScope? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.asciiLowercased {
        case "none":
            return CSSAnchorScope.none
        case "all":
            return CSSAnchorScope.all
        default:
            let names = CSSAnchorName.parseList(trimmed)
            return names.isEmpty ? nil : CSSAnchorScope.names(names)
        }
    }

    package func scopes(_ name: String) -> Bool {
        switch self {
        case .none:
            false
        case .all:
            true
        case .names(let scoped):
            scoped.contains(name)
        }
    }

    package var serialized: String {
        switch self {
        case .none:
            "none"
        case .all:
            "all"
        case .names(let names):
            names.joined(separator: ", ")
        }
    }

    package static func normalized(_ input: String) -> String? {
        parse(input)?.serialized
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

    package init(name: String?, side: Side, fallback: String?) {
        self.name = name
        self.side = side
        self.fallback = fallback
    }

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
                !CSSAnchorExpression.containsAnchorReference(rawFallback),
                let normalizedFallback = CSSPropertyValue.normalized(rawFallback, for: "top"),
                normalizedFallback != "auto",
                !CSSPropertyValue.cssWideKeywords.contains(normalizedFallback)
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

/// CSS Anchor Positioning 1 §4.2:
/// `anchor-size( [ <anchor-name> || <anchor-size> ]? , <length-percentage>? )`.
package struct CSSAnchorSizeFunction: Sendable, Equatable {
    package enum Size: String, Sendable, Equatable {
        case width
        case height
        case block
        case inline
        case selfBlock = "self-block"
        case selfInline = "self-inline"
    }

    package let name: String?
    package let size: Size?
    package let fallback: String?

    package init(name: String?, size: Size?, fallback: String?) {
        self.name = name
        self.size = size
        self.fallback = fallback
    }

    package init?(_ input: String, allowNegativeFallback: Bool = false) {
        let trimmed = input.trimmingCSSWhitespace()
        guard trimmed.count >= 13,
            trimmed.asciiLowercased.hasPrefix("anchor-size("),
            trimmed.utf8.last == 0x29
        else { return nil }
        let open = trimmed.utf8.index(trimmed.startIndex, offsetBy: 11)
        guard matchingParen(in: trimmed, from: open) == trimmed.utf8.index(before: trimmed.endIndex) else {
            return nil
        }
        let inner = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        let segments = CSSComponentScanner.splitTopLevel(inner, separator: ",", keepEmptyLast: true)
        guard (1...2).contains(segments.count) else { return nil }

        let targetTokens = splitWhitespace(segments[0])
        guard targetTokens.count <= 2 else { return nil }
        if targetTokens.isEmpty, segments.count == 2 { return nil }

        var parsedName: String?
        var parsedSize: Size?
        for token in targetTokens {
            if CSSAnchorName.isDashedIdent(token) {
                guard parsedName == nil else { return nil }
                parsedName = token
            } else if let size = Size(rawValue: token.asciiLowercased) {
                guard parsedSize == nil else { return nil }
                parsedSize = size
            } else {
                return nil
            }
        }

        var parsedFallback: String?
        if segments.count == 2 {
            let rawFallback = segments[1].trimmingCSSWhitespace()
            guard !rawFallback.isEmpty,
                !CSSAnchorExpression.containsAnchorReference(rawFallback),
                isLengthOrPercentage(rawFallback, allowNegative: allowNegativeFallback),
                let normalizedFallback = CSSPropertyValue.normalized(
                    rawFallback,
                    for: allowNegativeFallback ? "top" : "width"
                ),
                normalizedFallback != "auto",
                normalizedFallback != "none",
                !CSSPropertyValue.cssWideKeywords.contains(normalizedFallback)
            else { return nil }
            parsedFallback = normalizedFallback
        }

        self.name = parsedName
        self.size = parsedSize
        self.fallback = parsedFallback
    }

    package var serialized: String {
        var result = "anchor-size("
        let target = [name, size?.rawValue].compactMap { $0 }.joined(separator: " ")
        result += target
        if let fallback { result += ", \(fallback)" }
        result += ")"
        return result
    }

    package static func normalized(_ input: String, allowNegativeFallback: Bool = false) -> String? {
        CSSAnchorSizeFunction(input, allowNegativeFallback: allowNegativeFallback)?.serialized
    }
}

/// Scans, validates, normalizes, and transforms `anchor()` and `anchor-size()`
/// functional notations, both standalone and embedded inside CSS math functions.
package enum CSSAnchorExpression {
    package enum Call: Sendable, Equatable {
        case anchor(CSSAnchorFunction)
        case anchorSize(CSSAnchorSizeFunction)

        package var serialized: String {
            switch self {
            case .anchor(let function): function.serialized
            case .anchorSize(let function): function.serialized
            }
        }
    }

    private static let insetLonghands: Set<String> = [
        "top", "right", "bottom", "left",
        "inset-block-start", "inset-block-end", "inset-inline-start", "inset-inline-end",
    ]
    private static let insetShorthands: Set<String> = [
        "inset", "inset-block", "inset-inline",
    ]
    private static let marginLonghands: Set<String> = [
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "margin-block-start", "margin-block-end", "margin-inline-start", "margin-inline-end",
    ]
    private static let marginShorthands: Set<String> = [
        "margin", "margin-block", "margin-inline",
    ]
    private static let sizingProperties: Set<String> = [
        "width", "height", "min-width", "max-width", "min-height", "max-height",
        "inline-size", "block-size", "min-inline-size", "max-inline-size",
        "min-block-size", "max-block-size",
    ]

    package static func allowsAnchor(for property: String) -> Bool {
        insetLonghands.contains(property) || insetShorthands.contains(property)
    }

    package static func allowsAnchorSize(for property: String) -> Bool {
        allowsAnchor(for: property)
            || marginLonghands.contains(property)
            || marginShorthands.contains(property)
            || sizingProperties.contains(property)
    }

    package static func isSizingProperty(_ property: String) -> Bool {
        sizingProperties.contains(property)
    }

    package static func isShorthand(_ property: String) -> Bool {
        insetShorthands.contains(property) || marginShorthands.contains(property)
    }

    package static func containsAnchorReference(_ input: String) -> Bool {
        guard input.utf8.contains(0x28) else { return false }
        return containsFunction(in: input, matching: { $0 == "anchor" || $0 == "anchor-size" })
    }

    package static func containsAnchorSize(_ input: String) -> Bool {
        guard input.utf8.contains(0x28) else { return false }
        return containsFunction(in: input, matching: { $0 == "anchor-size" })
    }

    package static func forEachCall(
        in input: String,
        allowNegativeAnchorSizeFallback: Bool = true,
        _ body: (Call) -> Void
    ) {
        guard input.utf8.contains(0x28) else { return }
        _ = scan(
            input,
            allowAnchor: true,
            allowAnchorSize: true,
            allowNegativeAnchorSizeFallback: allowNegativeAnchorSizeFallback,
            stopOnError: false
        ) { call in
            body(call)
            return nil
        }
    }

    /// Rewrites every `anchor()` and `anchor-size()` call in `input`. Returns `nil` if any
    /// encountered call is disallowed, malformed, or `transform` returns `nil`.
    package static func rewrite(
        _ input: String,
        allowAnchor: Bool = true,
        allowAnchorSize: Bool = true,
        allowNegativeAnchorSizeFallback: Bool = true,
        _ transform: (Call) -> String?
    ) -> String? {
        guard input.utf8.contains(0x28) else { return input }
        return scan(
            input,
            allowAnchor: allowAnchor,
            allowAnchorSize: allowAnchorSize,
            allowNegativeAnchorSizeFallback: allowNegativeAnchorSizeFallback,
            stopOnError: true,
            transform: transform
        )
    }

    /// Validates all `anchor()` and `anchor-size()` calls in `input`, returning both the
    /// canonically normalized expression and a math type-check probe where each anchor call
    /// is replaced by a representative length (`1px`).
    static func prepare(
        _ input: String,
        allowAnchor: Bool,
        allowAnchorSize: Bool,
        allowNegativeAnchorSizeFallback: Bool
    ) -> (normalized: String, probe: String)? {
        guard
            let normalized = rewrite(
                input,
                allowAnchor: allowAnchor,
                allowAnchorSize: allowAnchorSize,
                allowNegativeAnchorSizeFallback: allowNegativeAnchorSizeFallback,
                { $0.serialized }
            ),
            let probe = rewrite(
                normalized,
                allowAnchor: allowAnchor,
                allowAnchorSize: allowAnchorSize,
                allowNegativeAnchorSizeFallback: allowNegativeAnchorSizeFallback,
                { _ in "1px" }
            )
        else { return nil }
        return (normalized, probe)
    }

    private static func isIdentByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), 0x80...:
            true
        default: false
        }
    }

    private static func skipString(_ bytes: [UInt8], from start: Int) -> Int {
        let quote = bytes[start]
        var i = start + 1
        while i < bytes.count {
            if bytes[i] == quote { return i + 1 }
            i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1
        }
        return bytes.count
    }

    private static func closingParen(_ bytes: [UInt8], from open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < bytes.count {
            switch bytes[i] {
            case UInt8(ascii: "("): depth += 1
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 { return i }
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                i = skipString(bytes, from: i)
                continue
            case UInt8(ascii: "\\"): i += 1
            default: break
            }
            i += 1
        }
        return nil
    }

    private static func containsFunction(in input: String, matching predicate: (String) -> Bool) -> Bool {
        let bytes = Array(input.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            switch b {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                i = skipString(bytes, from: i)
            case UInt8(ascii: "\\"):
                i += 2
            case _ where isIdentByte(b):
                let start = i
                while i < bytes.count, isIdentByte(bytes[i]) { i += 1 }
                if i < bytes.count, bytes[i] == UInt8(ascii: "(") {
                    let name = String(decoding: bytes[start..<i], as: UTF8.self).asciiLowercased
                    if predicate(name) { return true }
                }
            default:
                i += 1
            }
        }
        return false
    }

    private static func scan(
        _ input: String,
        allowAnchor: Bool,
        allowAnchorSize: Bool,
        allowNegativeAnchorSizeFallback: Bool,
        stopOnError: Bool,
        transform: (Call) -> String?
    ) -> String? {
        let bytes = Array(input.utf8)
        var i = 0
        var copied = 0
        var output: [UInt8] = []
        var changed = false
        while i < bytes.count {
            let b = bytes[i]
            switch b {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                i = skipString(bytes, from: i)
            case UInt8(ascii: "\\"):
                i += 2
            case _ where isIdentByte(b):
                let start = i
                while i < bytes.count, isIdentByte(bytes[i]) { i += 1 }
                guard i < bytes.count, bytes[i] == UInt8(ascii: "(") else { continue }
                let name = String(decoding: bytes[start..<i], as: UTF8.self).asciiLowercased
                guard name == "anchor" || name == "anchor-size" else {
                    i += 1
                    continue
                }
                guard let close = closingParen(bytes, from: i) else {
                    if stopOnError { return nil }
                    i += 1
                    continue
                }
                let rawCall = String(decoding: bytes[start...close], as: UTF8.self)
                let call: Call?
                if name == "anchor" {
                    if !allowAnchor {
                        if stopOnError { return nil }
                        i = close + 1
                        continue
                    }
                    call = CSSAnchorFunction(rawCall).map(Call.anchor)
                } else {
                    if !allowAnchorSize {
                        if stopOnError { return nil }
                        i = close + 1
                        continue
                    }
                    call = CSSAnchorSizeFunction(
                        rawCall,
                        allowNegativeFallback: allowNegativeAnchorSizeFallback
                    ).map(Call.anchorSize)
                }
                guard let call else {
                    if stopOnError { return nil }
                    i = close + 1
                    continue
                }
                if let replacement = transform(call) {
                    output += bytes[copied..<start]
                    output += replacement.utf8
                    copied = close + 1
                    changed = true
                } else if stopOnError {
                    return nil
                }
                i = close + 1
            default:
                i += 1
            }
        }
        guard changed else { return input }
        output += bytes[copied...]
        return String(decoding: output, as: UTF8.self)
    }
}

/// Physical axis mapping derived from CSS `writing-mode` and `direction`
/// (CSS Writing Modes 3/4 §6.1).
package struct CSSWritingModeAxes: Sendable, Equatable {
    /// True when the block flow axis is horizontal (`vertical-rl`, `vertical-lr`, `sideways-rl`, `sideways-lr`).
    package let isVertical: Bool
    /// True when `block-start` is at the physical max edge (`right` in `vertical-rl` / `sideways-rl`).
    package let isBlockReversed: Bool
    /// True when `inline-start` is at the physical max edge (`right` in horizontal RTL,
    /// `bottom` in vertical RTL or `sideways-lr` LTR).
    package let isInlineReversed: Bool

    package static let horizontalLTR = CSSWritingModeAxes(
        isVertical: false,
        isBlockReversed: false,
        isInlineReversed: false
    )

    package init(isVertical: Bool, isBlockReversed: Bool, isInlineReversed: Bool) {
        self.isVertical = isVertical
        self.isBlockReversed = isBlockReversed
        self.isInlineReversed = isInlineReversed
    }

    /// True when the start of the physical horizontal axis is the right edge (`maxX`).
    package var isXReversed: Bool { isVertical ? isBlockReversed : isInlineReversed }
    /// True when the start of the physical vertical axis is the bottom edge (`maxY`).
    package var isYReversed: Bool { isVertical ? isInlineReversed : isBlockReversed }
}

/// CSS Anchor Positioning 1 §3: `position-area: none | <position-area>`.
package struct CSSPositionArea: Sendable, Equatable {
    package enum Track: Sendable, Equatable {
        case start
        case center
        case end
        case spanStart
        case spanEnd
        case spanAll

        fileprivate func range(reversed: Bool = false) -> ClosedRange<Int> {
            switch self {
            case .start: reversed ? 2...3 : 0...1
            case .center: 1...2
            case .end: reversed ? 0...1 : 2...3
            case .spanStart: reversed ? 1...3 : 0...2
            case .spanEnd: reversed ? 0...2 : 1...3
            case .spanAll: 0...3
            }
        }

        fileprivate static func defaultAlignment(for range: ClosedRange<Int>, horizontal: Bool) -> String {
            switch (range.lowerBound, range.upperBound) {
            case (0, 1), (0, 2): horizontal ? "right" : "bottom"
            case (2, 3), (1, 3): horizontal ? "left" : "top"
            default: "center"
            }
        }
    }

    private enum AxisDirection: Sendable, Equatable {
        case physical
        case container
        case selfBox
    }

    private enum Spec: Sendable, Equatable {
        case physical(x: Track, xDir: AxisDirection, y: Track, yDir: AxisDirection)
        case logical(block: Track, inline: Track, useSelf: Bool)
    }

    private enum TokenKind {
        case shared(Track)
        case physicalX(Track, AxisDirection)
        case physicalY(Track, AxisDirection)
        case logicalBlock(Track)
        case logicalInline(Track)
        case selfLogicalBlock(Track)
        case selfLogicalInline(Track)
        case logicalBoth(Track)
        case selfLogicalBoth(Track)

        static func parse(_ raw: String) -> TokenKind? {
            switch raw {
            case "center": .shared(.center)
            case "span-all": .shared(.spanAll)
            case "left": .physicalX(.start, .physical)
            case "right": .physicalX(.end, .physical)
            case "span-left": .physicalX(.spanStart, .physical)
            case "span-right": .physicalX(.spanEnd, .physical)
            case "x-start": .physicalX(.start, .container)
            case "x-end": .physicalX(.end, .container)
            case "span-x-start": .physicalX(.spanStart, .container)
            case "span-x-end": .physicalX(.spanEnd, .container)
            case "self-x-start": .physicalX(.start, .selfBox)
            case "self-x-end": .physicalX(.end, .selfBox)
            case "span-self-x-start": .physicalX(.spanStart, .selfBox)
            case "span-self-x-end": .physicalX(.spanEnd, .selfBox)
            case "top": .physicalY(.start, .physical)
            case "bottom": .physicalY(.end, .physical)
            case "span-top": .physicalY(.spanStart, .physical)
            case "span-bottom": .physicalY(.spanEnd, .physical)
            case "y-start": .physicalY(.start, .container)
            case "y-end": .physicalY(.end, .container)
            case "span-y-start": .physicalY(.spanStart, .container)
            case "span-y-end": .physicalY(.spanEnd, .container)
            case "self-y-start": .physicalY(.start, .selfBox)
            case "self-y-end": .physicalY(.end, .selfBox)
            case "span-self-y-start": .physicalY(.spanStart, .selfBox)
            case "span-self-y-end": .physicalY(.spanEnd, .selfBox)
            case "block-start": .logicalBlock(.start)
            case "block-end": .logicalBlock(.end)
            case "span-block-start": .logicalBlock(.spanStart)
            case "span-block-end": .logicalBlock(.spanEnd)
            case "inline-start": .logicalInline(.start)
            case "inline-end": .logicalInline(.end)
            case "span-inline-start": .logicalInline(.spanStart)
            case "span-inline-end": .logicalInline(.spanEnd)
            case "self-block-start": .selfLogicalBlock(.start)
            case "self-block-end": .selfLogicalBlock(.end)
            case "span-self-block-start": .selfLogicalBlock(.spanStart)
            case "span-self-block-end": .selfLogicalBlock(.spanEnd)
            case "self-inline-start": .selfLogicalInline(.start)
            case "self-inline-end": .selfLogicalInline(.end)
            case "span-self-inline-start": .selfLogicalInline(.spanStart)
            case "span-self-inline-end": .selfLogicalInline(.spanEnd)
            case "start": .logicalBoth(.start)
            case "end": .logicalBoth(.end)
            case "span-start": .logicalBoth(.spanStart)
            case "span-end": .logicalBoth(.spanEnd)
            case "self-start": .selfLogicalBoth(.start)
            case "self-end": .selfLogicalBoth(.end)
            case "span-self-start": .selfLogicalBoth(.spanStart)
            case "span-self-end": .selfLogicalBoth(.spanEnd)
            default: nil
            }
        }
    }

    private let spec: Spec
    package let serialized: String

    package init?(_ input: String) {
        let tokens = splitWhitespace(input.asciiLowercased)
        guard (1...2).contains(tokens.count) else { return nil }
        let kinds = tokens.compactMap(TokenKind.parse)
        guard kinds.count == tokens.count else { return nil }

        let parsedSpec: Spec
        let canonical: String

        if kinds.count == 1 {
            switch kinds[0] {
            case .shared(let track):
                parsedSpec = .logical(block: track, inline: track, useSelf: false)
            case .physicalX(let track, let direction):
                parsedSpec = .physical(x: track, xDir: direction, y: .spanAll, yDir: .physical)
            case .physicalY(let track, let direction):
                parsedSpec = .physical(x: .spanAll, xDir: .physical, y: track, yDir: direction)
            case .logicalBlock(let track):
                parsedSpec = .logical(block: track, inline: .spanAll, useSelf: false)
            case .selfLogicalBlock(let track):
                parsedSpec = .logical(block: track, inline: .spanAll, useSelf: true)
            case .logicalInline(let track):
                parsedSpec = .logical(block: .spanAll, inline: track, useSelf: false)
            case .selfLogicalInline(let track):
                parsedSpec = .logical(block: .spanAll, inline: track, useSelf: true)
            case .logicalBoth(let track):
                parsedSpec = .logical(block: track, inline: track, useSelf: false)
            case .selfLogicalBoth(let track):
                parsedSpec = .logical(block: track, inline: track, useSelf: true)
            }
            canonical = tokens[0]
        } else {
            switch (kinds[0], kinds[1]) {
            case (.shared(let first), .shared(let second)):
                parsedSpec = .logical(block: first, inline: second, useSelf: false)
                canonical = first == second ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.physicalY(let y, let yDir), .physicalX(let x, let xDir)),
                (.physicalX(let x, let xDir), .physicalY(let y, let yDir)):
                parsedSpec = .physical(x: x, xDir: xDir, y: y, yDir: yDir)
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.logicalBlock(let b), .logicalInline(let i)),
                (.logicalInline(let i), .logicalBlock(let b)):
                parsedSpec = .logical(block: b, inline: i, useSelf: false)
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.selfLogicalBlock(let b), .selfLogicalInline(let i)),
                (.selfLogicalInline(let i), .selfLogicalBlock(let b)):
                parsedSpec = .logical(block: b, inline: i, useSelf: true)
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.logicalBoth(let b), .logicalBoth(let i)):
                parsedSpec = .logical(block: b, inline: i, useSelf: false)
                canonical = b == i ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.selfLogicalBoth(let b), .selfLogicalBoth(let i)):
                parsedSpec = .logical(block: b, inline: i, useSelf: true)
                canonical = b == i ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.shared(let s), let other), (let other, .shared(let s)):
                let otherIsFirst: Bool
                if case .shared = kinds[0] { otherIsFirst = false } else { otherIsFirst = true }
                let otherToken = otherIsFirst ? tokens[0] : tokens[1]
                switch other {
                case .physicalX(let x, let xDir):
                    parsedSpec = .physical(x: x, xDir: xDir, y: s, yDir: .physical)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .physicalY(let y, let yDir):
                    parsedSpec = .physical(x: s, xDir: .physical, y: y, yDir: yDir)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .logicalBlock(let b):
                    parsedSpec = .logical(block: b, inline: s, useSelf: false)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .selfLogicalBlock(let b):
                    parsedSpec = .logical(block: b, inline: s, useSelf: true)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .logicalInline(let i):
                    parsedSpec = .logical(block: s, inline: i, useSelf: false)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .selfLogicalInline(let i):
                    parsedSpec = .logical(block: s, inline: i, useSelf: true)
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .logicalBoth(let t):
                    parsedSpec = .logical(
                        block: otherIsFirst ? t : s,
                        inline: otherIsFirst ? s : t,
                        useSelf: false
                    )
                    canonical = "\(tokens[0]) \(tokens[1])"
                case .selfLogicalBoth(let t):
                    parsedSpec = .logical(
                        block: otherIsFirst ? t : s,
                        inline: otherIsFirst ? s : t,
                        useSelf: true
                    )
                    canonical = "\(tokens[0]) \(tokens[1])"
                case .shared:
                    return nil
                }
            default:
                return nil
            }
        }

        self.spec = parsedSpec
        self.serialized = canonical
    }

    package static func normalized(_ input: String) -> String? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.asciiLowercased == "none" { return "none" }
        return CSSPositionArea(trimmed)?.serialized
    }

    /// Resolves this `position-area` to physical `(row, column)` track ranges (`0...3`)
    /// for the given containing-block and self writing-mode axes.
    package func gridRanges(
        containerAxes: CSSWritingModeAxes,
        selfAxes: CSSWritingModeAxes
    ) -> (row: ClosedRange<Int>, column: ClosedRange<Int>) {
        switch spec {
        case .physical(let x, let xDir, let y, let yDir):
            let reverseX =
                switch xDir {
                case .physical: false
                case .container: containerAxes.isXReversed
                case .selfBox: selfAxes.isXReversed
                }
            let reverseY =
                switch yDir {
                case .physical: false
                case .container: containerAxes.isYReversed
                case .selfBox: selfAxes.isYReversed
                }
            return (row: y.range(reversed: reverseY), column: x.range(reversed: reverseX))
        case .logical(let block, let inline, let useSelf):
            let axes = useSelf ? selfAxes : containerAxes
            let blockRange = block.range(reversed: axes.isBlockReversed)
            let inlineRange = inline.range(reversed: axes.isInlineReversed)
            return axes.isVertical
                ? (row: inlineRange, column: blockRange)
                : (row: blockRange, column: inlineRange)
        }
    }

    /// Computes the position-area modified containing block and anchor-facing
    /// default alignment inside `containingBlock` for `anchor`.
    package func resolve(
        in containingBlock: CGRect,
        anchor: CGRect,
        containerAxes: CSSWritingModeAxes,
        selfAxes: CSSWritingModeAxes
    ) -> (area: CGRect, justifySelf: String, alignSelf: String) {
        let (rowRange, colRange) = gridRanges(containerAxes: containerAxes, selfAxes: selfAxes)
        let xs = [containingBlock.minX, anchor.minX, anchor.maxX, containingBlock.maxX]
        let ys = [containingBlock.minY, anchor.minY, anchor.maxY, containingBlock.maxY]
        let minX = xs[colRange.lowerBound]
        let maxX = xs[colRange.upperBound]
        let minY = ys[rowRange.lowerBound]
        let maxY = ys[rowRange.upperBound]
        let area = CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
        return (
            area: area,
            justifySelf: Track.defaultAlignment(for: colRange, horizontal: true),
            alignSelf: Track.defaultAlignment(for: rowRange, horizontal: false)
        )
    }

    /// Horizontal-writing-mode convenience overload.
    package func resolve(
        in containingBlock: CGRect,
        anchor: CGRect,
        containerRTL: Bool,
        selfRTL: Bool
    ) -> (area: CGRect, justifySelf: String, alignSelf: String) {
        resolve(
            in: containingBlock,
            anchor: anchor,
            containerAxes: CSSWritingModeAxes(
                isVertical: false,
                isBlockReversed: false,
                isInlineReversed: containerRTL
            ),
            selfAxes: CSSWritingModeAxes(
                isVertical: false,
                isBlockReversed: false,
                isInlineReversed: selfRTL
            )
        )
    }
}

/// CSS Anchor Positioning 1 §4.1 `<try-tactic>`:
/// `flip-block || flip-inline || flip-start || flip-x || flip-y`.
package enum CSSPositionTryTactic: String, Sendable, Equatable {
    case flipBlock = "flip-block"
    case flipInline = "flip-inline"
    case flipStart = "flip-start"
    case flipX = "flip-x"
    case flipY = "flip-y"
}

/// One comma-separated option in CSS Anchor Positioning 1 §4.1 `position-try-fallbacks`:
/// `[ <dashed-ident> || <try-tactic> ] | <position-area>`.
package struct CSSPositionTryFallback: Sendable, Equatable {
    package var rule: String?
    package var tactics: [CSSPositionTryTactic]
    package var positionArea: CSSPositionArea?

    package init(
        rule: String? = nil,
        tactics: [CSSPositionTryTactic] = [],
        positionArea: CSSPositionArea? = nil
    ) {
        self.rule = rule
        self.tactics = tactics
        self.positionArea = positionArea
    }

    package init?(_ input: String) {
        let tokens = splitWhitespace(input)
        guard !tokens.isEmpty else { return nil }
        if let first = tokens.first,
            CSSAnchorName.isDashedIdent(first)
                || CSSPositionTryTactic(rawValue: first.asciiLowercased) != nil
        {
            var parsedRule: String?
            var ruleIndex: Int?
            var parsedTactics: [CSSPositionTryTactic] = []
            for (index, token) in tokens.enumerated() {
                if CSSAnchorName.isDashedIdent(token) {
                    guard parsedRule == nil else { return nil }
                    parsedRule = token
                    ruleIndex = index
                } else if let tactic = CSSPositionTryTactic(rawValue: token.asciiLowercased),
                    !parsedTactics.contains(tactic)
                {
                    parsedTactics.append(tactic)
                } else {
                    return nil
                }
            }
            if let ruleIndex, !parsedTactics.isEmpty,
                ruleIndex != 0 && ruleIndex != tokens.count - 1
            {
                return nil
            }
            self.rule = parsedRule
            self.tactics = parsedTactics
            self.positionArea = nil
            return
        }
        guard let area = CSSPositionArea(input) else { return nil }
        self.rule = nil
        self.tactics = []
        self.positionArea = area
    }

    package var serialized: String {
        if let positionArea { return positionArea.serialized }
        var parts: [String] = []
        if let rule { parts.append(rule) }
        parts.append(contentsOf: tactics.map(\.rawValue))
        return parts.joined(separator: " ")
    }
}

/// CSS Anchor Positioning 1 §4.1:
/// `position-try-fallbacks: none | [ [ <dashed-ident> || <try-tactic> ] | <position-area> ]#`.
package enum CSSPositionTryFallbacks {
    package static func parse(_ input: String) -> [CSSPositionTryFallback]? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.asciiLowercased == "none" { return [] }
        let parts = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        guard !parts.isEmpty else { return nil }
        var result: [CSSPositionTryFallback] = []
        result.reserveCapacity(parts.count)
        for part in parts {
            guard let option = CSSPositionTryFallback(part) else { return nil }
            result.append(option)
        }
        return result
    }

    package static func normalized(_ input: String) -> String? {
        guard let options = parse(input) else { return nil }
        if options.isEmpty { return "none" }
        return options.map(\.serialized).joined(separator: ", ")
    }
}

/// CSS Anchor Positioning 1 §4.3:
/// `position-try: <'position-try-order'>? <'position-try-fallbacks'>`.
package enum CSSPositionTryShorthand {
    package static func parse(_ input: String) -> (order: String, fallbacks: String)? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let firstEnd = trimmed.firstIndex(where: { isCSSWhitespace($0) || $0 == "," }) ?? trimmed.endIndex
        let firstToken = String(trimmed[..<firstEnd])
        if let order = CSSPositionTryOrder(cssValue: firstToken) {
            guard firstEnd < trimmed.endIndex, isCSSWhitespace(trimmed[firstEnd]) else { return nil }
            let rest = String(trimmed[firstEnd...]).trimmingCSSWhitespace()
            guard !rest.isEmpty, let fallbacks = CSSPositionTryFallbacks.normalized(rest) else {
                return nil
            }
            return (order.rawValue, fallbacks)
        }
        guard let fallbacks = CSSPositionTryFallbacks.normalized(trimmed) else { return nil }
        return (CSSPositionTryOrder.normal.rawValue, fallbacks)
    }

    package static func normalized(_ input: String) -> String? {
        guard let parsed = parse(input) else { return nil }
        return parsed.order == CSSPositionTryOrder.normal.rawValue
            ? parsed.fallbacks
            : "\(parsed.order) \(parsed.fallbacks)"
    }
}

/// CSS Anchor Positioning 1 §4.2 `position-try-order`.
package enum CSSPositionTryOrder: String, CaseIterable, Sendable, Equatable {
    case normal = "normal"
    case mostWidth = "most-width"
    case mostHeight = "most-height"
    case mostBlockSize = "most-block-size"
    case mostInlineSize = "most-inline-size"

    package enum Axis: Sendable, Equatable {
        case width
        case height
    }

    package init?(cssValue raw: String) {
        let trimmed = raw.trimmingCSSWhitespace().asciiLowercased
        self.init(rawValue: trimmed)
    }

    package static func normalized(_ input: String) -> String? {
        CSSPositionTryOrder(cssValue: input)?.rawValue
    }

    /// Maps this ordering keyword to a physical box axis for the given writing mode,
    /// or `nil` for `normal` (preserve authored order).
    package func axis(isVerticalWritingMode: Bool = false) -> Axis? {
        switch self {
        case .normal: nil
        case .mostWidth: .width
        case .mostHeight: .height
        case .mostInlineSize: isVerticalWritingMode ? .height : .width
        case .mostBlockSize: isVerticalWritingMode ? .width : .height
        }
    }
}

/// CSS Anchor Positioning 1 §5 `position-visibility`:
/// `always | [ anchors-valid || anchors-visible || no-overflow ]`.
package struct CSSPositionVisibility: OptionSet, Sendable, Equatable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    package static let always = CSSPositionVisibility([])
    package static let anchorsValid = CSSPositionVisibility(rawValue: 1 << 0)
    package static let anchorsVisible = CSSPositionVisibility(rawValue: 1 << 1)
    package static let noOverflow = CSSPositionVisibility(rawValue: 1 << 2)
    package static let initial: CSSPositionVisibility = .anchorsVisible

    package init?(cssValue raw: String) {
        let tokens = splitWhitespace(raw).map(\.asciiLowercased)
        guard !tokens.isEmpty else { return nil }
        if tokens == ["always"] {
            self = .always
            return
        }
        var result: CSSPositionVisibility = []
        for token in tokens {
            let flag: CSSPositionVisibility
            switch token {
            case "anchors-valid": flag = .anchorsValid
            case "anchors-visible": flag = .anchorsVisible
            case "no-overflow": flag = .noOverflow
            default: return nil
            }
            guard !result.contains(flag) else { return nil }
            result.insert(flag)
        }
        self = result
    }

    package static func normalized(_ input: String) -> String? {
        CSSPositionVisibility(cssValue: input)?.cssText
    }

    package var cssText: String {
        guard !isEmpty else { return "always" }
        var parts: [String] = []
        if contains(.anchorsValid) { parts.append("anchors-valid") }
        if contains(.anchorsVisible) { parts.append("anchors-visible") }
        if contains(.noOverflow) { parts.append("no-overflow") }
        return parts.joined(separator: " ")
    }
}

/// CSS Anchor Positioning 1 §4.1.1 `@position-try --name { <declaration-list> }`.
///
/// Only the descriptors in `allowedProperties` (plus their logical and shorthand
/// equivalents: `inset`, `inset-block*`, `inset-inline*`, `margin`, `margin-block*`,
/// `margin-inline*`, logical sizes, and `place-self`) are kept. Declarations marked
/// `!important` are invalid in this rule and ignored.
package struct PositionTryRule: Sendable {
    private enum EntryKey: Sendable, Equatable {
        case physical(String)
        case insetBlockStart
        case insetBlockEnd
        case insetInlineStart
        case insetInlineEnd
        case marginBlockStart
        case marginBlockEnd
        case marginInlineStart
        case marginInlineEnd
        case inlineSize
        case blockSize
        case minInlineSize
        case maxInlineSize
        case minBlockSize
        case maxBlockSize

        func physicalName(containerAxes: CSSWritingModeAxes, selfAxes: CSSWritingModeAxes) -> String {
            func side(isBlock: Bool, isStart: Bool, axes: CSSWritingModeAxes) -> String {
                let isHorizontal = isBlock ? axes.isVertical : !axes.isVertical
                let reversed = isBlock ? axes.isBlockReversed : axes.isInlineReversed
                let atMin = isStart != reversed
                if isHorizontal {
                    return atMin ? "left" : "right"
                } else {
                    return atMin ? "top" : "bottom"
                }
            }
            switch self {
            case .physical(let name): return name
            case .insetBlockStart: return side(isBlock: true, isStart: true, axes: containerAxes)
            case .insetBlockEnd: return side(isBlock: true, isStart: false, axes: containerAxes)
            case .insetInlineStart: return side(isBlock: false, isStart: true, axes: containerAxes)
            case .insetInlineEnd: return side(isBlock: false, isStart: false, axes: containerAxes)
            case .marginBlockStart: return "margin-" + side(isBlock: true, isStart: true, axes: selfAxes)
            case .marginBlockEnd: return "margin-" + side(isBlock: true, isStart: false, axes: selfAxes)
            case .marginInlineStart: return "margin-" + side(isBlock: false, isStart: true, axes: selfAxes)
            case .marginInlineEnd: return "margin-" + side(isBlock: false, isStart: false, axes: selfAxes)
            case .inlineSize: return selfAxes.isVertical ? "height" : "width"
            case .blockSize: return selfAxes.isVertical ? "width" : "height"
            case .minInlineSize: return selfAxes.isVertical ? "min-height" : "min-width"
            case .maxInlineSize: return selfAxes.isVertical ? "max-height" : "max-width"
            case .minBlockSize: return selfAxes.isVertical ? "min-width" : "min-height"
            case .maxBlockSize: return selfAxes.isVertical ? "max-width" : "max-height"
            }
        }
    }

    private struct Entry: Sendable, Equatable {
        let key: EntryKey
        let value: String
    }

    package let name: String
    /// Physical longhand declarations materialized in horizontal-tb LTR (for default inspection).
    package let declarations: [String: String]
    private let entries: [Entry]
    var media: MediaQuery?

    /// The properties that a `@position-try` rule accepts, as physical longhands.
    package static let allowedProperties: Set<String> = [
        "top", "right", "bottom", "left",
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "width", "height", "min-width", "min-height", "max-width", "max-height",
        "align-self", "justify-self", "position-anchor", "position-area",
    ]

    private static let logicalKeyMap: [String: EntryKey] = [
        "inset-block-start": .insetBlockStart,
        "inset-block-end": .insetBlockEnd,
        "inset-inline-start": .insetInlineStart,
        "inset-inline-end": .insetInlineEnd,
        "margin-block-start": .marginBlockStart,
        "margin-block-end": .marginBlockEnd,
        "margin-inline-start": .marginInlineStart,
        "margin-inline-end": .marginInlineEnd,
        "inline-size": .inlineSize,
        "block-size": .blockSize,
        "min-inline-size": .minInlineSize,
        "max-inline-size": .maxInlineSize,
        "min-block-size": .minBlockSize,
        "max-block-size": .maxBlockSize,
    ]

    package init(name: String, declarations: [String: String]) {
        self.name = name
        self.declarations = declarations
        self.entries = declarations.map { Entry(key: .physical($0.key), value: $0.value) }
        self.media = nil
    }

    private init(name: String, entries: [Entry], media: MediaQuery?) {
        self.name = name
        self.entries = entries
        self.declarations = Self.materialize(
            entries,
            containerAxes: .horizontalLTR,
            selfAxes: .horizontalLTR
        )
        self.media = media
    }

    /// Resolves this rule's physical and logical declarations for the given
    /// containing-block and self writing modes, preserving source order.
    package func resolvedDeclarations(
        containerAxes: CSSWritingModeAxes,
        selfAxes: CSSWritingModeAxes
    ) -> [String: String] {
        Self.materialize(entries, containerAxes: containerAxes, selfAxes: selfAxes)
    }

    private static func materialize(
        _ entries: [Entry],
        containerAxes: CSSWritingModeAxes,
        selfAxes: CSSWritingModeAxes
    ) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            let physical = entry.key.physicalName(containerAxes: containerAxes, selfAxes: selfAxes)
            result[physical] = entry.value
        }
        return result
    }

    func mediaMatches(_ width: Double, height: Double?) -> Bool {
        media?.matches(width, height: height) ?? true
    }

    static func parse(prelude: String, body: Substring, media: MediaQuery?) -> PositionTryRule? {
        let keyword = "@position-try"
        guard prelude.asciiLowercased.hasPrefix(keyword) else { return nil }
        let rest = prelude.dropFirst(keyword.count)
        guard rest.first?.isWhitespace == true else { return nil }
        let name = String(rest.trimmingCSSWhitespace())
        guard CSSAnchorName.isDashedIdent(name) else { return nil }

        var entries: [Entry] = []
        for slice in CSSComponentScanner.declarationItems(in: body) {
            guard let colon = CSSComponentScanner.firstTopLevelColon(in: slice) else { continue }
            let rawName = CSSComponentScanner.strippingComments(slice[..<colon])
                .trimmingASCIIWhitespaceSlice()
            guard let unescaped = cssUnescapeIdentifier(rawName) else { continue }
            let property = canonicalCSSProperty(unescaped)
            let raw = CSSComponentScanner.strippingComments(slice[slice.index(after: colon)...])
                .trimmingASCIIWhitespaceSlice()
            guard let parsed = CSSComponentScanner.declarationValue(raw, custom: false),
                !parsed.important
            else { continue }
            let value = parsed.text.trimmingCSSWhitespace()
            guard !value.isEmpty else { continue }
            if let expanded = expandDescriptor(name: property, value: value) {
                entries.append(contentsOf: expanded)
            }
        }
        return PositionTryRule(name: name, entries: entries, media: media)
    }

    private static func expandDescriptor(name: String, value: String) -> [Entry]? {
        let isWide = CSSWideKeyword(value) != nil

        func prepareSingle(_ raw: String, for physicalProperty: String) -> String? {
            if CSSWideKeyword(raw) != nil { return raw.asciiLowercased }
            guard CSSPropertyValue.normalized(raw, for: physicalProperty) != nil else { return nil }
            if raw.utf8.contains(UInt8(ascii: "(")), !containsSubstitutionFunction(raw) {
                guard let cascaded = CSSCascadedValue(raw, for: physicalProperty) else { return nil }
                return cascaded.text
            }
            return raw
        }

        func expandQuad(_ keys: [EntryKey], validationProperty: String) -> [Entry]? {
            if isWide {
                let kw = value.asciiLowercased
                return keys.map { Entry(key: $0, value: kw) }
            }
            let tokens = splitWhitespace(value)
            guard (1...4).contains(tokens.count) else { return nil }
            var prepared: [String] = []
            prepared.reserveCapacity(tokens.count)
            for token in tokens {
                guard let valid = prepareSingle(token, for: validationProperty) else { return nil }
                prepared.append(valid)
            }
            return zip(keys, expandedQuad(prepared)).map { Entry(key: $0.0, value: $0.1) }
        }

        func expandTwoAxis(_ start: EntryKey, _ end: EntryKey, validationProperty: String) -> [Entry]? {
            if isWide {
                let kw = value.asciiLowercased
                return [Entry(key: start, value: kw), Entry(key: end, value: kw)]
            }
            let tokens = splitWhitespace(value)
            guard (1...2).contains(tokens.count) else { return nil }
            guard let first = prepareSingle(tokens[0], for: validationProperty) else { return nil }
            let second: String
            if tokens.count == 2 {
                guard let parsedSecond = prepareSingle(tokens[1], for: validationProperty) else { return nil }
                second = parsedSecond
            } else {
                second = first
            }
            return [Entry(key: start, value: first), Entry(key: end, value: second)]
        }

        switch name {
        case "inset":
            return expandQuad(
                [.physical("top"), .physical("right"), .physical("bottom"), .physical("left")],
                validationProperty: "top"
            )
        case "inset-block":
            return expandTwoAxis(.insetBlockStart, .insetBlockEnd, validationProperty: "top")
        case "inset-inline":
            return expandTwoAxis(.insetInlineStart, .insetInlineEnd, validationProperty: "left")
        case "margin":
            return expandQuad(
                [
                    .physical("margin-top"), .physical("margin-right"),
                    .physical("margin-bottom"), .physical("margin-left"),
                ],
                validationProperty: "margin-top"
            )
        case "margin-block":
            return expandTwoAxis(.marginBlockStart, .marginBlockEnd, validationProperty: "margin-top")
        case "margin-inline":
            return expandTwoAxis(.marginInlineStart, .marginInlineEnd, validationProperty: "margin-left")
        case "place-self":
            if isWide {
                let kw = value.asciiLowercased
                return [
                    Entry(key: .physical("align-self"), value: kw),
                    Entry(key: .physical("justify-self"), value: kw),
                ]
            }
            guard let pair = alignmentValues("place-self", value) else { return nil }
            return [
                Entry(key: .physical("align-self"), value: pair.align),
                Entry(key: .physical("justify-self"), value: pair.justify),
            ]
        default:
            if let logicalKey = logicalKeyMap[name] {
                let validationProperty = logicalKey.physicalName(
                    containerAxes: .horizontalLTR,
                    selfAxes: .horizontalLTR
                )
                guard let prepared = prepareSingle(value, for: validationProperty) else { return nil }
                return [Entry(key: logicalKey, value: prepared)]
            }
            guard allowedProperties.contains(name) else { return nil }
            guard let prepared = prepareSingle(value, for: name) else { return nil }
            return [Entry(key: .physical(name), value: prepared)]
        }
    }

    /// The rules in effect for a viewport. A later rule replaces an earlier one with the same name.
    package static func active(
        _ rules: [PositionTryRule],
        at width: Double,
        height: Double?
    ) -> [String: PositionTryRule] {
        var byName: [String: PositionTryRule] = [:]
        for rule in rules where rule.mediaMatches(width, height: height) {
            byName[rule.name] = rule
        }
        return byName
    }
}
