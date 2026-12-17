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

    @Test func boundedEvaluationLeavesTheRealmUsable() async throws {
        let page = Page(html: "<p>ready</p>", url: origin)
        try await page.prepare(session: session)
        let console = page.console
        _ = try await page.evaluateConsole("while (true) {}", in: console, session: session)
        #expect(console.snapshot.last?.level == .error)
        let update = try await page.evaluateConsole(
            "queueMicrotask(() => document.title = 'done'); const a = Array(100).fill(1); a[0] = a; a",
            in: console,
            session: session
        )
        #expect(update?.title == "done")
        let array = try #require(console.snapshot.last?.preview)
        #expect(array.kind == .array && array.text == "Array(100)")
        #expect(array.properties.count <= 5)
        var handle = array.handle
        for _ in 0..<8 {
            let current = try #require(handle)
            let children = try #require(page.expandConsole(current))
            #expect(children.count <= 64)
            handle = children.first?.value.handle
        }
        #expect(handle == nil)
        _ = try await page.evaluateConsole("Object('ab')", in: console, session: session)
        let boxed = try #require(console.snapshot.last?.preview)
        #expect(boxed.properties.map(\.value.text) == ["a", "b", "2"])
        _ = try await page.evaluateConsole("new Int32Array([-3])", in: console, session: session)
        let typed = try #require(console.snapshot.last?.preview)
        #expect(typed.text == "Int32Array" && typed.properties.first?.value.text == "-3")
    }
}
