import CSS
import DOM
import Foundation
import Graphics

struct RangeControl {
    static let defaultSize = CGSize(width: 129, height: 16)

    let value: RangeInputValue
    let rightToLeft: Bool
    let disabled: Bool
    let accent: Color

    func paint(in bounds: CGRect, commands: inout [DrawCommand]) {
        let diameter = min(bounds.width, bounds.height, Self.defaultSize.height)
        guard diameter > 0 else { return }
        let radius = diameter / 2
        let left = bounds.minX + radius
        let travel = bounds.width - diameter
        let fraction = value.fraction
        let center = left + travel * (rightToLeft ? 1 - fraction : fraction)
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
        node.namespace == .html && node.tag == "input" && node["type"]?.asciiLowercased == "range"
            && self["appearance"].lowercased() != "none"
    }

    var nativeControlSize: CGSize? {
        if usesNativeRange { return RangeControl.defaultSize }
        return nativeCheckable == nil ? nil : CGSize(width: 13, height: 13)
    }

    var controlAccent: Color {
        let specified = self["accent-color"]
        let accent =
            specified.lowercased() == "currentcolor" ? color : parseColor(specified) ?? Color(0, 0.46, 1, 1)
        // Accents on native widgets are opaque. Composite authored alpha over the canvas.
        let opaque = accent * accent.w + Color(repeating: 1 - accent.w)
        return Color(opaque.x, opaque.y, opaque.z, 1)
    }

    func paintRange(in bounds: CGRect, commands: inout [DrawCommand]) {
        RangeControl(
            value: RangeInputValue(
                minimum: node["min"],
                maximum: node["max"],
                value: node["value"],
                step: node["step"]
            ),
            rightToLeft: self["direction"].lowercased() == "rtl",
            disabled: node.isDisabledFormControl,
            accent: controlAccent
        )
        .paint(in: bounds, commands: &commands)
    }
}
