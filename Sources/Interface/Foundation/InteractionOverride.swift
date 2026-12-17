import AppKit

/// The pointer and keyboard condition of a component. Setting one on a component replaces its live
/// condition, so a gallery or a test can show any state without a pointer.
public struct InteractionOverride: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let hovered = InteractionOverride(rawValue: 1 << 0)
    public static let pressed = InteractionOverride(rawValue: 1 << 1)
    public static let focused = InteractionOverride(rawValue: 1 << 2)
    public static let disabled = InteractionOverride(rawValue: 1 << 3)
}
