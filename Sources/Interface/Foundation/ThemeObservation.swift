import AppKit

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
