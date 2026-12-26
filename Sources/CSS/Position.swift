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

    private enum ColumnDirection: Sendable, Equatable {
        case physical
        case container
        case selfBox
    }

    private enum TokenKind {
        case shared(Track)
        case physicalX(Track, ColumnDirection)
        case physicalY(Track)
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
            case "top", "y-start", "self-y-start": .physicalY(.start)
            case "bottom", "y-end", "self-y-end": .physicalY(.end)
            case "span-top", "span-y-start", "span-self-y-start": .physicalY(.spanStart)
            case "span-bottom", "span-y-end", "span-self-y-end": .physicalY(.spanEnd)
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

    package let row: Track
    package let column: Track
    private let columnDirection: ColumnDirection
    package let serialized: String

    package init?(_ input: String) {
        let tokens = splitWhitespace(input.asciiLowercased)
        guard (1...2).contains(tokens.count) else { return nil }
        let kinds = tokens.compactMap(TokenKind.parse)
        guard kinds.count == tokens.count else { return nil }

        let parsedRow: Track
        let parsedColumn: Track
        let parsedDirection: ColumnDirection
        let canonical: String

        if kinds.count == 1 {
            switch kinds[0] {
            case .shared(let track):
                parsedRow = track
                parsedColumn = track
                parsedDirection = .physical
            case .physicalX(let track, let direction):
                parsedRow = .spanAll
                parsedColumn = track
                parsedDirection = direction
            case .physicalY(let track), .logicalBlock(let track), .selfLogicalBlock(let track):
                parsedRow = track
                parsedColumn = .spanAll
                parsedDirection = .physical
            case .logicalInline(let track):
                parsedRow = .spanAll
                parsedColumn = track
                parsedDirection = .container
            case .selfLogicalInline(let track):
                parsedRow = .spanAll
                parsedColumn = track
                parsedDirection = .selfBox
            case .logicalBoth(let track):
                parsedRow = track
                parsedColumn = track
                parsedDirection = .container
            case .selfLogicalBoth(let track):
                parsedRow = track
                parsedColumn = track
                parsedDirection = .selfBox
            }
            canonical = tokens[0]
        } else {
            switch (kinds[0], kinds[1]) {
            case (.shared(let first), .shared(let second)):
                parsedRow = first
                parsedColumn = second
                parsedDirection = .physical
                canonical = first == second ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.physicalY(let y), .physicalX(let x, let dir)),
                (.physicalX(let x, let dir), .physicalY(let y)):
                parsedRow = y
                parsedColumn = x
                parsedDirection = dir
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.logicalBlock(let b), .logicalInline(let i)),
                (.logicalInline(let i), .logicalBlock(let b)):
                parsedRow = b
                parsedColumn = i
                parsedDirection = .container
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.selfLogicalBlock(let b), .selfLogicalInline(let i)),
                (.selfLogicalInline(let i), .selfLogicalBlock(let b)):
                parsedRow = b
                parsedColumn = i
                parsedDirection = .selfBox
                canonical = "\(tokens[0]) \(tokens[1])"
            case (.logicalBoth(let b), .logicalBoth(let i)):
                parsedRow = b
                parsedColumn = i
                parsedDirection = .container
                canonical = b == i ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.selfLogicalBoth(let b), .selfLogicalBoth(let i)):
                parsedRow = b
                parsedColumn = i
                parsedDirection = .selfBox
                canonical = b == i ? tokens[0] : "\(tokens[0]) \(tokens[1])"
            case (.shared(let s), let other), (let other, .shared(let s)):
                let otherIsFirst: Bool
                if case .shared = kinds[0] { otherIsFirst = false } else { otherIsFirst = true }
                let otherToken = otherIsFirst ? tokens[0] : tokens[1]
                switch other {
                case .physicalX(let x, let dir):
                    parsedRow = s
                    parsedColumn = x
                    parsedDirection = dir
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .physicalY(let y), .logicalBlock(let y), .selfLogicalBlock(let y):
                    parsedRow = y
                    parsedColumn = s
                    parsedDirection = .physical
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .logicalInline(let i):
                    parsedRow = s
                    parsedColumn = i
                    parsedDirection = .container
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .selfLogicalInline(let i):
                    parsedRow = s
                    parsedColumn = i
                    parsedDirection = .selfBox
                    canonical = s == .spanAll ? otherToken : "\(tokens[0]) \(tokens[1])"
                case .logicalBoth(let t):
                    parsedRow = otherIsFirst ? t : s
                    parsedColumn = otherIsFirst ? s : t
                    parsedDirection = .container
                    canonical = "\(tokens[0]) \(tokens[1])"
                case .selfLogicalBoth(let t):
                    parsedRow = otherIsFirst ? t : s
                    parsedColumn = otherIsFirst ? s : t
                    parsedDirection = .selfBox
                    canonical = "\(tokens[0]) \(tokens[1])"
                case .shared:
                    return nil
                }
            default:
                return nil
            }
        }

        self.row = parsedRow
        self.column = parsedColumn
        self.columnDirection = parsedDirection
        self.serialized = canonical
    }

    package static func normalized(_ input: String) -> String? {
        let trimmed = input.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.asciiLowercased == "none" { return "none" }
        return CSSPositionArea(trimmed)?.serialized
    }

    /// Computes the position-area modified containing block and anchor-facing
    /// default alignment inside `containingBlock` for `anchor` (both in the
    /// same coordinate space, horizontal writing mode).
    package func resolve(
        in containingBlock: CGRect,
        anchor: CGRect,
        containerRTL: Bool,
        selfRTL: Bool
    ) -> (area: CGRect, justifySelf: String, alignSelf: String) {
        let reverseColumn =
            switch columnDirection {
            case .physical: false
            case .container: containerRTL
            case .selfBox: selfRTL
            }
        let rowRange = row.range()
        let colRange = column.range(reversed: reverseColumn)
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
}

