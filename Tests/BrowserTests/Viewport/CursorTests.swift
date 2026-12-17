import AppKit
import Testing

@testable import Browser

@MainActor
struct CursorTests {
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func autoCursorFollowsTheTopmostSelectableText() async throws {
        _ = NSApplication.shared
        let window = KeyWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>
          body { margin:0; min-height:260px; font-size:16px; line-height:24px }
          div { height:24px; padding-left:8px }
          a:hover { cursor:grab !important }
          .cover { position:relative }
          .cover i { position:absolute; inset:0; background:white }
          .clip { cursor:crosshair; padding:0; width:30px; overflow:hidden; border-top-left-radius:22px }
        </style>
        <div>Plain</div>
        <div><a href="#" style="cursor:auto">Link</a></div>
        <div style="user-select:none">Protected</div>
        <div style="cursor:url(missing.png), GRAB"><span>Inherited</span></div>
        <div class=cover>Covered<i></i></div>
        <div class=cover>Exposed<i style="pointer-events:none"></i></div>
        <div class=clip>Clipped</div>
        <div style="cursor:crosshair"><span style="cursor:initial">Reset</span></div>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        let frame = try #require(viewport.frameData)
        func cursor(_ x: Double, _ y: Double) -> NSCursor {
            NSCursor.forCSS(frame.hit(at: CGPoint(x: x, y: y))?.cursor)
        }
        #expect(cursor(10, 12) === NSCursor.iBeam)
        #expect(cursor(180, 12) === NSCursor.arrow)
        #expect(cursor(10, 36) === NSCursor.pointingHand)
        #expect(cursor(10, 60) === NSCursor.arrow)
        #expect(cursor(10, 84) === NSCursor.openHand)
        #expect(cursor(10, 108) === NSCursor.arrow)
        #expect(cursor(10, 132) === NSCursor.iBeam)
        #expect(cursor(1, 145) === NSCursor.arrow)
        #expect(cursor(22, 156) === NSCursor.crosshair)
        #expect(cursor(31, 156) === NSCursor.arrow)
        #expect(cursor(10, 180) === NSCursor.iBeam)

        let point = viewport.convert(CGPoint(x: 10, y: 12), to: nil)
        let move = try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 0,
                pressure: 0
            )
        )
        viewport.mouseMoved(with: move)
        #expect(NSCursor.current === NSCursor.iBeam)
        await viewport.pageTasks?.value
        viewport.scroll(by: 24)
        await viewport.drawing?.value
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(NSCursor.current === NSCursor.openHand)

        func trackingEvent(_ type: NSEvent.EventType, x: Double) throws -> NSEvent {
            try #require(
                NSEvent.enterExitEvent(
                    with: type,
                    location: viewport.convert(CGPoint(x: x, y: 12), to: nil),
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 2,
                    trackingNumber: 0,
                    userData: nil
                )
            )
        }
        viewport.cursorUpdate(with: try trackingEvent(.cursorUpdate, x: 198))
        #expect(NSCursor.current === NSCursor.arrow)
        viewport.cursorUpdate(with: try trackingEvent(.cursorUpdate, x: 10))
        #expect(NSCursor.current === NSCursor.openHand)
        viewport.mouseExited(with: try trackingEvent(.mouseExited, x: -1))
        #expect(NSCursor.current === NSCursor.arrow)
    }
}
