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

    private func pointer(
        _ phase: DocumentInput.PointerPhase,
        on target: Node?,
        at point: CGPoint,
        pressed: Bool,
        clicks: Int = 1,
        in interaction: DocumentInteraction
    ) throws {
        var mouse = MouseEventDetails()
        mouse.clientX = point.x
        mouse.clientY = point.y
        mouse.buttons = pressed ? 1 : 0
        mouse.detail = clicks
        let id = target.map(ObjectIdentifier.init)
        _ = try interaction.handle(.pointer(phase, target: id, focus: id, mouse: mouse))
    }

    @Test func aDragOnTheBarOwnsThePointerUntilItsRelease() throws {
        let (document, video, interaction) = fixture()
        let body = try #require(document.descendants.first { $0.tag == "body" })
        var steps: [VideoControlPointer] = []
        var points: [CGPoint] = []
        var clickActions = 0
        interaction.videoControlPointer = { node, phase, point in
            #expect(node === video)
            steps.append(phase)
            points.append(point)
            return phase == .down
        }
        interaction.videoControlAction = { _, _ in
            clickActions += 1
            return true
        }
        try pointer(.move, on: video, at: CGPoint(x: 10, y: 10), pressed: false, in: interaction)
        try pointer(.down, on: video, at: CGPoint(x: 10, y: 10), pressed: true, in: interaction)
        // The pointer leaves the element while the button is held.
        try pointer(.move, on: body, at: CGPoint(x: 400, y: -30), pressed: true, in: interaction)
        try pointer(.up, on: body, at: CGPoint(x: 400, y: -30), pressed: false, in: interaction)
        #expect(steps == [.hover, .down, .drag, .up])
        #expect(points.last == CGPoint(x: 400, y: -30))
        // The release finished the drag, so no click action runs for it.
        #expect(clickActions == 0)

        // After the drag the pointer is elsewhere, and the bar is told that it left.
        try pointer(.move, on: body, at: CGPoint(x: 400, y: 300), pressed: false, in: interaction)
        #expect(steps == [.hover, .down, .drag, .up, .leave])
    }

    @Test func hoverFollowsThePointerAndLeavesWithIt() throws {
        let (document, video, interaction) = fixture()
        let body = try #require(document.descendants.first { $0.tag == "body" })
        var steps: [VideoControlPointer] = []
        var clickActions = 0
        interaction.videoControlPointer = { _, phase, _ in
            steps.append(phase)
            return false
        }
        interaction.videoControlAction = { _, _ in
            clickActions += 1
            return true
        }
        try pointer(.move, on: video, at: CGPoint(x: 10, y: 10), pressed: false, in: interaction)
        try pointer(.down, on: video, at: CGPoint(x: 10, y: 10), pressed: true, in: interaction)
        try pointer(.up, on: video, at: CGPoint(x: 10, y: 10), pressed: false, in: interaction)
        // A press that begins no drag is an ordinary click on the bar or the picture.
        #expect(steps == [.hover, .down, .up])
        #expect(clickActions == 1)
        try pointer(.move, on: body, at: CGPoint(x: 10, y: 400), pressed: false, in: interaction)
        #expect(steps == [.hover, .down, .up, .leave])
    }

    @Test func pageCanKeepAPressAndADoubleClickFromTheNativeControls() throws {
        let (_, video, interaction) = fixture()
        var steps: [VideoControlPointer] = []
        var doubleClicks = 0
        interaction.videoControlPointer = { _, phase, _ in
            steps.append(phase)
            return true
        }
        interaction.videoControlAction = { _, _ in true }
        interaction.videoControlDoubleClick = { _, _ in
            doubleClicks += 1
            return true
        }
        let point = CGPoint(x: 10, y: 10)
        try pointer(.down, on: video, at: point, pressed: true, clicks: 2, in: interaction)
        try pointer(.up, on: video, at: point, pressed: false, clicks: 2, in: interaction)
        #expect(doubleClicks == 1)

        steps = []
        _ = video.addEventListener("mousedown") { event in event.preventDefault() }
        _ = video.addEventListener("dblclick") { event in event.preventDefault() }
        try pointer(.down, on: video, at: point, pressed: true, clicks: 2, in: interaction)
        try pointer(.up, on: video, at: point, pressed: false, clicks: 2, in: interaction)
        #expect(!steps.contains(.down))
        #expect(doubleClicks == 1)
    }

    @Test func audioWithControlsGetsTheSameClickPressAndKeyRouting() throws {
        let (document, _, interaction) = fixture()
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let bar = Node(tag: "audio", attributes: ["controls": ""])
        let silent = Node(tag: "audio")
        _ = body.append(bar)
        _ = body.append(silent)
        var clicked: [Node] = []
        var steps: [VideoControlPointer] = []
        var keys: [String] = []
        interaction.videoControlAction = { node, _ in
            clicked.append(node)
            return true
        }
        interaction.videoControlPointer = { node, phase, _ in
            #expect(node === bar)
            steps.append(phase)
            return false
        }
        interaction.videoControlKey = { node, details in
            #expect(node === bar)
            keys.append(details.code)
            return true
        }
        let point = CGPoint(x: 10, y: 10)
        for target in [bar, silent] {
            try pointer(.move, on: target, at: point, pressed: false, in: interaction)
            try pointer(.down, on: target, at: point, pressed: true, in: interaction)
            try pointer(.up, on: target, at: point, pressed: false, in: interaction)
        }
        // An audio element without the attribute has no bar to press.
        #expect(clicked.count == 1 && clicked.first === bar)
        #expect(steps == [.hover, .down, .up, .leave])
        interaction.focus.focus(bar, visible: true)
        _ = try interaction.handle(.key(.init(key: " ", code: "Space"), down: true))
        interaction.focus.focus(nil, visible: false)
        _ = try interaction.handle(.key(.init(key: " ", code: "Space"), down: true))
        #expect(keys == ["Space"])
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
