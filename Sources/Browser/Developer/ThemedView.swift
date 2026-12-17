import AppKit
import Interface
import Workspace

/// A layer-backed shell view that sets its colours in `refresh()` and again when the theme changes.
@MainActor
class ThemedView: NSView, ThemeFollowing {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { refresh() }
    func refresh() {}
    func themeDidChange() { needsDisplay = true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
}
