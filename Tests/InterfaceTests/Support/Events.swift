import AppKit
import Testing

/// A titled window that is never ordered front and is kept when it closes.
@MainActor
func testWindow() -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 200, y: 300, width: 400, height: 300),
        styleMask: [.titled],
        backing: .buffered,
        defer: true
    )
    window.isReleasedWhenClosed = false
    return window
}

/// A key press, as a window or a key monitor receives it. The characters are the same with and
/// without the modifiers.
@MainActor
func key(
    _ characters: String,
    code: UInt16 = 0,
    at time: TimeInterval = 0,
    modifiers: NSEvent.ModifierFlags = [],
    in window: NSWindow? = nil
) throws -> NSEvent {
    try #require(
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: time,
            windowNumber: window?.windowNumber ?? 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: code
        )
    )
}

/// A mouse event at a point in window coordinates. A press or release is one click at full
/// pressure; a move has neither.
@MainActor
func mouse(
    _ type: NSEvent.EventType,
    at location: NSPoint,
    modifiers: NSEvent.ModifierFlags = [],
    in window: NSWindow? = nil
) throws -> NSEvent {
    let moves = type == .mouseMoved
    return try #require(
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: moves ? 0 : 1,
            pressure: moves ? 0 : 1
        )
    )
}

/// A turn of the scroll wheel by `delta` along the vertical axis, in points or in lines.
func scrollWheel(_ units: CGScrollEventUnit, by delta: Int32) throws -> NSEvent {
    let wheel = try #require(
        CGEvent(
            scrollWheelEvent2Source: nil,
            units: units,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        )
    )
    return try #require(NSEvent(cgEvent: wheel))
}
