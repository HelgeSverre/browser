import Foundation
import Networking
import Testing
import Web

@Suite("Geometry points")
struct DOMPointTests {
    @Test func windowPointAliasesAndCopiesKeepIndependentCoordinates() async throws {
        let page = Page(
            html: """
                <script>
                  const Point = DOMPoint;
                  const original = new Point("2", -0, undefined, 0);
                  const fixed = DOMPointReadOnly.fromPoint(original);
                  Object.defineProperty(original, "x", {get() { throw 1; }});
                  window.DOMPoint = null;
                  const [point, alias, copy] = structuredClone([original, original, fixed]);
                  point.z = "4";
                  copy.z = 9;
                  const data = point.toJSON();
                  document.title = [SVGPoint === Point, point === alias, point instanceof Point,
                    copy instanceof DOMPointReadOnly, copy instanceof Point, Object.is(data.y, -0),
                    data.x, data.z, data.w, original.z, copy.z, new SVGPoint().w].join();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,false,true,2,4,0,0,0,1")
    }

    @Test func workerPointDictionariesAndReceiverChecks() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const log = [];
            const point = DOMPoint.fromPoint({
              get x() { log.push("x"); return 5; },
              get w() { log.push("w"); }
            });
            function fails(f) { try { f() } catch (e) { return e instanceof TypeError } }
            const set = Object.getOwnPropertyDescriptor(DOMPoint.prototype, "z").set;
            [typeof SVGPoint, log.join(""), point.x, point.w, new DOMPointReadOnly().w,
              point instanceof DOMPointReadOnly, fails(() => DOMPoint.fromPoint(false)),
              fails(() => set.call(new DOMPointReadOnly(), 0)),
              fails(() => DOMPoint.prototype.toJSON.call(new DOMRect()))].join()
            """
        )
        #expect(result == .value("undefined,wx,5,1,1,true,true,true,true"))
    }

    @Test func matrixDictionariesValidateAliasesAndUseHomogeneousCoordinates() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const p = new DOMPointReadOnly(1, 2, 3, 2);
            const result = p.matrixTransform({a: 2, m12: 1, m31: 3, e: 5, m43: -2, m34: 2});
            const direction = new DOMPoint(4, 3, 2, 0).matrixTransform({f: 9});
            function rejects(init) { try { p.matrixTransform(init) } catch (e) { return e instanceof TypeError } }
            [result instanceof DOMPoint, result.x, result.y, result.z, result.w, direction.y,
              p.matrixTransform().z, rejects({a: 2, m11: 3}), rejects({is2D: true, m44: 2}),
              Number.isNaN(p.matrixTransform({a: NaN, m11: NaN}).x)].join()
            """
        )
        #expect(result == .value("true,21,3,-1,8,3,3,true,true,true"))
    }
}
