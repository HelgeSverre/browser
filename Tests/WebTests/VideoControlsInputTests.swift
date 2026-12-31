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
                    canEnterPictureInPicture: true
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
        #expect(sound.element == .audio && sound.paused && sound.playbackRate == nil)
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
