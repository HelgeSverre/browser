import CSS
import Foundation
import Graphics

extension Box {
    // The control supplies two independent default dimensions. Author sizing
    // on one axis does not establish an aspect ratio for the other.
    var radioDiameter: Double? {
        guard node.tag == "input", node["type"]?.lowercased() == "radio",
            self["appearance"] != "none", self["-webkit-appearance"] != "none"
        else { return nil }
        return 13
    }

    func paintRadio(in bounds: CGRect, commands: inout [DrawCommand]) {
        let radius = min(bounds.width, bounds.height) / 2
        guard radius > 0 else { return }
        let checked = node["checked"] != nil
        let disabled = node["disabled"] != nil
        let accent = parseColor(self["accent-color"]) ?? Color(0, 0.46, 1, 1)
        let ink = disabled ? Color(0.75, 0.75, 0.75, 1) : checked ? accent : Color(0.46, 0.46, 0.46, 1)
        let circle = CGRect(
            x: bounds.midX - radius,
            y: bounds.midY - radius,
            width: radius * 2,
            height: radius * 2
        )
        commands.append(.fill(circle, Color(repeating: 1), radius: radius))
        commands.append(.stroke(circle, ink, width: min(1, radius), radius: radius))
        if checked {
            let dot = circle.insetBy(dx: radius / 2, dy: radius / 2)
            commands.append(.fill(dot, ink, radius: radius / 2))
        }
    }
}
