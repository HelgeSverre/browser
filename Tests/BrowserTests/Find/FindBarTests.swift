import AppKit
import Carbon.HIToolbox
import Interface
import Testing

@testable import Browser

extension ViewportTests {
    @Test func findInPageFollowsTheKeyboardAndRevealsTheCurrentMatch() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let host = try #require(window.window)
        let item = try #require(MenuCommands.actionsMenu(in: window).item(withTitle: "Find in Page"))
        #expect(item.action == #selector(BrowserWindow.findInPage(_:)))
        #expect(!window.validateMenuItem(item))
        let command = try #require(
            MenuCommands.mainMenu().main.item(withTitle: "Go")?.submenu?.item(withTitle: "Find in Page")
        )
        #expect(command.keyEquivalent == "f" && command.keyEquivalentModifierMask == .command)
        tab.addressText = "https://example.test/tab"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        window.zoomPageIn(nil)
        await viewport.drawing?.value
        #expect(viewport.zoom.percent == 110)
        let chrome = try #require(window.chrome)
        let original = viewport.bounds
        let layout = chrome.arrangement
        #expect(window.validateMenuItem(command))
        window.findInPage(nil)
        let bar = try #require(window.chrome?.findBar)
        #expect(chrome.arrangement == layout)
        #expect(viewport.bounds == original)
        let page = chrome.convert(viewport.bounds, from: viewport)
        #expect(page.contains(bar.frame))
        #expect(bar.frame.midX > page.midX)
        #expect(bar.frame.minY - page.minY < bar.frame.height)
        let close = bar.close.convert(
            CGPoint(x: bar.close.bounds.midX, y: bar.close.bounds.midY),
            to: chrome.superview
        )
        #expect(chrome.hitTest(close)?.isDescendant(of: bar.close) == true)
        #expect(bar.field.editor.currentEditor() === host.firstResponder)
        func press(_ key: String, _ code: Int, modifiers: NSEvent.ModifierFlags = []) async throws {
            host.sendEvent(try keyEvent(key, code: code, modifiers: modifiers, in: host))
            await viewport.drawing?.value
            bar.layoutSubtreeIfNeeded()
        }
        // Before, Middle and After contain four occurrences, two below the fold.
        try await press("e", kVK_ANSI_E)
        #expect(bar.count.text == "1 of 4")
        // The software renderer receives the same list as Metal. The first match
        // should have a different tint when active, inactive and cleared.
        let request = try #require(viewport.frameData?.request)
        func sample(_ request: FrameRequest, at point: CGPoint) async throws -> NSColor {
            let frame = try await viewport.content.frame(for: request, target: nil)
            let bitmap = NSBitmapImageRep(cgImage: try #require(frame?.image))
            return try #require(
                bitmap.colorAt(x: Int(point.x * request.rasterScale), y: Int(point.y * request.rasterScale))
            )
        }
        let first = try #require(viewport.frameData?.searchResults.current?.rects.first)
        let point = CGPoint(x: first.midX, y: first.midY)
        var moved = request
        moved.search = request.search.moving(by: 1)
        let active = try await sample(request, at: point)
        let inactive = try await sample(moved, at: point)
        moved.search = .init(query: "")
        let plain = try await sample(moved, at: point)
        #expect(active != inactive && active != plain && inactive != plain)
        #expect(viewport.frameData?.request.scroll == 0)
        try await press("\u{F700}", kVK_UpArrow)
        #expect(bar.count.text == "4 of 4")
        #expect((viewport.frameData?.request.scroll ?? 0) > 0)
        func checkLastMatchVisible() throws {
            let frame = try #require(viewport.frameData)
            let rect = try #require(frame.searchResults.current?.rects.first)
            #expect(frame.searchResults.currentIndex == 3)
            #expect(rect.minY >= frame.request.scroll)
            #expect(rect.maxY <= frame.request.scroll + frame.request.cssSize.height)
        }
        let expanded = viewport.bounds.size
        viewport.setFrameSize(CGSize(width: expanded.width, height: expanded.height / 2))
        await viewport.drawing?.value
        try checkLastMatchVisible()
        window.zoomPageIn(nil)
        await viewport.drawing?.value
        try checkLastMatchVisible()
        viewport.scroll(by: -2000)
        await viewport.drawing?.value
        viewport.setFrameSize(expanded)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.scroll == 0)
        try await press("\r", kVK_Return)
        #expect(bar.count.text == "1 of 4")
        try await press("\u{F701}", kVK_DownArrow)
        #expect(bar.count.text == "2 of 4")
        try await press("\r", kVK_Return, modifiers: .shift)
        #expect(bar.count.text == "1 of 4")
        try await press("z", kVK_ANSI_Z)
        #expect(bar.count.text == "No matches")
        #expect(!bar.next.isEnabled && !bar.previous.isEnabled)
        try await press("\u{1b}", kVK_Escape)
        #expect(window.chrome?.findBar == nil)
        #expect(viewport.bounds == original)
        #expect(chrome.arrangement == layout)
        #expect(host.firstResponder === viewport)
        #expect(viewport.frameData?.searchResults.matches.isEmpty == true)
    }

    @Test func findAvoidsTheCurrentMatchWhenThePageNarrows() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let chrome = try #require(window.chrome)
        let viewport = tab.viewport
        await load("/fixed-text", in: tab)
        window.findInPage(nil)
        let bar = try #require(chrome.findBar)
        let initial = bar.frame
        bar.field.text = "word"
        bar.field.onChange?(bar.field.text)
        await viewport.drawing?.value
        func checkMatch() throws -> CGRect {
            let match = try #require(viewport.frameData?.searchResults.current?.rects.first)
            let highlight = chrome.convert(match, from: viewport)
            #expect(!bar.frame.intersects(highlight))
            #expect(chrome.convert(viewport.bounds, from: viewport).contains(bar.frame))
            return highlight
        }
        let highlight = try checkMatch()
        #expect(initial.intersects(highlight))

        browser.profile.settings.update { $0.bookmarksPosition = .side }
        window.window?.setContentSize(WindowChrome.minimumSize)
        chrome.layoutSubtreeIfNeeded()
        await viewport.drawing?.value
        bar.layoutSubtreeIfNeeded()
        _ = try checkMatch()
        #expect(!bar.field.frame.intersects(bar.previous.frame))
        #expect(bar.bounds.contains(bar.close.frame))
        #expect(bar.count.text == "1 of 1")
    }

    @Test func findInPageExposesItsCommandsAndClearsHighlightsWhenLeavingTheTab() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        tab.addressText = "https://example.test/start"
        tab.go()
        await tab.loading?.value
        window.findInPage(nil)
        let bar = try #require(window.chrome?.findBar)
        let root = try #require(window.window?.contentView)
        let regions = NSAccessibility.unignoredChildren(from: [root]).compactMap { $0 as? NSObject }
        #expect(regions.prefix(3).map { seen($0).identifier } == ["tab-strip", "toolbar", "find-bar"])
        #expect(seen(bar) == Seen(identifier: "find-bar", role: .group, label: "Find in page"))
        let elements = children(of: bar)
        #expect(
            elements.map(seen) == [
                Seen(identifier: "find-field", role: .textField, label: "Find in page"),
                Seen(identifier: "find-count", role: .staticText, label: "Matches"),
                Seen(identifier: "find-previous", role: .button, label: "Previous match"),
                Seen(identifier: "find-next", role: .button, label: "Next match"),
                Seen(identifier: "find-close", role: .button, label: "Close find bar"),
            ]
        )
        bar.field.text = "Next"
        #expect(bar.field.editor.sendAction(bar.field.editor.action, to: bar.field.editor.target))
        await tab.viewport.drawing?.value
        let count = try #require(elements.dropFirst().first as? NSAccessibilityProtocol)
        #expect(count.accessibilityValue() as? String == "1 of 1")
        #expect(bar.count.frame.width > 0)
        #expect(bar.next.accessibilityPerformPress())
        #expect(bar.previous.accessibilityPerformPress())
        #expect(bar.close.accessibilityPerformPress())
        #expect(window.chrome?.findBar == nil)
        window.findInPage(nil)
        let again = try #require(window.chrome?.findBar)
        again.field.text = "Next"
        #expect(again.field.editor.sendAction(again.field.editor.action, to: again.field.editor.target))
        await tab.viewport.drawing?.value
        #expect(tab.viewport.frameData?.searchResults.current != nil)
        window.openTab()
        #expect(window.chrome?.findBar == nil)
        await tab.viewport.drawing?.value
        #expect(tab.viewport.frameData?.searchResults.current == nil)
        window.select(tab)
        #expect(window.chrome?.findBar == nil)
        window.findInPage(nil)
        tab.reload()
        await tab.loading?.value
        #expect(window.chrome?.findBar == nil)
    }
}
