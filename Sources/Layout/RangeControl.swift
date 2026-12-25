import CSS
import DOM
import Foundation
import Graphics

/// Both paint and pointer input use the thumb's center-to-center travel.
package struct RangeGeometry {
    let bounds: CGRect
    package let rightToLeft: Bool

    var diameter: Double { min(bounds.width, bounds.height, RangeControl.defaultSize.height) }
    private var start: Double { bounds.minX + diameter / 2 }
    private var travel: Double { bounds.width - diameter }

    func center(at fraction: Double) -> Double {
        start + travel * (rightToLeft ? 1 - fraction : fraction)
    }

    package func grabOffset(at x: Double, fraction: Double) -> Double? {
        let offset = x - center(at: fraction)
        return abs(offset) <= diameter / 2 ? offset : nil
    }

    package func fraction(at x: Double) -> Double? {
        guard travel > 0, x.isFinite else { return nil }
        let position = (x - start) / travel
        return rightToLeft ? 1 - position : position
    }
}

extension ClientBox {
    package func rangeGeometry(scale: Double) -> RangeGeometry? {
        guard let box = control, box.node.isRangeInput, let frame = rects.first else { return nil }
        return box.rangeGeometry(in: box.contentBox(in: frame).snapped(to: scale))
    }
}

struct RangeControl {
    static let defaultSize = CGSize(width: 129, height: 16)

    let value: RangeInputValue
    let geometry: RangeGeometry
    let disabled: Bool
    let accent: Color

    func paint(commands: inout [DrawCommand]) {
        let bounds = geometry.bounds
        let rightToLeft = geometry.rightToLeft
        let diameter = geometry.diameter
        guard diameter > 0 else { return }
        let radius = diameter / 2
        let fraction = value.fraction
        let center = geometry.center(at: fraction)
        let trackHeight = min(6, diameter)
        let track = CGRect(
            x: bounds.minX,
            y: bounds.midY - trackHeight / 2,
            width: bounds.width,
            height: trackHeight
        )

        let trackColor = disabled ? Color(0.9, 0.9, 0.9, 1) : Color(0.83, 0.83, 0.83, 1)
        let ink = disabled ? Color(0.62, 0.62, 0.62, 1) : accent
        commands.append(.fill(track, trackColor, radius: trackHeight / 2))
        if fraction > 0 {
            let progress = CGRect(
                x: rightToLeft ? center : track.minX,
                y: track.minY,
                width: rightToLeft ? track.maxX - center : center - track.minX,
                height: track.height
            )
            commands.append(.fill(progress, ink, radius: trackHeight / 2))
        }
        let thumb = CGRect(x: center - radius, y: bounds.midY - radius, width: diameter, height: diameter)
        commands.append(.fill(thumb, ink, radius: radius))
    }
}

extension Box {
    var usesNativeRange: Bool {
        node.isRangeInput && self["appearance"].lowercased() != "none"
    }

    var nativeControlSize: CGSize? {
        if usesNativeRange { return RangeControl.defaultSize }
        if nativeCheckable != nil { return CGSize(width: 13, height: 13) }
        guard node.namespace == .html, node.tag == "input" else { return nil }
        switch node.inputType {
        case "color":
            return CGSize(width: 38, height: 19)
        case "file":
            return CGSize(width: (zeroAdvance * 34).rounded(), height: textControlLineHeight + 6)
        case "number":
            return CGSize(width: textControlWidth, height: textControlHeight)
        case "date":
            return CGSize(width: (zeroAdvance * 17).rounded(), height: textControlLineHeight)
        case "time":
            return CGSize(width: (zeroAdvance * 13).rounded(), height: textControlLineHeight)
        case "month":
            return CGSize(width: (zeroAdvance * 20).rounded(), height: textControlLineHeight)
        case "week":
            return CGSize(width: (zeroAdvance * 18).rounded(), height: textControlLineHeight)
        case "datetime-local":
            return CGSize(width: (zeroAdvance * 26).rounded(), height: textControlLineHeight)
        default:
            return nil
        }
    }

    /// HTML `<progress>` and `<meter>` widgets do not lay out fallback DOM children.
    var hidesElementChildren: Bool {
        node.namespace == .html && (node.tag == "progress" || node.tag == "meter")
    }

    var controlAccent: Color {
        let specified = self["accent-color"]
        let accent =
            specified.lowercased() == "currentcolor" ? color : parseColor(specified) ?? Color(0, 0.46, 1, 1)
        // Accents on native widgets are opaque. Composite authored alpha over the canvas.
        let opaque = accent * accent.w + Color(repeating: 1 - accent.w)
        return Color(opaque.x, opaque.y, opaque.z, 1)
    }

    func rangeGeometry(in bounds: CGRect) -> RangeGeometry {
        RangeGeometry(bounds: bounds, rightToLeft: self["direction"].lowercased() == "rtl")
    }

    func paintRange(in bounds: CGRect, commands: inout [DrawCommand]) {
        RangeControl(
            value: node.rangeValue,
            geometry: rangeGeometry(in: bounds),
            disabled: node.isDisabledFormControl,
            accent: controlAccent
        )
        .paint(commands: &commands)
    }
}
