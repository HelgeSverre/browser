import CoreGraphics
import Foundation
import Testing

@testable import CSS
@testable import DOM
@testable import Graphics
@testable import HTML
@testable import Layout

@Suite("Motion Path <coord-box> and shape()")
struct MotionPathCoordBoxAndShapeTests {
    private func targetTransform(
        html: String,
        css: String,
        viewport: CGSize = CGSize(width: 300, height: 300)
    ) throws -> Transform3D {
        let document = HTMLParser.parse(html)
        let result = LayoutEngine.render(document, css: css, viewport: viewport)
        let group = result.displayList.commands.compactMap { command -> Transform3D? in
            if case .group(_, let effects, _) = command, !effects.transform.isIdentity {
                return effects.transform
            }
            return nil
        }.first
        return try #require(group)
    }

    private func mapped(_ transform: Transform3D, _ point: CGPoint) -> CGPoint {
        transform.project(point) ?? .zero
    }

    private func approx(_ a: CGPoint, _ b: CGPoint, tol: Double = 0.5) -> Bool {
        abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol
    }

    @Test(
        "offset-path parses and serializes standalone <coord-box>, shape(), and <basic-shape> || <coord-box>"
    )
    func parsingAndSerialization() {
        for coordBox in [
            "border-box", "padding-box", "content-box", "margin-box",
            "fill-box", "stroke-box", "view-box",
        ] {
            #expect(StyleSheet.supports("offset-path: \(coordBox)"), "\(coordBox)")
            #expect(CSSParser.normalizedValue(coordBox, for: "offset-path") == coordBox, "\(coordBox)")
        }

        for (input, expected) in [
            ("content-box circle(40px)", "circle(40px) content-box"),
            ("circle(40px) border-box", "circle(40px)"),
            ("border-box circle(40px)", "circle(40px)"),
            ("padding-box inset(10px)", "inset(10px) padding-box"),
            (
                "shape(from 0px 0px, line to 100px 0px, vline by 50px, close)",
                "shape(from 0px 0px, line to 100px 0px, vline by 50px, close)"
            ),
            (
                "content-box shape(from 0 0, hline to 50%, vline to 50%)",
                "shape(from 0px 0px, hline to 50%, vline to 50%) content-box"
            ),
            (
                "shape(from 10px 20px, arc to 90px 20px of 40px cw) margin-box",
                "shape(from 10px 20px, arc to 90px 20px of 40px cw) margin-box"
            ),
            (
                #"path("M 0 0 L 100 0") content-box"#,
                #"path("M 0 0 L 100 0") content-box"#
            ),
        ] {
            #expect(StyleSheet.supports("offset-path: \(input)"), "\(input)")
            #expect(CSSParser.normalizedValue(input, for: "offset-path") == expected, "\(input)")
        }

        for invalid in [
            "half-border-box",
            "circle(40px) half-border-box",
            "half-border-box circle(40px)",
            "shape(from 0px 0px, line to 10px 0px) half-border-box",
            "border-box padding-box",
            "ray(90deg) content-box",
            "content-box ray(90deg)",
            "none border-box",
            "shape()",
            "shape(from 0px 0px)",
        ] {
            #expect(!StyleSheet.supports("offset-path: \(invalid)"), "\(invalid)")
        }
    }

