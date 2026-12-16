import AppKit
import Interface
import Profile
import Workspace

/// The one place where the model's colour names meet the kit's. The libraries cannot import one
/// another, so each declares its own list and these switches keep them in step.
@MainActor
enum ThemeBridge {
    nonisolated static func hue(_ color: GroupColor) -> Hue {
        switch color {
        case .blue: .blue
        case .orange: .orange
        case .green: .green
        case .purple: .purple
        case .pink: .pink
        case .teal: .teal
        }
    }

    nonisolated static func hue(_ accent: Settings.Accent) -> Hue {
        switch accent {
        case .blue: .blue
        case .orange: .orange
        case .green: .green
        case .purple: .purple
        case .pink: .pink
        case .teal: .teal
        }
    }

    /// The application appearance for a colour mode. Nil follows the system.
    static func appearance(for mode: Settings.ColorMode) -> NSAppearance? {
        switch mode {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }

    /// Windows, panels, the field editor and menus all inherit the application appearance.
    static func apply(_ mode: Settings.ColorMode) {
        NSApplication.shared.appearance = appearance(for: mode)
    }

    /// The colour mode a launch argument such as `--appearance=light` asks for.
    nonisolated static func colorMode(in arguments: [String]) -> Settings.ColorMode {
        let prefix = "--appearance="
        let value = arguments.last { $0.hasPrefix(prefix) }?.dropFirst(prefix.count)
        return value.flatMap { Settings.ColorMode(rawValue: String($0)) } ?? .system
    }

    /// Make a theme root the window's content view, so every kit view below it finds the accent.
    @discardableResult
    static func installRoot(in window: NSWindow, accent: Settings.Accent = .blue) -> ThemeRoot {
        let root = ThemeRoot(accent: hue(accent), frame: window.contentLayoutRect)
        window.contentView = root
        return root
    }
}
