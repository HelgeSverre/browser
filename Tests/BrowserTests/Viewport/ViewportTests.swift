import AppKit
import Carbon.HIToolbox
import DOM
import Graphics
import Layout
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
            try keyEvent(" ", code: kVK_Space, type: type, repeated: repeated, in: window)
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
        viewport.onLink = { url, disposition, _ in
            #expect(disposition == .newTab)
            activated.append(url.path)
        }
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        func press(_ key: Int, modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            window.sendEvent(
                try keyEvent("", code: key, modifiers: modifiers, repeated: repeated, in: window)
            )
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
            let event = try keyEvent(" ", code: kVK_Space, type: type, in: window)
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
        <base href="https://reader.test/text/">
        <a href="/before">Before</a>
        <section>
          <iframe srcdoc='<style>body{margin:0}div{height:20px;overflow:auto}a{display:block;height:12px}p{height:32px;margin:0}p+a{margin-left:100px;width:72px}</style><div><a href="inside" target="_top" tabindex="1">Inside</a><p></p><a href="/second">Second</a></div>'></iframe>
          <i></i>
        </section>
        <a href="/after">After</a>
        <iframe style="pointer-events:none" srcdoc='<body style="cursor:crosshair">Skipped'></iframe>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var activated: [String] = []
        viewport.onLink = { url, _, _ in activated.append(url.absoluteString) }
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        let first = try #require(viewport.frameData)
        #expect(first.focusTargets.map(\.href) == ["/before", "inside", "/second", "/after"])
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
        var hovered: String?
        viewport.onLinkHover = { hovered = $0?.url.absoluteString }
        viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: zoomedPoint))
        #expect(hovered == "https://reader.test/text/inside")
        let clipped = CGPoint(x: (childOrigin.x + 1) * 2, y: (childOrigin.y + 1) * 2)
        viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: clipped))
        #expect(hovered == nil)
        viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: zoomedPoint))
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: 40, dy: 20))
        try await waitFor { viewport.frameData?.request.revision != zoomed.request.revision }
        let shifted = try #require(viewport.frameData?.focusTargets.first { $0.id == second.id })
        #expect(shifted.bounds == original.bounds.offsetBy(dx: -20, dy: -10))
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: 104, dy: 52))
        try await waitFor { viewport.frameData?.hit(at: zoomedPoint)?.focusID == second.id }
        #expect(hovered == "https://reader.test/second")
        #expect(viewport.frameData?.request.scroll == first.request.scroll)
        viewport.scroll(at: zoomedPoint, by: CGVector(dx: -144, dy: -72))
        try await waitFor { viewport.frameData?.hit(at: zoomedPoint)?.focusID == inside.id }
        viewport.zoom = PageZoom()
        await viewport.drawing?.value
        try click(viewport, at: childLink.rect)
        await viewport.pageTasks?.value
        #expect(activated == ["https://reader.test/text/inside"])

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

    @Test func queuedKeysFollowFocusIntoAndOutOfAnInlineFrame() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        await load("/frame-keys", in: tab)
        let view = tab.viewport
        try await waitFor { view.frameData?.focusTargets.first?.href == "#" }
        let window = try #require(view.window)
        try #require(window.makeFirstResponder(view))

        func tabThenEnter() throws {
            view.keyDown(with: try keyEvent("\t", code: kVK_Tab, in: window))
            view.keyDown(with: try keyEvent("\r", code: kVK_Return, in: window))
            view.keyUp(with: try keyEvent("\r", code: kVK_Return, type: .keyUp, in: window))
        }
        try tabThenEnter()
        await settle(tab)
        #expect(view.frameData?.focusTargets.first?.href == "#keydownclickkeyup")
        #expect(tab.title == "Parent")

        try tabThenEnter()
        await settle(tab)
        #expect(tab.title == "Parentkeydownkeyup")
    }

    @Test func childCanCancelPageDownWhenParentHasNoScripts() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        await load("/frame-only", in: tab)
        let view = tab.viewport
        try await waitFor { view.frameData?.focusTargets.first?.href == "#" }
        let initial = try #require(view.frameData)
        try #require(initial.height > view.bounds.height)
        view.keyDown(with: try keyEvent("\t", code: kVK_Tab, in: view.window))
        view.keyDown(with: try keyEvent("", code: kVK_PageDown, in: view.window))
        await settle(tab)
        #expect(view.frameData?.focusTargets.first?.href == "#keydown")
        #expect(view.frameData?.request.scroll == 0)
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
        let window = try #require(tab.viewport.window)
        let screen = try #require(window.screen ?? NSScreen.main)
        let width = Int(screen.frame.width.rounded())
        let available = Int(screen.visibleFrame.height.rounded())
        let ratio = Int(window.backingScaleFactor * tab.viewport.zoom.factor)
        let frame = window.frame
        let area = NSScreen.screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        let x = Int((frame.minX - area.minX).rounded())
        let y = Int((area.maxY - frame.maxY).rounded())
        let initial = [
            Int(size.width), Int(size.height), width, available, ratio,
            Int(frame.width.rounded()), Int(frame.height.rounded()), x, y,
        ].map(String.init).joined(separator: ",")
        #expect(tab.title == initial)

        window.setFrameOrigin(CGPoint(x: frame.minX + 24, y: frame.minY + 18))
        let moved = window.frame
        let expected = WindowMetrics(
            x: moved.minX - area.minX,
            y: area.maxY - moved.maxY,
            width: moved.width,
            height: moved.height
        )
        try await waitFor { tab.viewport.frameData?.request.windowMetrics == expected }
        #expect(tab.title == initial)
    }

    @Test(arguments: [false, true])
    func childResizeRunsScheduledWorkWithoutFurtherInput(waiting: Bool) async throws {
        _ = NSApplication.shared
        let view = Viewport(frame: CGRect(x: 0, y: 0, width: 180, height: 100), session: TabPages.session())
        defer { view.pausePageTasks() }
        let url = try #require(URL(string: "https://example.test/embed\(waiting ? "?waiting" : "")"))
        _ = try await view.content.navigate(
            to: url,
            environment: Page.HostEnvironment(viewport: view.initialLayoutViewport)
        )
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

    @Test func fullscreenTransitionDefersIntermediateViewportFrames() async throws {
        let viewport = Viewport(
            frame: CGRect(x: 0, y: 0, width: 180, height: 100),
            session: TabPages.session()
        )
        defer { viewport.pausePageTasks() }
        let url = try #require(URL(string: "https://example.test/fixed-text"))
        _ = try await viewport.content.navigate(
            to: url,
            environment: Page.HostEnvironment(viewport: viewport.initialLayoutViewport)
        )
        viewport.startPage()
        await viewport.drawing?.value
        let initial = try #require(viewport.frameData?.request.size)

        viewport.changingFullscreen = true
        let settled = CGSize(width: 240, height: 100)
        viewport.setFrameSize(settled)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.size == initial)

        viewport.changingFullscreen = false
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.size == settled)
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

    func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }

    @Test func onlyDocumentReplacementsSwapAndRevealPages() async throws {
        let content = Content(session: TabPages.session())
        let start = try #require(URL(string: "https://example.test/leaving"))
        _ = try await content.navigate(to: start)
        _ = try await content.navigate(to: try #require(URL(string: "#part", relativeTo: start)?.absoluteURL))
        while try await content.nextTask() != nil {}
        _ = try await content.navigate(to: start.deletingLastPathComponent().appending(path: "arriving"))
        let (_, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        let timeout = ContinuousClock.now + .seconds(3)
        var title: String?
        while let deadline = await content.observeTasks(wake).deadline, ContinuousClock.now < timeout {
            try await Task.sleep(until: min(timeout, deadline), clock: .continuous)
            if let update = try await content.nextTask()?.title { title = update }
        }
        await content.close()
        #expect(title == "hash swap verified hide load show reveal verified frame end")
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

    @Test func editingCommandsStayInTheFocusedFieldAndProtectPasswords() async throws {
        try await withSelectionPage(
            """
            <style>body { margin: 0 } input { display: block; width: 120px }</style>
            <input value=field><input type=password value=private><input readonly value=fixed>page text
            <script>document.onkeydown = e => { document.title = e.key; };</script>
            """
        ) { viewport, window, _ in
            var written: [String] = []
            viewport.writeSelectionToPasteboard = { written.append($0) }
            var reads = 0
            viewport.readTextFromPasteboard = {
                reads += 1
                return "new"
            }
            let fields = try #require(viewport.frameData?.programmaticFocusTargets)
            try #require(fields.count == 3)
            let edit = try #require(MenuCommands.mainMenu().main.item(withTitle: "Edit")?.submenu)
            for item in edit.items { item.target = viewport }
            @MainActor func press(_ character: String, _ code: Int) async throws {
                let event = try keyEvent(character, code: code, modifiers: .command, in: window)
                try #require(edit.performKeyEquivalent(with: event))
                await viewport.pageTasks?.value
                await viewport.drawing?.value
            }
            @MainActor func enabled(_ key: String) throws -> Bool {
                edit.update()
                return try #require(edit.items.first { $0.keyEquivalent == key }).isEnabled
            }
            @MainActor func select(_ field: FocusTarget) async throws {
                try click(viewport, at: field.bounds)
                try #require(window.firstResponder === viewport)
                try await press("a", kVK_ANSI_A)
            }
            try await select(fields[0])
            try await press("x", kVK_ANSI_X)
            try await press("v", kVK_ANSI_V)
            try await press("a", kVK_ANSI_A)
            try await press("c", kVK_ANSI_C)
            #expect(written == ["field", "new"])

            try await select(fields[1])
            #expect(try !enabled("c"))
            #expect(try !enabled("x"))
            viewport.copy(nil)
            viewport.cut(nil)
            try await press("v", kVK_ANSI_V)
            viewport.keyDown(with: try keyEvent("\t", code: kVK_Tab, in: window))
            try await press("a", kVK_ANSI_A)
            #expect(viewport.focusedTargetID == fields[2].id)
            #expect(try !enabled("v"))
            #expect(try !enabled("x"))
            viewport.paste(nil)
            viewport.cut(nil)
            try await press("c", kVK_ANSI_C)
            #expect(reads == 2)
            #expect(written == ["field", "new", "fixed"])
        }
    }

    @Test func reverseDragCopiesTextWhileAnOrdinaryClickFollowsTheLink() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; min-height:240px; font:20px monospace }</style>
            <a href="/more" draggable="false">amber violet</a>
            """
        ) { viewport, window, file in
            let link = try #require(viewport.frameData?.links.first?.rect)
            let start = CGRect(x: link.maxX - 0.5, y: link.midY, width: 0, height: 0)
            let end = CGRect(x: link.minX + 0.5, y: link.midY, width: 0, height: 0)
            var followed: [String] = []
            var copied: [String] = []
            viewport.onLink = { url, _, _ in followed.append(url.path) }
            viewport.writeSelectionToPasteboard = { copied.append($0) }

            @MainActor func dragAndCopy(returningToAnchor: Bool) async throws {
                viewport.mouseDown(with: try mouseEvent(.leftMouseDown, in: viewport, at: start))
                viewport.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: viewport, at: end))
                if returningToAnchor {
                    viewport.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: viewport, at: start))
                }
                viewport.mouseUp(
                    with: try mouseEvent(.leftMouseUp, in: viewport, at: returningToAnchor ? start : end)
                )
                viewport.keyDown(with: try keyEvent("c", code: kVK_ANSI_C, modifiers: .command, in: window))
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

            viewport.keyDown(with: try keyEvent("a", code: kVK_ANSI_A, modifiers: .command, in: window))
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

    @Test func pageSelectionDragsByWordsAndParagraphsAndExtendsTheNearerEdge() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; font:20px/24px Menlo }</style>
            <div>one tw<b>of</b>our end</div><div>top<br>bottom</div>
            """
        ) { view, _, _ in
            var copied: [String] = []
            view.writeSelectionToPasteboard = { copied.append($0) }
            @MainActor func gesture(
                _ count: Int,
                at start: CGPoint,
                shift: Bool = false,
                drag: [CGPoint] = []
            ) async throws {
                let modifiers: NSEvent.ModifierFlags = shift ? .shift : []
                view.mouseDown(
                    with: try mouseEvent(
                        .leftMouseDown,
                        in: view,
                        at: start,
                        modifiers: modifiers,
                        clickCount: count
                    )
                )
                for point in drag {
                    view.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: view, at: point))
                }
                view.mouseUp(
                    with: try mouseEvent(
                        .leftMouseUp,
                        in: view,
                        at: drag.last ?? start,
                        modifiers: modifiers,
                        clickCount: count
                    )
                )
                view.copy(nil)
                await view.pageTasks?.value
            }
            let first = CGPoint(x: 11, y: 12)
            let middle = CGPoint(x: 78, y: 12)
            let last = CGPoint(x: 157, y: 12)
            let top = CGPoint(x: 17, y: 36)
            let bottom = CGPoint(x: 17, y: 60)
            try await gesture(2, at: middle)
            try await gesture(1, at: last, shift: true)
            try await gesture(2, at: middle, drag: [last, first])
            try await gesture(2, at: middle, drag: [first, last])
            #expect(copied == ["twofour", "twofour end", "one twofour", "twofour end"])
            copied.removeAll()
            try await gesture(3, at: top)
            try await gesture(3, at: top, drag: [bottom])
            try await gesture(3, at: top, drag: [bottom, first])
            #expect(copied == ["top\n", "top\nbottom", "one twofour end\ntop\n"])
            copied.removeAll()
            try await gesture(1, at: CGPoint(x: 49, y: 12))
            try await gesture(1, at: last, shift: true)
            try await gesture(1, at: first, shift: true)
            #expect(copied == ["twofour e", "ne twofour e"])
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

    @Test(arguments: ["mousedown", "selectstart"], [1, 2])
    func canceledMouseSelectionStillAllowsAnOrdinaryLinkClick(event: String, count: Int) async throws {
        // Default links are draggable, so single-click dragging starts a drag instead of selectstart.
        let draggable = event == "selectstart" && count == 1 ? " draggable=\"false\"" : ""
        try await withSelectionPage(
            """
            <style>body { margin:0; font:20px monospace }</style>
            <a href="/more"\(draggable)>paper lantern</a>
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
            viewport.onLink = { url, _, _ in followed.append(url.path) }
            viewport.writeSelectionToPasteboard = { copied.append($0) }

            viewport.mouseDown(
                with: try mouseEvent(.leftMouseDown, in: viewport, at: start.origin, clickCount: count)
            )
            viewport.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: viewport, at: end))
            viewport.mouseUp(
                with: try mouseEvent(.leftMouseUp, in: viewport, at: end.origin, clickCount: count)
            )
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

    @Test func draggingALinkStartsADragUntilDragstartIsCanceled() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; font:20px monospace }</style>
            <a href="/next">cedar harbor</a>
            <script>
            const link = document.querySelector('a');
            const log = [];
            let cancelDrag = false;
            link.addEventListener('dragstart', event => {
                log.push('dragstart:' + event.dataTransfer.getData('text/uri-list'));
                if (cancelDrag) event.preventDefault();
                document.title = log.join('|');
            });
            link.addEventListener('dragend', () => {
                log.push('dragend');
                document.title = log.join('|');
            });
            link.addEventListener('selectstart', () => {
                log.push('selectstart');
                document.title = log.join('|');
            });
            window.allowSelectionOnDrag = () => {
                cancelDrag = true;
                log.length = 0;
            };
            </script>
            """
        ) { viewport, _, _ in
            let link = try #require(viewport.frameData?.links.first?.rect)
            let start = CGRect(x: link.minX + 0.5, y: link.midY, width: 0, height: 0)
            let end = CGRect(x: link.maxX - 0.5, y: link.midY, width: 0, height: 0)
            var titles: [String] = []
            var followed: [String] = []
            var copied: [String] = []
            viewport.onDocumentUpdate = { if let title = $0.title { titles.append(title) } }
            viewport.onLink = { url, _, _ in followed.append(url.path) }
            viewport.writeSelectionToPasteboard = { copied.append($0) }

            @MainActor func dragAndCopy() async throws {
                viewport.mouseDown(with: try mouseEvent(.leftMouseDown, in: viewport, at: start))
                viewport.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: viewport, at: end))
                viewport.mouseUp(with: try mouseEvent(.leftMouseUp, in: viewport, at: end))
                viewport.copy(nil)
                await viewport.pageTasks?.value
                await viewport.drawing?.value
            }

            try await dragAndCopy()
            #expect(titles.last == "dragstart:/next|dragend")
            #expect(viewport.frameData?.hasTextSelection == false)
            #expect(copied.isEmpty)
            #expect(followed.isEmpty)

            let console = try #require(await viewport.content.console)
            await viewport.evaluate("allowSelectionOnDrag()", in: console)
            titles.removeAll()
            try await dragAndCopy()
            #expect(titles.last == "dragstart:/next|selectstart")
            #expect(viewport.frameData?.hasTextSelection == true)
            #expect(copied == ["cedar harbor"])
            #expect(followed.isEmpty)

            try click(viewport, at: link)
            await viewport.pageTasks?.value
            #expect(followed == ["/next"])
        }
    }

    @Test(arguments: [false, true])
    func listBoxExposesLiveSelectionAndRevealsKeyboardTarget(multiple: Bool) async throws {
        let html = """
            <select size=2 aria-label=Choices \(multiple ? "multiple" : "")>
              <option selected>A<option>B<option disabled>C<option>D
            </select>
            """
        try await withSelectionPage(html) { view, window, _ in
            let elements = view.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityElement }
            let list = try #require(elements?.first { $0.accessibilityRole() == .list })
            #expect(list.accessibilityLabel() == "Choices")
            let rows = try #require(list.accessibilityChildren() as? [NSAccessibilityElement])
            #expect(rows.map { $0.accessibilityLabel() } == ["A", "B", "C", "D"])
            #expect(!rows[2].isAccessibilityEnabled())
            #expect(rows[0].isAccessibilitySelected())
            let bounds = try #require(view.frameData?.focusTargets.first?.bounds)
            let second = CGRect(x: bounds.midX, y: bounds.minY + bounds.height * 0.75, width: 1, height: 1)
            view.mouseDown(with: try mouseEvent(.leftMouseDown, in: view, at: second))
            view.mouseUp(with: try mouseEvent(.leftMouseUp, in: view, at: second))
            await view.pageTasks?.value
            await view.drawing?.value
            #expect(list.accessibilityValue() as? String == "B")
            view.keyDown(with: try keyEvent("", code: kVK_End, in: window))
            await view.pageTasks?.value
            await view.drawing?.value
            let selected = try #require(list.accessibilitySelectedChildren() as? [NSAccessibilityElement])
            #expect(selected.map { $0.accessibilityLabel() } == ["D"])
            #expect(rows[3].isAccessibilitySelected())
            #expect(bounds.height >= rows[3].accessibilityFrameInParentSpace().maxY)
            #expect(view.frameData?.request.scroll == 0)
            #expect(view.tryToPerform(#selector(NSText.selectAll(_:)), with: nil))
            await view.pageTasks?.value
            await view.drawing?.value
            #expect(list.accessibilityValue() as? String == (multiple ? "A, B, D" : "D"))
        }
    }

    @Test func selectMenuRoutesChoicesToAZoomedFrameAndDismissesWithoutChanging() async throws {
        let html = """
            <style>body{margin:0}iframe{margin-left:12px;width:130px;height:46px;border:0}</style>
            <iframe srcdoc="
              <select><option>A</option><optgroup label='Other'><option disabled>X</option>
              <option label='B'>B</option></optgroup></select>
              "></iframe>
            """
        try await withSelectionPage(html) { view, window, _ in
            view.zoom = PageZoom(percent: 200)
            await view.drawing?.value
            let frame = try #require(view.frameData)
            let select = try #require(frame.focusTargets.first)
            let bounds = frame.request.zoom.viewRect(for: select.bounds)
            var opened: [String] = []
            view.showSelectMenu = { picker, rect, _ in
                #expect(rect == bounds)
                let items = picker.menu.items
                #expect(items.map(\.title) == ["A", "Other", "X", "B"])
                #expect(items[1].isSectionHeader)
                #expect(!items[2].isEnabled)
                opened.append(picker.current?.title ?? "")
                if opened.count == 1 { picker.menu.performActionForItem(at: 3) }
            }
            view.mouseDown(with: try mouseEvent(.leftMouseDown, in: view, at: bounds))
            await view.pageTasks?.value
            await view.drawing?.value
            view.keyDown(with: try keyEvent(" ", code: kVK_Space, in: window))
            await view.pageTasks?.value
            await view.drawing?.value
            #expect(opened == ["A", "B"])
            #expect(view.frameData?.request.scroll == 0)
        }
    }

    @Test(arguments: [true, false])
    func selectMenuDeliversOneClickAfterTheChoice(consumesRelease: Bool) async throws {
        let html = """
            <title></title><select><option>A</option><option>B</option></select>
            <script>
              for (const type of ["change", "click"]) {
                document.addEventListener(type, e => document.title += type + e.target.value);
              }
            </script>
            """
        try await withSelectionPage(html) { view, _, _ in
            let bounds = try #require(view.frameData?.focusTargets.first?.bounds)
            var title: String?
            view.onDocumentUpdate = { if let next = $0.title { title = next } }
            view.showSelectMenu = { picker, _, _ in picker.menu.performActionForItem(at: 1) }
            view.mouseDown(with: try mouseEvent(.leftMouseDown, in: view, at: bounds))
            if !consumesRelease {
                view.mouseUp(with: try mouseEvent(.leftMouseUp, in: view, at: bounds))
            }
            await view.pageTasks?.value
            #expect(title == "changeBclickB")
        }
    }

    @Test func inputClientReplacesMarkedTextAndCommitsOnlyOnce() async throws {
        try await withSelectionPage(
            """
            <textarea>ab
            cd</textarea><input type=password value=private><input readonly value=fixed>
            <script>document.onkeydown = e => { if (e.key === "z") e.preventDefault(); };</script>
            """
        ) { viewport, window, _ in
            let fields = try #require(viewport.frameData?.programmaticFocusTargets)
            @MainActor func settle() async {
                await viewport.pageTasks?.value
                await viewport.drawing?.value
            }
            try click(viewport, at: fields[0].bounds)
            await settle()
            try #require(window.firstResponder === viewport)
            let client = try #require(window.firstResponder as? NSTextInputClient)
            let current = NSRange(location: NSNotFound, length: 0)
            func caret(_ index: Int) -> NSRange { NSRange(location: index, length: 0) }
            let whole = NSRange(location: 0, length: 100)
            client.setMarkedText(
                NSAttributedString(string: "🦋x"),
                selectedRange: NSRange(location: 2, length: 1),
                replacementRange: NSRange(location: 3, length: 1)
            )
            #expect(client.markedRange() == NSRange(location: 3, length: 3))
            #expect(client.selectedRange() == NSRange(location: 5, length: 1))
            var actual = current
            let part = client.attributedSubstring(
                forProposedRange: NSRange(location: 3, length: 1),
                actualRange: &actual
            )
            #expect(actual == NSRange(location: 3, length: 2))
            #expect(part?.string == "🦋")
            await settle()
            #expect(
                client.attributedSubstring(forProposedRange: whole, actualRange: nil)?.string == "ab\n🦋xd"
            )
            let first = client.firstRect(forCharacterRange: caret(0), actualRange: nil)
            let second = client.firstRect(forCharacterRange: caret(5), actualRange: nil)
            #expect(second.minX > first.minX)
            #expect(second.minY < first.minY)
            #expect(second.width == 0)
            let glyph = client.firstRect(forCharacterRange: NSRange(location: 5, length: 1), actualRange: nil)
            #expect(glyph.minX == second.minX)
            #expect(client.characterIndex(for: CGPoint(x: glyph.midX, y: glyph.midY)) == 5)
            client.setMarkedText(
                "x",
                selectedRange: caret(1),
                replacementRange: NSRange(location: 3, length: 3)
            )
            client.insertText("é", replacementRange: current)
            client.unmarkText()
            await settle()
            #expect(!client.hasMarkedText())
            #expect(client.attributedSubstring(forProposedRange: whole, actualRange: nil)?.string == "ab\néd")
            client.setMarkedText("q", selectedRange: caret(1), replacementRange: current)
            client.setMarkedText("", selectedRange: caret(0), replacementRange: current)
            viewport.keyDown(with: try keyEvent("z", code: kVK_ANSI_Z, in: window))
            // The prefix of a dead key produces no characters. Its successor
            // supplies the composed character through the input manager.
            viewport.keyDown(with: try keyEvent("", code: kVK_ANSI_U, modifiers: .option, in: window))
            viewport.keyDown(with: try keyEvent("ö", code: kVK_ANSI_O, in: window))
            await settle()
            #expect(!client.hasMarkedText())
            #expect(
                client.attributedSubstring(forProposedRange: whole, actualRange: nil)?.string == "ab\néöd"
            )
            client.setMarkedText("a", selectedRange: caret(1), replacementRange: current)
            viewport.suspendFocus()
            await settle()
            #expect(client.selectedRange() == current)
            viewport.resumeFocus()
            try #require(window.makeFirstResponder(viewport))
            #expect(!client.hasMarkedText())
            #expect(
                client.attributedSubstring(forProposedRange: whole, actualRange: nil)?.string == "ab\néöad"
            )
            try click(viewport, at: fields[1].bounds)
            await settle()
            #expect(client.attributedSubstring(forProposedRange: whole, actualRange: nil) == nil)
            try click(viewport, at: fields[2].bounds)
            await settle()
            client.setMarkedText("no", selectedRange: caret(2), replacementRange: current)
            #expect(!client.hasMarkedText())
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

    @Test nonisolated func videoFramesAdvanceWithoutDocumentPaintAndRestWhenPaused() async throws {
        let context = try #require(
            CGContext(
                data: nil,
                width: 2,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let start = ContinuousClock.now
        let first = try #require(context.makeImage())
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
        let second = try #require(context.makeImage())
        let rect = CGRect(x: 1, y: 2, width: 8, height: 4)
        let command = DrawCommand.image(
            first,
            rect,
            sampling: .video { time in
                (time < start + .milliseconds(30) ? first : second, time < start + .milliseconds(60))
            }
        )
        let compositor = WindowCompositor()
        let list = DisplayList(size: CGSize(width: 10, height: 10), commands: [command])
        let result = try await compositor.render(list, scale: 1, target: nil, at: start)
        let initial = try #require(result.animation)
        let same = await compositor.advance(initial, at: start + .milliseconds(15))
        #expect(same.list == nil)
        let next = await compositor.advance(try #require(same.animation), at: start + .milliseconds(30))
        guard case .image(let image, let bounds, _) = next.list?.commands.first else {
            Issue.record("A new video sample should redraw the visible frame")
            return
        }
        #expect(image === second && bounds == rect)
        let paused = await compositor.advance(try #require(next.animation), at: start + .milliseconds(60))
        #expect(paused.animation == nil && paused.list == nil)
        let clipped = DisplayList(size: CGSize(width: 1, height: 1), commands: [command])
        #expect(!clipped.sampled(at: start).needsFrame)
    }

    @Test nonisolated func unchangedOpacityStepsNeedNoNewDrawable() async throws {
        let start = ContinuousClock.now
        let page = Page(
            html: """
                <style>
                @keyframes reveal { from {opacity:0} to {opacity:1} }
                div { height:8px; background:green; animation:reveal 2s steps(2,end) forwards }
                </style><div></div>
                """,
            url: try #require(URL(string: "https://example.test/"))
        )
        defer { page.close() }
        try await page.prepare(session: .init(), scripting: false, now: { start })
        let list = page.makeLayout(viewport: CGSize(width: 80, height: 40)).paint(scroll: 0).displayList
        let compositor = WindowCompositor()
        let initial = try await compositor.render(list, scale: 1, target: nil, at: start)
        let first = try #require(initial.animation)
        let same = await compositor.advance(first, at: start + .milliseconds(500))
        #expect(same.list == nil)
        let middle = await compositor.advance(try #require(same.animation), at: start + .seconds(1))
        #expect(middle.list != nil)
        let final = await compositor.advance(try #require(middle.animation), at: start + .seconds(2))
        #expect(final.list != nil && final.animation == nil)
    }

    @Test nonisolated func transformOnlyAnimationDrivesWindowCompositorAdvanceAndRespectsDelays() async throws
    {
        let start = ContinuousClock.now
        let wake = start + .seconds(1)
        let step2 = start + .seconds(2)
        let end = start + .seconds(3)
        let box = CGRect(x: 10, y: 10, width: 20, height: 10)
        var effects = GroupEffects(opacity: 1)
        effects.localBounds = box
        effects.transformEffect = { time in
            if time < wake {
                return TransformFrame(transform: .identity, needsFrame: false, wake: wake)
            }
            if time < step2 {
                return TransformFrame(transform: .translation(10, 0), needsFrame: true)
            }
            if time < end {
                return TransformFrame(transform: .translation(25, 0), needsFrame: true)
            }
            return TransformFrame(transform: .translation(40, 0), needsFrame: false)
        }
        let list = DisplayList(
            size: CGSize(width: 100, height: 40),
            commands: [
                .group(bounds: box, effects: effects, commands: [.fill(box, [1, 0, 0, 1], radius: 0)])
            ]
        )
        let compositor = WindowCompositor()
        let initial = try await compositor.render(list, scale: 1, target: nil, at: start)
        let delayed = try #require(initial.animation)
        #expect(delayed.wake == wake)

        let active = await compositor.advance(delayed, at: wake)
        #expect(active.list != nil)
        let running = try #require(active.animation)
        #expect(running.wake == nil)

        // Unchanged step needs no new drawable while staying scheduled.
        let held = await compositor.advance(running, at: start + .milliseconds(1500))
        #expect(held.list == nil)
        let stillRunning = try #require(held.animation)
        #expect(stillRunning.wake == nil)

        // Transform change with no opacity animation must produce a new drawable.
        let moved = await compositor.advance(stillRunning, at: step2)
        #expect(moved.list != nil)

        // Finishing stops the animation cleanly.
        let finished = await compositor.advance(try #require(moved.animation), at: end)
        #expect(finished.list != nil && finished.animation == nil)
    }

    @Test nonisolated func newerScrollInputDoesNotReplaceAPreviewWithAnOlderDocumentOffset() {
        func frame(
            at scroll: Double,
            preview: Bool = false,
            height: Double = 100,
            documentRequestedScroll: Bool = false,
            taskDeadlineChanged: Bool = false,
            revealSearch: Bool = false
        ) -> Frame {
            var request = FrameRequest(size: CGSize(width: 80, height: 40), scale: 1, scroll: scroll)
            request.revealSearch = revealSearch
            var result = Frame(
                image: nil,
                links: [],
                focusTargets: [],
                programmaticFocusTargets: [],
                focusDocuments: [:],
                overridesNativeFocus: [],
                inputRegions: [],
                documentViewports: [],
                documentID: ObjectIdentifier(NSObject()),
                hasScripts: false,
                isFullscreen: false,
                hasDocumentScrollRequest: documentRequestedScroll,
                taskDeadlineChanged: taskDeadlineChanged,
                hasTextSelection: false,
                focus: nil,
                height: height,
                request: request,
                searchResults: .init(matches: [], currentIndex: nil)
            )
            result.isScrollPreview = preview
            return result
        }
        func pending(_ scroll: Double, from request: FrameRequest) -> FrameRequest {
            var pending = request
            pending.scroll = scroll
            return pending
        }
        func shouldDefer(
            _ update: ScrollUpdate,
            document: Frame,
            from request: FrameRequest,
            preview: Double? = nil,
            pendingOffset: Double? = nil,
            pendingRequest: FrameRequest? = nil
        ) -> Bool {
            update.shouldDeferPresentation(
                of: document,
                from: request,
                after: preview.map { frame(at: $0, preview: true) },
                pending: pendingRequest ?? pendingOffset.map { pending($0, from: request) }
            )
        }
        let request = frame(at: 100).request
        let update = ScrollUpdate(from: nil, to: request)
        update.move(to: 160)

        #expect(
            shouldDefer(update, document: frame(at: 140), from: request, preview: 150, pendingOffset: 160)
        )
        #expect(!shouldDefer(update, document: frame(at: 140), from: request, pendingOffset: 160))
        #expect(
            !shouldDefer(update, document: frame(at: 140), from: request, preview: 150, pendingOffset: 150)
        )
        let stoppedAtPreview = ScrollUpdate(from: nil, to: request)
        stoppedAtPreview.move(to: 150)
        #expect(
            shouldDefer(
                stoppedAtPreview,
                document: frame(at: 140),
                from: request,
                preview: 150,
                pendingOffset: 150
            )
        )
        var changedDocument = frame(at: 160).request
        changedDocument.revision = 1
        #expect(
            !shouldDefer(
                update,
                document: frame(at: 140),
                from: request,
                preview: 150,
                pendingRequest: changedDocument
            )
        )
        #expect(
            !shouldDefer(
                update,
                document: frame(at: 140, documentRequestedScroll: true),
                from: request,
                preview: 150,
                pendingOffset: 160
            )
        )
        #expect(
            !shouldDefer(
                update,
                document: frame(at: 140, taskDeadlineChanged: true),
                from: request,
                preview: 150,
                pendingOffset: 160
            )
        )
        #expect(
            !shouldDefer(
                update,
                document: frame(at: 140, height: 101),
                from: request,
                preview: 150,
                pendingOffset: 160
            )
        )
        let reveal = frame(at: 100, revealSearch: true).request
        #expect(
            !shouldDefer(update, document: frame(at: 140), from: reveal, preview: 150, pendingOffset: 160)
        )

        let reverse = frame(at: 200).request
        let reverseUpdate = ScrollUpdate(from: nil, to: reverse)
        reverseUpdate.move(to: 140)
        #expect(
            shouldDefer(
                reverseUpdate,
                document: frame(at: 180),
                from: reverse,
                preview: 160,
                pendingOffset: 140
            )
        )
        #expect(
            !shouldDefer(
                reverseUpdate,
                document: frame(at: 140),
                from: reverse,
                preview: 160,
                pendingOffset: 140
            )
        )
        let stoppedReversePreview = ScrollUpdate(from: nil, to: reverse)
        stoppedReversePreview.move(to: 160)
        #expect(
            shouldDefer(
                stoppedReversePreview,
                document: frame(at: 180),
                from: reverse,
                preview: 160,
                pendingOffset: 160
            )
        )
    }

    @Test @MainActor func scrollingPreemptsAnObsoleteAnimationSample() async {
        let wasCancelled = Mutex(false)
        let sample = Task {
            try? await Task.sleep(for: .seconds(10))
            wasCancelled.withLock { $0 = Task.isCancelled }
        }

        await Viewport.preemptAnimation(sample)
        #expect(wasCancelled.withLock { $0 })
    }

    @Test func scrollingDuringLayoutMovesTargetsButKeepsFixedControlsInPlace() async throws {
        try await withSelectionPage(
            """
            <style>
            body { margin:0; height:500px }
            a { display:block; height:24px; width:60px; border-radius:10px }
            #top { position:fixed; top:0; z-index:1 }
            div { height:180px }
            </style>
            <a id=top href="#a">One</a><div></div><a href="#b"></a>
            """
        ) { viewport, _, _ in
            try await waitFor { viewport.frameData?.scrolling != nil }
            await viewport.drawing?.value
            var preview = try #require(viewport.frameData)
            let content = try #require(preview.scrolling)
            var changed = preview.request
            changed.revision += 1
            #expect(ScrollUpdate(from: preview, to: changed).retained == nil)
            let resized = FrameRequest(size: CGSize(width: 220, height: 120), scale: 1, scroll: 0)
            #expect(ScrollUpdate(from: preview, to: resized).retained == nil)
            // A stationary replacement must carry its own preview before the next
            // document task can occupy the actor. A resize still waits for idle.
            let stationary = preview
            let replacement = try await viewport.content.prepareFrame(
                for: changed,
                scrolling: ScrollUpdate(from: preview, to: changed)
            )
            var fresh = try #require(replacement?.0)
            let prepared = try #require(fresh.scrolling)
            #expect(fresh.awaitingFirstScroll)
            var next = changed
            next.revision += 1
            let burst = ScrollUpdate(from: fresh, to: next)
            #expect(!burst.shouldPrepareReplacement(fresh, preparationTime: .zero))
            #expect(burst.shouldPrepareReplacement(fresh, preparationTime: ScrollUpdate.preparationDelay))
            _ = try #require(prepared.position(&fresh, at: 140.1))
            #expect(fresh.hit(at: CGPoint(x: 14, y: 10))?.linkDestination?.fragment == "a")
            #expect(fresh.hit(at: CGPoint(x: 24, y: 50))?.linkDestination?.fragment == "b")
            _ = try #require(content.position(&preview, at: 140.1))
            #expect(preview.request.scroll == 140)
            #expect(preview.hit(at: CGPoint(x: 14, y: 10))?.linkDestination?.fragment == "a")
            #expect(preview.hit(at: CGPoint(x: 24, y: 50))?.linkDestination?.fragment == "b")
            #expect(preview.hit(at: CGPoint(x: 1, y: 41))?.linkDestination == nil)
            viewport.scroll(by: 140)
            await viewport.drawing?.value
            #expect(preview.links == viewport.frameData?.links)
            #expect(preview.focusTargets == viewport.frameData?.focusTargets)
            var resizedRevision = resized
            resizedRevision.revision = changed.revision
            let resizedFrame = try await viewport.content.prepareFrame(
                for: resizedRevision,
                scrolling: ScrollUpdate(from: stationary, to: resizedRevision)
            )
            #expect(try #require(resizedFrame?.0).scrolling == nil)
        }
    }

    @Test func movingPaintPreparesAnApproachingVectorBeforeItEntersTheViewport() async throws {
        try await withSelectionPage(
            """
            <style>
              body { margin:0; height:1300px }
              svg { position:absolute; left:0; top:220px }
            </style>
            <svg width="16" height="16"><rect width="12" height="12" fill="blue"/></svg>
            <svg style="top:500px" width="16" height="16"><circle cx="8" cy="8" r="6"/></svg>
            <svg style="top:1100px" width="16" height="16"><rect width="10" height="10"/></svg>
            """
        ) { viewport, _, _ in
            await viewport.drawing?.value
            let frame = try #require(viewport.frameData)
            for (origin, approach, visible) in [(0.0, 90.0, 130.0), (780.0, 550.0, 490.0)] {
                var previous = frame
                previous.request.scroll = origin
                previous.scrolling = await viewport.content.scrollContent(for: previous)
                let original = try #require(previous.scrolling)
                #expect(original.snapshot.displayList(at: approach) != nil)
                #expect(original.snapshot.displayList(at: visible) == nil)
                var request = previous.request
                request.scroll = approach
                let result = try await viewport.content.prepareFrame(
                    for: request,
                    scrolling: ScrollUpdate(from: previous, to: request)
                )
                let prepared = try #require(result?.0.scrolling)
                #expect(prepared.snapshot.displayList(at: visible) != nil)
                #expect(prepared.snapshot.displayList(at: 1050) == nil)
            }
        }
    }

    @Test func consecutiveRevisionsPrepareVectorsBeyondOneViewportOfTravel() async throws {
        try await withSelectionPage(
            """
            <style>
              body { margin:0; height:1400px }
              svg { position:absolute; left:0 }
            </style>
            <svg style="top:165px" width="16" height="16"><circle cx="8" cy="8" r="7"/></svg>
            <svg style="top:425px" width="16" height="16"><rect width="16" height="16"/></svg>
            <svg style="top:620px" width="16" height="16"><circle cx="8" cy="8" r="6"/></svg>
            <svg style="top:765px" width="16" height="16"><circle cx="8" cy="8" r="5"/></svg>
            <svg style="top:1020px" width="16" height="16"><rect width="12" height="12"/></svg>
            """
        ) { viewport, _, _ in
            await viewport.drawing?.value
            let frame = try #require(viewport.frameData)
            for (origin, step) in [(0.0, 100.0), (1100.0, -100.0)] {
                var previous = frame
                previous.request.scroll = origin
                previous.scrolling = await viewport.content.scrollContent(for: previous)
                for _ in 0..<2 {
                    var request = previous.request
                    request.scroll += step
                    request.revision += 1
                    let old = try #require(previous.scrolling)
                    #expect(old.position(&previous, at: request.scroll) != nil)
                    let result = try await viewport.content.prepareFrame(
                        for: request,
                        scrolling: ScrollUpdate(from: previous, to: request)
                    )
                    previous = try #require(result?.0)
                }
                let snapshot = try #require(previous.scrolling).snapshot
                let offset = previous.request.scroll
                #expect(snapshot.displayList(at: offset + 1.4 * step) != nil)
                #expect(snapshot.displayList(at: offset - 0.4 * step) != nil)
                #expect(snapshot.displayList(at: 600) == nil)
            }
        }
    }

    @Test func scrollPreparationRejectsReplacedDocumentsAndUnsupportedPaint() async throws {
        try await withSelectionPage("<body style='height:500px'>") { viewport, _, _ in
            let previous = try #require(viewport.frameData)
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
            defer { try? FileManager.default.removeItem(at: file) }
            try """
            <body style="height:600px"><div style="position:sticky;top:0">Label</div>
            """.write(to: file, atomically: true, encoding: .utf8)
            _ = try await viewport.content.navigate(to: file)
            viewport.startPage()
            await viewport.drawing?.value
            let current = try #require(viewport.frameData)
            #expect(current.documentID != previous.documentID)
            #expect(await viewport.content.scrollContent(for: previous) == nil)
            #expect(await viewport.content.scrollContent(for: current) == nil)
            viewport.scroll(by: 50)
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 50)
            #expect(viewport.frameData?.isScrollPreview == false)
        }
    }

    @Test func pointerInputKeepsItsScreenPositionInFramesAndItsWaitingMoves() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0; height:200px } iframe { position:absolute; left:30px; top:40px; border:0 }</style>
            <iframe width=100 height=60 srcdoc="<body style='margin:0;height:60px'><script>
              onmousedown = e => parent.postMessage([e.clientX, e.clientY, e.screenX, e.screenY], '*');
            </script>"></iframe>
            <script>
              const report = (name, [x, y, left, top]) => {
                document.title = [name, x, y, left - screenX, top - screenY].join();
              };
              onmessage = e => report('frame', e.data);
              onmousedown = e => report('page', [e.clientX, e.clientY, e.screenX, e.screenY]);
              onpointermove = e => {
                document.title = e.getCoalescedEvents().map(move => move.clientX).join();
              };
            </script>
            """
        ) { viewport, window, _ in
            var titles: [String] = []
            viewport.onDocumentUpdate = { if let title = $0.title { titles.append(title) } }
            for (name, point, local) in [
                ("page", CGPoint(x: 10, y: 20), CGPoint(x: 10, y: 20)),
                ("frame", CGPoint(x: 50, y: 70), CGPoint(x: 20, y: 30)),
            ] {
                let event = try mouseEvent(.leftMouseDown, in: viewport, at: point)
                viewport.mouseDown(with: event)
                viewport.mouseUp(with: try mouseEvent(.leftMouseUp, in: viewport, at: point))
                try await waitFor { titles.last?.hasPrefix(name) == true }
                let inWindow = [event.locationInWindow.x, window.frame.height - event.locationInWindow.y]
                let expected = [local.x, local.y] + inWindow
                #expect(titles.last == ([name] + expected.map { "\(Int($0))" }).joined(separator: ","))
            }
            // All three wait for the page, which gets one event.
            for x in [3.0, 6, 9] {
                let event = try mouseEvent(.mouseMoved, in: viewport, at: CGPoint(x: x, y: 5))
                viewport.mouseMoved(with: event)
            }
            await viewport.pageTasks?.value
            #expect(titles.last == "3,6,9")
        }
    }

    /// CSSOM View §6. A page and a frame that are shorter than their viewports.
    @Test func pointerInputBesideTheContentReachesTheRootElement() async throws {
        try await withSelectionPage(
            """
            <style>body { margin:0 } iframe { position:absolute; left:30px; top:40px; border:0 }</style>
            <iframe width=100 height=60 srcdoc="<body style='margin:0'><script>
              oncontextmenu = e => parent.postMessage(e.target.nodeName, '*');
            </script>"></iframe>
            <script>
              onmessage = e => { document.title = 'frame ' + e.data; };
              onmousedown = e => { document.title = 'page ' + e.target.nodeName; };
              document.documentElement.onpointerleave = () => { document.title = 'left'; };
            </script>
            """
        ) { viewport, _, _ in
            var titles: [String] = []
            viewport.onDocumentUpdate = { if let title = $0.title { titles.append(title) } }
            @MainActor func press(_ type: NSEvent.EventType, _ up: NSEvent.EventType, at point: CGPoint)
                throws
            {
                let down = try mouseEvent(type, in: viewport, at: point)
                let release = try mouseEvent(up, in: viewport, at: point)
                if type == .rightMouseDown {
                    viewport.rightMouseDown(with: down)
                    viewport.rightMouseUp(with: release)
                } else {
                    viewport.mouseDown(with: down)
                    viewport.mouseUp(with: release)
                }
            }
            try press(.leftMouseDown, .leftMouseUp, at: CGPoint(x: 10, y: 20))
            try await waitFor { titles.last == "page HTML" }
            try press(.rightMouseDown, .rightMouseUp, at: CGPoint(x: 50, y: 70))
            try await waitFor { titles.last == "frame HTML" }
            // A point outside the viewport is on no element.
            viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: CGPoint(x: 10, y: 20)))
            viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: CGPoint(x: -5, y: 20)))
            try await waitFor { titles.last == "left" }
        }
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
        viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: point))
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
        viewport.mouseDown(with: try mouseEvent(.leftMouseDown, in: viewport, at: point))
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
            window.sendEvent(try keyEvent("\t", code: kVK_Tab, modifiers: modifiers, in: window))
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
        viewport.mouseMoved(with: try mouseEvent(.mouseMoved, in: viewport, at: point))
        await settle()
        #expect(tab.title == "enter")
        #expect(viewport.frameData?.links.last?.rect.minY == 32)
        viewport.mouseDown(with: try mouseEvent(.leftMouseDown, in: viewport, at: point))
        await settle()
        #expect(tab.title == "pointer")
        #expect(viewport.focusedTargetID == first.nodeID)
        #expect(viewport.frameData?.links.last?.rect.minY == 44)
        viewport.mouseUp(with: try mouseEvent(.leftMouseUp, in: viewport, at: point))
        await settle()
        #expect(tab.title == "click")
        #expect(viewport.frameData?.links.last?.rect.minY == 32)
        viewport.moveFocus(.forward)
        await settle()
        #expect(tab.title == "keyboard")
        #expect(viewport.focusedTargetID == viewport.frameData?.links.last?.nodeID)
        viewport.mouseMoved(
            with: try mouseEvent(.mouseMoved, in: viewport, at: CGRect(x: 2, y: 74, width: 1, height: 1))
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
        viewport.keyDown(with: try keyEvent("\\r", code: kVK_Return, in: window))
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

    @Test func viewportAnchorsAfterStickyResizeUnlessScrollChanges() async throws {
        let content = Content()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>
          body { margin:0 } header { position:sticky; top:10px; height:70px }
          .small { height:45px } article { height:200px }
        </style>
        <div style="height:180px"></div><header></header><article></article><article></article>
        <script>const bar = document.querySelector('header')</script>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await content.navigate(to: url)
        let console = try #require(await content.console)
        func paint(_ scroll: Double) async throws -> Double? {
            let request = FrameRequest(size: CGSize(width: 240, height: 160), scale: 1, scroll: scroll)
            return try await content.prepareFrame(for: request, scrolling: nil)?.0.request.scroll
        }
        #expect(try await paint(220) == 220)
        _ = try await content.evaluateConsole("bar.className='small'", in: console)
        #expect(try await paint(220) == 195)
        #expect(try await paint(195) == 195)
        _ = try await content.evaluateConsole("bar.className=''", in: console)
        #expect(try await paint(215) == 215)
        _ = try await content.evaluateConsole("bar.style.height='40px';scrollTo(0,150)", in: console)
        #expect(try await paint(215) == 150)
        _ = try await content.evaluateConsole("bar.style.height='60px'", in: console)
        #expect(try await paint(0) == 0)
    }

    @Test func fragmentNavigationRestoresScrollAndSkipsMissingTargets() async throws {
        let content = Content()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>
          html { scroll-padding:10% 0 } body { margin:0 }
          div { height:200px; scroll-margin-top:15px }
        </style>
        <div></div><div id="two words"></div>
        """.write(to: url, atomically: true, encoding: .utf8)
        func paint(_ scroll: Double = 0) async throws -> Double? {
            let request = FrameRequest(size: CGSize(width: 250, height: 100), scale: 1, scroll: scroll)
            return try await content.frame(for: request, target: nil)?.request.scroll
        }
        let first = try await content.navigate(to: url)
        #expect(try await paint(80) == 80)
        let hash = try #require(URL(string: "#two%20words", relativeTo: url)?.absoluteURL)
        let second = try await content.navigate(to: hash)
        #expect(try await paint() == 175)
        #expect(try await paint(110) == 110)
        _ = try await content.navigate(to: url, replacing: first.history.current)
        #expect(try await paint() == 80)
        _ = try await content.navigate(to: hash, replacing: second.history.current)
        #expect(try await paint() == 110)
        _ = try await content.navigate(to: hash)
        #expect(try await paint() == 175)
        let missing = try #require(URL(string: "#missing", relativeTo: url)?.absoluteURL)
        let third = try await content.navigate(to: missing)
        #expect(third.history.previous == second.history.current)
        #expect(try await paint() == 175)
        _ = try await content.navigate(to: #require(URL(string: "#TOP", relativeTo: url)?.absoluteURL))
        #expect(try await paint() == 0)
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
        html { color-scheme: light }
        @media (max-width:500px) { html { color-scheme: dark } div { height:220px } }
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
        #expect(scroller.knobStyle == .light)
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
        #expect(scroller.knobStyle == .dark)
        #expect(final.links.first?.rect.minY == previous.rect.minY)
    }

    @Test func clickingCopyButtonsWritesToViewportClipboardBackend() async throws {
        _ = NSApplication.shared
        let clipboard = ClipboardBackend()
        let viewport = Viewport(frame: NSRect(x: 0, y: 0, width: 400, height: 240), clipboard: clipboard)
        let window = NSWindow(
            contentRect: viewport.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = viewport
        defer {
            viewport.stop()
            window.close()
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("copy.html")
        try """
        <style>button { display: block; width: 120px; height: 32px; margin: 8px; }</style>
        <button id=async-copy>Async Copy</button>
        <button id=range-copy>Range Copy</button>
        <script>
          document.getElementById("async-copy").addEventListener("click", async () => {
            await navigator.clipboard.writeText("via-async");
            document.title = "async-ok";
          });
          document.getElementById("range-copy").addEventListener("click", () => {
            const pre = document.createElement("pre");
            pre.textContent = "via-range";
            document.body.appendChild(pre);
            const range = document.createRange();
            range.selectNode(pre);
            const sel = getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            let ok = false;
            try { ok = document.execCommand("copy"); }
            finally { sel.removeAllRanges(); document.body.removeChild(pre); }
            document.title = "range-" + ok;
          });
        </script>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: url)
        viewport.startPage()
        await viewport.drawing?.value

        var latestTitle = ""
        viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }
        let targets = try #require(viewport.frameData?.focusTargets)
        #expect(targets.count == 2)

        try click(viewport, at: targets[0].bounds)
        await viewport.pageTasks?.value
        #expect(latestTitle == "async-ok")
        #expect(clipboard.readText() == "via-async")

        try click(viewport, at: targets[1].bounds)
        await viewport.pageTasks?.value
        #expect(latestTitle == "range-true")
        #expect(clipboard.readText() == "via-range")
    }

    @Test func wheelScrollFastPathHonorsPassiveAndNonPassiveListeners() async throws {
        try await withSelectionPage(
            """
            <style>body { margin: 0; height: 1200px; }</style>
            <div style="height: 1200px"></div>
            <script>
              window.passiveCount = 0;
              window.blocker = (e) => { e.preventDefault(); document.title = "blocked"; };
              window.addPassive = () => {
                window.addEventListener("wheel", () => {
                  window.passiveCount += 1;
                  document.title = "passive:" + window.passiveCount;
                }, { passive: true });
              };
              window.addBlocking = () => {
                window.addEventListener("wheel", window.blocker, { passive: false });
              };
              window.removeBlocking = () => {
                window.removeEventListener("wheel", window.blocker, { passive: false });
              };
            </script>
            """
        ) { viewport, _, _ in
            let initial = try #require(viewport.frameData)
            #expect(!initial.hasWheelListeners)
            #expect(!initial.hasNonPassiveWheelListeners)

            // 1. No wheel listeners: scrolls immediately on MainActor.
            let wheelDown = try makeWheelEvent(deltaY: -40)
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 40), event: wheelDown)
            await viewport.drawing?.value
            let afterFast = try #require(viewport.frameData)
            #expect(afterFast.request.scroll == 40)

            // 2. Passive listener only: still takes fast path AND dispatches passive listener.
            let console = try #require(await viewport.content.console)
            var latestTitle = ""
            viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }
            await viewport.evaluate("addPassive()", in: console)
            #expect(viewport.frameData?.hasWheelListeners == true)
            #expect(viewport.frameData?.hasNonPassiveWheelListeners == false)

            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 30), event: wheelDown)
            await viewport.drawing?.value
            await viewport.pageTasks?.value
            #expect(viewport.frameData?.request.scroll == 70)
            #expect(latestTitle == "passive:1")

            // 3. Non-passive listener calling preventDefault(): cancels scroll.
            await viewport.evaluate("addBlocking()", in: console)
            #expect(viewport.frameData?.hasNonPassiveWheelListeners == true)
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 50), event: wheelDown)
            try await waitFor { latestTitle == "blocked" }
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 70)

            // 4. Removing non-passive listener restores non-blocking fast path.
            await viewport.evaluate("removeBlocking()", in: console)
            #expect(viewport.frameData?.hasNonPassiveWheelListeners == false)
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 25), event: wheelDown)
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 95)
        }
    }

    private func makeWheelEvent(
        deltaY: Int32,
        phase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = []
    ) throws -> NSEvent {
        let cg = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: deltaY,
                wheel2: 0,
                wheel3: 0
            )
        )
        if !phase.isEmpty || !momentumPhase.isEmpty {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        }
        let cgPhase: Int64 =
            switch phase {
            case .began: 1
            case .changed: 2
            case .ended: 4
            case .cancelled: 8
            case .mayBegin: 128
            default: 0
            }
        if cgPhase != 0 {
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgPhase)
        }
        let cgMomentumPhase: Int64 =
            switch momentumPhase {
            case .began: 1
            case .changed: 2
            case .ended: 3
            default: 0
            }
        if cgMomentumPhase != 0 {
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: cgMomentumPhase)
        }
        return try #require(NSEvent(cgEvent: cg))
    }

    @Test func staleGestureEndSnapDoesNotRevertContinuedScrolling() async throws {
        try await withSelectionPage(
            """
            <style>
              body { margin:0; height:2000px }
            </style>
            <script>
              function busy(ms) {
                const end = performance.now() + ms;
                while (performance.now() < end) {}
              }
            </script>
            """
        ) { viewport, _, _ in
            let console = try #require(await viewport.content.console)
            #expect(viewport.frameData?.hasViewportScrollSnap == false)
            let endedEvent = try makeWheelEvent(deltaY: -40, phase: .ended)
            let changedEvent = try makeWheelEvent(deltaY: -40, phase: .changed)
            #expect(endedEvent.phase == .ended)
            #expect(changedEvent.phase == .changed)

            // Occupy the Content actor so the gesture-end snap check waits behind script work.
            let busyTask = Task { await viewport.evaluate("busy(180)", in: console) }
            try await Task.sleep(for: .milliseconds(25))

            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 40), event: endedEvent)
            for _ in 0..<3 {
                viewport.scroll(
                    at: CGPoint(x: 20, y: 20),
                    by: CGVector(dx: 0, dy: 40),
                    event: changedEvent
                )
            }
            #expect(viewport.currentScrollOffset == 160)

            await busyTask.value
            await viewport.drawing?.value
            for _ in 0..<10 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(30))
            await viewport.drawing?.value

            #expect(viewport.currentScrollOffset == 160)
            #expect(viewport.frameData?.request.scroll == 160)
        }
    }

    @Test func activeViewportScrollSnapCancelsStaleTaskWhenScrollingResumes() async throws {
        try await withSelectionPage(
            """
            <style>
              html { scroll-snap-type: y mandatory; }
              body { margin: 0; }
              section { height: 100px; scroll-snap-align: start; }
            </style>
            <section></section><section></section><section></section>
            <section></section><section></section><section></section>
            <script>
              function busy(ms) {
                const end = performance.now() + ms;
                while (performance.now() < end) {}
              }
            </script>
            """
        ) { viewport, _, _ in
            let console = try #require(await viewport.content.console)
            #expect(viewport.frameData?.hasViewportScrollSnap == true)
            let endedEvent = try makeWheelEvent(deltaY: -30, phase: .ended)
            let changedEvent = try makeWheelEvent(deltaY: -110, phase: .changed)
            let momentumEnded = try makeWheelEvent(deltaY: -30, momentumPhase: .ended)
            #expect(endedEvent.phase == .ended)
            #expect(changedEvent.phase == .changed)
            #expect(momentumEnded.momentumPhase == .ended)

            // Settled gesture-end snapping still snaps backwards and forwards.
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 30), event: endedEvent)
            try await waitFor { viewport.currentScrollOffset == 0 }
            await viewport.drawing?.value
            #expect(viewport.currentScrollOffset == 0)

            let snapForwardEvent = try makeWheelEvent(deltaY: -70, phase: .ended)
            viewport.scroll(
                at: CGPoint(x: 20, y: 20),
                by: CGVector(dx: 0, dy: 70),
                event: snapForwardEvent
            )
            try await waitFor { viewport.currentScrollOffset == 100 }
            await viewport.drawing?.value
            #expect(viewport.currentScrollOffset == 100)

            // While Content is busy, an earlier .ended at 130 (would snap back to 100)
            // is superseded by continued scrolling to 240 and momentum end at 270 (snaps to 300).
            let busyTask = Task { await viewport.evaluate("busy(180)", in: console) }
            try await Task.sleep(for: .milliseconds(25))

            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 30), event: endedEvent)
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 110), event: changedEvent)
            viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 30), event: momentumEnded)

            await busyTask.value
            try await waitFor { viewport.currentScrollOffset == 300 }
            await viewport.drawing?.value
            for _ in 0..<10 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(30))
            await viewport.drawing?.value

            #expect(viewport.currentScrollOffset == 300)
            #expect(viewport.frameData?.request.scroll == 300)
        }
    }

    @Test(arguments: [("auto", 30.0), ("contain", 0), ("none", 0)])
    func wheelAtTheEndOfAScrollerFollowsItsOverscrollBehavior(behavior: String, scroll: Double) async throws {
        try await withSelectionPage(
            """
            <style>
              body { margin:0 } div { height:60px; overflow:auto; overscroll-behavior:\(behavior) }
              p { margin:0; height:80px } section { height:900px }
            </style>
            <div><p></p></div><section></section>
            <script>
              let count = 0;
              document.querySelector("div").addEventListener("wheel", () => {
                document.title = "wheel " + ++count;
              }, { passive: true });
            </script>
            """
        ) { viewport, _, _ in
            let event = try makeWheelEvent(deltaY: -30)
            var latestTitle = ""
            viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }
            // The inner contents move by 20, and the rest of the first movement ends there.
            for (count, expected) in [(1, 0), (2, scroll)] {
                viewport.scroll(at: CGPoint(x: 20, y: 20), by: CGVector(dx: 0, dy: 30), event: event)
                try await waitFor { latestTitle == "wheel \(count)" }
                await viewport.drawing?.value
                #expect(viewport.frameData?.request.scroll == expected)
            }
            // The page itself scrolls outside the container.
            viewport.scroll(at: CGPoint(x: 20, y: 90), by: CGVector(dx: 0, dy: 25), event: event)
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == scroll + 25)
        }
    }

    @Test func keyboardFocusKeepsScrollMarginsInsideTheScrollPadding() async throws {
        try await withSelectionPage(
            """
            <style>
              html { scroll-padding:10px 0 } body { margin:0; height:900px }
              a { position:absolute; width:50px; font:10px/20px Menlo; scroll-margin:5px }
            </style>
            <a href="#a" style="top:300px">a</a><a href="#b" style="top:500px">b</a>
            """
        ) { viewport, _, _ in
            // The viewport is 100 high, so an element shows between 10 and 90 with its margins.
            for (direction, offset) in [
                (KeyboardNavigation.FocusDirection.forward, 235.0), (.forward, 435), (.backward, 285),
            ] {
                viewport.moveFocus(direction)
                await viewport.pageTasks?.value
                let deadline = ContinuousClock.now + .seconds(2)
                while viewport.frameData?.request.scroll != offset, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(viewport.frameData?.request.scroll == offset)
            }
        }
    }

    @Test(arguments: [0, 90])
    func focusInAFixedBoxLeavesThePageInPlace(top: Int) async throws {
        try await withSelectionPage(
            """
            <style>
              html { scroll-padding-top:40px } body { margin:0; height:900px }
              div { position:fixed; top:\(top)px } a { font:10px/20px Menlo }
            </style>
            <div><a href="#a">a</a></div>
            """
        ) { viewport, _, _ in
            viewport.scroll(by: 500)
            await viewport.drawing?.value
            #expect(viewport.frameData?.request.scroll == 500)
            viewport.moveFocus(.forward)
            await viewport.pageTasks?.value
            await viewport.drawing?.value
            #expect(viewport.focusedTargetID != nil)
            #expect(viewport.frameData?.request.scroll == 500)
        }
    }

    @Test func draggingResizeHandleUpdatesOnlyEnabledAxesAndClampsBounds() async throws {
        try await withSelectionPage(
            """
            <style>
              body { margin: 0 }
              #both { position: absolute; left: 0; top: 0; width: 60px; height: 30px;
                      box-sizing: border-box; overflow: auto; resize: both;
                      min-width: 40px; max-width: 90px; min-height: 20px; max-height: 60px }
              #horiz { position: absolute; left: 100px; top: 0; width: 50px; height: 30px;
                       padding: 5px; border: 2px solid black; box-sizing: content-box;
                       overflow: hidden; resize: horizontal }
              #vert { position: absolute; left: 200px; top: 0; width: 60px; height: 30px;
                      box-sizing: border-box; overflow: scroll; resize: vertical }
              #visible { position: absolute; left: 0; top: 70px; width: 60px; height: 25px;
                         overflow: visible; resize: both }
              #rtl { position: absolute; left: 140px; top: 55px; width: 60px; height: 30px;
                     box-sizing: border-box; overflow: auto; direction: rtl; resize: both }
            </style>
            <div id="both"></div>
            <div id="horiz"></div>
            <div id="vert"></div>
            <div id="visible"></div>
            <div id="rtl"></div>
            <script>
              window.clicked = false;
              document.getElementById('both').addEventListener('click', () => { window.clicked = true; });
              function report(id) {
                const el = document.getElementById(id);
                document.title = (el.getAttribute('style') || '') + '|' + window.clicked;
              }
            </script>
            """
        ) { viewport, window, _ in
            let console = try #require(await viewport.content.console)
            var latestTitle = ""
            viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }
            @MainActor func settle() async {
                await viewport.pageTasks?.value
                await viewport.drawing?.value
            }
            @MainActor func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
                try #require(
                    NSEvent.mouseEvent(
                        with: type,
                        location: viewport.convert(point, to: nil),
                        modifierFlags: [],
                        timestamp: 0,
                        windowNumber: window.windowNumber,
                        context: nil,
                        eventNumber: 0,
                        clickCount: 1,
                        pressure: type == .leftMouseUp ? 0 : 1
                    )
                )
            }
            @MainActor func drag(from start: CGPoint, to end: CGPoint) async throws {
                viewport.mouseDown(with: try mouse(.leftMouseDown, at: start))
                viewport.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
                viewport.mouseUp(with: try mouse(.leftMouseUp, at: end))
                await settle()
            }
            @MainActor func report(_ id: String) async -> String {
                await viewport.evaluate("report('\(id)')", in: console)
                return latestTitle
            }

            let handles = try #require(viewport.frameData?.resizeHandles)
            #expect(handles.count == 4)

            // Drag #both past max bounds: updates both axes, clamps, and intercepts click/selection.
            let bothStart = CGPoint(x: handles[0].rect.midX, y: handles[0].rect.midY)
            try await drag(from: bothStart, to: CGPoint(x: bothStart.x + 80, y: bothStart.y + 80))
            #expect(await report("both") == "width: 90px; height: 60px|false")
            #expect(viewport.frameData?.hasTextSelection == false)
            #expect(viewport.frameData?.resizeHandles[0].borderSize == CGSize(width: 90, height: 60))

            let grownBoth = try #require(viewport.frameData?.resizeHandles[0])
            try await drag(
                from: CGPoint(x: grownBoth.rect.midX, y: grownBoth.rect.midY),
                to: CGPoint(x: grownBoth.rect.midX - 150, y: grownBoth.rect.midY - 150)
            )
            #expect(await report("both") == "width: 40px; height: 20px|false")

            // Drag #horiz diagonally: updates only width (accounting for content-box padding+border).
            let horizHandle = try #require(viewport.frameData?.resizeHandles[1])
            let horizStart = CGPoint(x: horizHandle.rect.midX, y: horizHandle.rect.midY)
            try await drag(from: horizStart, to: CGPoint(x: horizStart.x + 25, y: horizStart.y + 30))
            #expect(await report("horiz") == "width: 75px|false")
            #expect(viewport.frameData?.resizeHandles[1].borderSize == CGSize(width: 89, height: 44))

            // Drag #vert diagonally: updates only height.
            let vertHandle = try #require(viewport.frameData?.resizeHandles[2])
            let vertStart = CGPoint(x: vertHandle.rect.midX, y: vertHandle.rect.midY)
            try await drag(from: vertStart, to: CGPoint(x: vertStart.x + 20, y: vertStart.y + 15))
            #expect(await report("vert") == "height: 45px|false")
            #expect(viewport.frameData?.resizeHandles[2].borderSize == CGSize(width: 60, height: 45))

            // Drag #rtl bottom-left grip leftward: widens box.
            let rtlHandle = try #require(viewport.frameData?.resizeHandles[3])
            #expect(rtlHandle.isRTL)
            let rtlStart = CGPoint(x: rtlHandle.rect.midX, y: rtlHandle.rect.midY)
            try await drag(from: rtlStart, to: CGPoint(x: rtlStart.x - 20, y: rtlStart.y + 10))
            #expect(await report("rtl") == "width: 80px; height: 40px|false")
            #expect(viewport.frameData?.resizeHandles[3].borderSize == CGSize(width: 80, height: 40))

            // Resigning key window mid-drag cancels resizeDrag cleanly so subsequent moves/drags work.
            let cancelHandle = try #require(viewport.frameData?.resizeHandles[0])
            let cancelStart = CGPoint(x: cancelHandle.rect.midX, y: cancelHandle.rect.midY)
            viewport.mouseDown(with: try mouse(.leftMouseDown, at: cancelStart))
            viewport.windowDidResignKey()
            let afterResign = viewport.frameData?.resizeHandles[0].borderSize
            viewport.mouseDragged(
                with: try mouse(.leftMouseDragged, at: CGPoint(x: cancelStart.x + 30, y: cancelStart.y + 20))
            )
            await settle()
            #expect(viewport.frameData?.resizeHandles[0].borderSize == afterResign)

            // A mouseMoved event mid-drag (left button already released) also clears resizeDrag.
            let movedHandle = try #require(viewport.frameData?.resizeHandles[0])
            let movedStart = CGPoint(x: movedHandle.rect.midX, y: movedHandle.rect.midY)
            viewport.mouseDown(with: try mouse(.leftMouseDown, at: movedStart))
            viewport.mouseMoved(
                with: try mouse(.mouseMoved, at: CGPoint(x: movedStart.x + 25, y: movedStart.y + 15))
            )
            viewport.mouseDragged(
                with: try mouse(.leftMouseDragged, at: CGPoint(x: movedStart.x + 40, y: movedStart.y + 40))
            )
            await settle()
            #expect(viewport.frameData?.resizeHandles[0].borderSize == afterResign)
        }
    }
}
