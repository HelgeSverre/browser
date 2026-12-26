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
