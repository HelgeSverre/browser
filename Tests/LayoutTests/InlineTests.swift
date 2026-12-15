import CoreText
import Foundation
import Testing
@testable import CSS
@testable import DOM
@testable import Graphics
@testable import Layout

@Suite("inline layout")
struct InlineTests {
    @Test("text uses shaped Core Text width")
    func shapesText() {
        let text = Node(tag: "#text", data: "hello")
        let engine = makeEngine()
        let box = Box(node: text, style: [:], parent: nil, engine: engine)
        #expect(engine.textWidth("hello", box: box) > 20)
    }

    @Test("inline flow returns at least one line height")
    func laysOutText() {
        let parent = Node(tag: "p")
        let text = Node(tag: "#text", data: "one two")
        parent.append(text)
        let engine = makeEngine()
        let parentBox = Box(node: parent, style: ["text-align": "left"], parent: nil, engine: engine)
        let textBox = Box(node: text, style: [:], parent: parentBox, engine: engine)
        parentBox.children = [textBox]
        #expect(engine.inline(parentBox.children, in: parentBox, y: 0, width: 100) >= 16)
        #expect(!parentBox.lines.isEmpty)
    }

    @Test("overflow-wrap anywhere preserves grapheme clusters while wrapping")
    func wrapsLongWord() {
        let parent = Node(tag: "p")
        let text = Node(tag: "#text", data: "abcdefghij")
        parent.append(text)
        let engine = makeEngine()
        let parentBox = Box(node: parent, style: [:], parent: nil, engine: engine)
        let textBox = Box(node: text, style: ["overflow-wrap": "anywhere"], parent: parentBox, engine: engine)
        parentBox.children = [textBox]

        #expect(engine.inline(parentBox.children, in: parentBox, y: 0, width: 12) > parentBox.lineHeight)
        #expect(parentBox.lines.count > 1)
    }

    @Test("anchor fragments retain the nearest href")
    func recordsAnchorFragments() {
        let parent = Node(tag: "p")
        let anchor = Node(tag: "a", attributes: ["href": "/about"])
        let text = Node(tag: "#text", data: "about")
        anchor.append(text)
        parent.append(anchor)
        let engine = makeEngine()
        let parentBox = Box(node: parent, style: [:], parent: nil, engine: engine)
        let anchorBox = Box(node: anchor, style: [:], parent: parentBox, engine: engine)
        let textBox = Box(node: text, style: [:], parent: anchorBox, engine: engine)
        anchorBox.children = [textBox]
        parentBox.children = [anchorBox]

        _ = engine.inline(parentBox.children, in: parentBox, y: 0, width: 100)
        #expect(parentBox.interactionFragments.first?.1 === anchor)
    }

    @Test("specified line height distributes half-leading around the baseline")
    func respectsSpecifiedLineHeight() {
        let parent = Node(tag: "p")
        let text = Node(tag: "#text", data: "baseline")
        parent.append(text)
        let engine = makeEngine()
        let parentBox = Box(node: parent, style: [:], parent: nil, engine: engine)
        let textBox = Box(node: text, style: ["line-height": "40px"], parent: parentBox, engine: engine)
        parentBox.children = [textBox]

        let height = engine.inline(parentBox.children, in: parentBox, y: 0, width: 200)
        #expect(abs(height - 40) < 0.01)
        guard let command = parentBox.lines.first,
              case let .text(_, _, _, origin, _) = command else {
            Issue.record("expected text command")
            return
        }
        #expect(origin.y > 10)
        #expect(origin.y < 30)
    }

    @Test("underlines are emitted with text commands")
    func emitsTextDecoration() {
        let parent = Node(tag: "p")
        let text = Node(tag: "#text", data: "linked")
        parent.append(text)
        let engine = makeEngine()
        let parentBox = Box(node: parent, style: [:], parent: nil, engine: engine)
        let textBox = Box(node: text, style: ["text-decoration": "underline"], parent: parentBox, engine: engine)
        parentBox.children = [textBox]

        _ = engine.inline(parentBox.children, in: parentBox, y: 0, width: 200)
        #expect(parentBox.lines.contains { command in
            if case .fill = command { return true }
            return false
        })
    }

    private func makeEngine() -> Engine {
        Engine(
            viewport: CGSize(width: 100, height: 100),
            sheet: StyleSheet("", viewportWidth: 100),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
    }
}
