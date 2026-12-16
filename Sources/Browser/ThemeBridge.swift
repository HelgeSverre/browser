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

    /// The colour mode a launch argument such as `--appearance=light` asks for, if any. It replaces
    /// the profile's setting for that launch.
    nonisolated static func colorMode(in arguments: [String]) -> Settings.ColorMode? {
        let prefix = "--appearance="
        let value = arguments.last { $0.hasPrefix(prefix) }?.dropFirst(prefix.count)
        return value.flatMap { Settings.ColorMode(rawValue: String($0)) }
    }

    /// The theme root `installRoot` gave a window.
    static func root(of window: NSWindow) -> ThemeRoot? {
        window.contentView as? ThemeRoot
    }

    /// Apply the colour mode to the application and the accent to every window's theme root.
    static func apply(_ settings: Settings, override: Settings.ColorMode? = nil, to windows: [NSWindow]) {
        apply(override ?? settings.colorMode)
        for window in windows {
            root(of: window)?.accent = hue(settings.accent)
        }
    }

    /// Apply the stored settings now and after every change, to the windows open at that moment,
    /// until the returned observation is cancelled or released.
    static func follow(
        _ store: Store<Settings>,
        override: Settings.ColorMode? = nil,
        windows: @escaping @MainActor () -> [NSWindow]
    ) -> Profile.Observation {
        apply(store.value, override: override, to: windows())
        return store.observe { old, new in
            guard old.colorMode != new.colorMode || old.accent != new.accent else { return }
            apply(new, override: override, to: windows())
        }
    }

    /// Make a theme root the window's content view, so every kit view below it finds the accent.
    @discardableResult
    static func installRoot(in window: NSWindow, accent: Settings.Accent = .blue) -> ThemeRoot {
        let root = ThemeRoot(accent: hue(accent), frame: window.contentLayoutRect)
        window.contentView = root
        return root
    }
}