    @Test("offset shorthand expands standalone <coord-box>, shape(), and <basic-shape> || <coord-box>")
    func offsetShorthandExpansion() {
        let sheet = StyleSheet(
            """
            .a { offset: padding-box 25% reverse / 10px 20px; }
            .b { offset: 10% 20% shape(from 0px 0px, line to 100px 0px) content-box 50% auto 30deg; }
            .c { offset: margin-box circle(40px) 40% 90deg; }
            .d { offset: half-border-box 50%; }
            .e { offset: circle(40px) half-border-box 50%; }
            .f { offset: ray(90deg) content-box 50%; }
            """,
            viewportWidth: 300
        )

        let a = sheet.style(for: Node(tag: "div", attributes: ["class": "a"]))
        #expect(a["offset-path"] == "padding-box")
        #expect(a["offset-distance"] == "25%")
        #expect(a["offset-rotate"] == "reverse")
        #expect(a["offset-anchor"] == "10px 20px")
        #expect(a["offset-position"] == "normal")

        let b = sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))
        #expect(b["offset-position"] == "10% 20%")
        #expect(b["offset-path"] == "shape(from 0px 0px, line to 100px 0px) content-box")
        #expect(b["offset-distance"] == "50%")
        #expect(b["offset-rotate"] == "auto 30deg")

        let c = sheet.style(for: Node(tag: "div", attributes: ["class": "c"]))
        #expect(c["offset-path"] == "circle(40px) margin-box")
        #expect(c["offset-distance"] == "40%")
        #expect(c["offset-rotate"] == "90deg")

        for cls in ["d", "e", "f"] {
            let invalid = sheet.style(for: Node(tag: "div", attributes: ["class": cls]))
            #expect(invalid["offset-path"] == nil, "\(cls)")
        }
    }

    @Test("shape() evaluates move, line, hline, vline, curve, smooth, arc, close, and open clamping")
    func shapeCommandsEvaluation() throws {
        func transformFor(_ offsetCSS: String) throws -> Transform3D {
            try targetTransform(
                html: "<div class='target'></div>",
                css: """
                    body { margin: 0; }
                    .target { width: 20px; height: 20px; background: red; \(offsetCSS) }
                    """,
                viewport: CGSize(width: 200, height: 200)
            )
        }

        // Open path with hline, vline, line by, and move: clamps >100% and <0%.
        let openClamped = try transformFor(
            "offset-path: shape(from 10px 20px, hline to 110px, vline by 60px); offset-distance: 150%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(openClamped, CGPoint(x: 10, y: 10)), CGPoint(x: 110, y: 80)))

        let openMid = try transformFor(
            "offset-path: shape(from 0px 0px, hline by 100px, vline to 100px); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(openMid, CGPoint(x: 10, y: 10)), CGPoint(x: 100, y: 0)))

        // Closed shape() wraps modulo total perimeter: 100x100 square (400px), 125% -> (100, 0).
        let closedWrap = try transformFor(
            "offset-path: shape(from 0px 0px, line to 100px 0px, line by 0px 100px, hline to 0px, close); offset-distance: 125%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(closedWrap, CGPoint(x: 10, y: 10)), CGPoint(x: 100, y: 0)))

        // Move command starts a new subpath: line to (50, 0), move to (50, 50), line to (100, 50).
        let withMove = try transformFor(
            "offset-path: shape(from 0px 0px, line to 50px 0px, move to 50px 50px, line to 100px 50px); offset-distance: 100%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(withMove, CGPoint(x: 10, y: 10)), CGPoint(x: 100, y: 50)))

        // Quadratic curve + smooth reflection: symmetric S-wave through (100, 50) ending at (200, 50).
        let quadSmoothMid = try transformFor(
            "offset-path: shape(from 0px 50px, curve to 100px 50px with 50px 0px, smooth to 200px 50px); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(quadSmoothMid, CGPoint(x: 10, y: 10)), CGPoint(x: 100, y: 50), tol: 1.0))

        // Cubic curve + smooth cubic: ends at (160, 40).
        let cubicEnd = try transformFor(
            "offset-path: shape(from 0px 40px, curve to 80px 40px with 20px 0px / 60px 0px, smooth to 160px 40px with 140px 80px); offset-distance: 100%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(cubicEnd, CGPoint(x: 10, y: 10)), CGPoint(x: 160, y: 40)))

        // Semicircle arc from (0, 50) to (100, 50) of radius 50px cw passes through top apex (50, 0) at 50%.
        let arcMid = try transformFor(
            "offset-path: shape(from 0px 50px, arc to 100px 50px of 50px cw); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(arcMid, CGPoint(x: 10, y: 10)), CGPoint(x: 50, y: 0), tol: 1.0))
    }

    @Test("standalone <coord-box> traces containing-block boxes and honors border-radius")
    func standaloneCoordBoxPerimeter() throws {
        // Container: content 200x100, padding 20, border 10, margin 15, border-radius 16.
        // Page geometry:
        //   margin-box:  (0, 0, 290, 190)   corner radius = 16 + 15 = 31
        //   border-box:  (15, 15, 260, 160) corner radius = 16
        //   padding-box: (25, 25, 240, 140) corner radius = 16 - 10 = 6
        //   content-box: (45, 45, 200, 100) corner radius = max(0, 16 - 30) = 0
        // Target (20x20) starts at (45, 45) with center at (55, 55).
        let containerCSS = """
            body { margin: 0; }
            .cb {
                width: 200px; height: 100px;
                padding: 20px; border: 10px solid black; margin: 15px;
                border-radius: 16px;
            }
            """
        let html = "<div class='cb'><div class='target'></div></div>"
        let center = CGPoint(x: 55, y: 55)

        let borderStart = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: border-box; offset-distance: 0%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(borderStart, center), CGPoint(x: 31, y: 15)))

        let paddingStart = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: padding-box; offset-distance: 0%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(paddingStart, center), CGPoint(x: 31, y: 25)))

        let contentStart = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: content-box; offset-distance: 0%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(contentStart, center), CGPoint(x: 45, y: 45)))

        // Content box (200x100, perimeter 600): 50% distance is bottom-right corner (245, 145).
        let contentHalf = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: content-box; offset-distance: 50%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(contentHalf, center), CGPoint(x: 245, y: 145)))

        let marginStart = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: margin-box; offset-distance: 0%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(marginStart, center), CGPoint(x: 31, y: 0)))
    }

    @Test("<basic-shape> <coord-box> resolves shape percentages against the selected reference box")
    func basicShapeWithCoordBoxSizing() throws {
        let containerCSS = """
            body { margin: 0; }
            .cb {
                width: 200px; height: 100px;
                padding: 20px; border: 10px solid black; margin: 15px;
            }
            """
        let html = "<div class='cb'><div class='target'></div></div>"
        let center = CGPoint(x: 55, y: 55)

        // shape(from 0% 0%, line to 100% 0%) spans the width of the chosen reference box.
        let contentEnd = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: shape(from 0% 0%, line to 100% 0%) content-box; offset-distance: 100%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(contentEnd, center), CGPoint(x: 245, y: 45)))

        let borderEnd = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: shape(from 0% 0%, line to 100% 0%) border-box; offset-distance: 100%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(borderEnd, center), CGPoint(x: 275, y: 15)))

        let paddingEnd = try targetTransform(
            html: html,
            css: containerCSS
                + ".target { width: 20px; height: 20px; offset-path: shape(from 0% 0%, line to 100% 0%) padding-box; offset-distance: 100%; offset-rotate: 0deg; }"
        )
        #expect(approx(mapped(paddingEnd, center), CGPoint(x: 265, y: 25)))
    }

    @Test(
        "CSSInterpolation interpolates compatible shape() and <basic-shape> <coord-box> and falls back discretely on mismatch"
    )
    func interpolationAndDiscreteFallback() {
        // Matching <coord-box> interpolates continuously and preserves the box keyword.
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "circle(20px) content-box",
                to: "circle(60px) content-box",
                progress: 0.5
            ) == "circle(40px) content-box"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "shape(from 0px 0px, hline to 100px) padding-box",
                to: "shape(from 20px 10px, hline to 200px) padding-box",
                progress: 0.5
            ) == "shape(from 10px 5px, hline to 150px) padding-box"
        )
        // Default border-box matches explicit border-box.
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "circle(20px) border-box",
                to: "circle(60px)",
                progress: 0.5
            ) == "circle(40px)"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "offset-path",
                "content-box circle(40px)",
                "circle(40px) content-box"
            )
        )
        #expect(
            !CSSInterpolation.valuesEqual(
                property: "offset-path",
                "circle(40px) content-box",
                "circle(40px) padding-box"
            )
        )

        // Different <coord-box> falls back to discrete 50% flip.
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "circle(20px) content-box",
                to: "circle(60px) padding-box"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "circle(20px) content-box",
                to: "circle(60px) padding-box",
                progress: 0.4
            ) == "circle(20px) content-box"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "circle(20px) content-box",
                to: "circle(60px) padding-box",
                progress: 0.6
            ) == "circle(60px) padding-box"
        )

        // Standalone <coord-box> and half-border-box do not smoothly interpolate.
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "border-box",
                to: "content-box"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "circle(20px) half-border-box",
                to: "circle(60px) half-border-box"
            )
        )
    }
}
