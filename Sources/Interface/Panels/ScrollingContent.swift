import AppKit

/// Content that scrolls when it is shown shorter than its fitting height. A `PopoverPanel` shortens
/// only such content to the room on the screen; other content keeps its height.
@MainActor
public protocol ScrollingContent: NSView {}

extension ListPanel: ScrollingContent {}
