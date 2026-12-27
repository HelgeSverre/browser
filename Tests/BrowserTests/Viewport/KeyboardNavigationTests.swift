import AppKit
import Carbon.HIToolbox
import DOM
import Layout
import Testing

@testable import Browser

@Suite("Keyboard page navigation")
struct KeyboardNavigationTests {
    @Test func scrollCommandsClampAtDocumentEdges() {
        let range = ScrollRange(viewportHeight: 300, contentHeight: 900)
        #expect(range.offset(for: .lineUp, from: 10) == 0)
        #expect(range.offset(for: .lineDown, from: 10) == 50)
        let nextPage = range.offset(for: .pageDown, from: 10)
        #expect(nextPage == 270)
        #expect(range.offset(for: .pageUp, from: nextPage) == 10)
        #expect(range.offset(for: .end, from: 0) == 600)
        #expect(range.offset(for: .home, from: 600) == 0)
        let short = ScrollRange(viewportHeight: 300, contentHeight: 120)
        #expect(short.offset(for: .pageDown, from: 0) == 0)
    }

    @Test func revealUsesAllInlineFragmentsAndOnlyMovesWhenNeeded() {
        let node = Node(tag: "a")
        let target = FocusTarget(
            id: ObjectIdentifier(node),
            href: "/next",
            rects: [
                CGRect(x: 10, y: 190, width: 20, height: 20), CGRect(x: 10, y: 230, width: 30, height: 20),
            ],
            tabIndex: nil
        )
        func reveal(from y: CGFloat, height: CGFloat = 200) -> Double {
            target.bounds.verticalRevealOffset(in: CGRect(x: 0, y: y, width: 300, height: height))
        }
        #expect(reveal(from: 0) == 50)
        #expect(reveal(from: 100) == 0)
        #expect(reveal(from: 240) == -50)
        #expect(reveal(from: 200, height: 30) == 0)
    }

    @Test func navigationKeysLeaveUnrelatedShortcutsAlone() {
        func command(_ key: Int, _ flags: NSEvent.ModifierFlags = []) -> KeyboardNavigation.Command? {
            let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(key)
            )
            return event.flatMap(KeyboardNavigation.command)
        }
        #expect(command(kVK_Tab) == .focus(.forward))
        #expect(command(kVK_Tab, .shift) == .focus(.backward))
        #expect(command(kVK_PageDown) == .scroll(.pageDown))
        #expect(command(kVK_Home, .function) == .scroll(.home))
        #expect(command(kVK_Space, .shift) == command(kVK_PageUp))
        #expect(command(kVK_Return) == nil)
        #expect(command(kVK_ANSI_KeypadEnter) == nil)
        #expect(command(kVK_UpArrow) == .scroll(.lineUp))
        #expect(command(kVK_DownArrow, .command) == command(kVK_End))
        #expect(command(kVK_LeftArrow, .command) == .back)
        #expect(command(kVK_RightArrow, .command) == .forward)
        #expect(command(kVK_ANSI_LeftBracket, .command) == nil)
        #expect(command(kVK_ANSI_RightBracket, .command) == nil)
        #expect(command(kVK_ANSI_L, .command) == nil)
        #expect(command(kVK_Space, .option) == nil)
    }
}
