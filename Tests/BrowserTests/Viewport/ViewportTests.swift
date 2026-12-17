import AppKit
import Carbon.HIToolbox
import DOM
import Layout
import Networking
import Synchronization
import Testing

@testable import Browser
@testable import Web

@MainActor
@Suite("Browser viewport", .serialized)
struct ViewportTests {
    @Test func spacePressesAFocusedButtonWithoutPagingTheDocument() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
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
        <style>body { margin:0 } div { height:200px } button { width:30px } button:active { width:90px }</style>
        <button>Action</button><div></div>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        viewport.moveFocus(.forward)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        func space(_ type: NSEvent.EventType, repeated: Bool = false) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: " ",
                    charactersIgnoringModifiers: " ",
                    isARepeat: repeated,
                    keyCode: UInt16(kVK_Space)
                )
            )
        }
        for repeated in [false, true] {
            viewport.keyDown(with: try space(.keyDown, repeated: repeated))
            await viewport.pageTasks?.value
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 0)
            #expect(viewport.frameData?.focusTargets.first?.rects.first?.width == 90)
        }
        viewport.keyUp(with: try space(.keyUp))
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.focusTargets.first?.rects.first?.width == 30)
    }

    @Test func keyboardFocusRevealsLinksAndActivatesTheFocusedDestination() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 360, height: 180),
            styleMask: [.titled, .resizable],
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
        <style>body{margin:0}div{height:190px}a{display:block;height:20px}</style>
        <div></div><a href="/first">First</a><div></div><div></div><a href="/second" target="_bLaNk">Second</a><div></div>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var activated: [String] = []
        viewport.onLink = { href, disposition in
            #expect(disposition == .newTab)
            activated.append(href)
        }
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        func press(_ key: Int, modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: "",
                    charactersIgnoringModifiers: "",
                    isARepeat: repeated,
                    keyCode: UInt16(key)
                )
            )
            window.sendEvent(event)
        }
        let initial = try #require(viewport.frameData)
        let first = try #require(initial.focusTargets.first)
        let second = try #require(initial.focusTargets.last)
        try press(kVK_Tab)
        #expect(viewport.focusedTargetID == first.id)
        try press(kVK_Tab)
        await viewport.drawing?.value
        #expect(viewport.focusedTargetID == second.id)
        let revealed = try #require(viewport.frameData?.focusTargets.last?.rects.last)
        #expect(revealed.maxY == viewport.bounds.maxY)
        try press(kVK_Return)
        try press(kVK_Return, repeated: true)
        await viewport.pageTasks?.value
        #expect(activated == ["/second"])

        var exited = false
        viewport.onFocusExit = { exited = true }
        try press(kVK_Tab)
        #expect(exited && viewport.focusedTargetID == nil)
        try press(kVK_Tab, modifiers: .shift)
        #expect(viewport.focusedTargetID == second.id)
        try press(kVK_Tab, modifiers: .shift)
        #expect(viewport.focusedTargetID == first.id)
        try press(kVK_Home)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.scroll == 0)
        try #require(window.makeFirstResponder(nil))
        #expect(viewport.focusedTargetID == nil)
    }

    @Test func suspendedFocusSurvivesLosingFirstResponderUntilARealResign() async throws {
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
        <button>Action</button>
        <script>
          const button = document.querySelector("button");
          button.addEventListener("blur", () => { document.title = "blurred"; });
          button.addEventListener("click", () => {
            document.title = document.activeElement === button ? "still focused" : "lost";
          });
        </script>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var titles: [String] = []
        viewport.onDocumentUpdate = { update in
            if let title = update.title { titles.append(title) }
        }
        func settle() async {
            await viewport.pageTasks?.value
            await viewport.drawing?.value
        }
        viewport.startPage()
        await settle()
        try #require(window.makeFirstResponder(viewport))
        viewport.moveFocus(.forward)
        await settle()
        let button = try #require(viewport.frameData?.focusTargets.first)
        #expect(viewport.focusedTargetID == button.id)
        #expect(!viewport.focusOverlay.isHidden)

        viewport.suspendFocus()
        await settle()
        #expect(window.firstResponder !== viewport)
        #expect(viewport.focusOverlay.isHidden)
        #expect(viewport.focusedTargetID == button.id)

        viewport.resumeFocus()
        try #require(window.makeFirstResponder(viewport))
        #expect(!viewport.focusOverlay.isHidden)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(
                NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: " ",
                    charactersIgnoringModifiers: " ",
                    isARepeat: false,
                    keyCode: UInt16(kVK_Space)
                )
            )
            if type == .keyDown { viewport.keyDown(with: event) } else { viewport.keyUp(with: event) }
            await settle()
        }
        #expect(titles == ["still focused"])
        #expect(viewport.focusedTargetID == button.id)

        try #require(window.makeFirstResponder(nil))
        await settle()
        #expect(titles == ["still focused", "blurred"])
        #expect(viewport.focusedTargetID == nil)
    }

    @Test func inlineFramesRoutePointerAndTabTraversalAcrossDocumentBoundaries() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 140),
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
        <style>
          body { margin:0 }
          iframe { display:block; width:100px; height:24px; border:0 }
          section { position:relative; width:100px; overflow:hidden; border-top-left-radius:14px }
          section i { position:absolute; inset:0 0 0 80px; cursor:crosshair }
        </style>
        <a href="/before">Before</a>
        <section>
          <iframe srcdoc='<style>body{margin:0}div{height:20px;overflow:auto}a{display:block;height:12px}p{height:32px;margin:0}p+a{margin-left:100px;width:72px}</style><div><a href="/inside" tabindex="1">Inside</a><p></p><a href="/second">Second</a></div>'></iframe>
          <i></i>
        </section>
        <a href="/after">After</a>
        <iframe style="pointer-events:none" srcdoc='<body style="cursor:crosshair">Skipped'></iframe>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var activated: [String] = []
        viewport.onLink = { href, _ in activated.append(href) }
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        let first = try #require(viewport.frameData)
        #expect(first.focusTargets.map(\.href) == ["/before", "/inside", "/second", "/after"])
        let before = try #require(first.focusTargets.first)
        let inside = try #require(first.focusTargets.dropFirst().first)
        let second = try #require(first.focusTargets.dropFirst(2).first)
        let after = try #require(first.focusTargets.last)
        let childDocument = try #require(first.documentID(forFocusTarget: inside.id))
        #expect(first.documentID(forFocusTarget: before.id) == first.documentID)
        #expect(first.documentID(forFocusTarget: after.id) == first.documentID)
        #expect(first.documentID(forFocusTarget: second.id) == childDocument)
        let childViewport = try #require(first.documentViewports.first { $0.documentID == childDocument })
        let childOrigin = childViewport.rect.origin
        #expect(first.hit(at: CGPoint(x: childOrigin.x + 90, y: childOrigin.y + 5))?.cursor == "crosshair")
        #expect(
            first.hit(at: CGPoint(x: childOrigin.x + 1, y: childOrigin.y + 1))?.documentID == first.documentID
        )
        let skipped = try #require(first.documentViewports.first { $0.documentID != childDocument }).rect
        #expect(first.hit(at: CGPoint(x: skipped.midX, y: skipped.midY))?.documentID == first.documentID)
        let childLink = try #require(
            first.inputRegions.filter {
                $0.documentID == childDocument && $0.focusID == inside.id
                    && $0.rect.intersects(childViewport.rect)
            }.min { $0.rect.minY < $1.rect.minY }
        )
        let wheelPoint = CGPoint(x: childOrigin.x + 28, y: childOrigin.y + 10)
        #expect(first.hit(at: wheelPoint)?.hasWheelTarget == true)
        viewport.zoom = PageZoom(percent: 200)
        await viewport.drawing?.value
        let zoomedPoint = CGPoint(x: wheelPoint.x * 2, y: wheelPoint.y * 2)
        let zoomed = try #require(viewport.frameData)
        let original = try #require(zoomed.focusTargets.first { $0.id == second.id })
        try #require(zoomed.hit(at: zoomedPoint)?.hasWheelTarget == true)
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: 40, dy: 20))
        try await waitFor { viewport.frameData?.request.revision != zoomed.request.revision }
        let shifted = try #require(viewport.frameData?.focusTargets.first { $0.id == second.id })
        #expect(shifted.bounds == original.bounds.offsetBy(dx: -20, dy: -10))
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: 104, dy: 52))
        try await waitFor { viewport.frameData?.hit(at: zoomedPoint)?.focusID == second.id }
        #expect(viewport.frameData?.request.scroll == first.request.scroll)
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: -144, dy: -72))
        try await waitFor { viewport.frameData?.hit(at: zoomedPoint)?.focusID == inside.id }
        viewport.zoom = PageZoom()
        await viewport.drawing?.value
        try click(viewport, at: childLink.rect)
        await viewport.pageTasks?.value
        #expect(activated == ["/inside"])

        viewport.moveFocus(.backward)
        await viewport.pageTasks?.value
        #expect(viewport.focusedTargetID == before.id)
        #expect(!childViewport.rect.intersects(second.bounds))
        for (direction, targets) in [
            (KeyboardNavigation.FocusDirection.forward, [inside, second, after]),
            (.backward, [second, inside, before]),
        ] {
            for target in targets {
                viewport.moveFocus(direction)
                await viewport.pageTasks?.value
                await viewport.drawing?.value
                #expect(viewport.focusedTargetID == target.id)
                if target.id == inside.id || target.id == second.id {
                    let current = try #require(viewport.frameData)
                    let link = try #require(current.focusTargets.first { $0.id == target.id })
                    #expect(childViewport.rect.contains(link.bounds))
                    #expect(current.inputRegions.contains { $0.focusID == target.id })
                }
            }
        }

        viewport.pausePageTasks()
        try "<a href='/replacement'>Replacement</a>".write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        let replacement = try #require(try await viewport.content.frame(for: first.request, target: nil))
        let replacementLink = try #require(replacement.focusTargets.first)
        #expect(replacementLink.href == "/replacement")
        #expect(replacement.focusDocuments == [replacementLink.id: replacement.documentID])
        #expect(replacement.documentID(forFocusTarget: inside.id) == nil)
        #expect(
            try await viewport.content.nextTask(
                input: DocumentInput(documentID: childLink.documentID, action: .focus(childLink.focusID))
            ) == nil
        )
    }

    func makeBrowser() -> Browser {
        // The test host has no app icon. Native tabs otherwise ask IconServices
        // for the runner's file icon, which can block the main thread in CI.
        NSApplication.shared.applicationIconImage = NSImage(
            systemSymbolName: "globe",
            accessibilityDescription: nil
        )
        return Browser(session: TabPages.session())
    }

    @Test func navigationScriptsMeasureTheFirstLogicalViewport() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.viewport.zoom = PageZoom(percent: 200)
        tab.addressText = "https://example.test/viewport"
        tab.go()
        await tab.loading?.value
        await tab.viewport.drawing?.value
        let size = try #require(tab.viewport.frameData?.request.cssSize)
        #expect(tab.title == "\(Int(size.width)),\(Int(size.height))")
    }

    @Test(arguments: [false, true])
    func childResizeRunsScheduledWorkWithoutFurtherInput(waiting: Bool) async throws {
        _ = NSApplication.shared
        let view = Viewport(frame: CGRect(x: 0, y: 0, width: 180, height: 100), session: TabPages.session())
        defer { view.pausePageTasks() }
        let url = try #require(URL(string: "https://example.test/embed\(waiting ? "?waiting" : "")"))
        _ = try await view.content.navigate(to: url, viewport: view.initialLayoutViewport)
        view.startPage()
        try await waitFor { view.frameData?.focusTargets.first?.rects.first?.width == 90 }
        if !waiting { await view.pageTasks?.value }
        let initial = try #require(view.frameData?.documentViewports.first?.documentID)
        for width: CGFloat in [240, 180] {
            view.setFrameSize(CGSize(width: width, height: 100))
            await view.drawing?.value
            try await waitFor { view.frameData?.focusTargets.first?.rects.first?.width == width / 2 }
            let frame = try #require(view.frameData)
            #expect(frame.documentViewports.first?.documentID == initial)
            #expect(frame.documentViewports.first?.rect.width == width)
            #expect(
                frame.hit(at: CGPoint(x: 105, y: 10))?.focusID
                    == (width == 240 ? frame.focusTargets.first?.id : nil)
            )
        }
    }

    @Test func timerTreeWalksFinishWhileAnotherTaskObservesThePage() async throws {
        let content = Content(session: TabPages.session())
        let url = try #require(URL(string: "https://example.test/tree"))
        _ = try await content.navigate(to: url)
        let (_, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // A competing caller can otherwise drain the actor on a small system stack.
        let observer = Task.detached {
            defer { wake.finish() }
            for _ in 0..<128 {
                if Task.isCancelled { return }
                _ = await content.observeTasks(wake)
            }
        }
        defer { observer.cancel() }
        for index in 0..<4 {
            #expect(try await content.nextTask()?.title == "\(index):240")
        }
        await observer.value
        await content.close()
    }

    @Test func timerMutationUpdatesAnExistingFrameAndTheOwningTab() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/timer"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
        #expect(tab.title == "Updated")
        let link = try #require(tab.viewport.frameData?.links.first)
        #expect(link.rect.minY == 140)
    }

    @Test func aFailedNavigationKeepsTheCurrentPageAndIsReportedByTheTab() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        #expect(tab.load == .idle)
        #expect(tab.title == "New Tab")
        tab.addressText = "https://example.test/start"
        tab.go()
        #expect(tab.load == .loading)
        await tab.loading?.value
        #expect(tab.load == .idle)
        #expect(tab.title == "First")
        tab.addressText = "https://example.test/unreachable"
        tab.go()
        await tab.loading?.value
        guard case .failed(let reason) = tab.load else {
            Issue.record("expected a failed load, got \(tab.load)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(tab.title == reason)
        #expect(tab.viewport.window?.title == reason)
        #expect(tab.current?.path == "/start")
        #expect(tab.addressText == "https://example.test/start")
    }

    @Test func typingInTheAddressFieldAndSettingTheTabsDraftStayInStep() throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        let editor = try #require(tab.viewport.window?.firstResponder as? NSTextView)
        editor.insertText("typed", replacementRange: editor.selectedRange())
        #expect(tab.addressText == "typed")
        tab.addressText = "replaced"
        #expect(editor.string == "replaced")
    }

    @Test func fetchReceivesCookiesAndConsumesBodiesOnlyOnce() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/fetch"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
        #expect(tab.title == "404:sent=1:TypeError:SyntaxError:received=1")
        #expect(tab.viewport.frameData?.links.first?.rect.minY == 52)
    }

    @Test func fetchProducesABrandedBinaryResponseWithOneShotConsumption() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/bytes"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        #expect(tab.title == "bytes:TypeError")
    }

    @Test(arguments: ["cors", "connect", "fallback", "method", "mode"])
    func fetchRejectsDisallowedRequestsWithoutExposingBodies(reason: String) async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/rejected?\(reason)"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        #expect(tab.title == "TypeError")
    }

    private func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }

    @Test(arguments: ["classic", "module"])
    func busyWorkerRepliesSurviveOnlySameDocumentNavigation(_ type: String) async throws {
        let session = TabPages.session()
        let content = Content(session: session)
        let owner = try #require(URL(string: "https://example.test/owner?\(type)"))
        let (_, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        defer {
            wake.finish()
            TabPages.finishRead()
        }
        _ = try await content.navigate(to: owner)
        try await waitFor { TabPages.readPending }
        try await waitFor { await content.observeTasks(wake).deadline != nil }
        try #require(try await content.nextTask()?.title == "batch 1")

        // The owner timer requests another result. Leave the reply queued across navigation.
        @MainActor func queueReply() async throws {
            try #require(try await content.nextTask()?.title == "timer")
            try await waitFor { await content.observeTasks(wake).deadline != nil }
            try #require(TabPages.readPending)
        }

        try await queueReply()
        let fragment = try #require(URL(string: "#section", relativeTo: owner)?.absoluteURL)
        _ = try await content.navigate(to: fragment)
        // Fragment navigation can also deliver a hashchange before the reply.
        var reply: String?
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline, let update = try await content.nextTask() {
            if let title = update.title {
                reply = title
                break
            }
        }
        try #require(reply == "batch 2")

        try await queueReply()
        let replacement = try #require(URL(string: "/timer", relativeTo: owner)?.absoluteURL)
        _ = try await content.navigate(to: replacement)
        try await waitFor { !TabPages.readPending }
        #expect(try await content.nextTask()?.title == "Updated")
        #expect(try await content.nextTask() == nil)
        let delivered = await session.documentCookie(for: owner)
        #expect(delivered == "batch=2")
    }

    @Test(arguments: [false, true])
    func aPendingReadAllowsTimersAndInputAndEndsOnReplacement(replace: Bool) async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer {
            tab.close()
            TabPages.finishRead()
        }
        tab.addressText = "https://example.test/pending"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        try await waitFor { TabPages.readPending && tab.title == "timer" }
        let link = try #require(viewport.frameData?.links.first)
        try click(viewport, at: link.rect)
        try await waitFor { tab.title == "clicked" }
        if replace {
            tab.addressText = "https://example.test/start"
            tab.go()
            await tab.loading?.value
            try await waitFor { !TabPages.readPending }
            #expect(tab.title == "First")
        } else {
            TabPages.finishRead()
            await viewport.pageTasks?.value
            #expect(tab.title == "clicked:received")
        }
    }

    func mouse(
        _ type: NSEvent.EventType,
        in viewport: Viewport,
        at rect: CGRect,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let window = try #require(viewport.window)
        let point = viewport.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
        return try #require(
            NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
    }

    func click(
        _ viewport: Viewport,
        at down: CGRect,
        releasingAt up: CGRect? = nil,
        modifiers: NSEvent.ModifierFlags = []
    ) throws {
        viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: down, modifiers: modifiers))
        viewport.mouseUp(with: try mouse(.leftMouseUp, in: viewport, at: up ?? down, modifiers: modifiers))
    }

    @Test func reverseDragCopiesTextWhileAnOrdinaryClickFollowsTheLink() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; min-height:240px; font:20px monospace }</style>
            <a href="/more">amber violet</a>
            """
        ) { viewport, window, file in
            let link = try #require(viewport.frameData?.links.first?.rect)
            let start = CGRect(x: link.maxX - 0.5, y: link.midY, width: 0, height: 0)
            let end = CGRect(x: link.minX + 0.5, y: link.midY, width: 0, height: 0)
            var followed: [String] = []
            var copied: [String] = []
            viewport.onLink = { href, _ in followed.append(href) }
            viewport.writeSelectionToPasteboard = { copied.append($0) }

            @MainActor func dragAndCopy(returningToAnchor: Bool) async throws {
                viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: start))
                viewport.mouseDragged(with: try mouse(.leftMouseDragged, in: viewport, at: end))
                if returningToAnchor {
                    viewport.mouseDragged(with: try mouse(.leftMouseDragged, in: viewport, at: start))
                }
                viewport.mouseUp(
                    with: try mouse(.leftMouseUp, in: viewport, at: returningToAnchor ? start : end)
                )
                viewport.keyDown(with: try commandKey("c", code: kVK_ANSI_C, in: window))
                await viewport.pageTasks?.value
            }
            try await dragAndCopy(returningToAnchor: true)
            #expect(followed.isEmpty)
            #expect(copied.isEmpty)
            try await dragAndCopy(returningToAnchor: false)
            #expect(followed.isEmpty)
            #expect(copied == ["amber violet"])

            viewport.setFrameSize(CGSize(width: 120, height: 100))
            await viewport.drawing?.value
            let linkBelow = try #require(viewport.frameData?.links.last?.rect)
            #expect(linkBelow.minY > link.minY)
            viewport.scroll(by: 12)
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 12)
            #expect(viewport.frameData?.hasTextSelection == true)
            viewport.copy(nil)
            await viewport.pageTasks?.value
            #expect(copied == ["amber violet", "amber violet"])

            try click(viewport, at: CGRect(x: 32, y: 80, width: 1, height: 1))
            viewport.copy(nil)
            await viewport.pageTasks?.value
            #expect(copied.count == 2)
            let reflowedLink = try #require(viewport.frameData?.links.last?.rect)
            try click(viewport, at: reflowedLink)
            await viewport.pageTasks?.value
            #expect(followed == ["/more"])

            viewport.keyDown(with: try commandKey("a", code: kVK_ANSI_A, in: window))
            viewport.copy(nil)
            await viewport.pageTasks?.value
            #expect(copied.last == "amber violet")
            #expect(copied.count == 3)

            let address = NSTextField(string: "address")
            address.frame = CGRect(x: 5, y: 5, width: 100, height: 25)
            window.contentView?.addSubview(address)
            try #require(window.makeFirstResponder(address))
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            #expect(editor.tryToPerform(#selector(NSText.selectAll(_:)), with: nil))
            #expect(editor.selectedRange().length == "address".utf16.count)
            #expect(window.firstResponder === editor)
            #expect(copied.count == 3)

            try "<p>Replacement</p>".write(to: file, atomically: true, encoding: .utf8)
            _ = try await viewport.content.navigate(to: file)
            viewport.startPage()
            await viewport.drawing?.value
            try #require(window.makeFirstResponder(viewport))
            viewport.copy(nil)
            await viewport.pageTasks?.value
            #expect(viewport.frameData?.hasTextSelection == false)
            #expect(copied.count == 3)
        }
    }

    @Test func selectionColorsMoveWithDocumentTextAndClearOnClick() async throws {
        try await withSelectionPage(
            """
            <style>
            body { margin: 0; min-height: 200px; font: 20px/40px Menlo }
            p { position: absolute; top: 48px; margin: 0 }
            span { position: fixed; left: 120px; top: 8px }
            </style>
            <p>H H</p><span>H H</span>
            """
        ) { viewport, _, _ in
            @MainActor func currentImage() async throws -> (CGImage, FrameRequest) {
                let request = try #require(viewport.frameData?.request)
                let frame = try await viewport.content.frame(for: request, target: nil)
                return (try #require(frame?.image), request)
            }

            func pixel(_ image: CGImage, _ request: FrameRequest, x: Double, y: Double) throws -> SIMD4<Float>
            {
                let rect = CGRect(
                    x: floor(x * request.scale),
                    y: floor(y * request.scale),
                    width: 1,
                    height: 1
                )
                let crop = try #require(image.cropping(to: rect))
                var rgba = SIMD4<UInt8>.zero
                try withUnsafeMutableBytes(of: &rgba) { bytes in
                    let context = try #require(
                        CGContext(
                            data: bytes.baseAddress,
                            width: 1,
                            height: 1,
                            bitsPerComponent: 8,
                            bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                | CGBitmapInfo.byteOrder32Big.rawValue
                        )
                    )
                    context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                return SIMD4<Float>(rgba) / 255
            }

            func expectPixel(
                _ image: CGImage,
                _ request: FrameRequest,
                x: Double,
                y: Double,
                _ expected: SIMD4<Float>
            ) throws {
                let actual = try pixel(image, request, x: x, y: y)
                #expect(
                    (0..<4).allSatisfy { abs(actual[$0] - expected[$0]) <= 1.0 / 255 },
                    "At (\(x), \(y)) expected \(expected), got \(actual)"
                )
            }

            viewport.appearance = NSAppearance(named: .aqua)
            viewport.selectAll(nil)
            await viewport.pageTasks?.value
            await viewport.drawing?.value
            let (selected, initial) = try await currentImage()
            try #require(viewport.frameData?.hasTextSelection == true)
            let lightBackground = initial.selectionPalette.background
            #expect(initial.selectionPalette == ViewportSelection.palette(in: viewport.effectiveAppearance))
            try expectPixel(selected, initial, x: 18, y: 60, lightBackground)
            try expectPixel(selected, initial, x: 138, y: 20, lightBackground)

            viewport.appearance = NSAppearance(named: .darkAqua)
            await viewport.drawing?.value
            let (dark, appearanceChanged) = try await currentImage()
            let background = appearanceChanged.selectionPalette.background
            #expect(background != lightBackground)
            #expect(
                appearanceChanged.selectionPalette
                    == ViewportSelection.palette(in: viewport.effectiveAppearance)
            )
            try expectPixel(dark, appearanceChanged, x: 18, y: 60, background)

            viewport.scroll(by: 24)
            await viewport.drawing?.value
            let (scrolled, moved) = try await currentImage()
            #expect(moved.scroll == 24)
            try expectPixel(scrolled, moved, x: 18, y: 36, background)
            try expectPixel(scrolled, moved, x: 138, y: 20, background)
            try expectPixel(scrolled, moved, x: 18, y: 60, SIMD4(repeating: 1))

            try click(viewport, at: CGRect(x: 250, y: 75, width: 1, height: 1))
            await viewport.pageTasks?.value
            await viewport.drawing?.value
            let (cleared, last) = try await currentImage()
            #expect(viewport.frameData?.hasTextSelection == false)
            try expectPixel(cleared, last, x: 18, y: 36, SIMD4(repeating: 1))
            try expectPixel(cleared, last, x: 138, y: 20, SIMD4(repeating: 1))
        }
    }

    @Test(arguments: ["mousedown", "selectstart"])
    func canceledMouseSelectionStillAllowsAnOrdinaryLinkClick(event: String) async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; font:20px monospace }</style>
            <a href="/more">paper lantern</a>
            <script>
            document.querySelector('a').addEventListener('\(event)', event => {
                document.title = event.type;
                event.preventDefault();
            });
            </script>
            """
        ) { viewport, _, _ in
            let link = try #require(viewport.frameData?.links.first?.rect)
            let start = CGRect(x: link.minX + 0.5, y: link.midY, width: 0, height: 0)
            let end = CGRect(x: link.maxX - 0.5, y: link.midY, width: 0, height: 0)
            var updates: [String] = []
            var followed: [String] = []
            var copied: [String] = []
            viewport.onDocumentUpdate = { if let title = $0.title { updates.append(title) } }
            viewport.onLink = { href, _ in followed.append(href) }
            viewport.writeSelectionToPasteboard = { copied.append($0) }

            viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: start))
            viewport.mouseDragged(with: try mouse(.leftMouseDragged, in: viewport, at: end))
            viewport.mouseUp(with: try mouse(.leftMouseUp, in: viewport, at: end))
            viewport.copy(nil)
            await viewport.pageTasks?.value
            #expect(updates.contains(event))
            #expect(copied.isEmpty)
            followed.removeAll()
            try click(viewport, at: link)
            await viewport.pageTasks?.value
            #expect(followed == ["/more"])
        }
    }

    private func withSelectionPage(
        _ html: String,
        run: @MainActor (Viewport, NSWindow, URL) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        let viewport = Viewport(frame: root.bounds)
        window.contentView = root
        root.addSubview(viewport)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer {
            viewport.stop()
            window.close()
            try? FileManager.default.removeItem(at: file)
        }
        try html.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        try await run(viewport, window, file)
    }

    private func commandKey(_ letter: String, code: Int, in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: letter,
                charactersIgnoringModifiers: letter,
                isARepeat: false,
                keyCode: UInt16(code)
            )
        )
    }

    @Test func staticStylesFollowAStationaryPointerWhenScrolling() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/rollover"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        let point = CGRect(x: 5, y: 5, width: 1, height: 1)
        viewport.mouseMoved(with: try mouse(.mouseMoved, in: viewport, at: point))
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.links.map(\.rect.width) == [90, 120])
        #expect(viewport.frameData?.hit(at: point.origin)?.cursor == "crosshair")
        viewport.scroll(by: 40)
        await viewport.drawing?.value
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.links.map(\.rect.width) == [120, 90])
        viewport.moveFocus(.forward)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.links.first?.rect.width == 150)
        viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: point))
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.links.first?.rect.width == 110)
        let window = try #require(tab.viewport.window)
        window.delegate?.windowDidResignKey?(
            Notification(name: NSWindow.didResignKeyNotification, object: window)
        )
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.links.first?.rect.width == 120)
    }

    @Test func canceledInputAndNegativeTabIndexPreserveTheNavigationStart() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/tab"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        let window = try #require(tab.viewport.window)
        let initial = try #require(viewport.frameData)
        let middle = try #require(initial.programmaticFocusTargets.first { $0.tabIndex == -1 })
        #expect(viewport.focusedTargetID == middle.id)
        #expect(initial.request.scroll == 0)
        let first = try #require(initial.links.first)
        try click(viewport, at: first.rect)
        await viewport.pageTasks?.value
        #expect(viewport.focusedTargetID == middle.id)
        func tabKey(_ modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: "\t",
                    charactersIgnoringModifiers: "\t",
                    isARepeat: false,
                    keyCode: UInt16(kVK_Tab)
                )
            )
            window.sendEvent(event)
        }
        try tabKey(.shift)
        await viewport.pageTasks?.value
        #expect(tab.title == "canceled")
        #expect(viewport.focusedTargetID == middle.id)
        try tabKey()
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.focusedTargetID == initial.links.last?.nodeID)
        #expect(try #require(viewport.frameData?.request.scroll) > 0)
        try tabKey(.shift)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.focusedTargetID == first.nodeID)
        #expect(viewport.frameData?.request.scroll == 0)
    }

    @Test func pointerAndKeyboardChangeTheSameDocumentState() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.addressText = "https://example.test/actions"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        func settle() async {
            await viewport.pageTasks?.value
            await viewport.drawing?.value
        }
        await settle()
        let first = try #require(viewport.frameData?.links.first)
        let point = CGRect(x: first.rect.minX + 2, y: first.rect.midY, width: 1, height: 1)
        viewport.mouseMoved(with: try mouse(.mouseMoved, in: viewport, at: point))
        await settle()
        #expect(tab.title == "enter")
        #expect(viewport.frameData?.links.last?.rect.minY == 32)
        viewport.mouseDown(with: try mouse(.leftMouseDown, in: viewport, at: point))
        await settle()
        #expect(tab.title == "pointer")
        #expect(viewport.focusedTargetID == first.nodeID)
        #expect(viewport.frameData?.links.last?.rect.minY == 44)
        viewport.mouseUp(with: try mouse(.leftMouseUp, in: viewport, at: point))
        await settle()
        #expect(tab.title == "click")
        #expect(viewport.frameData?.links.last?.rect.minY == 32)
        viewport.moveFocus(.forward)
        await settle()
        #expect(tab.title == "keyboard")
        #expect(viewport.focusedTargetID == viewport.frameData?.links.last?.nodeID)
        viewport.mouseMoved(
            with: try mouse(.mouseMoved, in: viewport, at: CGRect(x: 2, y: 74, width: 1, height: 1))
        )
        await settle()
        #expect(tab.title == "leave")
        #expect(viewport.frameData?.links.last?.rect.minY == 20)
        (tab.host as? BrowserWindow)?.openLocation(nil)
        await settle()
        #expect(tab.title == "blur")
        #expect(viewport.focusedTargetID == nil)
    }

    @Test(arguments: [false, true])
    func linkActivationInterruptsWaitingAndHonorsCancellation(pendingTimer: Bool) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        tab.addressText = "https://example.test/links" + (pendingTimer ? "?pending" : "")
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        if !pendingTimer { await viewport.pageTasks?.value }
        let window = try #require(tab.viewport.window)
        let first = try #require(viewport.frameData?.links.first)
        let link = try #require(viewport.frameData?.links.last)
        try click(viewport, at: first.rect, releasingAt: link.rect)
        try click(viewport, at: link.rect, modifiers: .command)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(browser.tabs == [tab])
        #expect(tab.title == "clicked")
        #expect(viewport.frameData?.links.first?.rect.minY == 80)
        // Canceling click suppresses navigation, not the earlier focus on mousedown.
        #expect(viewport.focusedTargetID == link.nodeID)
        viewport.moveFocus(.backward)
        #expect(viewport.focusedTargetID == first.nodeID)
        let enter = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\\r",
                charactersIgnoringModifiers: "\\r",
                isARepeat: false,
                keyCode: UInt16(kVK_Return)
            )
        )
        viewport.keyDown(with: enter)
        await viewport.pageTasks?.value
        await tab.loading?.value
        #expect(tab.current?.path == "/next")
        #expect(tab.title == "origin=key")
    }

    @Test func tabAndDocumentTraverseTheSameHistory() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        // The new tab's start page precedes both documents and the two pushed states.
        #expect(tab.page == .start)
        for path in ["/before", "/steps"] {
            tab.addressText = "https://example.test\(path)"
            tab.go()
            await tab.loading?.value
        }
        await tab.viewport.pageTasks?.value
        #expect(tab.current?.path == "/two")
        #expect(tab.addressText == "https://example.test/two")
        #expect(tab.title == "2:5")
        // A canceled provisional document must not claim the next slot.
        defer { TabPages.finishRead() }
        tab.addressText = "https://example.test/slow"
        tab.go()
        let canceled = tab.loading
        try await waitFor { TabPages.readPending }
        tab.previous()
        TabPages.finishRead()
        await canceled?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        #expect(tab.current?.path == "/one")
        #expect(tab.title == "1:5")
        tab.next()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        #expect(tab.title == "2:5")
        tab.reload()
        await tab.loading?.value
        #expect(tab.title == "reload:2:5")
        tab.addressText = "https://other.test/return"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        #expect(tab.current?.absoluteString == "https://example.test/two")
        #expect(tab.title == "reload:2:6")
    }

    @Test func delayedReplacementSendsCookiesAndReplacesTheHistoryEntry() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        for path in ["/before", "/redirect"] {
            tab.addressText = "https://example.test\(path)"
            tab.go()
            await tab.loading?.value
        }
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        #expect(tab.current?.path == "/next")
        #expect(tab.title == "answer=kept")
        tab.previous()
        await tab.loading?.value
        #expect(tab.current?.path == "/before")
    }

    @Test func tabsShareCookiesButKeepTheirOwnNavigationAndScroll() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        first.addressText = "https://example.test/start"
        first.go()
        await first.loading?.value
        await first.viewport.drawing?.value
        let window = try #require(first.host as? BrowserWindow)
        let link = try #require(first.viewport.frameData?.links.first)
        try click(first.viewport, at: link.rect, modifiers: .command)
        await first.viewport.pageTasks?.value
        let second = try #require(browser.tabs.first { $0 !== first })
        #expect(window.strip.tabs.map(\.id) == [first.id, second.id])
        #expect(window.strip.selected == first.id)
        second.addressText = "editing while loading"
        await second.loading?.value
        #expect(second.addressText == "editing while loading")
        #expect(second.current?.path == "/next")
        #expect(second.title == "session=shared")
        first.viewport.scroll(by: 125)
        await first.viewport.drawing?.value
        first.addressText = "unfinished address"
        let item = NSMenuItem()
        item.tag = 9
        window.selectTab(item)
        #expect(window.strip.selected == second.id)
        #expect(window.window?.title == "session=shared")
        second.previous()
        await second.loading?.value
        #expect(second.current?.path == "/next")
        item.tag = 1
        window.selectTab(item)
        #expect(window.strip.selected == first.id)
        #expect(first.current?.path == "/start")
        #expect(first.addressText == "unfinished address")
        #expect(first.viewport.frameData?.request.scroll == 125)
        second.addressText = "https://example.test/other"
        second.go()
        let pending = second.loading
        second.close()
        await pending?.value
        #expect(second.current?.path == "/next")
        #expect(browser.tabs == [first])
        #expect(second.viewport.frameData == nil)
        #expect(first.title == "First")
        #expect(window.window?.title == "First")
    }

    @Test func sameDocumentFragmentPreservesLoadedPageUntilReload() async throws {
        let content = Content()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <title>Initial</title><style>body{margin:0} div{height:180px}</style>
        <div></div><div id="second"></div>
        <script>
          setTimeout(() => { document.title = location.hash; }, 0);
          setTimeout(() => { document.title = 'obsolete'; }, 0);
        </script>
        """.write(to: url, atomically: true, encoding: .utf8)
        let first = try await content.navigate(to: url)
        #expect(first.title == "Initial")
        try "<title>Reloaded</title>".write(to: url, atomically: true, encoding: .utf8)
        let fragment = try #require(URL(string: "#second", relativeTo: url)?.absoluteURL)
        let next = try await content.navigate(to: fragment)
        #expect(next.url == fragment)
        #expect(next.title == "Initial")
        let update = try await content.nextTask()
        #expect(update?.title == "#second")
        let request = FrameRequest(size: CGSize(width: 250, height: 100), scale: 1, scroll: 0)
        let frame = try await content.frame(for: request, target: nil)
        #expect(frame?.request.scroll == 180)
        let back = try await content.navigate(to: url)
        #expect(back.title == "#second")
        let top = try await content.frame(for: request, target: nil)
        #expect(top?.request.scroll == 0)
        let reloaded = try await content.navigate(to: fragment, action: .userReload)
        #expect(reloaded.title == "Reloaded")
        #expect(try await content.nextTask() == nil)
    }

    @Test func liveResizeReflowsAndClampsScroll() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>
        body { margin:0 }
        div { height:50px }
        p { margin:0; font-size:18px; line-height:24px }
        @media (max-width:500px) { div { height:220px } }
        </style>
        <div></div><p>\(String(repeating: "real text with line breaks ", count: 18))</p>
        <a href="/end">Bottom</a>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: url)
        viewport.startPage()
        await viewport.drawing?.value
        let wide = try #require(viewport.frameData)
        #expect(wide.request.size.width == 800)
        #expect(viewport.surface.frame.size == wide.request.size)
        #expect(viewport.surface.contentsGravity == .topLeft)
        #expect(viewport.surface.contentsScale == window.backingScaleFactor)
        window.setContentSize(CGSize(width: 480, height: 300))
        window.setContentSize(wide.request.size)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request == wide.request)
        for width in stride(from: 790, through: 330, by: -10) {
            window.setContentSize(CGSize(width: width, height: 300))
        }
        // While the next paint is pending, AppKit must clip the original bitmap.
        #expect(viewport.bounds.width == 330)
        #expect(viewport.surface.frame.size == wide.request.size)
        await viewport.drawing?.value
        let narrow = try #require(viewport.frameData)
        #expect(narrow.request.size == CGSize(width: 330, height: 300))
        #expect(narrow.height > wide.height + 170)
        if let layer = viewport.surface.sublayers?.first as? CAMetalLayer {
            #expect(narrow.image == nil)
            #expect(layer.drawableSize.width == 330 * window.backingScaleFactor)
            #expect(layer.frame.size == narrow.request.size)
        } else {
            #expect(narrow.image?.width == Int(330 * window.backingScaleFactor))
        }
        #expect(viewport.surface.frame.size == narrow.request.size)
        let previous = try #require(wide.links.first)
        let moved = try #require(narrow.links.first)
        #expect(moved.rect.minY > previous.rect.minY + 170)

        let scroller = viewport.scroller
        // Automation and assistive technology meet it by name, as every part of the window.
        #expect(
            seen(scroller)
                == Seen(identifier: "page-scroll-bar", role: .scrollBar, label: "Vertical scroll bar")
        )
        let edge = CGPoint(x: 328, y: 70)
        #expect(scroller.alphaValue == 0)
        #expect(viewport.hitTest(edge) === viewport)
        viewport.scroll(by: 10_000)
        await viewport.drawing?.value
        let scrolled = try #require(viewport.frameData)
        #expect(!scroller.isHidden)
        #expect(scroller.alphaValue == 1)
        #expect(!scroller.isOpaque)
        #expect(scroller.frame.maxX == viewport.bounds.maxX)
        #expect(viewport.hitTest(CGPoint(x: 120, y: 70)) === viewport)
        #expect(scroller.trackEdge(at: edge))
        #expect(viewport.hitTest(edge) === scroller)
        #expect(!scroller.trackEdge(at: CGPoint(x: 300, y: 70)))
        #expect(scroller.doubleValue == 1)
        #expect(abs(scroller.knobProportion - 300 / scrolled.height) < 0.001)
        #expect(scrolled.request.scroll == narrow.height - 300)
        #expect(scrolled.links[0].rect.minY < 300)
        scroller.doubleValue = 90 / (scrolled.height - 300)
        scroller.sendAction(scroller.action, to: scroller.target)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.scroll == 90)
        window.setContentSize(CGSize(width: 800, height: 640))
        await viewport.drawing?.value
        let final = try #require(viewport.frameData)
        #expect(final.request.scroll == 0)
        #expect(final.request.size == viewport.bounds.size)
        #expect(final.height < 640)
        #expect(scroller.isHidden)
        #expect(final.links.first?.rect.minY == previous.rect.minY)
    }
}

/// The focus ring is drawn only in the key window, and a test process never owns one.
final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

final class TabPages: URLProtocol, @unchecked Sendable {
    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TabPages.self]
        return BrowserSession(configuration: configuration)
    }

    private static let held = Mutex<(@Sendable () -> Void)?>(nil)
    static var readPending: Bool { held.withLock { $0 != nil } }
    static func finishRead() {
        let loading = held.withLock { value in
            defer { value = nil }
            return value
        }
        loading?()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/bytes-data" {
            respond(data: Data([0, 1, 127, 255]), status: 201, contentType: "application/octet-stream")
            return
        }
        if url.path == "/slow" {
            Self.held.withLock { $0 = { [self] in respond(body: "received") } }
            return
        }
        if url.path == "/unreachable" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? "missing"
        let body: String =
            switch url.path {
            case "/ticking":
                """
                <title>Ticking</title>
                <script>
                  function tick(count) {
                    document.title = "tick " + count;
                    if (count < 40) setTimeout(() => tick(count + 1), 1);
                  }
                  setTimeout(() => tick(1), 1);
                </script>
                """
            case "/escape":
                """
                <title>Escape</title><a href="about:settings">Settings</a>
                <script>setTimeout(() => { location.href = "about:settings"; }, 0)</script>
                """
            case "/marked":
                """
                <title>Marked</title>
                <link rel=icon href="data:image/gif;base64,R0lGODlhAgABAIAAAAAAAP///ywAAAAAAgABAAACAkwKADs=">
                """
            case "/start":
                "<title>First</title><a href='/next'>Next</a><div style='height:2400px'></div>"
            case "/hover":
                """
                <title>Hover</title>
                <style>body { margin:0 } a, div { display:block; height:40px } .rest { height:4000px }</style>
                <a href="guide/layout?view=single#top">Guide</a><div></div>
                <a class=rest href="mailto:hello@example.test">Write</a>
                <script>
                  document.addEventListener("mousedown", event => {
                    document.title = "down " + Math.round(event.clientX) + " " + Math.round(event.clientY);
                  });
                </script>
                """
            case "/two":
                "<script>document.title = 'reload:' + history.state + ':' + history.length</script>"
            case "/return":
                "<script>if (history.state === null) history.back()</script>"
            case "/steps":
                """
                <script>
                  onpopstate = e => { document.title = e.state + ':' + history.length; };
                  history.pushState(1, '', '/one');
                  setTimeout(() => {
                    history.pushState(2, '', '/two');
                    document.title = history.state + ':' + history.length;
                  }, 0);
                </script>
                """
            case "/redirect":
                """
                <script>setTimeout(() => {
                  document.cookie = 'answer=kept; Path=/';
                  location.replace('/next');
                }, 0)</script>
                """
            case "/rollover":
                """
                <style>
                  body { margin:0; height:1800px } a { display:block; width:120px; height:40px }
                  @media (hover:hover) { a:hover { width:90px; cursor:crosshair } }
                  a:focus-visible { width:150px } a:active { width:110px }
                </style>
                <a href="/one">One</a><a href="/two">Two</a>
                """
            case "/tab":
                """
                <style>body { margin:0 } div { height:1700px } a { display:block; height:30px }</style>
                <a href="/before">Before</a><div></div><span tabindex="-1">Middle</span><a href="/after">After</a>
                <script>
                  document.querySelector("span").focus({preventScroll: true});
                  document.addEventListener("mousedown", e => e.preventDefault());
                  document.addEventListener("click", e => e.preventDefault());
                  document.addEventListener("keydown", e => {
                    if (e.shiftKey && e.key === "Tab" && e.target === document.activeElement) {
                      e.preventDefault();
                      document.title = "canceled";
                    }
                  }, {once: true});
                </script>
                """
            case "/actions":
                """
                <title>Ready</title>
                <style>
                  body { margin:0 } a { display:block; height:20px }
                  section:hover a { height:32px }
                  section:active a { height:44px }
                </style>
                <section><a href="/first"><span>Pointer</span></a></section><a href="/second">Keyboard</a>
                <script>
                  const section = document.querySelector("section");
                  const link = section.querySelector("a");
                  const next = document.querySelector("section + a");
                  section.addEventListener("mouseenter", e => {
                    if (section.matches(":hover")) document.title = "enter";
                  });
                  section.addEventListener("mouseleave", e => { document.title = "leave"; });
                  section.addEventListener("focusin", e => {
                    if (document.activeElement === link && section.matches(":focus-within")
                        && !link.matches(":focus-visible")) document.title = "pointer";
                  });
                  link.addEventListener("click", e => {
                    e.preventDefault();
                    if (e.target === document.querySelector("span") && !link.matches(":active")) document.title = "click";
                  });
                  next.addEventListener("focus", e => {
                    if (e.relatedTarget === link && next.matches(":focus-visible")) document.title = "keyboard";
                  });
                  next.addEventListener("blur", e => { if (document.activeElement === document.body) document.title = "blur"; });
                </script>
                """
            case "/links":
                """
                <title>Ready</title><style>body { margin:0 } .tall { height:80px }</style>
                <div id=gap></div><a href="/next">First</a> <a id=other href="/next">Second</a>
                <script>
                  let ready = true;
                  const pending = location.search ? setTimeout(() => { ready = false; }, 2000) : 0;
                  const other = document.querySelector("#other");
                  other.addEventListener("click", event => {
                    event.preventDefault();
                    clearTimeout(pending);
                    if (ready && event.metaKey && event.button === 0 && event.target === other) {
                      setTimeout(() => {
                        document.title = "clicked";
                        document.getElementById("gap").className = "tall";
                      }, 0);
                    }
                  });
                  document.addEventListener("click", event => {
                    if (event.detail === 0) document.cookie = "origin=key; Path=/";
                  });
                </script>
                """
            case "/owner":
                """
                <script>
                  const worker = new Worker('/work.js', {type: location.search.slice(1)});
                  let last = 0, batch = 0;
                  worker.onmessage = event => {
                    if (!(event.data > last)) return;
                    last = event.data;
                    document.title = 'batch ' + (++batch);
                    document.cookie = 'batch=' + batch;
                    setTimeout(() => {
                      document.title = 'timer';
                      worker.postMessage(null);
                    }, 0);
                  };
                </script>
                """
            case "/work.js":
                """
                fetch('/slow');
                let total = 0, report = true;
                self.onmessage = () => { report = true; };
                setInterval(() => {
                  for (let i = 1; i <= 500; i++) total += i;
                  if (report) postMessage(total);
                  report = false;
                }, 0);
                """
            case "/pending":
                """
                <a href="/next">Next</a>
                <script>
                  document.addEventListener("click", event => {
                    event.preventDefault();
                    document.title = "clicked";
                  });
                  setTimeout(() => { document.title = "timer"; }, 0);
                  fetch("/slow").then(r => r.text()).then(value => { document.title += ":" + value; });
                </script>
                """
            case "/fetch":
                """
                <style>body { margin:0 } .updated { height:52px }</style>
                <div id="gap"></div><a href="/next">Next</a>
                <script>
                  document.cookie = 'sent=1; Path=/';
                  let result = '';
                  fetch('/answer#hidden').then(response => {
                    if (response.ok || response.url !== location.origin + '/answer' ||
                        response.headers.get('set-cookie') !== null || response.headers.get('X-Detail') !== 'shown')
                      throw new Error();
                    result = response.status + ':';
                    return response.text().then(value => {
                      result += value + ':';
                      if (response.bodyUsed) return response.json();
                    });
                  }).catch(error => {
                    result += error.name + ':';
                    return fetch('/invalid').then(response => response.json());
                  }).catch(error => {
                    result += error.name + ':';
                    return window.fetch('data', {credentials:'omit'}).then(response => response.json());
                  }).then(data => {
                    document.getElementById('gap').className = data.style;
                    document.title = result + document.cookie.split('; ')[1];
                  });
                </script>
                """
            case "/bytes":
                """
                <script>
                  fetch('/bytes-data').then(response => {
                    if (!(response instanceof Response) || response.status !== 201 ||
                        response.headers.get('content-type') !== 'application/octet-stream' || response.bodyUsed)
                      throw new Error();
                    return response.arrayBuffer().then(buffer => {
                      if (!(buffer instanceof ArrayBuffer) || buffer.byteLength !== 4 || !response.bodyUsed)
                        throw new Error();
                      return response.text();
                    });
                  }).then(() => { document.title = 'read'; }, error => { document.title = 'bytes:' + error.name; });
                </script>
                """
            case "/answer": cookie
            case "/invalid": "{"
            case "/data":
                #"""
                {"style":"updated"}
                """#
            case "/rejected":
                """
                <script>
                  const url = location.search === '?cors' || location.search === '?mode'
                    ? 'https://elsewhere.test/private' : '/private';
                  const options = location.search === '?method' ? {method:'TRACE'}
                    : location.search === '?mode' ? {mode:'same-origin'} : {};
                  fetch(url, options).then(response => { document.title = 'read'; },
                    error => { document.title = error.name; });
                </script>
                """
            case "/private":
                "unshared"
            case "/control":
                """
                <title>Control</title><button>Action</button>
                <script>
                  const button = document.querySelector("button");
                  button.addEventListener("blur", () => { document.title = "blurred"; });
                  button.addEventListener("click", () => {
                    document.title = document.activeElement === button ? "pressed" : "lost";
                  });
                </script>
                """
            case "/viewport":
                """
                <style>body { margin:0 }</style><body>
                <script>
                  const initial = document.body.getBoundingClientRect();
                  window.onload = () => {
                    const loaded = document.body.getClientRects()[0];
                    document.title = [Math.floor(initial.width), Math.floor(loaded.height)].join();
                  };
                </script>
                <style>body { height:100vh }</style>
                """
            case "/embed":
                """
                <style>body{margin:0} iframe{display:block;width:100%;height:60px;border:0}</style>
                <iframe src="/responsive"></iframe>
                <script>if (location.search) setTimeout(() => {}, 60000)</script>
                """
            case "/responsive":
                """
                <style>body{margin:0} a{display:block;height:20px}</style><a href="/next">Link</a>
                <script>
                  function update() { document.querySelector('a').style.width = innerWidth / 2 + 'px'; }
                  update();
                  onresize = () => requestAnimationFrame(update);
                </script>
                """
            case "/tree":
                """
                <script>
                  function size(node) {
                    let total = 1;
                    for (const child of node.children) total += size(child);
                    return total;
                  }
                  let root = { children: [] };
                  for (let i = 1; i < 240; ++i) root = { children: [root] };
                  for (let i = 0; i < 4; ++i) setTimeout(() => document.title = i + ':' + size(root), 0);
                </script>
                """
            case "/timer":
                """
                <title>Initial</title>
                <style>body { margin:0 } .tall { height:140px } a { display:block; height:20px }</style>
                <div id="block"></div><a href="/next">Next</a>
                <script>
                  setTimeout(() => {
                    document.getElementById("block").className = "tall";
                    document.title = "Updated";
                  }, 0);
                </script>
                """
            case "/console":
                """
                <title>Console</title>
                <script>
                  console.log("ready");
                  setTimeout(() => { console.warn("slow"); }, 0);
                  setTimeout(() => { throw new TypeError("broken"); }, 0);
                  const basket = { count: 2, get total() { document.title = "read"; return 5; } };
                </script>
                """
            case "/console-next":
                "<title>Next</title><script>console.info('next');</script>"
            default:
                "<title>\(cookie)</title>"
            }
        respond(body: body)
    }

    private func respond(body: String) {
        respond(
            data: Data(body.utf8),
            status: request.url?.path == "/answer" ? 404 : 200,
            contentType: request.url?.pathExtension == "js" ? "text/javascript" : "text/html"
        )
    }

    private func respond(data: Data, status: Int, contentType: String) {
        guard let url = request.url, let client else { return }
        var headers = ["Content-Type": contentType]
        if url.path == "/start" { headers["Set-Cookie"] = "session=shared; Path=/" }
        switch url.path {
        case "/answer":
            headers["Set-Cookie"] = "received=1; Path=/"
            headers["X-Detail"] = "shown"
        case "/data":
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        case "/rejected" where url.query == "connect":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; connect-src 'none'"
        case "/rejected" where url.query == "fallback":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; default-src 'none'"
        case "/private":
            #expect(
                url.host == "elsewhere.test"
                    && request.value(forHTTPHeaderField: "Origin") == "https://example.test"
            )
        default: break
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.path == "/slow" { Self.held.withLock { $0 = nil } }
    }
}
