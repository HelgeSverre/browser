import AppKit
import Automation
import ConformanceSupport
import Interface
import Networking
import Testing

@testable import Browser

extension ViewportTests {
    @Test func downloadingAnAttachmentKeepsTheDocumentAndHistory() async throws {
        let browser = makeBrowser()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        browser.profile.settings.update { $0.downloadFolder = folder.path }
        let tab = browser.openTab()
        defer { tab.close() }
        let document = URL(string: "https://example.test/start")!
        let log = tab.viewport.networkLog
        log.isRecording = true
        tab.open(document)
        await tab.loading?.value
        let original = try #require(log.snapshot.first?.navigationID)
        tab.open(URL(string: "/bytes-data", relativeTo: document)!.absoluteURL, from: document)
        await tab.loading?.value
        #expect(tab.load == .idle)
        #expect(tab.current == document)
        #expect(tab.title == "First")
        #expect(tab.addressText == document.absoluteString)
        let entry = try #require(browser.downloads.entries.first)
        await browser.downloads.waitForCompletion(of: entry.id)
        guard case .saved(let url) = browser.downloads.entries.first?.state else {
            Issue.record("Expected a saved response")
            return
        }
        #expect(try Data(contentsOf: url) == Data([0, 1, 127, 255]))
        let console = try #require(await tab.viewport.content.console)
        _ = try await tab.viewport.content.evaluateConsole("fetch('/next')", in: console)
        tab.viewport.resumePageTasks()
        await tab.viewport.pageTasks?.value
        #expect(log.snapshot.last?.kind == .fetch)
        #expect(log.snapshot.last?.navigationID == original)
        let window = try #require(tab.host as? BrowserWindow)
        window.showDownloads(nil)
        let group = window.downloadsPanel.panel.surface
        let list = try #require(children(of: group).first)
        #expect(
            children(of: list).map(seen) == [
                Seen(
                    identifier: "download-\(entry.id.uuidString)",
                    role: .button,
                    label: "\(url.lastPathComponent), Show in Finder"
                )
            ]
        )
        window.showDownloads(nil)
        #expect(!window.toolbar.downloads.isOn)
        tab.previous()
        #expect(tab.page == .start)
    }

    @Test func aFileLinkedFromAFrameIsSavedAndLeavesTheFrameInPlace() async throws {
        let browser = makeBrowser()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = browser.openTab()
        defer { tab.close() }
        await load("/framed-file", in: tab)
        // The folder is read when the link is followed, not when the page loads.
        browser.profile.settings.update { $0.downloadFolder = folder.path }
        let viewport = tab.viewport
        func links() -> [String] { viewport.frameData?.focusTargets.compactMap(\.href) ?? [] }
        try await waitFor { links() == ["/bytes-data"] }
        try click(viewport, at: CGRect(x: 10, y: 10, width: 0, height: 0))
        try await waitFor { !browser.downloads.entries.isEmpty }
        let entry = try #require(browser.downloads.entries.first)
        await browser.downloads.waitForCompletion(of: entry.id)
        guard case .saved(let url) = browser.downloads.entries.first?.state else {
            Issue.record("Expected a saved response")
            return
        }
        #expect(url.deletingLastPathComponent().lastPathComponent == folder.lastPathComponent)
        #expect(try Data(contentsOf: url) == Data([0, 1, 127, 255]))
        #expect(tab.current?.path == "/framed-file")
        #expect(links() == ["/bytes-data"])
    }

    @Test(arguments: [false, true])
    func downloadsOutliveTheirTabUntilCancelledInAnotherWindowOrAtQuit(quitting: Bool) async throws {
        _ = NSApplication.shared
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingAttachment.self]
        config.timeoutIntervalForRequest = 5
        let session = BrowserSession(configuration: config)
        let browser = Browser(session: session)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        browser.profile.settings.update { $0.downloadFolder = folder.path }
        let tab = browser.openTab()
        let window = browser.openWindow()
        defer { for open in browser.tabs { open.close() } }
        let button = window.toolbar.downloads
        #expect(button.accessibilityPerformPress())
        let panel = window.downloadsPanel.panel
        #expect(panel.isShown)
        #expect(button.accessibilityValue() as? Int == 1)
        let group = panel.surface
        #expect(seen(group) == Seen(identifier: "downloads-panel", role: .group, label: "Downloads"))
        let list = try #require(children(of: group).first)
        #expect(seen(list) == Seen(identifier: "downloads-list", role: .list, label: "Downloads"))
        #expect(
            children(of: list).map(seen) == [
                Seen(identifier: "downloads-empty", role: .button, label: "No downloads")
            ]
        )
        panel.dismiss()
        #expect(!button.isOn)
        let url = URL(string: "https://example.test/file")!
        tab.open(url)
        await tab.loading?.value
        let entry = try #require(browser.downloads.entries.first)
        tab.close()
        try await waitFor {
            browser.downloads.entries.first?.state == .receiving(bytes: 8192, total: 16384)
        }
        if quitting {
            // Hold another attachment between network acceptance and its handoff to the panel.
            let response = try await session.navigate(to: url, downloadFolder: folder)
            let download = try #require(response.download)
            defer { download.cancel() }
            var states = download.updates.makeAsyncIterator()
            try #require(await states.next() == .receiving(bytes: 8192, total: 16384))
            try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
            var replied = false
            let pending = session.downloadTransfers.cancelForTermination {
                replied = true
                #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [])
            }
            try #require(pending)
            try await waitFor { replied }
            #expect(await states.next() == .cancelled)
            await browser.downloads.waitForCompletion(of: entry.id)
            #expect(browser.downloads.entries.first?.state == .cancelled)
            await #expect(throws: CancellationError.self) {
                try await session.navigate(to: url, downloadFolder: folder)
            }
            #expect(browser.applicationShouldTerminate(.shared) == .terminateNow)
            return
        }
        #expect(button.isOn)
        #expect(button.accessibilityPerformPress())
        let row = try #require(children(of: list).first)
        #expect(seen(row).identifier == "download-\(entry.id.uuidString)")
        #expect(seen(row).role == .button)
        #expect(seen(row).label.hasPrefix("note.txt, "))
        #expect(seen(row).label.hasSuffix("Cancel"))
        #expect((row as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
        await browser.downloads.waitForCompletion(of: entry.id)
        #expect(
            children(of: list).map(seen) == [
                Seen(
                    identifier: "download-\(entry.id.uuidString)",
                    role: .button,
                    label: "note.txt, Cancelled"
                )
            ]
        )
        panel.dismiss()
        #expect(button.accessibilityValue() as? Int == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    enum WayToAFile: CaseIterable { case address, link, linkInFrame }

    @Test(arguments: WayToAFile.allCases)
    func aFileOpenedThroughRemoteControlIsSavedAndLeavesThePageInPlace(way: WayToAFile) async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let adapter = BrowserAutomationAdapter(browser: browser)
        var events = await adapter.events().makeAsyncIterator()
        let target = tab.id.raw.uuidString
        func open(_ path: String) async throws -> AutomationNavigateResult {
            try await adapter.navigate(
                targetId: target,
                url: "https://example.test" + path,
                frameId: nil,
                waitUntil: .complete
            )
        }
        let path = way == .linkInFrame ? "/framed-file" : "/file-link"
        let page = try await open(path)
        let frames = try await adapter.frameTree(targetId: target)
        try await adapter.setDownloadBehavior(
            .allow(folder: folder.path, namedByID: way != .address),
            userContextId: nil
        )
        if way != .address {
            for kind in [AutomationMouseEvent.Kind.pressed, .released] {
                try await adapter.dispatchMouseEvent(
                    targetId: target,
                    event: AutomationMouseEvent(kind: kind, x: 5, y: 5, button: "left")
                )
            }
        } else {
            let result = try await open("/bytes-data")
            #expect(result.isDownload && result.errorText == "net::ERR_ABORTED")
        }
        var started: AutomationEvent?
        var finished: AutomationDownload?
        while finished == nil, let event = await events.next() {
            if case .downloadStarted = event { started = event }
            if case .downloadChanged(let download) = event, download.state != .inProgress {
                finished = download
            }
        }
        let entry = try #require(browser.downloads.entries.first)
        let id = entry.id.uuidString
        #expect(
            started
                == .downloadStarted(
                    targetId: target,
                    frameId: frames.children.first?.id ?? target,
                    navigationId: started?.navigationId,
                    id: id,
                    url: "https://example.test/bytes-data",
                    filename: entry.filename
                )
        )
        #expect((started?.navigationId == nil) == (way == .linkInFrame))
        let file = folder.appending(path: way == .address ? entry.filename : id)
        #expect(try Data(contentsOf: file) == Data([0, 1, 127, 255]))
        #expect(
            finished
                == AutomationDownload(id: id, received: 4, total: 4, state: .completed, path: file.path)
        )
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)

        #expect(tab.load == .idle)
        #expect(tab.current?.path == path)
        #expect(tab.addressText == "https://example.test" + path)
        #expect(frames.loaderId == page.loaderId)
        #expect(try await adapter.frameTree(targetId: target) == frames)
        let history = try await adapter.navigationHistory(targetId: target)
        #expect(history.entries.last?.url == "https://example.test" + path)
    }

    @Test func aDeniedDownloadLeavesNoFile() async throws {
        let browser = makeBrowser()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        browser.profile.settings.update { $0.downloadFolder = folder.path }
        let tab = browser.openTab()
        defer { tab.close() }
        let adapter = BrowserAutomationAdapter(browser: browser)
        func download() async throws -> Download.State? {
            let result = try await adapter.navigate(
                targetId: tab.id.raw.uuidString,
                url: "https://example.test/bytes-data",
                frameId: nil,
                waitUntil: .complete
            )
            #expect(result.isDownload)
            await browser.downloads.waitForCompletion(of: try #require(browser.downloads.entries.first).id)
            return browser.downloads.entries.first?.state
        }
        try await adapter.setDownloadBehavior(.deny, userContextId: nil)
        #expect(try await download() == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        try await adapter.setDownloadBehavior(nil, userContextId: nil)
        guard case .saved = try await download() else {
            Issue.record("Expected the folder in Settings to be used again")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    }

    @Test func aRemoteControlClientCancelsADownloadByItsID() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingAttachment.self]
        let browser = Browser(session: BrowserSession(configuration: config))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = browser.openTab()
        defer { tab.close() }
        let adapter = BrowserAutomationAdapter(browser: browser)
        try await adapter.setDownloadBehavior(
            .allow(folder: folder.path, namedByID: false),
            userContextId: nil
        )
        // The command answers while the file is still arriving.
        _ = try await adapter.navigate(
            targetId: tab.id.raw.uuidString,
            url: "https://example.test/note",
            frameId: nil,
            waitUntil: .complete
        )
        #expect(browser.downloads.hasActiveDownloads)
        await #expect(throws: AutomationError.self) { try await adapter.cancelDownload(UUID().uuidString) }
        let entry = try #require(browser.downloads.entries.first)
        try await adapter.cancelDownload(entry.id.uuidString)
        await browser.downloads.waitForCompletion(of: entry.id)
        #expect(browser.downloads.entries.first?.state == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aFileFromAFileServerIsSavedWithoutTheLoginInItsAddress() async throws {
        let bytes = Data([0, 0x0D, 0x0A, 0xFF])
        let login = ServerLogin(user: "name", password: "secret")
        try await withFTPServer(files: ["data.bin": bytes], login: login) { server in
            let browser = makeBrowser(serving: [])
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let tab = browser.openTab()
            defer { tab.close() }
            let adapter = BrowserAutomationAdapter(browser: browser)
            try await adapter.setDownloadBehavior(
                .allow(folder: folder.path, namedByID: false),
                userContextId: nil
            )
            let file = server.appending(path: "data.bin")
            var address = try #require(URLComponents(url: file, resolvingAgainstBaseURL: true))
            address.user = login.user
            address.password = login.password
            let result = try await adapter.navigate(
                targetId: tab.id.raw.uuidString,
                url: try #require(address.string),
                frameId: nil,
                waitUntil: .complete
            )
            #expect(result.isDownload)
            let entry = try #require(browser.downloads.entries.first)
            await browser.downloads.waitForCompletion(of: entry.id)
            #expect(entry.url == file)
            #expect(try Data(contentsOf: folder.appending(path: "data.bin")) == bytes)
        }
    }
}

private final class PendingAttachment: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "Content-Type": "text/plain",
                "Content-Length": "16384",
                "Content-Disposition": "attachment; filename=note.txt",
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 8192))
    }

    override func stopLoading() {}
}

extension AutomationEvent {
    fileprivate var navigationId: String? {
        guard case .downloadStarted(_, _, let id, _, _, _) = self else { return nil }
        return id
    }
}
