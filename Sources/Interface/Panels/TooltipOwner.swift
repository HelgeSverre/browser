import AppKit

/// A view that shows a kit tooltip while the pointer rests on it.
@MainActor
protocol TooltipOwner: NSView {
    /// The tooltip's text, or nil for no tooltip.
    var tooltipText: String? { get }
    /// The keys shown after the text.
    var tooltipShortcut: String? { get }
}
