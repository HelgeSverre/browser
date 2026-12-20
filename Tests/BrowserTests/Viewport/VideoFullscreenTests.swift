import AppKit
import Testing

@testable import Browser

extension ViewportTests {
    @Test func fullscreenExitControl() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let chrome = try #require(window.chrome)
        var exited = false
        chrome.onExitFullscreen = { exited = true }
        chrome.pageFullscreen = true
        chrome.layoutSubtreeIfNeeded()
        let button = try #require(
            chrome.subviews.first { $0.identifier?.rawValue == "fullscreen-exit" } as? NSButton
        )
        #expect(button.image != nil)
        #expect(button.accessibilityLabel() == "Exit Full Screen")
        #expect(chrome.bounds.contains(button.frame))
        #expect(button.frame.width == button.frame.height)
        button.performClick(nil)
        #expect(exited)
        chrome.pageFullscreen = false
        #expect(button.superview == nil)
    }

    @Test func fullScreenVideoCommandUsesTheLargestVisibleVideoAndAppearsInBothViewMenus() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let view = try #require(MenuCommands.mainMenu().main.item(withTitle: "View")?.submenu)
        let command = try #require(view.item(withTitle: "Full Screen Video"))
        let toolbarCommand = try #require(
            MenuCommands.actionsMenu(in: window).item(withTitle: "Full Screen Video")
        )

        #expect(command.keyEquivalent.isEmpty)
        #expect(command.action == toolbarCommand.action)
        #expect(!window.validateMenuItem(command))

        await load("/fullscreen-video", in: tab)

        let region = try #require(tab.viewport.fullscreenVideoRegion)
        #expect(region.rect.size == CGSize(width: 160, height: 90))
        #expect(window.validateMenuItem(command))
        #expect(NSApp.sendAction(try #require(command.action), to: window, from: command))
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
        #expect(tab.viewport.frameData?.isFullscreen == true)
        #expect(!window.validateMenuItem(command))
    }
}
