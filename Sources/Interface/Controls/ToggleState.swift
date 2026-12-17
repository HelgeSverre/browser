import AppKit

/// The state of a control that is on or off.
public struct ToggleState: Hashable, Sendable {
    public var isOn: Bool
    public var interaction: InteractionOverride

    public init(isOn: Bool = false, interaction: InteractionOverride = []) {
        self.isOn = isOn
        self.interaction = interaction
    }
}
