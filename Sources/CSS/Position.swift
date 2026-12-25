import CoreGraphics

/// CSS Values §8.3. Keep the original units until the image has a concrete size.
package struct CSSPosition {
    private struct Coordinate {
        let edge: String?
        let offset: String?

        var horizontal: Bool { edge == "left" || edge == "right" }
        var vertical: Bool { edge == "top" || edge == "bottom" }
        var text: String { [edge, offset].compactMap { $0 }.joined(separator: " ") }

        /// The distance from the left or top edge.
        var length: String {
            let distance = offset.map { cssNumber($0) == 0 ? "0px" : $0 }
            switch edge {
            case "center": return "50%"
            case "right", "bottom": return distance.map { "calc(100% - \($0))" } ?? "100%"
            default: return distance ?? "0%"
            }
        }

        func resolve(_ basis: Double, lengths: CSSLength) -> Double? {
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
    }

    private let x: Coordinate
    private let y: Coordinate

    package init?(_ components: [String], background: Bool = false) {
        guard (1...4).contains(components.count), components.count != 3 || background else { return nil }
        let edgeOffsets = components.count > 2
        var words = components[...]
        func coordinate() -> Coordinate? {
            guard let token = words.popFirst() else { return nil }
            let edge = token.lowercased()
            switch edge {
            case "left", "right", "top", "bottom":
                if edgeOffsets, let offset = words.first, CSSLength.accepts(offset) {
                    words.removeFirst()
                    return Coordinate(edge: edge, offset: offset)
                }
                return Coordinate(edge: edge, offset: nil)
            case "center":
                return Coordinate(edge: edge, offset: nil)
            default:
                guard !edgeOffsets, CSSLength.accepts(token) else { return nil }
                return Coordinate(edge: nil, offset: token)
            }
        }
        guard var first = coordinate() else { return nil }
        var second = Coordinate(edge: "center", offset: nil)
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

    var lengths: (x: String, y: String) { (x.length, y.length) }

    package func resolve(in space: CGSize, lengths: CSSLength) -> CGPoint? {
        guard let x = x.resolve(space.width, lengths: lengths),
            let y = y.resolve(space.height, lengths: lengths)
        else { return nil }
        return CGPoint(x: x, y: y)
    }
}
