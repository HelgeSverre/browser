import AppKit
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

        try choose("video-menu.save", in: try await openMenu())
        try await waitFor { !browser.downloads.entries.isEmpty }
        let entry = try #require(browser.downloads.entries.first)
        await browser.downloads.waitForCompletion(of: entry.id)
        guard case .saved(let file) = browser.downloads.entries.first?.state else {
            Issue.record("Expected the video to be saved")
            return
        }
        #expect(file.deletingLastPathComponent().path == folder.path)
        #expect(try Data(contentsOf: file) == Data([0, 0, 0, 24, 102, 116, 121, 112]))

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
        hooks.chooseFile = { name, _, answer in answer(folder.appending(path: name)) }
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
                isFullscreen: true
            ),
            hooks: hooks
        ) { command in
            if case .media(let command) = command { sent.append(command) }
        }
        let menu = playing.menu()
        #expect(
            titles(menu) == [
                "Pause", "Unmute", "Loop", "Show controls", "Playback speed", "-", "Exit full screen", "-",
                "Copy video frame", "Save video frame as…",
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
}
