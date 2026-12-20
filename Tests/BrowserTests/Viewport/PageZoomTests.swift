import AppKit
import Interface
import Layout
import Testing

@testable import Browser

extension ViewportTests {
    @Test func pageZoomCommandsAndSliderFollowTheSelectedDocument() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "View")?.submenu)
        let zoomIn = try #require(menu.item(withTitle: "Zoom In"))
        let zoomOut = try #require(menu.item(withTitle: "Zoom Out"))
        let reset = try #require(menu.item(withTitle: "Actual Size"))
        #expect([zoomIn, zoomOut, reset].map(\.keyEquivalent) == ["+", "-", "0"])
        let alternate = try #require(menu.items.first { $0.action == zoomIn.action && $0.isHidden })
        #expect(alternate.keyEquivalent == "=" && alternate.allowsKeyEquivalentWhenHidden)
        #expect(!window.validateMenuItem(zoomIn))

        let titles = ["Zoom In", "Zoom Out", "Actual Size"]
        func zoomActions(in elements: [MenuElement]) -> [MenuItem] {
            var actions: [MenuItem] = []
            for case .item(let item) in elements {
                if titles.contains(item.title) { actions.append(item) }
                if let submenu = item.submenu { actions += zoomActions(in: submenu) }
            }
            return actions
        }
        #expect(window.toolbar.more.accessibilityPerformPress())
        let native = try #require(KitMenu.shown)
        #expect(zoomActions(in: native.elements).isEmpty)
        native.dismiss()

        func openDocument(_ tab: BrowserTab) async {
            tab.addressText = "https://example.test/control"
            tab.go()
            await tab.loading?.value
            await tab.viewport.drawing?.value
        }
        func run(_ command: NSMenuItem) throws {
            try #require(window.validateMenuItem(command))
            let action = try #require(command.action)
            #expect(NSApp.sendAction(action, to: window, from: command))
        }
        await openDocument(first)
        try run(zoomIn)
        #expect(first.viewport.zoom.percent == 110)
        #expect(window.toolbar.more.accessibilityPerformPress())
        let popup = try #require(KitMenu.shown)
        let actions = zoomActions(in: popup.elements)
        #expect(actions.map(\.title) == titles)
        #expect(actions.map(\.shortcut) == ["⌘+", "⌘-", "⌘0"])
        #expect(actions.map(\.isEnabled) == [true, true, true])
        let root = try #require(popup.levels.first)
        let list = try #require(children(of: root.panel.surface).first)
        func zoomItem() throws -> NSAccessibilityProtocol {
            try #require(
                children(of: list).first { seen($0).identifier == "window-menu.zoom" }
                    as? NSAccessibilityProtocol
            )
        }
        #expect(try zoomItem().accessibilityLabel() == "Zoom 110%")
        #expect(try zoomItem().accessibilityPerformPress())
        let submenu = try #require(popup.levels.last { $0 !== root })
        let group = try #require(children(of: submenu.panel.surface).first)
        #expect(seen(group) == Seen(identifier: "page-zoom", role: .group, label: "Zoom"))
        let controls = children(of: group)
        #expect(
            controls.map(seen) == [Seen(identifier: "page-zoom.slider", role: .slider, label: "Page zoom")]
        )
        let slider = try #require(controls.first as? Slider)
        #expect(slider.accessibilityValue() as? Double == 110)
        #expect(slider.accessibilityPerformIncrement())
        #expect(first.viewport.zoom.percent == 120)
        #expect(try zoomItem().accessibilityLabel() == "Zoom 120%")
        #expect(slider.accessibilityPerformDecrement())
        let start = NSPoint(x: 1, y: slider.bounds.midY)
        let end = NSPoint(x: slider.bounds.maxX - 1, y: slider.bounds.midY)
        submenu.panel.window.sendEvent(try mouseEvent(.leftMouseDown, in: slider, at: start))
        #expect(first.viewport.zoom.percent == 50)
        #expect(zoomActions(in: popup.elements).map(\.isEnabled) == [true, false, true])
        submenu.panel.window.sendEvent(try mouseEvent(.leftMouseDragged, in: slider, at: end))
        submenu.panel.window.sendEvent(try mouseEvent(.leftMouseUp, in: slider, at: end))
        #expect(first.viewport.zoom.percent == 300)
        #expect(zoomActions(in: popup.elements).map(\.isEnabled) == [false, true, true])
        #expect(!window.validateMenuItem(zoomIn))
        let commands = try #require(children(of: submenu.panel.surface).last)
        #expect(children(of: commands).map { seen($0).label } == titles)
        func choose(_ title: String) throws -> Bool {
            let command = try #require(
                children(of: commands).first { seen($0).label == title } as? NSAccessibilityProtocol
            )
            return command.accessibilityPerformPress()
        }
        #expect(try !choose("Zoom In"))
        slider.setValueFromUser(100)
        #expect(try choose("Zoom In"))
        #expect(first.viewport.zoom.percent == 110)
        #expect(!popup.isShown)

        let second = window.openTab(beside: first)
        await openDocument(second)
        #expect(second.viewport.zoom.percent == 100)
        try run(zoomOut)
        #expect(second.viewport.zoom.percent == 90)
        window.select(first)
        #expect(first.viewport.zoom.percent == 110)
        try run(reset)
        #expect(first.viewport.zoom.percent == 100)
        #expect(second.viewport.zoom.percent == 90)
    }

    @Test func zoomKeepsTheBackingSizeAndScrollsInCSSPixels() async throws {
        let content = Content()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>body{margin:0}div{height:300px}a{display:block;height:20px}</style>
        <div></div><a href="/link">End</a>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await content.navigate(to: url)
        for percent in [200, 110, 80] {
            let size = CGSize(width: 221, height: 176)
            let request = FrameRequest(size: size, scale: 2, scroll: 500, zoom: PageZoom(percent: percent))
            let frame = try #require(try await content.frame(for: request, target: nil))
            #expect(frame.image?.width == 442)
            #expect(frame.image?.height == 352)
            let visible = 17600.0 / Double(percent)
            #expect(frame.request.scroll == 320 - visible)
            #expect(frame.links.first?.rect.maxY == CGFloat(visible))
        }
    }

    @Test func zoomAlignsFocusHitTestingAndEventCoordinates() async throws {
        _ = NSApplication.shared
        let window = KeyWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>body{margin:0}div{height:100px}a{display:block;width:40px;height:20px}</style>
        <div></div><a href="/link">End</a><div></div>
        <a href="/next" style="position:absolute;top:106px;left:50px;width:1px;height:2px"></a>
        <script>
        document.querySelector("a").addEventListener("click", event => {
          event.preventDefault();
          document.title = event.clientX + "," + event.clientY;
        });
        </script>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var title: String?
        viewport.onDocumentUpdate = { if let text = $0.title { title = text } }
        viewport.startPage()
        await viewport.drawing?.value
        viewport.zoom = PageZoom(percent: 200)
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        viewport.moveFocus(.forward)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.scroll == 60)
        #expect(viewport.focusOverlay.path?.boundingBoxOfPath == CGRect(x: 0, y: 80, width: 80, height: 40))
        #expect(abs(viewport.scroller.knobProportion - 60.0 / 220) < 0.001)
        try click(viewport, at: CGRect(x: 60, y: 100, width: 0, height: 0))
        await viewport.pageTasks?.value
        #expect(title == "30,50")
        viewport.moveFocus(.forward)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.focusOverlay.path?.boundingBoxOfPath == CGRect(x: 100, y: 92, width: 2, height: 4))
    }
}
