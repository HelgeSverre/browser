import CSS
import DOM
import Foundation
import JavaScript
import Layout

struct IntersectionMargin {
    private struct Offset {
        let value: Double
        let percent: Bool

        func resolve(_ width: Double) -> Double {
            percent ? width * (value / 100) : value
        }
    }

    private let sides: [Offset]
    var isZero: Bool { sides.allSatisfy { $0.value == 0 } }
    var description: String {
        sides.map { JSValue.number($0.value).description + ($0.percent ? "%" : "px") }.joined(separator: " ")
    }

    init(_ source: String) throws {
        let invalid = JSHostException("SyntaxError", "Expected up to four absolute lengths or percentages")
        let parts = source.split(
            maxSplits: 4,
            whereSeparator: { " \t\n\r\u{c}".contains($0) || $0 == "\r\n" }
        )
        guard parts.count <= 4 else { throw invalid }
        let lengths = CSSLength(fontSize: 0, viewport: .zero)
        var offsets = try parts.map { token -> Offset in
            if token.hasSuffix("%"), let value = cssNumber(String(token.dropLast())) {
                return Offset(value: value, percent: true)
            }
            let unit = token.suffix(2).lowercased()
            let count = token.last?.lowercased() == "q" ? 1 : 2
            guard count == 1 || ["px", "in", "mm", "cm", "pt", "pc"].contains(unit),
                cssNumber(String(token.dropLast(count))) != nil,
                case .length(let value) = lengths.evaluate(String(token), basis: 0)
            else { throw invalid }
            return Offset(value: value, percent: false)
        }
        if offsets.isEmpty { offsets.append(Offset(value: 0, percent: false)) }
        if offsets.count == 1 { offsets.append(offsets[0]) }
        if offsets.count == 2 { offsets.append(offsets[0]) }
        if offsets.count == 3 { offsets.append(offsets[1]) }
        sides = offsets
    }

    func bounds(in viewport: CGSize) -> CGRect {
        // Both horizontal and vertical percentages use the original root width.
        let top = sides[0].resolve(viewport.width)
        let right = sides[1].resolve(viewport.width)
        let bottom = sides[2].resolve(viewport.width)
        let left = sides[3].resolve(viewport.width)
        return CGRect(
            x: -left,
            y: -top,
            width: max(0, viewport.width + left + right),
            height: max(0, viewport.height + top + bottom)
        )
    }
}

/// A paint snapshot holds only geometry and the target. JavaScript wrappers
/// are created later, in the document task or when script takes the records.
struct IntersectionSample {
    let target: Node
    let time: Double
    let root: CGRect
    let bounds: CGRect
    let intersection: CGRect
    let intersects: Bool
    let ratio: Double

    init(target: Node, time: Double, root: CGRect, layout: LayoutResult) {
        self.target = target
        self.time = time
        self.root = root
        let id = ObjectIdentifier(target)
        guard let rect = layout.frames[id] else {
            bounds = .zero
            intersection = .zero
            intersects = false
            ratio = 0
            return
        }
        bounds = rect
        let overlap = Self.overlap(rect, root)
        intersects = !overlap.isNull
        let clipped = layout.ancestorClips[id].map { Self.overlap(overlap, $0) } ?? overlap
        intersection = clipped.isNull ? .zero : clipped
        let area = rect.width * rect.height
        ratio = area > 0 ? intersection.width * intersection.height / area : (intersects ? 1 : 0)
    }

    // Retain the location of an edge contact, even when its area is zero.
    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGRect {
        guard !a.isNull, !b.isNull else { return .null }
        let x = max(a.minX, b.minX)
        let y = max(a.minY, b.minY)
        let right = min(a.maxX, b.maxX)
        let bottom = min(a.maxY, b.maxY)
        guard x <= right, y <= bottom else { return .null }
        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }
}
