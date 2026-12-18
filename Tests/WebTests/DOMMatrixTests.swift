import Foundation
import Networking
import Testing
import Web

@Suite("Geometry matrices")
struct DOMMatrixTests {
    @Test func workerFactoriesReadIntrinsicViewsAndPreserveDimensionality() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const view = new Float32Array([9, 2, 0, 0, 3, 4, 5, 9]).subarray(1, 7);
            view[Symbol.iterator] = () => { throw 1; };
            const matrix = DOMMatrixReadOnly.fromFloat32Array(view);
            view[0] = 6;
            matrix.a = 5;
            const full = DOMMatrix.fromFloat64Array(matrix.toFloat64Array());
            function fails(f) { try { f(); } catch (e) { return e instanceof TypeError; } }
            [matrix.a, matrix.m22, matrix.is2D, full.is2D, full.m42, full instanceof DOMMatrixReadOnly,
             typeof SVGMatrix, typeof WebKitCSSMatrix, typeof full.setMatrixValue,
             fails(() => new DOMMatrix("none")), fails(() => new DOMMatrix([1, 2])),
             fails(() => DOMMatrix.fromFloat64Array(view)), fails(() => DOMMatrix.fromMatrix({e: 2, m41: 3}))].join()
            """
        )
        #expect(result == .value("2,3,true,false,5,true,undefined,undefined,undefined,true,true,true,true"))
    }

    @Test func cloningAndMultiplicationUseIndependentColumnMajorMatrices() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const source = new DOMMatrix([2, 0, 0, 3, 1, 2]);
            source.m13 = -0;
            const fixed = DOMMatrixReadOnly.fromMatrix(source);
            const [m, alias, copy] = structuredClone([source, source, fixed]);
            const signed = Object.is(source.m13, -0) && Object.is(m.m13, 0);
            const same = m.preMultiplySelf({e: 4}).translateSelf(1, 2, 3);
            const p = m.transformPoint({x: 2, y: 3, w: 2});
            const inverse = m.inverse().transformPoint(p);
            m.m43 = 0;
            const singular = new DOMMatrix().scale(0).invertSelf();
            [m === alias, same === m, copy instanceof DOMMatrix, copy.e, source.e, alias.e,
             m.is2D, p.x, p.y, p.z, p.w, Math.round(inverse.x), Math.round(inverse.y),
             !singular.is2D && [...singular.toFloat32Array()].every(Number.isNaN), signed].join()
            """
        )
        #expect(result == .value("true,true,false,1,1,7,false,18,25,6,2,2,3,true,true"))
    }

    @Test func windowParsesAbsoluteTransformsAndRejectsContextDependentLengths() async throws {
        let page = Page(
            html: """
                <script>
                  const m = new WebKitCSSMatrix("scale(2) translate(1in, calc(3 * 2px))");
                  let error;
                  try { m.setMatrixValue("translateX(5%)"); } catch (e) { error = e.name; }
                  const text = String(m);
                  m.setMatrixValue("rotateX(90deg)");
                  const p = new DOMPoint(0, 1).matrixTransform(m);
                  document.title = [SVGMatrix === DOMMatrix, error, text, m.is2D, Math.round(p.z)].join("|");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|SyntaxError|matrix(2, 0, 0, 2, 192, 12)|false|1")
    }
}
