import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct URLTests {
    @Test func moduleResolvesRelativePathsAndKeepsOneLiveQuery() async throws {
        let page = Page(
            html: """
                <script type=module>
                  const u = new URL('../item?a=red blue~&a=2#end', import.meta.url);
                  const p = u.searchParams, initial = u.search;
                  p.append('key', 'a+b');
                  const link = u.href;
                  u.search = 'z=+&z=3';
                  const values = p.getAll('z').join(',');
                  u.href = 'https://other.test/?k=9';
                  if (p === u.searchParams) document.title = [initial, link, values, p.get('k')].join('|');
                </script>
                """,
            url: URL(string: "https://example.test/a/b/index.html")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "?a=red%20blue~&a=2|https://example.test/a/item?a=red+blue%7E&a=2&key=a%2Bb#end| ,3|9"
        )
    }

    @Test func workerURLComponentsAndInvalidInputs() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const u = new URL('https://Name:p@EXAMPLE.test:443');
            u.pathname = 'p/../a b';
            u.port = '8080';
            u.hash = 'part two';
            let errors = 0;
            for (const fail of [() => new URL('/relative'), () => { u.href = 'invalid' },
                                 () => URL.prototype.toString.call(Object.create(URL.prototype)),
                                 () => URLSearchParams.prototype.get.call(u, 'k')]) {
              try { fail(); } catch (e) { if (e instanceof TypeError) errors++; }
            }
            [u.origin, u.toJSON(), URL.canParse('https://a:99999'), URL.parse('/x') === null, errors].join('|')
            """
        )
        #expect(
            result
                == .value(
                    "https://example.test:8080|https://Name:p@example.test:8080/a%20b#part%20two|false|true|4"
                )
        )
    }

    @Test func queryIterationFollowsEditsAndPreservesDuplicateOrder() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const p = new URLSearchParams([['b','1'],['a','3'],['b','2']]);
            const it = p.entries();
            const first = it.next().value;
            p.sort();
            p.delete('b','1');
            p.append('c','%');
            const copy = new URLSearchParams(p);
            p.forEach((v,k) => { if (k === 'c') p.append('d', v); });
            [first, [...it], [...p.keys()], copy, new URLSearchParams({q:'a b'})].join('|')
            """
        )
        #expect(result == .value("b,1|b,2,c,%,d,%|a,b,c,d|a=3&b=2&c=%25|q=a+b"))
    }

    @Test func liveIterationChargesTheWorkerBudgetForNativeCallbacks() async {
        let worker = DedicatedWorkerRuntime(limits: .init(execution: .init(maximumSteps: 128)))
        let result = await worker.run("new URLSearchParams('a=b&'.repeat(256)).forEach(String)")
        guard case .failure(.budgetExceeded) = result else {
            Issue.record("Iteration continued past the execution budget")
            return
        }
    }

    @Test func detachedParametersOutliveTheirURLAndCyclesCanBeCollected() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)
        weak var tracked: AnyObject?
        context.setHostFunction("track") { args in
            if case .object(let object) = args.first { tracked = object }
            return .undefined
        }
        try context.evaluate(
            """
            const parse = URL.parse;
            const saved = parse('https://example.test/?a=%2Z%FF+ok').searchParams;
            (() => {
              const u = new URL('https://example.test/');
              u.searchParams.owner = u;
              track(u);
            })();
            globalThis.URL = null;
            """
        )
        context.collectCycles()
        #expect(tracked == nil)
        #expect(try context.evaluate("saved.get('a')").description == "%2Z� ok")
        #expect(try context.evaluate("parse('https://x.test').pathname").description == "/")
    }
}
