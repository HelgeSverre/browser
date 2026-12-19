import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct DataTransferTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func itemsListSupportsStringsFilesRemovalAndClear() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }

                  const dt = new DataTransfer();
                  const items = dt.items;
                  const checks = [
                    typeof DataTransferItem === "function",
                    typeof DataTransferItemList === "function",
                    errorName(() => new DataTransferItem()) === "TypeError",
                    errorName(() => new DataTransferItemList()) === "TypeError",
                    items instanceof DataTransferItemList,
                    items === dt.items,
                    items.length === 0,
                    dt.types.length === 0,
                    dt.files.length === 0,
                    [...items].length === 0,
                    Array.from(items).length === 0,
                    errorName(() => items.add()) === "TypeError",
                    errorName(() => items.add(new Blob(["x"], { type: "text/plain" }))) === "TypeError",
                    errorName(() => items.add({})) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(DataTransferItem.prototype, "kind").get.call({})) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(DataTransferItemList.prototype, "length").get.call({})) === "TypeError",
                  ];

                  const liveFiles = dt.files;
                  // String items
                  const plain = items.add("hello world", "TEXT/PLAIN");
                  checks.push(
                    dt.files === liveFiles && liveFiles.length === 0,
                    plain instanceof DataTransferItem,
                    plain === items[0],
                    plain.kind === "string",
                    plain.type === "text/plain",
                    plain.getAsFile() === null,
                    items.length === 1,
                    dt.getData("text/plain") === "hello world",
                    dt.getData("text") === "hello world",
                    dt.types.join(",") === "text/plain",
                    errorName(() => items.add("dup", "text/plain")) === "NotSupportedError",
                    errorName(() => items.add("dup", "Text/Plain")) === "NotSupportedError",
                    errorName(() => plain.getAsString()) === "TypeError",
                    errorName(() => plain.getAsString(42)) === "TypeError",
                  );

                  // getAsString null/undefined are no-ops
                  plain.getAsString(null);
                  plain.getAsString(undefined);

                  // getAsString delivers asynchronously
                  const order = [];
                  const plainValue = new Promise(resolve => {
                    plain.getAsString(s => { order.push("cb"); resolve(s); });
                  });
                  order.push("sync");
                  checks.push(await plainValue === "hello world", order.join(",") === "sync,cb");

                  // File items
                  const payload = new Uint8Array([0, 1, 2, 127, 255]);
                  const fileA = new File([payload], "sample.bin", { type: "application/octet-stream" });
                  const fileB = new File(["note"], "note.txt", { type: "text/plain" });
                  const itemA = items.add(fileA);
                  const itemB = items.add(fileB);
                  checks.push(
                    itemA instanceof DataTransferItem,
                    itemA.kind === "file",
                    itemA.type === "application/octet-stream",
                    itemB.kind === "file",
                    itemB.type === "text/plain",
                    items.length === 3,
                    dt.types.join(",") === "text/plain,Files",
                    dt.files === liveFiles,
                    liveFiles.length === 2,
                    dt.files.length === 2,
                    dt.files[0] instanceof File,
                    dt.files[0].name === "sample.bin",
                    dt.files[0].type === "application/octet-stream",
                    dt.files[0].size === 5,
                    dt.files[1].name === "note.txt",
                  );

                  const extracted = itemA.getAsFile();
                  const bytes = new Uint8Array(await extracted.arrayBuffer());
                  checks.push(
                    extracted instanceof File,
                    extracted.name === "sample.bin",
                    bytes.length === 5 && bytes[0] === 0 && bytes[3] === 127 && bytes[4] === 255,
                    await dt.files[1].text() === "note",
                  );

                  // getAsString on a file item does not invoke callback
                  let fileStringCalled = false;
                  itemA.getAsString(() => { fileStringCalled = true; });
                  await Promise.resolve();
                  checks.push(!fileStringCalled);

                  // Iteration returns live items
                  const iterated = [...items];
                  checks.push(iterated.length === 3 && iterated[0] === plain && iterated[1] === itemA && iterated[2] === itemB);

                  // clearData removes only string items, preserving files
                  dt.clearData();
                  checks.push(
                    items.length === 2,
                    dt.types.join(",") === "Files",
                    dt.files.length === 2,
                    plain.kind === "",
                    plain.type === "",
                    plain.getAsFile() === null,
                    items[0] === itemA,
                  );

                  // Duplicate check after clearData succeeds again
                  const html = items.add("<p>ok</p>", "text/html");
                  checks.push(html.type === "text/html", dt.types.join(",") === "text/html,Files");

                  // remove(index) shifts remaining items and detaches the removed one
                  items.remove(99);
                  checks.push(items.length === 3);
                  items.remove(0);
                  checks.push(
                    items.length === 2,
                    itemA.kind === "",
                    itemA.type === "",
                    itemA.getAsFile() === null,
                    items[0] === itemB,
                    items[1] === html,
                    dt.files.length === 1,
                    dt.files[0].name === "note.txt",
                  );

                  // clear() removes both strings and files
                  items.clear();
                  checks.push(
                    items.length === 0,
                    dt.types.length === 0,
                    dt.files.length === 0,
                    itemB.kind === "",
                    html.kind === "",
                  );

                  document.title = checks.every(Boolean)
                    ? "ok"
                    : "fail:" + checks.map((c, i) => c ? "" : i).filter(Boolean).join(",");
                })();
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)

        // DataTransferItem / DataTransferItemList are Window-only.
        let worker = DedicatedWorkerRuntime()
        let workerResult = await worker.run(
            """
            typeof DataTransfer === "undefined" &&
              typeof DataTransferItem === "undefined" &&
              typeof DataTransferItemList === "undefined"
            """
        )
        #expect(workerResult == .value("true"))
    }

    @Test func dropEffectAndEffectAllowedValidateValues() async throws {
        let page = Page(
            html: """
                <script>
                  const dt = new DataTransfer();
                  const results = [dt.dropEffect, dt.effectAllowed];
                  dt.dropEffect = "copy";
                  dt.dropEffect = "invalid";
                  results.push(dt.dropEffect);
                  dt.dropEffect = "move";
                  results.push(dt.dropEffect);
                  dt.dropEffect = "link";
                  results.push(dt.dropEffect);
                  dt.dropEffect = "none";
                  results.push(dt.dropEffect);

                  dt.effectAllowed = "copyMove";
                  dt.effectAllowed = "bogus";
                  results.push(dt.effectAllowed);
                  dt.effectAllowed = "all";
                  results.push(dt.effectAllowed);
                  dt.effectAllowed = "uninitialized";
                  results.push(dt.effectAllowed);
                  document.title = results.join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "none|uninitialized|copy|move|link|none|copyMove|all|uninitialized")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func richPastePreservesStringAndFileEntriesReadOnlyThenProtects() async throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let entries: [DataTransfer.Entry] = [
            .string(type: "text/plain", value: "plain body"),
            .string(type: "text/html", value: "<b>rich</b>"),
            .file(DataTransfer.FileItem(name: "clip.png", type: "image/png", data: pngBytes)),
        ]

        let page = Page(
            html: """
                <input><script>
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }
                  const input = document.querySelector("input");
                  let heldData = null;
                  let heldItem = null;
                  let heldFile = null;
                  let duringChecks = [];
                  let asyncText = "";

                  input.onpaste = e => {
                    const dt = e.clipboardData;
                    heldData = dt;
                    heldItem = dt.items[0];
                    heldFile = dt.items[2].getAsFile();
                    dt.items[0].getAsString(s => {
                      asyncText = s;
                    });
                    duringChecks = [
                      dt.types.join(",") === "text/plain,text/html,Files",
                      dt.getData("text/plain") === "plain body",
                      dt.getData("text/html") === "<b>rich</b>",
                      dt.items.length === 3,
                      dt.items[0].kind === "string" && dt.items[0].type === "text/plain",
                      dt.items[1].kind === "string" && dt.items[1].type === "text/html",
                      dt.items[2].kind === "file" && dt.items[2].type === "image/png",
                      dt.files.length === 1 && dt.files[0].name === "clip.png" && dt.files[0].size === 10,
                      heldFile instanceof File && heldFile.type === "image/png" && heldFile.size === 10,
                      dt.items.add("x", "text/custom") === null,
                      dt.items.add(new File(["x"], "x.txt")) === null,
                      errorName(() => dt.items.remove(0)) === "InvalidStateError",
                    ];
                    dt.items.clear();
                    dt.setData("text/plain", "mutated");
                    duringChecks.push(dt.items.length === 3 && dt.getData("text/plain") === "plain body");
                  };

                  input.onchange = async () => {
                    const afterChecks = [
                      heldData.types.length === 0,
                      heldData.files.length === 0,
                      heldData.items.length === 0,
                      heldData.getData("text/plain") === "",
                      heldItem.kind === "",
                      heldItem.type === "",
                      heldItem.getAsFile() === null,
                      heldData.items.add("y", "text/plain") === null,
                      errorName(() => heldData.items.remove(0)) === "InvalidStateError",
                      asyncText === "plain body",
                    ];
                    let lateCalled = false;
                    heldItem.getAsString(() => { lateCalled = true; });
                    await Promise.resolve();
                    const fileBytes = new Uint8Array(await heldFile.arrayBuffer());
                    afterChecks.push(
                      !lateCalled,
                      fileBytes.length === 10 && fileBytes[0] === 0x89 && fileBytes[9] === 0x02,
                    );
                    const all = duringChecks.concat(afterChecks);
                    document.title = all.every(Boolean)
                      ? "ok"
                      : "fail:" + all.map((c, i) => c ? "" : i).filter(Boolean).join(",");
                  };
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let input = try #require(page.document.descendants.first { $0.tag == "input" })
        let result = try input.dispatchClipboardTransfer(.pasteRich(entries))
        #expect(result.allowed && result.entries.isEmpty)
        try input.dispatchEvent(DOMEvent(type: "change"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func canceledCopyReturnsStringAndFileEntries() async throws {
        let page = Page(
            html: """
                <input><script>
                  const input = document.querySelector("input");
                  input.oncopy = e => {
                    e.clipboardData.items.add("copied", "text/plain");
                    e.clipboardData.items.add(new File([new Uint8Array([9, 8, 7])], "copy.bin", { type: "application/octet-stream" }));
                    e.preventDefault();
                  };
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let input = try #require(page.document.descendants.first { $0.tag == "input" })
        let result = try input.dispatchClipboardTransfer(.copy)
        #expect(!result.allowed)
        #expect(
            result.entries == [
                .string(type: "text/plain", value: "copied"),
                .file(
                    DataTransfer.FileItem(
                        name: "copy.bin",
                        type: "application/octet-stream",
                        data: Data([9, 8, 7])
                    )
                ),
            ]
        )
        #expect(page.diagnostics.isEmpty)
    }
}
