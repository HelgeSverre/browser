import AppKit
import Darwin
import Foundation
import Profile
import QuartzCore
import TerminalHost
import TerminalUI
import Testing

@testable import Browser

private final class KeyableWindow: NSWindow {
    var forcedKey = false
    override var isKeyWindow: Bool { forcedKey }
}

@MainActor
@Suite(.serialized)
struct TerminalPageTests {
    private func waitUntil(
        timeout: Duration = .seconds(5),
        poll: Duration = .milliseconds(50),
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: poll)
        }
        return predicate()
    }

    @Test func interactiveShellDoesNotInheritColorSuppressionFromADumbTerminal() {
        let launcher = TerminalPage.loginShell(inheriting: ["TERM": "dumb", "NO_COLOR": "1"])
        #expect(launcher.environment["NO_COLOR"] == "")

        let interactive = TerminalPage.loginShell(inheriting: ["TERM": "xterm-256color", "NO_COLOR": "1"])
        #expect(interactive.environment["NO_COLOR"] == nil)
        #expect(TerminalPage.loginShell(inheriting: ["TERM": "dumb"]).environment["NO_COLOR"] == nil)
    }

    @Test func terminalStartupFindZoomAndExit() async throws {
        let browser = Browser()
        let terminalTab = browser.openTab(showing: .terminal)
        let window = try #require(terminalTab.host as? BrowserWindow)
        let startTab = window.openTab(beside: terminalTab, selected: false, showing: .start)
        let nsWindow = try #require(window.window)
        let page = try #require(window.selectedTerminalPage)

        nsWindow.makeKeyAndOrderFront(nil)
        nsWindow.contentView?.layoutSubtreeIfNeeded()

        #expect(page.canvas.layer is CAMetalLayer)
        #expect(nsWindow.firstResponder === page.canvas)
        #expect(TerminalFonts.defaultFamily == "Obel Mono")
        // The Nerd Font folder icon used by directory listings.
        #expect(NSFont(name: "SymbolsNFM", size: 13)?.coveredCharacterSet.contains("\u{F07B}") == true)

        let started = await waitUntil {
            page.session.processIdentifier != nil
                && page.canvas.gridSize != nil
                && !page.canvas.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        #expect(started)
        let resolvedPID1 = try #require(page.session.processIdentifier)

        // Environment & shell integration.
        let envOut = "/tmp/browser-terminal-env-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: envOut) }
        page.session.send(
            text:
                "printf 'TERM_PROGRAM=%s\\nTERM=%s\\nINT=%s\\n' \"$TERM_PROGRAM\" \"$TERM\" \"$HELGE_TERMINAL_INTEGRATION_DIRECTORY\" > '\(envOut)' && echo ENV_DONE\r"
        )
        let echoed = await waitUntil { page.canvas.visibleText.contains("ENV_DONE") }
        #expect(echoed)
        let envContents = (try? String(contentsOfFile: envOut, encoding: .utf8)) ?? ""
        #expect(envContents.contains("TERM_PROGRAM=Browser"))
        #expect(envContents.contains("TERM=xterm-256color"))
        #expect(envContents.contains("ShellIntegration"))

        // OSC 0 title propagation.
        page.session.send(text: "printf '\\033]0;Custom Tab Title\\007'\r")
        let titled = await waitUntil {
            terminalTab.title == "Custom Tab Title" && nsWindow.title == "Custom Tab Title"
        }
        #expect(titled)

        // Find bar lifecycle & validation state.
        #expect(!page.isFindVisible)
        #expect(!page.canFindNext)
        #expect(!page.canFindPrevious)
        window.findInPage(nil)
        #expect(page.isFindVisible)
        window.select(startTab)
        window.select(terminalTab)
        #expect(!page.isFindVisible)

        // Font zoom via public increaseFont / decreaseFont / resetFont, preserved across theme color updates.
        let gridBefore = try #require(page.canvas.gridSize)
        let fontBefore = page.canvas.fontSize
        for _ in 0..<5 { window.zoomPageIn(nil) }
        let zoomedIn = await waitUntil(timeout: .seconds(2)) {
            guard let g = page.canvas.gridSize else { return false }
            return g.columns < gridBefore.columns && g.rows < gridBefore.rows
        }
        #expect(zoomedIn)
        #expect(page.canvas.fontSize == fontBefore + 5)
        var recoloredConfig = page.canvas.configuration
        recoloredConfig.session.colors = recoloredConfig.session.colors == .light ? .standard : .light
        page.canvas.apply(recoloredConfig)
        #expect(page.canvas.fontSize == fontBefore + 5)
        window.resetPageZoom(nil)
        let resetDone = await waitUntil(timeout: .seconds(2)) {
            page.canvas.gridSize?.columns == gridBefore.columns
                && page.canvas.gridSize?.rows == gridBefore.rows
                && page.canvas.fontSize == fontBefore
        }
        #expect(resetDone)

        // Shell exit closes tab & terminates process via SessionEnd.closesPane.
        page.session.send(text: "exit\r")
        let exitedAndClosed = await waitUntil {
            window.tabs[terminalTab.id] == nil && kill(resolvedPID1, 0) != 0
        }
        #expect(exitedAndClosed)

        // Navigating away from about:terminal to about:start terminates the child shell.
        let tabNav = window.openTab(showing: .terminal)
        let pageNav = try #require(window.selectedTerminalPage)
        let startedNav = await waitUntil { pageNav.session.processIdentifier != nil }
        #expect(startedNav)
        let pidNav = try #require(pageNav.session.processIdentifier)
        tabNav.show(.start)
        let killedNav = await waitUntil(timeout: .seconds(3)) {
            kill(pidNav, 0) != 0
        }
        #expect(killedNav)

        // Closing tab terminates child shell and waitForChildrenToExit completes.
        let tab2 = window.openTab(showing: .terminal)
        let page2 = try #require(window.selectedTerminalPage)
        let started2 = await waitUntil { page2.session.processIdentifier != nil }
        #expect(started2)
        let pid2 = try #require(page2.session.processIdentifier)
        window.close(tab2)
        let killed2 = await waitUntil(timeout: .seconds(3)) {
            kill(pid2, 0) != 0
        }
        await TerminalSession.waitForChildrenToExit()
        #expect(killed2)
    }

    @Test func terminalFocusNotificationsWithKeyableWindow() async throws {
        let runtime = TerminalRuntime()
        let page = TerminalPage(runtime: runtime, onTitle: { _ in }, onOpenLink: { _ in }, onClose: {})
        let window = KeyableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let other = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        page.frame = host.bounds
        host.addSubview(page)
        host.addSubview(other)
        window.contentView = host
        window.contentView?.layoutSubtreeIfNeeded()
        defer {
            page.close()
            window.close()
        }

        window.forcedKey = false
        window.makeFirstResponder(page.canvas)
        let started = await waitUntil {
            page.session.processIdentifier != nil
                && page.canvas.gridSize != nil
                && !page.canvas.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        #expect(started)

        let focusLog = "/tmp/browser-terminal-focus-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: focusLog) }
        page.session.send(
            text:
                "printf '\\033[?1004h'; /usr/bin/python3 -c 'import os,sys,tty; tty.setraw(0); f=open(sys.argv[1],\"ab\",0); f.write(b\"READY\\n\"); \nwhile True:\n d=os.read(0,64)\n if not d or b\"\\x03\" in d: break\n f.write(repr(d).encode()+b\"\\n\")' '\(focusLog)'\r"
        )
        let logReady = await waitUntil {
            ((try? String(contentsOfFile: focusLog, encoding: .utf8)) ?? "").contains("READY")
        }
        #expect(logReady)
        func logText() -> String { (try? String(contentsOfFile: focusLog, encoding: .utf8)) ?? "" }

        window.forcedKey = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        let focusInOnBecomeKeyNote = await waitUntil(timeout: .seconds(2)) {
            logText().contains("\\x1b[I")
        }

        let beforeResign = logText()
        window.forcedKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        let focusOutOnResignKeyNote = await waitUntil(timeout: .seconds(2)) {
            logText().components(separatedBy: "\\x1b[O").count
                > beforeResign.components(separatedBy: "\\x1b[O").count
        }

        page.session.rawInput(Data([0x03]))
        try? await Task.sleep(for: .milliseconds(100))

        #expect(focusInOnBecomeKeyNote)
        #expect(focusOutOnResignKeyNote)
    }

    @Test func verifyNewEmbeddingAPIs() async throws {
        let rendering = try TerminalRendering()
        let customPB = NSPasteboard(name: NSPasteboard.Name("browser.terminal.test.\(UUID().uuidString)"))
        defer { customPB.releaseGlobally() }
        let uniquePaste = "CUSTOM_PB_TOKEN_\(UUID().uuidString.prefix(8))"
        customPB.clearContents()
        customPB.setString(uniquePaste, forType: .string)

        let clipboard = ClipboardAccess(
            writingTo: customPB,
            decidingReads: { _, _, answer in answer(.deny) }
        )
        #expect(clipboard.pasteboard === customPB)

        let session = TerminalSession(launch: .loginShell(cwd: NSHomeDirectory()), startsAtFirstGrid: true)
        session.setNotificationsAvailable(true)
        var reportedDirs: [URL?] = []
        var notifications: [TerminalNotificationRequest] = []
        session.onWorkingDirectory = { reportedDirs.append($0) }
        session.onNotification = { notifications.append($0) }

        let canvas1 = TerminalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            session: session,
            rendering: rendering,
            clipboard: clipboard,
            configuration: TerminalViewConfiguration(
                fontSize: 13,
                ligatures: true,
                cursorStyle: 2,
                contentInset: 10,
                session: TerminalSessionConfiguration(colors: .light)
            )
        )
        let started = await waitUntil {
            session.processIdentifier != nil
                && !canvas1.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        #expect(started)

        // paste(_:) reads from customPB instead of .general.
        canvas1.paste(nil)
        let pasted = await waitUntil(timeout: .seconds(3)) {
            canvas1.visibleText.contains(uniquePaste)
        }
        #expect(pasted)
        session.rawInput(Data([0x0d]))
        try? await Task.sleep(for: .milliseconds(250))

        // OSC 7 workingDirectory + OSC 9 notification callbacks.
        let marker = "REATTACH_MARKER_\(UUID().uuidString.prefix(8))"
        session.send(
            text: "cd /tmp && printf '\\033]9;Hello from browser\\007' && echo \(marker)\r"
        )
        let gotCallbacks = await waitUntil(timeout: .seconds(3)) {
            reportedDirs.contains(where: { $0?.path == "/tmp" })
                && notifications.contains(where: {
                    $0.body == "Hello from browser" || $0.title == "Hello from browser"
                })
        }
        #expect(gotCallbacks)

        // Explicit detach() and reattach to the same live session.
        canvas1.detach()
        let canvas2 = TerminalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            session: session,
            rendering: rendering,
            clipboard: clipboard,
            configuration: TerminalViewConfiguration(fontSize: 13)
        )
        let reattached = await waitUntil(timeout: .seconds(3)) {
            canvas2.visibleText.contains(marker)
        }
        #expect(reattached)

        canvas2.detach()
        session.close()
        await TerminalSession.waitForChildrenToExit()
    }

    @Test func movingTerminalTabToNewWindowKeepsShellAndZoomAlive() async throws {
        let browser = Browser()
        let startTab = browser.openTab(showing: .start)
        let window1 = try #require(startTab.host as? BrowserWindow)
        let terminalTab = window1.openTab(beside: startTab, selected: true, showing: .terminal)
        let page = try #require(window1.selectedTerminalPage)
        let nsWindow1 = try #require(window1.window)
        nsWindow1.makeKeyAndOrderFront(nil)
        nsWindow1.contentView?.layoutSubtreeIfNeeded()

        let started = await waitUntil {
            page.session.processIdentifier != nil
                && page.canvas.gridSize != nil
                && !page.canvas.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        #expect(started)
        let pid1 = try #require(page.session.processIdentifier)

        let marker = "MOVE_MARKER_\(UUID().uuidString.prefix(8))"
        page.session.send(text: "echo \(marker)\r")
        let echoed = await waitUntil { page.canvas.visibleText.contains(marker) }
        #expect(echoed)

        let baseFont = page.canvas.fontSize
        for _ in 0..<3 { window1.zoomPageIn(nil) }
        #expect(page.canvas.fontSize == baseFont + 3)

        let window2 = try #require(browser.moveToNewWindow(terminalTab))
        let nsWindow2 = try #require(window2.window)
        defer { if !window2.tabs.isEmpty { nsWindow2.close() } }
        #expect(window2.selectedTerminalPage === page)
        #expect(page.session.processIdentifier == pid1)
        #expect(kill(pid1, 0) == 0)
        #expect(page.canvas.visibleText.contains(marker))
        #expect(page.canvas.fontSize == baseFont + 3)

        page.session.send(text: "printf '\\033]0;Moved Tab Title\\007'\r")
        let retitled = await waitUntil {
            terminalTab.title == "Moved Tab Title" && nsWindow2.title == "Moved Tab Title"
        }
        #expect(retitled)

        page.session.send(text: "exit\r")
        let exitedAndClosed = await waitUntil {
            window2.tabs[terminalTab.id] == nil && kill(pid1, 0) != 0
        }
        #expect(exitedAndClosed)
        await TerminalSession.waitForChildrenToExit()
    }
}
