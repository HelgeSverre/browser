import CoreGraphics
import Graphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("CSS 2D and 3D transforms")
struct TransformRenderingTests {
    private func render(_ html: String, css: String, size: CGSize, metal: Bool = false) throws -> CGImage {
        let document = HTMLParser.parse(html)
        let list = LayoutEngine.render(document, css: css, viewport: size).displayList
        if metal {
            return try MetalRenderer().render(list)
        }
        return try SoftwareRenderer.render(list)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let bytes = rgbaBytes(image)
        let offset = (y * image.width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    @Test(
        "2D scale, skew, matrix, composed transform lists and individual properties paint accurately",
        arguments: [false, true]
    )
    func twoDimensionalTransformLists(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // A 20x20 red square at (0, 0) scaled by (2, 1) about (0, 0) covers x in [0, 40), y in [0, 20).
        let scaled = try render(
            "<div class='a'></div>",
            css: """
                body { margin: 0; background: white; }
                .a { width: 20px; height: 20px; background: rgb(255, 0, 0); transform-origin: 0 0; transform: scale(2, 1); }
                """,
            size: CGSize(width: 60, height: 40),
            metal: metal
        )
        #expect(pixel(scaled, x: 35, y: 10) == [255, 0, 0, 255])
        #expect(pixel(scaled, x: 45, y: 10) == [255, 255, 255, 255])
        #expect(pixel(scaled, x: 10, y: 25) == [255, 255, 255, 255])

        // Composed list: translate(10px, 5px) rotate(90deg) scale(2) about (0, 0).
        // A 10x5 green box [0,10]x[0,5] -> scale(2): [0,20]x[0,10] -> rotate(90deg): [-10,0]x[0,20]
        // -> translate(10, 5): [0,10]x[5,25].
        let composed = try render(
            "<div class='b'></div>",
            css: """
                body { margin: 0; background: white; }
                .b { width: 10px; height: 5px; background: rgb(0, 128, 0); transform-origin: 0 0;
                     transform: translate(10px, 5px) rotate(90deg) scale(2); }
                """,
            size: CGSize(width: 40, height: 40),
            metal: metal
        )
        #expect(pixel(composed, x: 5, y: 15) == [0, 128, 0, 255])
        #expect(pixel(composed, x: 15, y: 15) == [255, 255, 255, 255])
        #expect(pixel(composed, x: 5, y: 2) == [255, 255, 255, 255])

        // matrix(1, 0, 1, 1, 0, 0) (skewX(45deg)) shifts (0, 18) to (18, 18), and scale: 2 1 doubles width.
        let matrixAndIndividual = try render(
            "<div class='skew'></div><div class='ind'></div>",
            css: """
                body { margin: 0; background: white; }
                .skew { position: absolute; left: 0; top: 0; width: 10px; height: 20px; background: rgb(0, 0, 255);
                        transform-origin: 0 0; transform: matrix(1, 0, 1, 1, 0, 0); }
                .ind { position: absolute; left: 40px; top: 0; width: 10px; height: 10px; background: rgb(255, 0, 0);
                       transform-origin: 0 0; scale: 2 1; }
                """,
            size: CGSize(width: 70, height: 30),
            metal: metal
        )
        #expect(pixel(matrixAndIndividual, x: 22, y: 18) == [0, 0, 255, 255])
        #expect(pixel(matrixAndIndividual, x: 2, y: 18) == [255, 255, 255, 255])
        #expect(pixel(matrixAndIndividual, x: 55, y: 5) == [255, 0, 0, 255])
        #expect(pixel(matrixAndIndividual, x: 65, y: 5) == [255, 255, 255, 255])
    }

    @Test("Edge-on rotateY(90deg) and hidden backface paint nothing", arguments: [false, true])
    func edgeOnAndBackfaceCulling(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let edgeOn = try render(
            "<div class='edge'></div>",
            css: """
                body { margin: 0; background: white; }
                .edge { width: 40px; height: 40px; background: rgb(255, 0, 0); transform: rotateY(90deg); }
                """,
            size: CGSize(width: 60, height: 60),
            metal: metal
        )
        #expect(pixel(edgeOn, x: 20, y: 20) == [255, 255, 255, 255])

        let backface = try render(
            "<div class='back'></div>",
            css: """
                body { margin: 0; background: white; }
                .back { width: 40px; height: 40px; background: rgb(255, 0, 0);
                        backface-visibility: hidden; transform: rotateY(180deg); }
                """,
            size: CGSize(width: 60, height: 60),
            metal: metal
        )
        #expect(pixel(backface, x: 20, y: 20) == [255, 255, 255, 255])
    }

    @Test("Perspective with rotateX projects a square into the expected trapezoid", arguments: [false, true])
    func perspectiveRotateXProjectsTrapezoid(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // 100x100 stage with perspective: 200px, perspective-origin: 50% 50% (50, 50).
        // 60x60 red square centered at (20..80, 20..80) rotated +60deg around its center (50, 50).
        // Top edge (dy = -30): z' = -25.98, w = 1.1299 -> x in [23.45, 76.55], y = 36.72.
        // Bottom edge (dy = +30): z' = +25.98, w = 0.8701 -> x in [15.52, 84.48], y = 67.24.
        let image = try render(
            "<div class='stage'><div class='card'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .stage { width: 100px; height: 100px; perspective: 200px; perspective-origin: 50% 50%; position: relative; }
                .card { position: absolute; left: 20px; top: 20px; width: 60px; height: 60px;
                        background: rgb(255, 0, 0); transform: rotateX(60deg); }
                """,
            size: CGSize(width: 100, height: 100),
            metal: metal
        )
        #expect(pixel(image, x: 50, y: 50) == [255, 0, 0, 255])
        #expect(pixel(image, x: 21, y: 38) == [255, 255, 255, 255])
        #expect(pixel(image, x: 28, y: 38) == [255, 0, 0, 255])
        #expect(pixel(image, x: 18, y: 65) == [255, 0, 0, 255])
        #expect(pixel(image, x: 12, y: 65) == [255, 255, 255, 255])
    }

    @Test(
        "preserve-3d depth-sorts children by z regardless of DOM order and grouping properties flatten",
        arguments: [false, true]
    )
    func preserve3DDepthSortingAndFlattening(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let sorted = try render(
            "<div class='stage'><div class='scene'><div class='front'></div><div class='back'></div></div></div>",
            css: """
                body { margin: 0; background: white; }
                .stage { perspective: 400px; }
                .scene { position: relative; width: 80px; height: 80px; transform-style: preserve-3d; transform: rotateY(15deg); }
                .front { position: absolute; inset: 10px; background: rgb(255, 0, 0); transform: translateZ(30px); }
                .back { position: absolute; inset: 10px; background: rgb(0, 0, 255); transform: translateZ(-30px); }
                """,
            size: CGSize(width: 80, height: 80),
            metal: metal
        )
        #expect(pixel(sorted, x: 40, y: 40) == [255, 0, 0, 255])

        let flattened = try render(
            "<div class='stage'><div class='scene'><div class='front'></div><div class='back'></div></div></div>",
            css: """
                body { margin: 0; background: white; }
                .stage { perspective: 400px; }
                .scene { position: relative; width: 80px; height: 80px; transform-style: preserve-3d;
                         overflow: hidden; transform: rotateY(15deg); }
                .front { position: absolute; inset: 10px; background: rgb(255, 0, 0); transform: translateZ(30px); }
                .back { position: absolute; inset: 10px; background: rgb(0, 0, 255); transform: translateZ(-30px); }
                """,
            size: CGSize(width: 80, height: 80),
            metal: metal
        )
        #expect(pixel(flattened, x: 40, y: 40) == [0, 0, 255, 255])
    }

    @Test(
        "Scaled borders and text rasterize at destination resolution with sharp edges",
        arguments: [false, true]
    )
    func scaledBordersStayCrisp(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // A 20x20 white box with a 2px black border scaled 4x about (0, 0) yields
        // an 80x80 box whose border occupies x in [0, 8) and [72, 80) with white inside [8, 72).
        let image = try render(
            "<div class='box'>H</div>",
            css: """
                body { margin: 0; background: white; }
                .box {
                  box-sizing: border-box;
                  width: 20px;
                  height: 20px;
                  border: 2px solid rgb(0, 0, 0);
                  background: rgb(255, 255, 255);
                  color: rgb(0, 0, 0);
                  font: 10px/12px Menlo;
                  transform-origin: 0 0;
                  transform: scale(4);
                }
                """,
            size: CGSize(width: 100, height: 100),
            metal: metal
        )
        // Sharp step right at the 8px inner border edge (no bilinear smear across x=7/8).
        #expect(pixel(image, x: 7, y: 40) == [0, 0, 0, 255])
        #expect(pixel(image, x: 8, y: 40) == [255, 255, 255, 255])
        #expect(pixel(image, x: 72, y: 40) == [0, 0, 0, 255])
        #expect(pixel(image, x: 80, y: 40) == [255, 255, 255, 255])
        // Bottom edge also sharp at y=72.
        #expect(pixel(image, x: 40, y: 71) == [255, 255, 255, 255])
        #expect(pixel(image, x: 40, y: 72) == [0, 0, 0, 255])
        #expect(pixel(image, x: 40, y: 80) == [255, 255, 255, 255])
    }

    @Test(
        "Projective 3D transform with magnification samples higher-resolution raster cleanly",
        arguments: [false, true]
    )
    func projectivePerspectiveUsesPeakJacobianScale(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // perspective: 200px, translateZ(80px) gives w = 1 - 80/200 = 0.6 (~1.67x magnification),
        // and rotateX(20deg) makes the homography genuinely projective.
        let image = try render(
            "<div class='stage'><div class='card'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .stage {
                  width: 120px;
                  height: 120px;
                  perspective: 200px;
                  perspective-origin: 50% 50%;
                  position: relative;
                }
                .card {
                  box-sizing: border-box;
                  position: absolute;
                  left: 35px;
                  top: 35px;
                  width: 50px;
                  height: 50px;
                  border: 3px solid rgb(0, 0, 0);
                  background: rgb(255, 0, 0);
                  transform: translateZ(80px) rotateX(20deg);
                }
                """,
            size: CGSize(width: 120, height: 120),
            metal: metal
        )
        // Center stays solid red; magnified top border stays solid black; outside stays white.
        #expect(pixel(image, x: 60, y: 60) == [255, 0, 0, 255])
        #expect(pixel(image, x: 60, y: 5) == [255, 255, 255, 255])
        let topColumn = (0..<60).map { pixel(image, x: 60, y: $0) }
        #expect(topColumn.contains([0, 0, 0, 255]))
    }

    @Test(
        "Extreme scale clamps cleanly to RenderLimits.maximumDimension without dropping the layer",
        arguments: [false, true]
    )
    func extremeScaleClampsWithoutDroppingLayer(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let image = try render(
            "<div class='huge'></div>",
            css: """
                body { margin: 0; background: white; }
                .huge {
                  width: 40px;
                  height: 40px;
                  background: rgb(255, 0, 0);
                  transform-origin: 0 0;
                  transform: scale(500);
                }
                """,
            size: CGSize(width: 60, height: 60),
            metal: metal
        )
        #expect(pixel(image, x: 10, y: 10) == [255, 0, 0, 255])
        #expect(pixel(image, x: 50, y: 50) == [255, 0, 0, 255])
    }
}
