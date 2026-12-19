import Foundation
import Networking
import Testing
import Web

@Suite struct ConsolePromptTests {
    let session = BrowserSession()
    let origin = URL(string: "https://example.org/")!

    @Test func promptSharesTheDocumentAndRejectsStaleInput() async throws {
        let page = Page(html: "<p id=one>test</p>", url: origin)
        try await page.prepare(session: session)
        let console = page.console
        let methods = page.completeConsole("document.qu", in: console)
        #expect(methods.first { $0.name == "querySelector" }?.kind == .method)
        _ = try await page.evaluateConsole("1 + 1", in: console, session: session)
        #expect(console.snapshot.map(\.origin) == [.input, .result])
        #expect(console.snapshot.last?.preview?.kind == .number)
        #expect(console.snapshot.last?.text == "2")
        let update = try await page.evaluateConsole(
            "const el = document.querySelector('p'); document.title = el.id; el",
            in: console,
            session: session
        )
        #expect(update?.title == "one")
        let element = try #require(console.snapshot.last?.preview)
        #expect(element.kind == .element && element.text.contains("one"))
        let handle = try #require(element.handle)
        try await page.prepare(session: session)
        #expect(page.expandConsole(handle) == nil)
        #expect(
            try await page.evaluateConsole("document.title = 'bad'", in: console, session: session) == nil
        )
        _ = try await page.evaluateConsole("typeof el", in: page.console, session: session)
        #expect(page.console.snapshot.last?.text == "undefined")
        #expect(page.title == "one")
    }

    @Test func inspectionReadsOnlyStoredData() async throws {
        let page = Page(
            html: """
                <title>safe</title><script>
                  function trap() { document.title = 'read'; throw 0; }
                  const target = new Proxy({}, { ownKeys: trap, getPrototypeOf: trap, get: trap });
                  const value = { get bad() { trap(); }, target, nested: [1], toString: trap, [Symbol.toPrimitive]: trap };
                  Object.defineProperty(value, "valueOf", { get: trap });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        let console = page.console
        _ = try await page.evaluateConsole("value", in: console, session: session)
        let preview = try #require(console.snapshot.last?.preview)
        #expect(preview.properties.first { $0.name == "bad" }?.value.kind == .accessor)
        let handle = try #require(preview.handle)
        let properties = try #require(page.expandConsole(handle))
        #expect(properties.first { $0.name == "target" }?.value.kind == .proxy)
        let array = try #require(properties.first { $0.name == "nested" }?.value.handle)
        #expect(page.expandConsole(array)?.first?.value.text == "1")
        let names = page.completeConsole("value.", in: console)
        #expect(names.first { $0.name == "nested" }?.kind == .property)
        #expect(names.first { $0.name == "toString" }?.kind == .method)
        #expect(names.first { $0.name == "valueOf" }?.kind == .accessor)
        #expect(names.first { $0.name == "bad" }?.kind == .accessor)
        #expect(page.completeConsole("tra", in: console).first { $0.name == "trap" }?.kind == .function)
        #expect(page.completeConsole("value.bad.", in: console).isEmpty)
        #expect(page.completeConsole("value.target.", in: console).isEmpty)
        _ = try await page.evaluateConsole("throw value", in: console, session: session)
        #expect(console.snapshot.last?.preview?.kind == .object)
        _ = try await page.evaluateConsole("throw new TypeError('oops')", in: console, session: session)
        let entry = try #require(console.snapshot.last)
        #expect(entry.level == .error && entry.origin == .result)
        #expect(entry.preview?.kind == .error && entry.text.contains("TypeError"))
        #expect(page.title == "safe")
        _ = try await page.evaluateConsole(
            "let e = new URIError('invalid'); Object.defineProperty(e, 'name', { get: trap }); throw e",
            in: console,
            session: session
        )
        #expect(console.snapshot.last?.text == "URIError: invalid")
        #expect(page.title == "safe")
    }

    @Test func promptExpandsCyclicObjectsOneLevelAtATime() async throws {
        let page = Page(html: "<p>ready</p>", url: origin)
        try await page.prepare(session: session)
        let console = page.console
        let whitespace = String(repeating: " ", count: 65_536)
        let update = try await page.evaluateConsole(
            whitespace
                + "queueMicrotask(() => document.title = 'done'); const a = Array(100).fill(1); a[0] = a; a",
            in: console,
            session: session
        )
        #expect(update?.title == "done")
        let array = try #require(console.snapshot.last?.preview)
        #expect(array.kind == .array && array.text == "Array(100)")
        var handle = try #require(array.handle)
        for _ in 0..<10 {
            let children = try #require(page.expandConsole(handle))
            #expect(children.contains { $0.name == "99" && $0.value.text == "1" })
            handle = try #require(children.first?.value.handle)
        }
        _ = try await page.evaluateConsole("Object('ab')", in: console, session: session)
        let boxed = try #require(console.snapshot.last?.preview)
        #expect(boxed.properties.map(\.value.text) == ["a", "b", "2"])
        _ = try await page.evaluateConsole("new Int32Array([-3])", in: console, session: session)
        let typed = try #require(console.snapshot.last?.preview)
        #expect(typed.text == "Int32Array" && typed.properties.first?.value.text == "-3")
    }

    @Test func standardTimingCountingGroupingAndInspectionMethodsWork() async throws {
        let page = Page(
            html: """
                <script>
                  console.time("step");
                  console.timeLog("step", "mid");
                  console.timeEnd("step");
                  console.timeEnd("step");
                  console.count("hits");
                  console.count("hits");
                  console.countReset("hits");
                  console.count("hits");
                  console.group("section");
                  console.groupCollapsed("nested");
                  console.groupEnd();
                  console.dir({ a: 1 });
                  console.dirxml(document.body);
                  console.table([1, 2]);
                  console.timeStamp("frame", 0, 1, "track", "group");
                  console.profile("p");
                  console.profileEnd("p");
                  document.title = "ok";
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
        let texts = page.console.snapshot.map(\.text)
        #expect(texts.contains { $0.hasPrefix("step:") && $0.contains("mid") })
        #expect(texts.contains("Timer 'step' does not exist"))
        #expect(texts.contains("hits: 1"))
        #expect(texts.contains("hits: 2"))
        #expect(texts.contains("section"))
    }
}
