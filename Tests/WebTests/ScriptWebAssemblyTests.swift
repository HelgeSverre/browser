import Foundation
import Networking
import Testing
import Web

@Suite("WebAssembly in a script realm")
struct ScriptWebAssemblyTests {
    @Test func exportedStructsRejectPrivateBrandsButOrdinaryFrozenObjectsAcceptThem() async throws {
        let page = Page(
            html: """
                <script>
                // Export an immutable global initialized with an empty struct.
                const bytes = new Uint8Array([0,97,115,109,1,0,0,0,1,3,1,95,0,
                    6,8,1,100,0,0,251,0,0,11,7,5,1,1,103,3,0]);
                const g = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports.g;
                class Base { constructor(o) { return o } }
                class Stamp extends Base { #field = 1 }
                const ordinary = Object.freeze({});
                let rejected = false;
                try {new Stamp(g.value)} catch (error) {rejected = error instanceof TypeError}
                document.title = String(rejected && new Stamp(ordinary) === ordinary &&
                    Object.getPrototypeOf(g.value) === null && g.value === g.value);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    @Test func compiledModulesCrossFramesButNotScriptProxies() async throws {
        let page = Page(
            html: """
                <iframe></iframe><script>
                const other = document.querySelector("iframe").contentWindow;
                const binary = new other.Uint8Array([0,97,115,109,1,0,0,0]);
                const module = new other.WebAssembly.Module(binary);
                let rejected = false;
                try { new WebAssembly.Instance(new Proxy(module, {})) }
                catch (error) { rejected = error instanceof TypeError }
                const local = new WebAssembly.Instance(module);
                WebAssembly.instantiate(module).then(instance => {
                  document.title = String(rejected && local instanceof WebAssembly.Instance &&
                    instance instanceof WebAssembly.Instance && WebAssembly.Module.exports(module).length === 0);
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    @Test func storageUsesItsDeclaredAddressType() async throws {
        let page = Page(
            html: """
                <script>
                const memory = new WebAssembly.Memory({address:"i64",initial:0n,maximum:1n});
                const table = new WebAssembly.Table({element:"externref",address:"i64",initial:1n,maximum:3n});
                table.set(0n,"a");
                const before = table.grow(1n,"b");
                let rejected = false;
                try {table.get(0)} catch(e){rejected = e instanceof TypeError}
                document.title = String(memory.grow(1n) === 0n && table.length === 2n && before === 1n && table.get(0n) === "a" && table.get(1n) === "b" && rejected);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    @Test func integerLanesCrossTheScriptBoundaryAsBigInts() async throws {
        // (i64) -> i64, splat and extract the second lane.
        let bytes: [UInt8] = [
            0, 97, 115, 109, 1, 0, 0, 0, 1, 6, 1, 96, 1, 126, 1, 126, 3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 0, 10,
            11, 1, 9, 0, 32, 0, 253, 18, 253, 29, 1, 11,
        ]
        let page = Page(
            html: """
                <script>
                const f = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(\(bytes)))).exports.f;
                let rejected = false;
                try {f(2)} catch(e){rejected = e instanceof TypeError}
                document.title = String(rejected && f(-9007199254740993n) === -9007199254740993n && f(18446744073709551615n) === -1n);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    // Import e.f: i32 -> i32 and export g(x) = f(x) + 1.
    static let callbackBytes: [UInt8] = [
        0, 97, 115, 109, 1, 0, 0, 0, 1, 6, 1, 96, 1, 127, 1, 127,
        2, 7, 1, 1, 101, 1, 102, 0, 0, 3, 2, 1, 0, 7, 5, 1, 1, 103, 0, 1,
        10, 11, 1, 9, 0, 32, 0, 16, 0, 65, 1, 106, 11,
    ]
    private var callbackModule: String { "new Uint8Array(\(Self.callbackBytes))" }

    @Test func streamingAdoptsSourcesAndRejectsWithOriginalValues() async throws {
        let page = Page(
            html: """
                <script>
                  const W = WebAssembly, token = {}, rejected = Promise.reject(token);
                  rejected.then = () => { throw 1; };
                  const same = error => error === token, type = error => error instanceof TypeError;
                  let read = false;
                  const source = { get then() { read = true; return () => {}; } };
                  Promise.all([
                    W.compileStreaming(rejected).catch(same),
                    W.instantiateStreaming({ then(resolve, reject) { reject(token); } }).catch(same),
                    W.compileStreaming(Object.create(Response.prototype)).catch(type),
                    W.compileStreaming().catch(type),
                    W.instantiateStreaming(source, null).catch(type),
                    read
                  ]).then(checks => document.title = String(checks.every(v => v === true)));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    @Test func streamingSourceConversionPreservesExecutionLimits() async {
        let worker = DedicatedWorkerRuntime(limits: .init(maximumSteps: 128))
        defer { worker.terminate() }
        let result = await worker.run(
            "WebAssembly.compileStreaming({get then() {while (true) {}}}).catch(() => {})"
        )
        guard case .failure(.budgetExceeded) = result else {
            Issue.record("Expected an interrupted worker task, got \(result)")
            return
        }
    }

    @Test func asyncInstantiationCopiesViewBytesBeforeReturningAndCallsImports() async throws {
        let page = Page(
            html: """
                <script>
                  const W = WebAssembly, bytes = \(callbackModule);
                  const input = new Uint8Array(bytes.length + 2);
                  input.set(bytes, 1);
                  const view = new DataView(input.buffer, 1, bytes.length);
                  const log = [W.validate(view), W.validate(input)];
                  W.instantiate(view, {e: {f: n => n * 2}}).then(result => {
                    log.push(result.module instanceof W.Module, result.instance.exports.g(4));
                    return W.instantiate(result.module, {e: {f: n => n - 3}});
                  }).then(second => {
                    log.push(second instanceof W.Instance, second.exports.g(10));
                    document.title = log.join(',');
                  });
                  input[1] = 0xff;
                  log.push(W.validate(view));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,false,false,true,9,true,8")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func workerExportCallsPreserveScriptThrowsAndDistinguishNativeErrors() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const W = WebAssembly, module = new W.Module(\(callbackModule));
            const token = {};
            const instance = new W.Instance(module, {e: {f() { throw token; }}});
            const trap = new W.Module(new Uint8Array([0,97,115,109,1,0,0,0, 1,4,1,96,0,0, 3,2,1,0,
                                                     7,5,1,1,102,0,0, 10,5,1,3,0,0,11]));
            function check(type, operation) {
              try { operation(); } catch (e) { return e instanceof Error && e instanceof type; }
              return false;
            }
            let preserved = false;
            try { instance.exports.g(1); } catch (e) { preserved = e === token; }
            preserved && check(W.CompileError, () => new W.Module(new Uint8Array(1))) &&
              check(W.LinkError, () => new W.Instance(module, {e: {f: 1}})) &&
              check(W.RuntimeError, () => new W.Instance(trap).exports.f()) &&
              Object.isFrozen(instance.exports) && Object.getPrototypeOf(instance.exports) === null
            """
        )
        #expect(result == .value("true"))
    }

    @Test func importedStateRetainsItsIdentityAndAliasesRemainLive() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const W = WebAssembly;
            const g = new W.Global({value: 'i32', mutable: true}, 4);
            const t = new W.Table({element: 'externref', initial: 1, maximum: 2});
            const m = new W.Memory({initial: 1});
            const module = new W.Module(new Uint8Array([
              0,97,115,109,1,0,0,0, 0,3,1,97,42,
              2,23,3, 1,101,1,103,3,127,1, 1,101,1,116,1,111,0,1, 1,101,1,109,2,0,1,
              7,13,3, 1,103,3,0, 1,116,1,0, 1,109,2,0
            ]));
            const exports = new W.Instance(module, {e: {g,t,m}}).exports;
            exports.g.value += 3;
            const old = exports.t.grow(1, g);
            exports.t.set(0, m);
            W.Module.imports(module).map(i => i.kind).join() === 'global,table,memory' &&
              W.Module.exports(module).map(i => i.name).join() === 'g,t,m' &&
              new Uint8Array(W.Module.customSections(module, 'a')[0])[0] === 42 &&
              exports.g === g && g.valueOf() === 7 && exports.t === t && t.length === 2 &&
              old === 1 && t.get(0) === m && t.get(1) === g && exports.m === m
            """
        )
        #expect(result == .value("true"))
    }

    @Test func memoryCanGrowButCannotBeTransferred() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const memory = new WebAssembly.Memory({initial: 1, maximum: 2});
            const original = memory.buffer, other = new ArrayBuffer(8);
            new Uint8Array(original)[2] = 99;
            let refused = false;
            try { structuredClone([original, other], { transfer: [other, original] }); }
            catch (e) { refused = e.name === 'DataCloneError'; }
            refused && !other.detached && original === memory.buffer && memory.grow(1) === 1 &&
              original.detached && memory.buffer.byteLength === 131072 && new Uint8Array(memory.buffer)[2] === 99
            """
        )
        #expect(result == .value("true"))
    }
}
