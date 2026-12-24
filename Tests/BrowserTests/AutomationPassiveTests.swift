import AppKit
import Automation
import Foundation
import Profile
import Testing

@testable import Browser

/// A client that only attaches must leave the window as it was. `agent/check-remote-control.swift`
/// checks the same for the page.
@Suite("Attaching leaves the window alone", .serialized)
@MainActor
struct AutomationPassiveTests {
    enum Focus: CaseIterable { case page, address }
    enum Client: CaseIterable { case cdp, bidi }

    /// Everything the user can see or reach with the keyboard, in every window.
    @MainActor
    private struct Look {
        var lines: [String] = []
        var pixels: [Data] = []

        init(_ browser: Browser) throws {
            lines.append("key \(Self.name(NSApp.keyWindow)) main \(Self.name(NSApp.mainWindow))")
            lines.append("active \(NSApp.isActive) menu \(NSApp.mainMenu.map(Self.titles) ?? [])")
            for controller in browser.windows {
                let window = try #require(controller.window)
                lines.append("window \(window.title) \(window.frame) visible \(window.isVisible)")
                lines.append("focus \(Self.name(window.firstResponder))")
                lines.append("sheets \(window.sheets.count) children \(window.childWindows?.count ?? 0)")
                lines.append(
                    "tabs \(controller.strip.tabs) selected \(Self.name(controller.selectedTab))"
                )
                lines.append("address \(controller.address.displayedText)")
                lines.append("developer \(controller.developer.isOpen)")
                let content = try #require(window.contentView)
                content.layoutSubtreeIfNeeded()
                add(content, depth: 0)
                let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: bitmap)
                pixels.append(try #require(bitmap.tiffRepresentation))
            }
        }

        private mutating func add(_ view: NSView, depth: Int) {
            lines.append(
                """
                \(depth) \(Self.name(view)) \(view.frame) hidden \(view.isHidden) alpha \(view.alphaValue) \
                \(view.accessibilityIdentifier()) \(view.accessibilityLabel() ?? "") \
                \(view.accessibilityValue().map { "\($0)" } ?? "") \(view.toolTip ?? "")
                """
            )
            for child in view.subviews { add(child, depth: depth + 1) }
        }

        private static func name(_ object: AnyObject?) -> String {
            object.map { "\(type(of: $0)) \(UInt(bitPattern: ObjectIdentifier($0).hashValue))" } ?? "none"
        }

        private static func titles(_ menu: NSMenu) -> [String] {
            menu.items.flatMap {
                ["\($0.title) \($0.isEnabled) \($0.state.rawValue)"] + ($0.submenu.map(titles) ?? [])
            }
        }

        func differences(from other: Look) -> [String] {
            var changes = lines.difference(from: other.lines).map { "\($0)" }
            if pixels != other.pixels { changes.append("pixels") }
            return changes
        }
    }

    /// Commands without an effect of their own: they connect, attach and turn events on or off.
    private actor Connection {
        private let task: URLSessionWebSocketTask
        private var nextID = 1

        init(_ address: String?) throws {
            task = URLSession.shared.webSocketTask(with: try #require(address.flatMap(URL.init)))
            task.resume()
        }

        @discardableResult
        func send(_ method: String, _ params: JSONValue = [:], session: String? = nil) async throws
            -> JSONValue
        {
            let id = nextID
            nextID += 1
            var message: [String: JSONValue] = ["id": .int(id), "method": .string(method), "params": params]
            if let session { message["sessionId"] = .string(session) }
            try await task.send(.string(try JSONValue.object(message).encodeString()))
            while true {
                guard case .string(let text) = try await task.receive() else { continue }
                let reply = try JSONValue.decode(text)
                guard reply["id"]?.intValue == id else { continue }
                try #require(reply["error"] == nil, "\(method): \(text)")
                return reply["result"] ?? [:]
            }
        }

        func close() { task.cancel(with: .normalClosure, reason: nil) }
    }

    /// Lets late changes arrive before the window is looked at.
    private func look(at browser: Browser) async throws -> Look {
        try await Task.sleep(for: .milliseconds(300))
        return try Look(browser)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Client.allCases, Focus.allCases)
    func attachingChangesNothingInTheWindow(client: Client, focus: Focus) async throws {
        let browser = Browser(session: TabPages.session(), profile: UserProfile())
        defer { for tab in browser.tabs { tab.close() } }
        let adapter = BrowserAutomationAdapter(browser: browser)
        let front = browser.openTab()
        let window = try #require(front.host as? BrowserWindow)
        let behind = try await adapter.createTarget(
            url: "https://example.test/next",
            width: nil,
            height: nil,
            userContextId: nil
        )
        let ids = [front.id.raw.uuidString, behind.id]
        _ = try await adapter.navigate(
            targetId: ids[0],
            url: "https://example.test/start",
            frameId: nil,
            waitUntil: .complete
        )
        try await adapter.activateTarget(ids[0])
        switch focus {
        case .page: window.window?.makeFirstResponder(front.viewport)
        case .address:
            window.openLocation(nil)
            let editor = try #require(window.window?.firstResponder as? NSTextView)
            editor.insertText("unfinished", replacementRange: editor.selectedRange())
        }

        let server = AutomationServer.makeDefault(backend: adapter)
        _ = try await server.start()
        let before = try await look(at: browser)
        #expect(try await look(at: browser).differences(from: before) == [], "The window is not still")

        switch client {
        case .cdp:
            let connection = try Connection(await server.webSocketDebuggerURL)
            try await connection.send("Target.setDiscoverTargets", ["discover": true])
            var sessions: [String] = []
            for id in ids {
                let attached = try await connection.send(
                    "Target.attachToTarget",
                    ["targetId": .string(id), "flatten": true]
                )
                sessions.append(try #require(attached["sessionId"]?.stringValue))
            }
            #expect(try await look(at: browser).differences(from: before) == [], "Attached")
            let domains = ["Page", "Runtime", "DOM", "Network", "Log", "Accessibility"]
            for session in sessions {
                for domain in domains { try await connection.send("\(domain).enable", session: session) }
                try await connection.send(
                    "Page.setLifecycleEventsEnabled",
                    ["enabled": true],
                    session: session
                )
            }
            #expect(try await look(at: browser).differences(from: before) == [], "Enabled")
            for domain in domains { try await connection.send("\(domain).disable", session: sessions[0]) }
            try await connection.send("Target.detachFromTarget", ["sessionId": .string(sessions[0])])
            #expect(try await look(at: browser).differences(from: before) == [], "Detached")
            await connection.close()
        case .bidi:
            let connection = try Connection(await server.bidiWebSocketURL)
            try await connection.send("session.new", ["capabilities": [:]])
            let events: JSONValue = ["events": ["browsingContext", "script", "network", "log"]]
            try await connection.send("session.subscribe", events)
            try await connection.send("browsingContext.getTree")
            #expect(try await look(at: browser).differences(from: before) == [], "Subscribed")
            try await connection.send("session.end")
            await connection.close()
        }
        #expect(try await look(at: browser).differences(from: before) == [], "Disconnected")

        // The comparison sees a tab that a command brings to the front.
        try await adapter.activateTarget(ids[1])
        let activated = try await look(at: browser).differences(from: before)
        #expect(activated.contains { $0.contains("selected") })
        #expect(activated.contains("pixels"))
        await server.stop()
    }
}
