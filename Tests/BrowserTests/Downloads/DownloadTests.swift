import AppKit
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
