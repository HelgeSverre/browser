import CoreGraphics
import DOM
import Foundation
import ImageIO
import Networking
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

@Suite("Media context menu")
struct MediaContextMenuTests {
    private func rightClick(
        _ node: Node,
        in page: Page,
        session: BrowserSession,
        shift: Bool = false
    ) async throws -> ContextMenuTarget? {
        var mouse = MouseEventDetails()
        mouse.button = 2
        mouse.buttons = 2
        mouse.modifiers.shiftKey = shift
        return try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.down, target: ObjectIdentifier(node), focus: nil, mouse: mouse)
            )
        )?.contextMenu
    }

    private func media(_ target: ContextMenuTarget?) -> ContextMenuTarget.MediaTarget? {
        guard case .media(let media) = target?.kind else { return nil }
        return media
    }

    @Test func rightClickReportsTheMediaElementUnlessThePageCancelsWithoutShift() async throws {
        let page = Page(
            html: """
                <video id=first src="clips/one.mp4" preload=none loop muted></video>
                <video id=second preload=none controls disablepictureinpicture>
                  <source src="blob:https://media.test/made-by-script">
                </video>
                <audio id=sound src="/sound.mp3"></audio>
                <p id=text>Text</p>
                <script>
                document.getElementById("second").addEventListener("contextmenu", event => {
                  event.preventDefault();
                });
                </script>
                """,
            url: URL(string: "https://media.test/page/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        func node(_ id: String) throws -> Node {
            try #require(page.document.descendants.first { $0["id"] == id })
        }

        let first = try node("first")
        let reported = try await rightClick(first, in: page, session: session)
        #expect(reported?.nodeID == ObjectIdentifier(first))
        #expect(
            media(reported)
                == ContextMenuTarget.MediaTarget(
                    element: .video,
                    paused: true,
                    muted: true,
                    loop: true,
                    controls: false,
                    playbackRate: 1,
                    hasFrame: false,
                    source: URL(string: "https://media.test/page/clips/one.mp4"),
                    canFetchSource: true,
                    canEnterFullscreen: true,
                    isFullscreen: false,
                    canEnterPictureInPicture: false,
                    isInPictureInPicture: false
                )
        )

        // The page answers first, and Shift opens the menu all the same.
        let second = try node("second")
        #expect(try await rightClick(second, in: page, session: session) == nil)
        let forced = try #require(
            media(try await rightClick(second, in: page, session: session, shift: true))
        )
        #expect(forced.controls && !forced.loop && !forced.muted)
        #expect(forced.source?.scheme == "blob" && !forced.canFetchSource)
        #expect(!forced.canEnterPictureInPicture)

        let sound = try #require(media(try await rightClick(try node("sound"), in: page, session: session)))
        #expect(sound.element == .audio && sound.paused && sound.playbackRate == 1)
        #expect(sound.source == URL(string: "https://media.test/sound.mp3") && sound.canFetchSource)
        #expect(!sound.canEnterFullscreen && !sound.canEnterPictureInPicture && !sound.hasFrame)

        // Other targets have no commands of their own yet.
        #expect(try await rightClick(try node("text"), in: page, session: session) == nil)
    }

    @Test func commandsChangeTheElementTheyNameAndIgnoreOneThatLeft() async throws {
        let page = Page(
            html: """
                <video id=clip src="clip.mp4" preload=none></video>
                <script>
                const clip = document.getElementById("clip");
                let rates = 0;
                clip.addEventListener("ratechange", () => {
                  document.title = `${++rates}:${clip.playbackRate}`;
                });
                clip.addEventListener("volumechange", () => clip.remove());
                </script>
                """,
            url: URL(string: "https://media.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let clip = try #require(page.document.descendants.first { $0["id"] == "clip" })
        func perform(_ command: MediaCommand) async throws -> Data? {
            let update = try await page.runDueTask(
                session: session,
                input: DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .media(command, target: ObjectIdentifier(clip))
                )
            )
            while try await page.runDueTask(session: session) != nil {}
            return update?.mediaFrame
        }
        let element = try #require(page.scripts).video.element(for: clip)

        _ = try await perform(.toggleLoop)
        _ = try await perform(.toggleControls)
        #expect(clip["loop"] != nil && clip["controls"] != nil)
        _ = try await perform(.toggleLoop)
        #expect(clip["loop"] == nil)
        _ = try await perform(.setPlaybackRate(1.5))
        #expect(element.playbackRate == 1.5)
        #expect(page.title == "1:1.5")
        // No picture has been decoded.
        #expect(try await perform(.captureFrame) == nil)

        // The page removes the element when its volume changes.
        _ = try await perform(.toggleMute)
        #expect(element.muted && clip.parent == nil)
        _ = try await perform(.setPlaybackRate(2))
        #expect(element.playbackRate == 1.5)
    }

    @Test func aVideoBelowAnEmptyPlayerPartIsTheTargetAndABackdropBelowContentIsNot() async throws {
        let page = Page(
            html: """
                <body style="margin: 0">
                <style>
                .box { position: relative; width: 200px; height: 100px }
                video { display: block; width: 200px; height: 100px }
                .over { position: absolute; left: 0; top: 0; width: 200px; height: 100px }
                .part { position: absolute; left: 20px; top: 20px; width: 60px; height: 30px; margin: 0 }
                </style>
                <div class=box>
                  <video id=player src="clip.mp4" preload=none></video>
                  <div id=shield class=over><div id=shade style="width: 200px; height: 50px"></div></div>
                </div>
                <div class=box>
                  <video id=backdrop src="clip.mp4" preload=none></video>
                  <div id=content class=over>
                    <p id=text class=part>Words</p>
                    <a id=link class=part href="/next" style="left: 100px"><span id=inlink>Go</span></a>
                    <button id=button class=part style="top: 60px"></button>
                    <canvas id=picture class=part style="left: 100px; top: 60px"></canvas>
                  </div>
                </div>
                <script>document.title = "ready";</script>
                """,
            url: URL(string: "https://media.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 300)))
        func node(_ id: String) throws -> Node {
            try #require(page.document.descendants.first { $0["id"] == id })
        }
        func rightClick(_ id: String, at point: CGPoint) async throws -> ObjectIdentifier? {
            var mouse = MouseEventDetails()
            mouse.button = 2
            mouse.buttons = 2
            mouse.clientX = point.x
            mouse.clientY = point.y
            return try await page.runDueTask(
                session: session,
                input: DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(.down, target: ObjectIdentifier(try node(id)), focus: nil, mouse: mouse)
                )
            )?.contextMenu?.nodeID
        }
        // Empty parts of a player, one inside the other, leave the menu to the video.
        let player = ObjectIdentifier(try node("player"))
        #expect(try await rightClick("shade", at: CGPoint(x: 50, y: 25)) == player)
        #expect(try await rightClick("shield", at: CGPoint(x: 50, y: 75)) == player)

        // Text, a link, a form control and a picture above a video keep the menu their own.
        #expect(try await rightClick("text", at: CGPoint(x: 30, y: 130)) == nil)
        #expect(try await rightClick("inlink", at: CGPoint(x: 110, y: 130)) == nil)
        #expect(try await rightClick("button", at: CGPoint(x: 30, y: 170)) == nil)
        #expect(try await rightClick("picture", at: CGPoint(x: 110, y: 170)) == nil)
        // Beside that content, only its empty container is above the video.
        #expect(
            try await rightClick("content", at: CGPoint(x: 190, y: 105))
                == ObjectIdentifier(try node("backdrop"))
        )
        // No media element is painted under this point.
        #expect(try await rightClick("content", at: CGPoint(x: 250, y: 250)) == nil)
    }

    @Test func pictureInPictureFromTheMenuAndFromScriptIsOneStateThatTheHostHears() async throws {
        let page = Page(
            html: """
                <video id=clip src="clip.mp4" preload=none></video>
                <script>
                const clip = document.getElementById("clip");
                const log = [];
                window.sizes = [];
                document.title = "none";
                for (const type of ["enterpictureinpicture", "leavepictureinpicture"]) {
                  clip.addEventListener(type, event => {
                    log.push(type.slice(0, 5) + ":" + (document.pictureInPictureElement === clip));
                    document.title = log.join(" ");
                  });
                }
                </script>
                """,
            url: URL(string: "https://media.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let clip = try #require(page.document.descendants.first { $0["id"] == "clip" })
        /// Runs a command and answers what the host would hear about the picture afterwards.
        func perform(_ command: MediaCommand) async throws -> PictureInPictureChange? {
            _ = try await page.runDueTask(
                session: session,
                input: DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .media(command, target: ObjectIdentifier(clip))
                )
            )
            return page.takePictureInPictureChange()
        }
        func entered(_ change: PictureInPictureChange?) -> PictureInPictureSource? {
            if case .entered(let source) = change { source } else { nil }
        }
        func left(_ change: PictureInPictureChange?) -> Bool {
            if case .left(let id) = change { id == ObjectIdentifier(page.document) } else { false }
        }

        // The size of the picture is unknown, so a request is refused and nothing is reported.
        #expect(
            media(try await rightClick(clip, in: page, session: session))?.canEnterPictureInPicture == false
        )
        #expect(try await perform(.setPictureInPicture(true)) == nil)
        #expect(page.title == "none")

        let element = try #require(page.scripts).video.element(for: clip)
        element.readyState = 4
        element.naturalSize = CGSize(width: 640, height: 360)
        let offered = try #require(media(try await rightClick(clip, in: page, session: session)))
        #expect(offered.canEnterPictureInPicture && !offered.isInPictureInPicture)

        let fromMenu = try #require(entered(try await perform(.setPictureInPicture(true))))
        #expect(
            fromMenu.nodeID == ObjectIdentifier(clip)
                && fromMenu.documentID == ObjectIdentifier(page.document)
        )
        #expect(fromMenu.naturalSize == CGSize(width: 640, height: 360))
        #expect(page.title == "enter:true")
        #expect(media(try await rightClick(clip, in: page, session: session))?.isInPictureInPicture == true)
        // Asking again changes and reports nothing.
        #expect(try await perform(.setPictureInPicture(true)) == nil)
        // Script ends what the menu began, and the host hears of it.
        _ = try await page.evaluateConsole(
            "document.exitPictureInPicture()",
            in: page.console,
            session: session
        )
        #expect(left(page.takePictureInPictureChange()))
        #expect(page.title == "enter:true leave:false")

        // The window opens no wider than 400, and reports the sizes the host's window is given.
        #expect(fromMenu.windowSize == CGSize(width: 400, height: 225))
        _ = try await page.evaluateConsole(
            """
            document.getElementById('clip').requestPictureInPicture().then(win => {
              sizes.push(win.width + "x" + win.height);
              win.onresize = () => sizes.push(win.width + "x" + win.height);
            })
            """,
            in: page.console,
            session: session
        )
        while try await page.runDueTask(session: session) != nil {}
        #expect(entered(page.takePictureInPictureChange())?.windowSize == CGSize(width: 400, height: 225))
        #expect(try await perform(.resizePictureInPicture(width: 320, height: 180)) == nil)
        // The same size again is no change.
        _ = try await perform(.resizePictureInPicture(width: 320, height: 180))
        _ = try await page.evaluateConsole(
            "document.title = sizes.join(' ')",
            in: page.console,
            session: session
        )
        #expect(page.title == "400x225 320x180")
        _ = try await page.evaluateConsole(
            "document.exitPictureInPicture()",
            in: page.console,
            session: session
        )
        #expect(page.title == "enter:true leave:false enter:true leave:false")
        #expect(left(page.takePictureInPictureChange()))

        // Script begins, and the host closing its picture ends it.
        _ = try await page.evaluateConsole(
            "document.getElementById('clip').requestPictureInPicture()",
            in: page.console,
            session: session
        )
        #expect(entered(page.takePictureInPictureChange())?.nodeID == ObjectIdentifier(clip))
        #expect(left(try await perform(.setPictureInPicture(false))))
        #expect(page.title == "enter:true leave:false enter:true leave:false enter:true leave:false")
        #expect(page.scripts?.pictureInPictureElement == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func aFrameBecomesAPNGOfTheNaturalSize() throws {
        let context = try #require(
            CGContext(
                data: nil,
                width: 8,
                height: 4,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
        let frame = try #require(context.makeImage())
        func decoded(_ naturalSize: CGSize) throws -> CGImage {
            let data = try #require(VideoFrameFile.png(of: frame, naturalSize: naturalSize))
            #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
        let same = try decoded(CGSize(width: 8, height: 4))
        #expect(same.width == 8 && same.height == 4)
        // Pixels that are not square: the file has the size the video is shown at.
        let wide = try decoded(CGSize(width: 16, height: 4))
        #expect(wide.width == 16 && wide.height == 4)
    }
}
