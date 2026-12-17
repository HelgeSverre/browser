import AppKit
import Testing

@testable import Browser

/// Events made as AppKit would deliver them, for the tests that drive views with them.
extension ViewportTests {
    func press(
        _ type: NSEvent.EventType,
        in view: NSView,
        at point: CGPoint,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type,
                location: view.convert(point, to: nil),
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: view.window?.windowNumber ?? 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
    }

    func mouse(
        _ type: NSEvent.EventType,
        in viewport: Viewport,
        at rect: CGRect,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let window = try #require(viewport.window)
        let point = viewport.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
        return try #require(
            NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
    }

    func click(
        _ viewport: Viewport,
        at down: CGRect,
        releasingAt up: CGRect? = nil,
        modifiers: NSEvent.ModifierFlags = []
    ) throws {
        viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: down, modifiers: modifiers))
        viewport.mouseUp(with: try mouse(.leftMouseUp, in: viewport, at: up ?? down, modifiers: modifiers))
    }

    /// An event source that hands over `events` one at a time and then runs out, as a followed
    /// press reads them. Before each event `observe` is called with the number handed over so far.
    func handing(_ events: [NSEvent], observe: @escaping (Int) -> Void = { _ in }) -> () -> NSEvent? {
        var index = 0
        return {
            observe(index)
            defer { index += 1 }
            return index < events.count ? events[index] : nil
        }
    }

    func escapeKeyDown(in window: NSWindow?) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )
    }
}
