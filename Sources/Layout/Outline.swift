import CoreGraphics
import DOM
import Graphics

/// Accumulates author outlines separately from layout. An outline is ink
/// overflow, so recording and painting it never changes box geometry.
struct OutlineCollector {
    private struct Style {
        let width: Double
        let offset: Double
        let color: Color
        let radius: Double
    }

    /// Explicit outlines replace the host's fallback focus ring, including
    /// `none` and zero-width declarations that intentionally suppress it.
    private(set) var overridesNativeFocus = Set<ObjectIdentifier>()
    private var styles: [ObjectIdentifier: Style] = [:]
    private var boxes: [ObjectIdentifier: CGRect] = [:]
    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var order: [ObjectIdentifier] = []

    mutating func register(_ box: Box, rect: CGRect, scale: Double) {
        let id = ObjectIdentifier(box.node)
        guard let style = Self.style(for: box, scale: scale) else {
            if Self.overridesNativeFocus(box) { overridesNativeFocus.insert(id) }
            return
        }
        if styles[id] == nil { order.append(id) }
        styles[id] = style
        if !rect.isEmpty { boxes[id] = rect }
        overridesNativeFocus.insert(id)
    }

    mutating func record(_ fragment: CGRect, for node: Node) {
        guard !fragment.isEmpty else { return }
        // Inline layout records the deepest element that owns the shaped text.
        // Every ancestor may own an outline, so retain the fragment while the
        // walk is already bounded by the DOM tree depth.
        for owner in node.elementAncestors {
            fragments[ObjectIdentifier(owner), default: []].append(fragment)
        }
    }

    func append(to commands: inout [DrawCommand], scale: Double) {
        for id in order {
            guard let style = styles[id] else { continue }
            let shapes = fragments[id]?.isEmpty == false ? fragments[id]! : [boxes[id]].compactMap { $0 }
            for shape in shapes {
                let inset = style.offset + style.width / 2
                let outline = shape.insetBy(dx: -inset, dy: -inset)
                guard !outline.isEmpty else { continue }
                let radius = max(0, min(style.radius + inset, min(outline.width, outline.height) / 2))
                commands.append(.stroke(outline.snapped(to: scale), style.color, width: style.width, radius: radius))
            }
        }
    }

    private static func style(for box: Box, scale: Double) -> Style? {
        guard box["outline-style"].lowercased() == "solid" else { return nil }
        let width = outlineWidth(box, scale: scale)
        guard width > 0 else { return nil }
        let offset = box.lengths.resolve(box["outline-offset"], basis: box.frame.width) ?? 0
        let color = box["outline-color"].lowercased() == "currentcolor"
            ? box.color : parseColor(box["outline-color"]) ?? box.color
        guard color.w > 0 else { return nil }
        let radius = min(min(box.frame.width, box.frame.height) / 2,
                         box.value("border-radius", box.frame.width) ?? 0)
        return Style(width: width, offset: offset, color: color, radius: radius)
    }

    private static func outlineWidth(_ box: Box, scale: Double) -> Double {
        switch box["outline-width"].lowercased() {
        case "thin": return 1
        case "medium", "": return 3
        case "thick": return 5
        default:
            guard let value = box.lengths.resolve(box["outline-width"], basis: 0), value > 0 else { return 0 }
            return max(1 / scale, floor(value * scale) / scale)
        }
    }

    private static func overridesNativeFocus(_ box: Box) -> Bool {
        switch box["outline-style"].lowercased() {
        case "none": return true
        case "solid": return true
        default: return false
        }
    }
}
