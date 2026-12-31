import AppKit
import Testing

@testable import Browser

@MainActor
struct SideButtonTests {
    /// Stands for the views and window behind a viewport.
    private final class Behind: NSResponder {
        var released: [Int] = []
        override func otherMouseDown(with event: NSEvent) {}
        override func otherMouseUp(with event: NSEvent) { released.append(event.buttonNumber) }
    }

    private func event(_ type: CGEventType, button: UInt32) throws -> NSEvent {
        let button = try #require(CGMouseButton(rawValue: button))
        let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: .zero,
            mouseButton: button
        )
        return try #require(event.flatMap(NSEvent.init(cgEvent:)))
    }

    @Test(arguments: [(3, 3, 8), (4, 4, 16), (2, 1, 4)])
    func otherButtonsKeepTheirDOMNumbers(native: Int, button: Int, buttons: Int) throws {
        let down = try event(.otherMouseDown, button: UInt32(native)).mouseDetails(at: .zero)
        #expect(down.button == button)
        #expect(down.buttons == buttons)
    }

    @Test func sideButtonsStepThroughHistoryAndPassOnWithoutAPage() async throws {
        _ = NSApplication.shared
        let viewport = Viewport()
        viewport.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let behind = Behind()
        viewport.nextResponder = behind
        var steps: [String] = []
        viewport.onBack = { steps.append("back") }
        viewport.onForward = { steps.append("forward") }
        func click(_ button: UInt32) throws {
            viewport.otherMouseDown(with: try event(.otherMouseDown, button: button))
            viewport.otherMouseUp(with: try event(.otherMouseUp, button: button))
        }

        try click(3)
        #expect(behind.released == [3])

        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try "<p>Page</p>".write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        try click(3)
        await viewport.pageTasks?.value
        try click(4)
        await viewport.pageTasks?.value
        #expect(steps == ["back", "forward"])
        #expect(behind.released == [3])
    }
}
