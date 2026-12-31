import AppKit
import Automation
import Interface
import Testing
import Web

@testable import Browser

extension ViewportTests {
    private func items(in elements: [MenuElement]) -> [MenuItem] {
        elements.compactMap {
            if case .item(let item) = $0 { item } else { nil }
        }
    }

    /// Right clicks a point of a viewport and returns the kit menu that opened, if one did.
    private func contextMenu(
        in viewport: Viewport,
        at point: CGPoint,
        modifiers: NSEvent.ModifierFlags = []
    ) async throws -> PopupMenu? {
        KitMenu.dismiss()
        viewport.rightMouseDown(
            with: try mouseEvent(.rightMouseDown, in: viewport, at: point, modifiers: modifiers)
        )
        viewport.rightMouseUp(
            with: try mouseEvent(.rightMouseUp, in: viewport, at: point, modifiers: modifiers)
        )
        await viewport.pageTasks?.value
        return KitMenu.shown
    }

    /// Chooses the item with an identifier in a kit menu or one of its submenus.
    private func choose(_ identifier: String, in menu: PopupMenu) throws {
        func find(_ elements: [MenuElement]) -> MenuItem? {
            for item in items(in: elements) {
                if item.identifier == identifier { return item }
                if let found = item.submenu.flatMap(find) { return found }
            }
            return nil
        }
        let item = try #require(find(menu.elements))
        #expect(item.isEnabled)
        menu.dismiss()
        let action = try #require(item.action)
        action()
    }

    @Test func rightClickOnAVideoOpensAMenuWhoseCommandsChangeThatVideo() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        browser.profile.settings.update { $0.downloadFolder = folder.path }
        let tab = browser.openTab()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        tab.viewport.mediaMenuHooks.pasteboard = { pasteboard }
        await load("/media-menu", in: tab)
        let viewport = tab.viewport
        let clip = CGPoint(x: 100, y: 60)
        func openMenu() async throws -> PopupMenu {
            try #require(try await contextMenu(in: viewport, at: clip))
        }

