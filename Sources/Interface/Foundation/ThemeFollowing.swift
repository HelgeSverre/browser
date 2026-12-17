import AppKit

/// A view that is told when the theme above it changes: the accent of its `ThemeRoot`, or the scheme.
@MainActor
public protocol ThemeFollowing: AnyObject {
    func themeDidChange()
}
