import AppKit

public enum Scheme: Sendable, CaseIterable {
    case dark, light

    /// The scheme an AppKit appearance stands for.
    public init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    /// The AppKit appearance that selects this scheme for a view or window.
    public var appearance: NSAppearance {
        NSAppearance(named: self == .dark ? .darkAqua : .aqua)!
    }
}
