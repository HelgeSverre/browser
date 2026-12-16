import AppKit

/// A view that is told when the theme above it changes: the accent of its `ThemeRoot`, or the scheme.
@MainActor
public protocol ThemeFollowing: AnyObject {
    func themeDidChange()
}

/// The view that carries the accent for the views below it. The scheme comes from each view's own
/// effective appearance, so a subtree can show another scheme by setting `appearance`.
public final class ThemeRoot: NSView {
    public var accent: Hue {
        didSet { if accent != oldValue { broadcast() } }
    }

    private var observers: [UUID: @MainActor (Theme) -> Void] = [:]

    public init(accent: Hue = .blue, frame: NSRect = .zero) {
        self.accent = accent
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The theme this root resolves for itself.
    public var theme: Theme { Theme.resolve(scheme: Scheme(effectiveAppearance), accent: accent) }

    /// Takes over another view's resolved theme: its accent and its scheme. A panel's root uses this,
    /// because a child window has no ancestor in the window it was opened from.
    public func adopt(_ theme: Theme) {
        appearance = theme.scheme.appearance
        accent = theme.accent
        broadcast()
    }

    /// Calls `handler` after every theme change until the returned token is cancelled.
    public func observe(_ handler: @escaping @MainActor (Theme) -> Void) -> ThemeObservation {
        let id = UUID()
        observers[id] = handler
        return ThemeObservation { [weak self] in self?.observers[id] = nil }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        broadcast()
    }

    private func broadcast() {
        func visit(_ view: NSView) {
            (view as? ThemeFollowing)?.themeDidChange()
            // A nested root keeps its own accent, yet its scheme may have changed with ours.
            for child in view.subviews { visit(child) }
        }
        for child in subviews { visit(child) }
        let theme = theme
        for handler in Array(observers.values) { handler(theme) }
    }
}

/// Ends a `ThemeRoot.observe` registration.
@MainActor
public final class ThemeObservation {
    private var stop: (() -> Void)?

    init(stop: @escaping () -> Void) { self.stop = stop }

    public func cancel() {
        stop?()
        stop = nil
    }
}

extension NSView {
    /// The theme this view draws with: its own effective scheme and the accent of the nearest `ThemeRoot`.
    public var interfaceTheme: Theme {
        var view: NSView? = self
        while let current = view {
            if let root = current as? ThemeRoot {
                return Theme.resolve(scheme: Scheme(effectiveAppearance), accent: root.accent)
            }
            view = current.superview
        }
        return Theme.resolve(scheme: Scheme(effectiveAppearance), accent: .blue)
    }
}
