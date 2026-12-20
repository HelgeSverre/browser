import CoreGraphics
import DOM
import Testing

@testable import Web

@Suite("Native video control input")
struct VideoControlsInputTests {
    private func fixture() -> (document: Node, video: Node, interaction: DocumentInteraction) {
        let document = Node(tag: "#document")
        let html = Node(tag: "html")
        let body = Node(tag: "body")
        let video = Node(tag: "video", attributes: ["controls": ""])
        _ = document.append(html)
        _ = html.append(body)
        _ = body.append(video)
        return (document, video, DocumentInteraction(document: document))
    }

    @Test func pointerControlRunsAfterAnUncancelledClick() throws {
        let (document, video, interaction) = fixture()
        var clicks = 0
        var points: [CGPoint] = []
        _ = video.addEventListener("click") { _ in clicks += 1 }
        interaction.videoControlAction = { node, point in
            #expect(node === video)
            points.append(point)
            return true
        }
        var mouse = MouseEventDetails()
        mouse.clientX = 48
        mouse.clientY = 96
        mouse.buttons = 1
        _ = try interaction.handle(
            .pointer(.down, target: ObjectIdentifier(video), focus: ObjectIdentifier(video), mouse: mouse)
        )
        mouse.buttons = 0
        _ = try interaction.handle(
            .pointer(.up, target: ObjectIdentifier(video), focus: ObjectIdentifier(video), mouse: mouse)
        )
        #expect(document.descendants.contains { $0 === video })
        #expect(clicks == 1)
        #expect(points == [CGPoint(x: 48, y: 96)])
    }

    @Test func canceledClickLeavesNativeControlUntouched() throws {
        let (_, video, interaction) = fixture()
        var actions = 0
        _ = video.addEventListener("click") { event in event.preventDefault() }
        interaction.videoControlAction = { _, _ in
            actions += 1
            return true
        }
        var mouse = MouseEventDetails()
        mouse.buttons = 1
        _ = try interaction.handle(
            .pointer(.down, target: ObjectIdentifier(video), focus: ObjectIdentifier(video), mouse: mouse)
        )
        mouse.buttons = 0
        _ = try interaction.handle(
            .pointer(.up, target: ObjectIdentifier(video), focus: ObjectIdentifier(video), mouse: mouse)
        )
        #expect(actions == 0)
    }

    @Test func focusedVideoUsesTheNativeKeyHandlerAfterKeydown() throws {
        let (_, video, interaction) = fixture()
        var keys: [String] = []
        interaction.focus.focus(video, visible: true)
        interaction.videoControlKey = { node, details in
            #expect(node === video)
            keys.append(details.code)
            return true
        }
        let result = try interaction.handle(.key(.init(key: " ", code: "Space"), down: true))
        #expect(result.handledKeyboardActivation)
        #expect(keys == ["Space"])
    }
}