/// CSS Anchor Positioning 1 §4.1 `<try-tactic>`: `flip-block || flip-inline || flip-start`.
package enum CSSPositionTryTactic: String, Sendable, Equatable {
    case flipBlock = "flip-block"
    case flipInline = "flip-inline"
    case flipStart = "flip-start"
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
/// Only the descriptors in `allowedProperties` are kept. Declarations marked
/// `!important` are invalid in this rule and ignored. Logical sizes and insets
/// are stored as the physical longhands the cascade uses.
package struct PositionTryRule: Sendable {
    package let name: String
    package let declarations: [String: String]
    var media: MediaQuery?

    /// The properties that a `@position-try` rule accepts, as physical longhands.
    package static let allowedProperties: Set<String> = [
        "top", "right", "bottom", "left",
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "width", "height", "min-width", "min-height", "max-width", "max-height",
        "align-self", "justify-self", "position-anchor", "position-area",
    ]

    private static let logicalSizes = [
        "inline-size": "width", "block-size": "height",
        "min-inline-size": "min-width", "max-inline-size": "max-width",
        "min-block-size": "min-height", "max-block-size": "max-height",
    ]

    package init(name: String, declarations: [String: String]) {
        self.name = name
        self.declarations = declarations
        self.media = nil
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
        var declarations: [String: String] = [:]
        for declaration in CSSParser.declarations(String(body)) where !declaration.important {
            let property = logicalSizes[declaration.name] ?? declaration.name
            guard allowedProperties.contains(property) else { continue }
            let value = declaration.value.trimmingCSSWhitespace()
            guard !value.isEmpty, validates(value, for: property) else { continue }
            declarations[property] = value
        }
        var rule = PositionTryRule(name: name, declarations: declarations)
        rule.media = media
        return rule
    }

    private static func validates(_ value: String, for property: String) -> Bool {
        switch property {
        case "position-area": CSSPositionArea.normalized(value) != nil
        case "position-anchor": CSSPositionAnchor.normalized(value) != nil
        default: true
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
