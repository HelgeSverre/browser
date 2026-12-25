/// How a group combines with its backdrop (Compositing and Blending 1 §9 and Level 2). The raw values
/// select a formula in the Metal shader.
package enum BlendMode: UInt32, CaseIterable, Sendable {
    case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn, hardLight, softLight,
        difference, exclusion, hue, saturation, color, luminosity, plusLighter

    package var name: String {
        switch self {
        case .normal: "normal"
        case .multiply: "multiply"
        case .screen: "screen"
        case .overlay: "overlay"
        case .darken: "darken"
        case .lighten: "lighten"
        case .colorDodge: "color-dodge"
        case .colorBurn: "color-burn"
        case .hardLight: "hard-light"
        case .softLight: "soft-light"
        case .difference: "difference"
        case .exclusion: "exclusion"
        case .hue: "hue"
        case .saturation: "saturation"
        case .color: "color"
        case .luminosity: "luminosity"
        case .plusLighter: "plus-lighter"
        }
    }

    package init?(name: String) {
        guard let mode = Self.allCases.first(where: { $0.name == name }) else { return nil }
        self = mode
    }
}

extension DrawCommand {
    /// Whether the command mixes with the content below it in its group.
    package var isBlended: Bool {
        if case .group(_, let effects, _) = self {
            return effects.blendMode != .normal || effects.backdrop != nil
        }
        return false
    }
}
