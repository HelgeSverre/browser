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

    func expanding(_ rect: CGRect, also margin: IntersectionMargin? = nil) -> CGRect {
        // Resolve both sets of percentages against the original, undilated width.
        func offset(_ index: Int) -> Double {
            sides[index].resolve(rect.width) + (margin?.sides[index].resolve(rect.width) ?? 0)
        }
        let top = offset(0)
        let right = offset(1)
        let bottom = offset(2)
        let left = offset(3)
        return CGRect(
            x: rect.minX - left,
            y: rect.minY - top,
            width: max(0, rect.width + left + right),
            height: max(0, rect.height + top + bottom)
        )
    }
}

struct IntersectionRoot {
    let id: ObjectIdentifier?
    let bounds: CGRect
    let clip: CGRect
    let scrollMargin: IntersectionMargin

    init(
        node: Node?,
        viewport: CGSize,
        layout: LayoutResult,
        margin: IntersectionMargin,
        scrollMargin: IntersectionMargin
    ) {
        id = node.map(ObjectIdentifier.init)
        self.scrollMargin = scrollMargin
        let rect: CGRect
        let scrollable: Bool
        if let id {
            guard let frame = layout.frames[id] else {
                bounds = .zero
                clip = .null
                return
            }
            (rect, scrollable) = layout.ancestorClips.root(id, frame: frame)
        } else {
            rect = CGRect(origin: .zero, size: viewport)
            scrollable = true
        }
        // scrollMargin changes the effective clip, not the reported rootBounds.
        bounds = margin.expanding(rect)
        clip = scrollable && !scrollMargin.isZero ? margin.expanding(rect, also: scrollMargin) : bounds
    }

    func clip(for target: ObjectIdentifier, in layout: LayoutResult) -> CGRect? {
        guard !clip.isNull else { return nil }
        if id == nil && scrollMargin.isZero {
            return layout.ancestorClips[target].map { clip.intersection($0) } ?? clip
        }
        let ancestors = layout.ancestorClips.clip(for: target, within: id) {
            scrollMargin.expanding($0)
        }
        return ancestors.map { clip.intersection($0) }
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

    init(target: Node, time: Double, root: IntersectionRoot, layout: LayoutResult) {
        self.target = target
        self.time = time
        let id = ObjectIdentifier(target)
        guard let rect = layout.frames[id], let clip = root.clip(for: id, in: layout) else {
            self.root = .zero
            bounds = .zero
            intersection = .zero
            intersects = false
            ratio = 0
            return
        }
        self.root = root.bounds
        bounds = rect
        let overlap = rect.intersection(clip)
        intersects = !overlap.isNull
        intersection = intersects ? overlap : .zero
        let area = rect.width * rect.height
        ratio = area > 0 ? intersection.width * intersection.height / area : (intersects ? 1 : 0)
    }
}