        var menu = try await openMenu()
        #expect(menu.automationIdentifier == "video-menu")
        #expect(
            menu.elements.map {
                if case .item(let item) = $0 { item.identifier ?? "" } else { "-" }
            } == [
                "video-menu.play", "video-menu.mute", "video-menu.loop", "video-menu.controls",
                "video-menu.speed", "-", "video-menu.fullscreen", "-", "video-menu.open",
                "video-menu.save", "video-menu.copy-address",
            ]
        )
        var shown = items(in: menu.elements)
        #expect(
            shown.map(\.title) == [
                "Play", "Mute", "Loop", "Show controls", "Playback speed", "Enter full screen",
                "Open video in new tab", "Save video as…", "Copy video address",
            ]
        )
        #expect(shown.map(\.shortcut).prefix(2) == ["Space", "M"] && shown[5].shortcut == "F")
        #expect(shown.map(\.isChecked).allSatisfy { !$0 } && shown[4].trailing == "Normal")
        #expect(
            items(in: shown[4].submenu ?? []).map(\.title) == [
                "0.5×", "0.75×", "Normal", "1.25×", "1.5×", "2×",
            ]
        )

        try choose("video-menu.loop", in: menu)
        try await waitFor { tab.title == "true false 1" }
        try choose("video-menu.controls", in: try await openMenu())
        try await waitFor { tab.title == "true true 1" }
        try choose("video-menu.speed.1.5", in: try await openMenu())
        try await waitFor { tab.title == "true true 1.5" }

        // The next menu shows what the element has become.
        menu = try await openMenu()
        shown = items(in: menu.elements)
        #expect(shown.map(\.isChecked).prefix(4) == [false, false, true, true])
        #expect(shown[4].trailing == "1.5×")
        #expect(items(in: shown[4].submenu ?? []).filter(\.isChecked).map(\.title) == ["1.5×"])

        try choose("video-menu.copy-address", in: menu)
        #expect(pasteboard.string(forType: .string) == "https://example.test/clip.mp4")

        // Save asks where first. Declining starts nothing.
        var asked: [String] = []
        var destination: URL?
        tab.viewport.mediaMenuHooks.chooseFile = { name, start, _, answer in
            asked.append("\(name) in \(start?.lastPathComponent ?? "-")")
            answer(destination)
        }
        try choose("video-menu.save", in: try await openMenu())
        #expect(asked == ["clip.mp4 in \(folder.lastPathComponent)"])
        #expect(browser.downloads.entries.isEmpty)

        let chosen = folder.appending(path: "kept.mp4")
        try Data([1]).write(to: chosen)
        destination = chosen
        try choose("video-menu.save", in: try await openMenu())
        let entry = try #require(browser.downloads.entries.first)
        #expect(entry.filename == "kept.mp4" && entry.kind == .download)
        await browser.downloads.waitForCompletion(of: entry.id)
        guard case .completed(let saved, _, _) = browser.downloads.entries.first?.transferState else {
            Issue.record("Expected the video to be saved")
            return
        }
        // The panel asked about the file that was there, so it is replaced.
        #expect(saved?.path == chosen.path)
        #expect(try Data(contentsOf: chosen) == Data([0, 0, 0, 24, 102, 116, 121, 112]))

        // The page keeps the menu of the second video closed, and Shift opens it all the same.
        let own = CGPoint(x: 260, y: 30)
        #expect(try await contextMenu(in: viewport, at: own) == nil)
        let forced = try #require(try await contextMenu(in: viewport, at: own, modifiers: .shift))
        #expect(items(in: forced.elements).map(\.isChecked).prefix(3) == [false, false, true])
        forced.dismiss()
    }

    @Test func mediaMenuLeavesOutWhatDoesNotApplyAndUsesTheFrameTheDocumentAnswersWith() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var hooks = MediaMenu.Hooks()
        hooks.pasteboard = { pasteboard }
        hooks.chooseFile = { name, _, _, answer in answer(folder.appending(path: name)) }
        var sent: [MediaCommand] = []
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }
        func choose(_ title: String, in menu: NSMenu) throws {
            let item = try #require(menu.item(withTitle: title))
            #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        }

        let playing = MediaMenu(
            ContextMenuTarget.MediaTarget(
                element: .video,
                paused: false,
                muted: true,
                hasFrame: true,
                source: URL(string: "https://example.test/media/clip.mp4"),
                isFullscreen: true,
                isInPictureInPicture: true
            ),
            hooks: hooks
        ) { command in
            if case .media(let command) = command { sent.append(command) }
        }
        let menu = playing.menu()
        #expect(
            titles(menu) == [
                "Pause", "Unmute", "Loop", "Show controls", "Playback speed", "-", "Exit picture in picture",
                "Exit full screen", "-", "Copy video frame", "Save video frame as…",
            ]
        )
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        try choose("Copy video frame", in: menu)
        #expect(sent == [.captureFrame] && pasteboard.data(forType: .png) == nil)
        playing.finishFrame(png)
        #expect(pasteboard.data(forType: .png) == png)
        try choose("Save video frame as…", in: menu)
        playing.finishFrame(png)
        #expect(try Data(contentsOf: folder.appending(path: "clip.png")) == png)
        // A picture nobody asked for goes nowhere.
        pasteboard.clearContents()
        playing.finishFrame(png)
        #expect(pasteboard.data(forType: .png) == nil)

        try choose("Exit picture in picture", in: menu)
        #expect(sent.last == .setPictureInPicture(false))
        let offered = MediaMenu(
            ContextMenuTarget.MediaTarget(
                element: .video,
                canEnterFullscreen: true,
                canEnterPictureInPicture: true
            ),
            hooks: hooks
        ) { command in
            if case .media(let command) = command { sent.append(command) }
        }
        #expect(titles(offered.menu()).suffix(2) == ["Picture in picture", "Enter full screen"])
        try choose("Picture in picture", in: offered.menu())
        #expect(sent.last == .setPictureInPicture(true))

        let sound = MediaMenu(
            ContextMenuTarget.MediaTarget(
                element: .audio,
                playbackRate: nil,
                source: URL(string: "https://example.test/sound.mp3"),
                canFetchSource: true
            ),
            hooks: hooks
        ) { _ in }
        #expect(sound.name == .audio)
        #expect(
            titles(sound.menu()) == [
                "Play", "Mute", "Loop", "Show controls", "-", "Open audio in new tab", "Save audio as…",
                "Copy audio address",
            ]
        )
    }

    @Test func aSaveThatFailsBeforeAnyResponseShowsAsAFailedDownload() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = browser.openTab()
        await load("/start", in: tab)
        let file = folder.appending(path: "clip.mp4")
        tab.saveResource(URL(string: "https://example.test/unreachable")!, to: file)
        let entry = try #require(browser.downloads.entries.first)
        await browser.downloads.waitForCompletion(of: entry.id)
        guard case .failed(let message) = browser.downloads.entries.first?.transferState else {
            Issue.record("Expected a failed download")
            return
        }
        #expect(!message.isEmpty && browser.downloads.entries.first?.canRetry == true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aRightClickFromARemoteClientOpensTheMenuTheUsersOwnWould() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        await load("/media-menu", in: tab)
        let adapter = BrowserAutomationAdapter(browser: browser)
        KitMenu.dismiss()
        defer { KitMenu.dismiss() }
        let target = tab.id.raw.uuidString
        // A left press opens nothing.
        try await adapter.dispatchMouseEvent(
            targetId: target,
            event: AutomationMouseEvent(kind: .pressed, x: 100, y: 60, button: "left", buttons: 1)
        )
        try await adapter.dispatchMouseEvent(
            targetId: target,
            event: AutomationMouseEvent(kind: .released, x: 100, y: 60, button: "left")
        )
        #expect(KitMenu.shown?.isShown != true)
        try await adapter.dispatchMouseEvent(
            targetId: target,
            event: AutomationMouseEvent(kind: .pressed, x: 100, y: 60, button: "right", buttons: 2)
        )
        let menu = try #require(KitMenu.shown)
        #expect(menu.isShown && menu.automationIdentifier == "video-menu")
    }

    @Test func savingALocalFileCopiesItAndAMissingOneFails() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source.bin")
        try Data([1, 2, 3, 4]).write(to: source)
        let file = folder.appending(path: "copy.bin")
        try Data([9]).write(to: file)
        let tab = browser.openTab()
        await load("/start", in: tab)

        tab.saveResource(source, to: file)
        let saved = try #require(browser.downloads.entries.first)
        await browser.downloads.waitForCompletion(of: saved.id)
        // The panel has asked about the name, so the file there is replaced.
        #expect(try Data(contentsOf: file) == Data([1, 2, 3, 4]))

        let other = folder.appending(path: "other.bin")
        tab.saveResource(folder.appending(path: "missing.bin"), to: other)
        let failed = try #require(browser.downloads.entries.first { $0.id != saved.id })
        await browser.downloads.waitForCompletion(of: failed.id)
        guard case .failed = browser.downloads.entries.first(where: { $0.id == failed.id })?.transferState
        else {
            Issue.record("Expected a failed download")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: other.path))
    }

    @Test func theViewportShowsOnePictureInPictureAndClosesItWithItsDocument() async throws {
        final class Picture: PictureInPicturePresenting {
            var shown: [CGSize] = []
            var isClosed = false
            let actions: PictureInPictureActions
            init(_ actions: PictureInPictureActions) { self.actions = actions }
            func show(_ source: PictureInPictureSource) { shown.append(source.naturalSize) }
            func close() { isClosed = true }
        }
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        await load("/media-menu", in: tab)
        let viewport = tab.viewport
        var pictures: [Picture] = []
        viewport.makePictureInPicture = { actions in
            pictures.append(Picture(actions))
            return pictures[pictures.count - 1]
        }
        final class Identity {}
        let (document, other, first, second) = (Identity(), Identity(), Identity(), Identity())
        func source(_ node: Identity, in document: Identity, width: CGFloat = 640) -> PictureInPictureSource {
            PictureInPictureSource(
                documentID: ObjectIdentifier(document),
                nodeID: ObjectIdentifier(node),
                naturalSize: CGSize(width: width, height: 360),
                frames: { _ in (nil, false) }
            )
        }

        viewport.apply(.entered(source(first, in: document)))
        #expect(pictures.count == 1 && pictures[0].shown == [CGSize(width: 640, height: 360)])
        // The same element with a new source keeps its picture.
        viewport.apply(.entered(source(first, in: document, width: 480)))
        #expect(pictures.count == 1 && pictures[0].shown.count == 2 && !pictures[0].isClosed)
        // Another element takes the picture over. A document that has none leaves it alone.
        viewport.apply(.entered(source(second, in: document)))
        #expect(pictures.count == 2 && pictures[0].isClosed && !pictures[1].isClosed)
        viewport.apply(.left(ObjectIdentifier(other)))
        #expect(!pictures[1].isClosed && viewport.pictureInPicture != nil)
        viewport.apply(.left(ObjectIdentifier(document)))
        #expect(pictures[1].isClosed && viewport.pictureInPicture == nil)

        // The user closes the picture: nothing shows, and a later report opens a new one.
        viewport.apply(.entered(source(first, in: document)))
        pictures[2].actions.closed()
        #expect(pictures[2].isClosed && viewport.pictureInPicture == nil)
        // A new document takes the place of the one that owned the picture.
        viewport.apply(.entered(source(first, in: document)))
        await load("/start", in: tab)
        #expect(pictures.count == 4 && pictures[3].isClosed && viewport.pictureInPicture == nil)
    }

    @Test func thePictureHasControlsOfItsOwnThatShowUnderThePointer() throws {
        let view = PictureInPictureView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 225)
        view.layoutSubtreeIfNeeded()
        var toggles = 0
        var closes = 0
        view.onTogglePlayback = { toggles += 1 }
        view.onClose = { closes += 1 }
        func pointer(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(
                NSEvent.enterExitEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    eventNumber: 0,
                    trackingNumber: 0,
                    userData: nil
                )
            )
        }

        // Hidden until the pointer is over the picture, and again after it leaves.
        #expect(!view.showsControls)
        view.mouseEntered(with: try pointer(.mouseEntered))
        #expect(view.showsControls)
        view.mouseExited(with: try pointer(.mouseExited))
        #expect(!view.showsControls)

        // The middle button plays or pauses and says which; it sits in the middle.
        #expect(view.playback.accessibilityLabel() == "Play")
        #expect(view.playback.frame.midX == 200 && abs(view.playback.frame.midY - 112.5) <= 0.5)
        view.show(nil, playing: true)
        #expect(view.playback.accessibilityLabel() == "Pause")
        #expect(view.playback.accessibilityPerformPress() && toggles == 1)
        // The way back is in the top leading corner.
        #expect(view.back.accessibilityLabel() == "Back to page")
        #expect(view.controls.isFlipped && view.back.frame.origin == CGPoint(x: 8, y: 8))
        #expect(view.back.accessibilityPerformPress() && closes == 1)

        // Space plays or pauses; another key does not.
        func key(_ characters: String, _ code: UInt16) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: code
                )
            )
        }
        view.keyDown(with: try key(" ", 49))
        #expect(toggles == 2)
        view.keyDown(with: try key("x", 7))
        #expect(toggles == 2 && closes == 1)
    }
}
