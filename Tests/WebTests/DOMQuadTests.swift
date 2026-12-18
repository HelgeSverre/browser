import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Geometry quadrilaterals")
struct DOMQuadTests {
    @Test func signedCornersRemainLiveWhileBoundsAreSnapshots() async throws {
        let page = Page(
            html: """
                <script>
                  const quad = DOMQuad.fromRect({x: 4, y: -2, width: -7, height: 5});
                  const {p1, p2, p3, p4} = quad.toJSON();
                  const Rect = DOMRect;
                  window.DOMRect = null;
                  const bounds = quad.getBounds();
                  p2.y = -6;
                  Object.defineProperty(p3, "x", {get() { throw 1; }});
                  const moved = quad.getBounds();
                  document.title = [p2 === quad.p2, p1.x, p2.x, p3.y, p4.x, bounds instanceof Rect,
                    bounds.x, bounds.y, bounds.width, bounds.height, moved.y, moved.height].join();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,4,-3,3,4,true,-3,-2,7,5,-6,9")
    }

    @Test func workerCopiesPointDictionariesInOrderAndChecksReceivers() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const order = [];
            const input = {get x() { order.push("x"); return 2; }, get w() { order.push("w"); }};
            const quad = DOMQuad.fromQuad({get p2() { order.push("2"); return input; },
              get p1() { order.push("1"); return input; }, p3: null});
            quad.p2.x = NaN;
            const bounds = quad.getBounds();
            function rejects(f) { try { f(); } catch (e) { return e instanceof TypeError; } }
            [order.join(""), quad.p1.x, quad.p3.w, quad.p4 instanceof DOMPoint,
              Number.isNaN(bounds.x), Number.isNaN(bounds.width), bounds.height,
              rejects(() => DOMQuad.fromQuad(4)), rejects(() => DOMQuad.fromQuad({p4:false})),
              rejects(() => DOMQuad.prototype.toJSON.call(quad.p1))].join()
            """
        )
        #expect(result == .value("1wx2wx,2,1,true,true,true,0,true,true,true"))
    }

    @Test func cloningPreservesSharedCornersInEitherTraversalOrder() async throws {
        let sender = JSContext()
        let worker = DedicatedWorkerRuntime()
        defer {
            sender.invalidate()
            worker.terminate()
        }
        DOMQuad.install(
            in: sender,
            pointPrototype: DOMPoint.install(in: sender, isWindow: true),
            rectanglePrototype: RectangleInterfaces.install(in: sender).mutable
        )
        let input = try sender.evaluate(
            """
            const q = new DOMQuad({x:-0, y:Infinity}, {z:NaN, w:0});
            const first = q.p1;
            Object.defineProperty(q, "p1", {get() { throw 1; }});
            Object.defineProperty(q.p2, "w", {get() { throw 2; }});
            [first, q, q.p2, q]
            """
        )
        let message = try sender.serializeStructuredClone(input)
        try sender.evaluate("first.z = 8")
        _ = await worker.run(
            """
            const Quad = DOMQuad, Point = DOMPoint;
            self.DOMQuad = self.DOMPoint = null;
            let result;
            onmessage = ({data}) => {
              const [a, copy, b, alias] = structuredClone(data);
              a.z = 4;
              result = [copy instanceof Quad, a instanceof Point, copy === alias, a === copy.p1, b === copy.p2,
                Object.is(a.x, -0), a.y === Infinity, Number.isNaN(b.z), b.w, copy.p1.z, data[0].z].join();
            };
            """
        )
        worker.post(message)
        #expect(await worker.run("result") == .value("true,true,true,true,true,true,true,true,0,4,0"))
    }
}
