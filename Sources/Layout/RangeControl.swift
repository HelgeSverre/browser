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
    private var usesNativeAppearance: Bool {
        self["appearance"].lowercased() != "none" && self["-webkit-appearance"].lowercased() != "none"
    }

    var usesNativeRange: Bool {
        node.isRangeInput && usesNativeAppearance
    }

    var usesNativeProgress: Bool {
        node.namespace == .html && node.tag == "progress" && usesNativeAppearance
    }

    var usesNativeMeter: Bool {
        node.namespace == .html && node.tag == "meter" && usesNativeAppearance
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

    private var explicitControlAccent: Color? {
        let specified = self["accent-color"]
        guard !specified.isEmpty, specified.lowercased() != "auto",
            let accent = parseColor(specified, currentColor: color)
        else { return nil }
        // Accents on native widgets are opaque. Composite authored alpha over the canvas.
        let opaque = accent * accent.w + Color(repeating: 1 - accent.w)
        return Color(opaque.x, opaque.y, opaque.z, 1)
    }

    var controlAccent: Color {
        explicitControlAccent ?? Color(0, 0.46, 1, 1)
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

    func paintProgress(in bounds: CGRect, commands: inout [DrawCommand]) {
        guard let track = barTrack(in: bounds) else { return }
        let radius = track.height / 2
        commands.append(.fill(track, Color(0.87, 0.87, 0.87, 1), radius: radius))
        let accent = controlAccent
        guard let rawValue = node["value"] else {
            // Indeterminate <progress>: deterministic accent segment inside the track.
            let width = track.width * 0.3
            let bar = CGRect(
                x: track.minX + (track.width - width) / 2,
                y: track.minY,
                width: width,
                height: track.height
            )
            commands.append(.fill(bar, accent, radius: min(radius, width / 2)))
            return
        }
        // HTML §4.10.13: max defaults to 1 (when missing/invalid/<=0); value defaults to 0.
        let parsedMax = htmlFloat(node["max"])
        let maximum = parsedMax.flatMap { $0 > 0 ? $0 : nil } ?? 1
        let value = min(maximum, max(0, htmlFloat(rawValue) ?? 0))
        let fraction = value / maximum
        guard fraction > 0 else { return }
        let width = track.width * fraction
        let rightToLeft = self["direction"].lowercased() == "rtl"
        let bar = CGRect(
            x: rightToLeft ? track.maxX - width : track.minX,
            y: track.minY,
            width: width,
            height: track.height
        )
        commands.append(.fill(bar, accent, radius: min(radius, width / 2)))
    }

    func paintMeter(in bounds: CGRect, commands: inout [DrawCommand]) {
        guard let track = barTrack(in: bounds) else { return }
        let radius = track.height / 2
        commands.append(.fill(track, Color(0.87, 0.87, 0.87, 1), radius: radius))
        let meter = MeterState(node: node)
        guard meter.fraction > 0 else { return }
        let ink =
            explicitControlAccent
            ?? {
                switch meter.region {
                case .optimum: Color(0.18, 0.67, 0.30, 1)
                case .suboptimum: Color(0.95, 0.68, 0.08, 1)
                case .evenLessGood: Color(0.88, 0.24, 0.22, 1)
                }
            }()
        let width = track.width * meter.fraction
        let rightToLeft = self["direction"].lowercased() == "rtl"
        let bar = CGRect(
            x: rightToLeft ? track.maxX - width : track.minX,
            y: track.minY,
            width: width,
            height: track.height
        )
        commands.append(.fill(bar, ink, radius: min(radius, width / 2)))
    }

    private func barTrack(in bounds: CGRect) -> CGRect? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let height = min(bounds.height, max(6, bounds.height * 0.75))
        return CGRect(x: bounds.minX, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }
}

private struct MeterState {
    enum Region {
        case optimum, suboptimum, evenLessGood
    }

    let fraction: Double
    let region: Region

    /// HTML §4.10.14 clamping and region classification for `<meter>`.
    init(node: Node) {
        let minimum = htmlFloat(node["min"]) ?? 0
        let rawMax = htmlFloat(node["max"]) ?? max(1, minimum)
        let maximum = max(minimum, rawMax)
        let value = min(maximum, max(minimum, htmlFloat(node["value"]) ?? 0))
        let low = min(maximum, max(minimum, htmlFloat(node["low"]) ?? minimum))
        let high = min(maximum, max(low, htmlFloat(node["high"]) ?? maximum))
        let optimum = min(maximum, max(minimum, htmlFloat(node["optimum"]) ?? (minimum + maximum) / 2))
        fraction = maximum > minimum ? (value - minimum) / (maximum - minimum) : 0
        if optimum < low {
            if value <= low {
                region = .optimum
            } else if value <= high {
                region = .suboptimum
            } else {
                region = .evenLessGood
            }
        } else if optimum > high {
            if value >= high {
                region = .optimum
            } else if value >= low {
                region = .suboptimum
            } else {
                region = .evenLessGood
            }
        } else {
            region = value >= low && value <= high ? .optimum : .suboptimum
        }
    }
}

private func htmlFloat(_ raw: String?) -> Double? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
        let value = Double(trimmed), value.isFinite
    else { return nil }
    return value
}
