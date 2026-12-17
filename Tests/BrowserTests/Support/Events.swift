import AppKit
import Carbon.HIToolbox
import Testing

@testable import Browser

/// Input as the user gives it: events made as AppKit would deliver them, and typing in fields.
extension ViewportTests {
    /// A mouse event at `point` of `view`, for the window the view is in.
    func mouseEvent(
        _ type: NSEvent.EventType,
        in view: NSView,
        at point: CGPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1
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
                clickCount: clickCount,
                pressure: 1
            )
        )
    }

    /// A mouse event at the centre of `rect` of a viewport, which must be in a window.
    func mouseEvent(
        _ type: NSEvent.EventType,
        in viewport: Viewport,
        at rect: CGRect,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        _ = try #require(viewport.window)
        return try mouseEvent(
            type,
            in: viewport,
            at: CGPoint(x: rect.midX, y: rect.midY),
            modifiers: modifiers
        )
    }

    /// A left click on a viewport, pressed at the centre of `down` and released at the centre of `up`.
    func click(
        _ viewport: Viewport,
        at down: CGRect,
        releasingAt up: CGRect? = nil,
        modifiers: NSEvent.ModifierFlags = []
    ) throws {
        viewport.mouseDown(with: try mouseEvent(.leftMouseDown, in: viewport, at: down, modifiers: modifiers))
        viewport.mouseUp(
            with: try mouseEvent(.leftMouseUp, in: viewport, at: up ?? down, modifiers: modifiers)
        )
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

    /// A key event for `window` with the virtual key `code`, which types `characters` with or
    /// without its modifiers.
    func keyEvent(
        _ characters: String,
        code: Int,
        type: NSEvent.EventType = .keyDown,
        modifiers: NSEvent.ModifierFlags = [],
        repeated: Bool = false,
        in window: NSWindow?
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: repeated,
                keyCode: UInt16(code)
            )
        )
    }

    /// The Escape key going down, for `window`.
    func escapeKeyDown(in window: NSWindow?) throws -> NSEvent {
        try keyEvent("\u{1B}", code: kVK_Escape, in: window)
    }

    /// The field a window is editing, when its first responder is a field editor.
    func editedField(in window: NSWindow?) -> NSView? {
        (window?.firstResponder as? NSText)?.delegate as? NSView
    }

    /// Puts the keyboard in a window's address field and types `text` there, as the field editor
    /// does for key presses. Returns the field editor.
    @discardableResult
    func typeAddress(_ text: String, in window: BrowserWindow) throws -> NSTextView {
        window.openLocation(nil)
        let editor = try #require(window.window?.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return editor
    }
}
