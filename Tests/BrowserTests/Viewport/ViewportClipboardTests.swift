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
@Suite("Viewport clipboard and permissions", .serialized)
struct ViewportClipboardTests {
    private func click(_ viewport: Viewport, at rect: CGRect) throws {
        let point = viewport.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
        let windowNumber = viewport.window?.windowNumber ?? 0
        let down = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let up = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        viewport.mouseDown(with: down)
        viewport.mouseUp(with: up)
    }

    private func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }

    private func makeWindowedViewport(
        size: CGSize = CGSize(width: 320, height: 140),
        clipboard: ClipboardBackend
    ) -> (NSWindow, Viewport) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let viewport = Viewport(frame: CGRect(origin: .zero, size: size), clipboard: clipboard)
        window.contentView = viewport
        return (window, viewport)
    }

    @Test(arguments: [
        (["clipboard-read=()", "clipboard-write=()"], "denied", "denied"),
        (["clipboard-read=()", "clipboard-write=(self)"], "denied", "prompt"),
        (["clipboard-read=(self)", "clipboard-write=(self)"], "prompt", "prompt"),
        ([], "prompt", "prompt"),
    ])
    func permissionsQueryReflectsClipboardPermissionsPolicy(
        directives: [String],
        expectedRead: String,
        expectedWrite: String
    ) async throws {
        let url = try #require(URL(string: "https://policy.example.test/page"))
        let html = """
            <!doctype html>
            <script>
              Promise.all([
                navigator.permissions.query({ name: "clipboard-read" }),
                navigator.permissions.query({ name: "clipboard-write" }),
              ]).then(([readStatus, writeStatus]) => {
                document.title = readStatus.state + "," + writeStatus.state;
              }).catch((err) => {
                document.title = "error:" + err;
              });
            </script>
            """
        let clipboard = ClipboardBackend()
        let page = Page(
            html: html,
            url: url,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: .root,
            clipboard: clipboard
        )
        defer { page.close() }
        let session = BrowserSession()
        let network = DocumentNetwork(navigation: nil)
        network.clientHints.policy = ClientHintPolicy(url: url, permissionsPolicy: directives)
        let headers = directives.isEmpty ? [:] : ["Permissions-Policy": directives]
        try await page.prepare(
            response: Response(
                data: Data(html.utf8),
                url: url,
                status: 200,
                mimeType: "text/html",
                headers: headers
            ),
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 120)),
            screen: nil,
            network: network,
            timeOrigin: .now
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while page.title != "\(expectedRead),\(expectedWrite)", ContinuousClock.now < deadline {
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.title == "\(expectedRead),\(expectedWrite)")
    }

    @Test func nativeCopyOnRenderedSelectionDispatchesCancelableCopyEvent() async throws {
        let clipboard = ClipboardBackend()
        let (window, viewport) = makeWindowedViewport(clipboard: clipboard)
        defer {
            viewport.stop()
            window.close()
        }
        var pastedOut: [String] = []
        viewport.writeSelectionToPasteboard = { pastedOut.append($0) }

        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>body { margin: 0; font: 20px Menlo }</style>
        <p>sample words</p>
        <script>
          window.overrideCopy = false;
          document.addEventListener("copy", (e) => {
            const flags = `${e.type}:${e.bubbles}:${e.cancelable}:${e.composed}`;
            if (window.overrideCopy) {
              e.preventDefault();
              e.clipboardData.setData("text/plain", "custom-plain");
              e.clipboardData.setData("text/html", "<b>custom-html</b>");
              document.title = "override:" + flags;
            } else {
              document.title = "default:" + flags;
            }
          });
        </script>
        """.write(to: file, atomically: true, encoding: .utf8)

        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))

        var latestTitle = ""
        viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }

        viewport.selectAll(nil)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.frameData?.hasTextSelection == true)

        // Uncanceled copy dispatches ClipboardEvent and writes rendered selection.
        viewport.copy(nil)
        await viewport.pageTasks?.value
        #expect(latestTitle == "default:copy:true:true:true")
        #expect(pastedOut == ["sample words"])
        #expect(clipboard.readText() == "sample words")

        // Canceled copy with custom clipboardData writes all MIME representations.
        let console = try #require(await viewport.content.console)
        await viewport.evaluate("window.overrideCopy = true;", in: console)
        viewport.copy(nil)
        await viewport.pageTasks?.value
        #expect(latestTitle == "override:copy:true:true:true")
        #expect(pastedOut == ["sample words", "custom-plain"])
        #expect(clipboard.readText() == "custom-plain")
        let htmlRep = clipboard.read().flatMap(\.representations).first { $0.type == "text/html" }
        #expect(htmlRep.map { String(decoding: $0.data, as: UTF8.self) } == "<b>custom-html</b>")
    }

    @Test func nativePasteDeliversRichPayloadToPageAndEditableControl() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let svgData = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)
        let clipboard = ClipboardBackend()
        clipboard.write([
            ClipboardRecord(
                representations: [
                    ClipboardRepresentation(type: "text/plain", data: Data("hello".utf8)),
                    ClipboardRepresentation(type: "text/html", data: Data("<em>hello</em>".utf8)),
                    ClipboardRepresentation(type: "image/png", data: pngData),
                    ClipboardRepresentation(type: "image/svg+xml", data: svgData),
                ],
                presentationStyle: "inline"
            )
        ])

        let entries = Viewport.pasteEntries(from: clipboard.read())
        #expect(
            entries == [
                .string(type: "text/plain", value: "hello"),
                .string(type: "text/html", value: "<em>hello</em>"),
                .file(DataTransfer.FileItem(name: "image.png", type: "image/png", data: pngData)),
                .file(DataTransfer.FileItem(name: "image.svg", type: "image/svg+xml", data: svgData)),
            ]
        )

        let (window, viewport) = makeWindowedViewport(clipboard: clipboard)
        defer {
            viewport.stop()
            window.close()
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>body { margin: 0 } input { display: block; width: 160px; height: 24px }</style>
        <input id=edit value="">
        <input id=ro readonly value="fixed">
        <script>
          window.lastPaste = "";
          function record(label, e) {
            const plain = e.clipboardData.getData("text/plain");
            const html = e.clipboardData.getData("text/html");
            const types = e.clipboardData.types.join("+");
            const files = Array.from(e.clipboardData.files).map(f => `${f.name}:${f.type}:${f.size}`).join(",");
            const fileItems = Array.from(e.clipboardData.items)
              .filter(it => it.kind === "file")
              .map(it => {
                const f = it.getAsFile();
                return `${it.type}:${f ? f.name : "null"}`;
              })
              .join(",");
            window.lastPaste = `${label}|${e.cancelable}|${e.bubbles}|${e.composed}|${types}|${plain}|${html}|${files}|${fileItems}`;
            document.title = window.lastPaste;
          }
          document.addEventListener("paste", (e) => {
            if (e.target === document.body) record("page", e);
          });
          document.getElementById("edit").addEventListener("paste", (e) => {
            record("input", e);
          });
        </script>
        """.write(to: file, atomically: true, encoding: .utf8)

        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))

        var latestTitle = ""
        viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }

        let pasteMenuItem = NSMenuItem(
            title: "Paste",
            action: #selector(Viewport.paste(_:)),
            keyEquivalent: "v"
        )
        // Unfocused page allows Cmd+V and dispatches rich paste event to page.
        #expect(viewport.validateMenuItem(pasteMenuItem))
        viewport.paste(nil)
        try await waitFor { latestTitle.hasPrefix("page|") }
        #expect(
            latestTitle
                == "page|true|true|true|text/plain+text/html+Files|hello|<em>hello</em>|image.png:image/png:\(pngData.count),image.svg:image/svg+xml:\(svgData.count)|image/png:image.png,image/svg+xml:image.svg"
        )

        // Editable input allows Cmd+V, receives rich paste event, and inserts plain text.
        let targets = try #require(viewport.frameData?.programmaticFocusTargets)
        try #require(targets.count == 2)
        try click(viewport, at: targets[0].bounds)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(viewport.validateMenuItem(pasteMenuItem))
        viewport.paste(nil)
        try await waitFor { latestTitle.hasPrefix("input|") }
        #expect(
            latestTitle
                == "input|true|true|true|text/plain+text/html+Files|hello|<em>hello</em>|image.png:image/png:\(pngData.count),image.svg:image/svg+xml:\(svgData.count)|image/png:image.png,image/svg+xml:image.svg"
        )

        let console = try #require(await viewport.content.console)
        var inputValue = ""
        viewport.onDocumentUpdate = { if let title = $0.title { inputValue = title } }
        await viewport.evaluate("document.title = document.getElementById('edit').value;", in: console)
        try await waitFor { !inputValue.isEmpty }
        #expect(inputValue == "hello")

        // Readonly input disables Cmd+V menu item.
        try click(viewport, at: targets[1].bounds)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(!viewport.validateMenuItem(pasteMenuItem))
    }

    @Test func pollExternalChangesNotifiesObserversWhenChangeCountAdvances() async throws {
        struct FakePasteboard {
            var count = 1
            var records: [ClipboardRecord] = []
        }
        let store = Mutex(FakePasteboard())
        let clipboard = ClipboardBackend(
            read: { store.withLock { $0.records } },
            write: { records in
                store.withLock {
                    $0.records = records
                    $0.count += 1
                }
            },
            changeCount: { store.withLock { $0.count } }
        )

        let notices = Mutex<[ClipboardChangeNotice]>([])
        let token = clipboard.addChangeObserver { notice in
            notices.withLock { $0.append(notice) }
        }
        defer { clipboard.removeChangeObserver(token) }

        let (window, viewport) = makeWindowedViewport(clipboard: clipboard)
        defer {
            viewport.stop()
            window.close()
        }

        // Unchanged count does not notify.
        viewport.windowDidBecomeKey()
        #expect(notices.withLock { $0.isEmpty })

        // External update advancing changeCount notifies via windowDidBecomeKey.
        store.withLock {
            $0.count = 2
            $0.records = [
                ClipboardRecord(
                    representations: [
                        ClipboardRepresentation(type: "text/plain", data: Data("ext-1".utf8)),
                        ClipboardRepresentation(
                            type: "image/svg+xml",
                            data: Data("<svg/>".utf8)
                        ),
                    ],
                    presentationStyle: "inline"
                )
            ]
        }
        viewport.windowDidBecomeKey()
        #expect(notices.withLock { $0.map(\.types) } == [["text/plain", "image/svg+xml"]])

        // Repeated poll without change does not notify again.
        viewport.windowDidBecomeKey()
        #expect(notices.withLock { $0.count } == 1)

        // Second external update notifies during Content.nextTask.
        store.withLock {
            $0.count = 3
            $0.records = [
                ClipboardRecord(
                    representations: [
                        ClipboardRepresentation(type: "text/html", data: Data("<p>ext-2</p>".utf8))
                    ]
                )
            ]
        }
        _ = try await viewport.content.nextTask()
        #expect(
            notices.withLock { $0.map(\.types) } == [
                ["text/plain", "image/svg+xml"],
                ["text/html"],
            ]
        )
    }

    @Test func idleWindowDidBecomeKeyAndInputMultiMIMECopyDeliverClipboardChangeToJS() async throws {
        let storage = Mutex<[ClipboardRecord]>([])
        let changeCount = Mutex<Int>(1)
        let clipboard = ClipboardBackend(
            read: { storage.withLock { $0 } },
            write: { records in
                storage.withLock { $0 = records }
                changeCount.withLock { $0 += 1 }
            },
            changeCount: { changeCount.withLock { $0 } }
        )

        let (window, viewport) = makeWindowedViewport(clipboard: clipboard)
        defer {
            viewport.stop()
            window.close()
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>body { margin: 0 } input { width: 160px; height: 24px }</style>
        <input id=edit value="hello">
        <script>
          const events = [];
          navigator.clipboard.addEventListener("clipboardchange", (e) => {
            events.push(e.types.join("+"));
            document.title = "changes:" + events.join("|");
          });
          document.getElementById("edit").addEventListener("copy", (e) => {
            e.preventDefault();
            e.clipboardData.setData("text/plain", "override-plain");
            e.clipboardData.setData("text/html", "<b>override</b>");
            e.clipboardData.items.add(new File(["abc"], "note.txt", { type: "text/plain" }));
          });
          document.title = "ready";
        </script>
        """.write(to: file, atomically: true, encoding: .utf8)

        _ = try await viewport.content.navigate(to: file)
        viewport.startPage()
        await viewport.drawing?.value
        await viewport.pageTasks?.value

        var latestTitle = ""
        viewport.onDocumentUpdate = { if let title = $0.title { latestTitle = title } }

        // Simulate external pasteboard change while pageTasks is idle, then wake via windowDidBecomeKey.
        storage.withLock {
            $0 = [
                ClipboardRecord(representations: [
                    ClipboardRepresentation(type: "text/plain", data: Data("external".utf8))
                ])
            ]
        }
        changeCount.withLock { $0 += 1 }
        viewport.windowDidBecomeKey()
        try await waitFor { latestTitle == "changes:text/plain" }

        // Focus input, select all, and Cmd+C: canceled copy writes all MIME + file entries and fires clipboardchange.
        let targets = try #require(viewport.frameData?.programmaticFocusTargets)
        try click(viewport, at: targets[0].bounds)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        viewport.selectAll(nil)
        await viewport.pageTasks?.value
        viewport.copy(nil)
        try await waitFor { latestTitle == "changes:text/plain|text/plain+text/html" }

        let records = clipboard.read()
        #expect(records.count == 1)
        #expect(records[0].plainText == "override-plain")
        #expect(
            records[0].representations.contains {
                $0.type == "text/html" && String(decoding: $0.data, as: UTF8.self) == "<b>override</b>"
            }
        )
        #expect(
            records[0].representations.contains {
                $0.type == "text/plain" && String(decoding: $0.data, as: UTF8.self) == "abc"
            }
        )
    }
}
