import CoreGraphics
import Foundation
import Layout
import Networking
import Testing
import Web

@Suite("SVG interfaces")
struct SVGInterfaceTests {
    /// Runs a script against a laid out page. Every failed check adds its name to the title.
    private func failures(_ html: String, _ script: String) async throws -> String {
        let page = Page(html: html, url: try #require(URL(string: "https://example.com/")))
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.layout(viewport: CGSize(width: 400, height: 300))
        _ = try await page.evaluateConsole(
            """
            {
              const failures = [];
              const find = selector => document.querySelector(selector);
              const make = name => document.createElementNS("http://www.w3.org/2000/svg", name);
              const check = (name, value) => { if (!value) failures.push(name); };
              const near = (name, actual, expected, limit = 0.01) => {
                const a = [actual].flat(), b = [expected].flat();
                if (a.length !== b.length || !a.every((value, i) => Math.abs(value - b[i]) < limit))
                  failures.push(name + ": " + a);
              };
              const same = (name, actual, expected) => {
                if (String(actual) !== String(expected)) failures.push(name + ": " + actual);
              };
              const throws = (name, error, action) => {
                try { action(); failures.push(name + " did not throw"); }
                catch (thrown) { if (thrown.name !== error) failures.push(name + ": " + thrown.name); }
              };
              const xy = point => [point.x, point.y];
              try { \(script) } catch (error) { failures.push("stopped: " + error); }
              document.title = failures.join("; ") || "passed";
            }
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func pathLengthsAndPointsMatchTheirCalculation() async throws {
        let result = try await failures(
            "",
            """
            const shape = (name, attributes) => {
              const element = make(name);
              for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, value);
              return element;
            };
            const line = shape("line", { x1: 0, y1: 0, x2: 30, y2: 40 });
            near("line", line.getTotalLength(), 50);
            near("line point", xy(line.getPointAtLength(25)), [15, 20]);
            near("clamped", [...xy(line.getPointAtLength(-5)), ...xy(line.getPointAtLength(99))], [0, 0, 30, 40]);
            check("point type", line.getPointAtLength(0) instanceof DOMPoint);

            const circle = shape("circle", { cx: 50, cy: 50, r: 10 });
            near("circle", circle.getTotalLength(), 20 * Math.PI);
            near("quarter", xy(circle.getPointAtLength(5 * Math.PI)), [50, 60]);
            near("arc", shape("path", { d: "M10 0A10 10 0 0 1 0 10" }).getTotalLength(), 5 * Math.PI);

            // The parabola y = 100(x / 100)^2 has a closed form for its length.
            const parabola = shape("path", { d: "M0 0Q50 0 100 100" });
            near("parabola", parabola.getTotalLength(), 25 * (2 * Math.sqrt(5) + Math.asinh(2)));
            const x = 40, part = 25 * (0.8 * Math.sqrt(1.64) + Math.asinh(0.8));
            near("parabola point", xy(parabola.getPointAtLength(part)), [x, 16]);

            const jump = shape("path", { d: "M0 0H10M100 0V10z" });
            near("subpaths", jump.getTotalLength(), 30);
            near("second subpath", xy(jump.getPointAtLength(15)), [100, 5]);
            near("rect", shape("rect", { width: 10, height: 20 }).getTotalLength(), 60);
            const rounded = shape("rect", { x: 5, y: 5, width: 40, height: 20, rx: 5 });
            near("rounded", rounded.getTotalLength(), 80 + 10 * Math.PI);
            near("rounded start", xy(rounded.getPointAtLength(0)), [10, 5]);
            near("polygon", shape("polygon", { points: "0,0 3,0 3,4" }).getTotalLength(), 12);

            const cusp = shape("path", { d: "M0 0C100 100 0 100 100 0" });
            near("cusp", xy(cusp.getPointAtLength(cusp.getTotalLength() / 2)), [50, 75]);
            shape("path", { d: "M0 0C1e300 1e300 -1e300 1e300 1 1" }).getTotalLength();

            const empty = make("path");
            same("empty", empty.getTotalLength(), 0);
            throws("empty point", "InvalidStateError", () => empty.getPointAtLength(0));
            throws("missing distance", "TypeError", () => line.getPointAtLength());
            """
        )
        #expect(result == "passed")
    }

    @Test func pointsHitTheFillAndStrokeOfAShape() async throws {
        let result = try await failures(
            """
            <svg width="100" height="100">
              <path id="ring" d="M0 0H30V30H0z M10 10H20V20H10z" fill-rule="evenodd"/>
              <path id="solid" d="M0 0H30V30H0z M10 10H20V20H10z"/>
              <line x1="10" y1="50" x2="50" y2="50" stroke-width="6"/>
              <line id="cap" x1="10" y1="50" x2="50" y2="50" stroke-width="6" stroke-linecap="square"/>
              <circle cx="50%" cy="50%" r="10%"/>
              <path id="dashed" d="M10 80H50" stroke-width="6" stroke-dasharray="5" stroke-dashoffset="-5"/>
              <rect id="styled" style="x: 60px; y: 70px; width: 10px; height: 10px" width="1" height="1"/>
            </svg>
            """,
            """
            same("dashes", [12, 17, 22].map(x => find("#dashed").isPointInStroke({ x, y: 80 })), "false,true,false");
            const styled = find("#styled");
            same("styled", [styled.isPointInFill({ x: 65, y: 75 }), styled.getTotalLength()], "true,40");
            const ring = find("#ring"), solid = find("#solid"), line = find("line"), circle = find("circle");
            const point = find("svg").createSVGPoint();
            point.x = 5; point.y = 5;
            same("fill", [ring.isPointInFill(point), ring.isPointInFill({ x: 15, y: 15 }),
              solid.isPointInFill({ x: 15, y: 15 }), solid.isPointInFill({ x: 40, y: 0 })],
              "true,false,true,false");
            same("stroke", [line.isPointInStroke({ x: 30, y: 52 }), line.isPointInStroke({ x: 30, y: 54 }),
              line.isPointInStroke({ x: 8, y: 50 }), find("#cap").isPointInStroke({ x: 8, y: 50 })],
              "true,false,false,true");
            same("percentages", [circle.isPointInFill({ x: 58, y: 50 }), circle.isPointInFill({ x: 62, y: 50 }),
              circle.isPointInFill({ x: NaN, y: 50 })], "true,false,false");
            """
        )
        #expect(result == "passed")
    }

    @Test func matricesMapToTheViewportAndTheScreen() async throws {
        let result = try await failures(
            """
            <body style="margin: 0"><div style="height: 20px"></div>
            <svg style="display: block; margin-left: 10px" width="100" height="100" viewBox="0 0 50 50">
              <g transform="translate(5 6)"><rect width="1" height="1" transform="scale(3)"/></g>
              <svg x="10" y="20" width="20" height="20" viewBox="0 0 10 10"><circle r="1"/></svg>
              <ellipse transform="skewX(45)"/><path display="none" d="M0 0"/>
            </svg></body>
            """,
            """
            const list = ({ a, b, c, d, e, f }) => [a, b, c, d, e, f];
            const rect = find("rect"), circle = find("circle"), root = find("svg");
            check("matrix type", rect.getCTM() instanceof DOMMatrix);
            near("viewport", list(rect.getCTM()), [6, 0, 0, 6, 10, 12]);
            near("screen", list(rect.getScreenCTM()), [6, 0, 0, 6, 20, 32]);
            near("nested", list(circle.getCTM()), [2, 0, 0, 2, 10, 20]);
            near("nested screen", list(circle.getScreenCTM()), [4, 0, 0, 4, 30, 60]);
            near("skew", list(find("ellipse").getCTM()), [2, 0, 2, 2, 0, 0]);
            near("root", list(root.getScreenCTM()), [2, 0, 0, 2, 10, 20]);
            same("hidden", [find("path").getCTM(), make("rect").getScreenCTM()], ",");
            const point = root.createSVGPoint();
            point.x = 30; point.y = 40;
            near("client point", xy(point.matrixTransform(root.getScreenCTM().inverse())), [10, 10]);
            same("ancestors", [rect.ownerSVGElement === root, circle.viewportElement === circle.parentNode,
              circle.parentNode.ownerSVGElement === root, root.ownerSVGElement], "true,true,true,");
            """
        )
        #expect(result == "passed")
    }

    @Test func textMeasurementsFollowCharacterPositions() async throws {
        let result = try await failures(
            """
            <svg width="300" height="200">
              <text id="plain" x="10" y="20" font-size="10">a <tspan>bc</tspan></text>
              <text y="20" font-size="10"><tspan id="raised" baseline-shift="4">a</tspan>
                <tspan id="lowered" baseline-shift="-50%">a</tspan></text>
              <text id="spaced" x="10" y="20" font-size="10" letter-spacing="5">a bc</text>
              <text id="placed" x="10 50" y="20" dy="0 4" rotate="0 90" font-size="10">abc</text>
              <text id="middle" x="100" y="20" text-anchor="middle" font-size="10">abc</text>
              <text id="fitted" x="10" y="20" textLength="100" font-size="10">abc</text>
              <text id="scaled" x="10" y="20" textLength="90" lengthAdjust="spacingAndGlyphs"
                font-size="10">aaa</text>
              <path id="down" d="M50 10V110"/>
              <text id="along" font-size="10"><textPath href="#down" startOffset="50%">ab</textPath></text>
            </svg>
            """,
            """
            const plain = find("#plain"), tspan = find("tspan"), length = plain.getComputedTextLength();
            same("counts", [plain.getNumberOfChars(), tspan.getNumberOfChars()], "4,2");
            near("start", xy(plain.getStartPositionOfChar(0)), [10, 20]);
            check("length", length > 0);
            near("end", xy(plain.getEndPositionOfChar(3)), [10 + length, 20]);
            near("adjacent", xy(plain.getEndPositionOfChar(0)), xy(plain.getStartPositionOfChar(1)));
            near("parts", plain.getSubStringLength(0, 2) + tspan.getComputedTextLength(), length);
            near("rest", plain.getSubStringLength(2, 99), tspan.getComputedTextLength());
            near("child index", xy(tspan.getStartPositionOfChar(0)), xy(plain.getStartPositionOfChar(2)));
            const extent = plain.getExtentOfChar(0);
            near("extent", [extent.x, extent.width], [10, plain.getSubStringLength(0, 1)]);
            const [raised, lowered] = [find("#raised"), find("#lowered")].map(node => node.getStartPositionOfChar(0).y);
            near("baseline shift", [raised, lowered], [16, 25]);
            check("extent spans the baseline", extent.y < 20 && extent.y + extent.height > 20);
            same("hit", [plain.getCharNumAtPosition({ x: 10 + length - 1, y: 18 }),
              tspan.getCharNumAtPosition({ x: 10 + length - 1, y: 18 }),
              plain.getCharNumAtPosition({ x: 0, y: 18 })], "3,1,-1");
            throws("index", "IndexSizeError", () => plain.getStartPositionOfChar(4));
            throws("range", "IndexSizeError", () => tspan.getSubStringLength(2, 1));
            near("letter spacing", find("#spaced").getComputedTextLength(), length + 20);

            const placed = find("#placed");
            near("moved", xy(placed.getStartPositionOfChar(1)), [50, 24]);
            same("rotation", [0, 1, 2].map(i => placed.getRotationOfChar(i)), "0,90,90");
            near("rotated end", xy(placed.getEndPositionOfChar(1)), [50, 24 + placed.getSubStringLength(1, 1)]);
            const middle = find("#middle");
            near("anchor", middle.getStartPositionOfChar(0).x, 100 - middle.getComputedTextLength() / 2);
            const fitted = find("#fitted");
            near("fitted", fitted.getEndPositionOfChar(2).x - fitted.getStartPositionOfChar(0).x, 100);
            near("scaled", find("#scaled").getSubStringLength(1, 1), 30);

            const along = find("#along"), first = along.getSubStringLength(0, 1);
            near("path start", xy(along.getStartPositionOfChar(0)), [50, 60]);
            near("path end", xy(along.getEndPositionOfChar(0)), [50, 60 + first]);
            near("path angle", along.getRotationOfChar(0), 90);

            const detached = make("text");
            detached.textContent = " a  b ";
            same("detached", [detached.getNumberOfChars(), detached.getComputedTextLength()], "3,0");
            throws("detached position", "InvalidStateError", () => detached.getStartPositionOfChar(0));
            plain.selectSubString(1, 2);
            same("selection", getSelection().toString(), " b");
            """
        )
        #expect(result == "passed")
    }

    @Test func paintPropertiesParseAndSerialize() async throws {
        let result = try await failures(
            """
            <svg><rect id="a" stroke-width="2" stroke-dasharray="1 2,3" stroke-dashoffset="-4"
              paint-order="stroke" fill="url(#g) red" stroke="url(#g)" vector-effect="non-scaling-stroke"/>
              <circle r="calc(2px + 4px)" stroke-width="-1"/></svg>
            """,
            """
            const style = getComputedStyle(find("#a"));
            same("dashes", style.strokeDasharray, "1px, 2px, 3px");
            same("lengths", [style.strokeDashoffset, style.strokeWidth], "-4px,2px");
            same("order", [style.paintOrder, style.vectorEffect], "stroke,non-scaling-stroke");
            same("fill", style.fill, 'url("#g") rgb(255, 0, 0)');
            const circle = getComputedStyle(find("circle"));
            same("circle", [circle.r, circle.strokeWidth, circle.strokeDasharray, circle.paintOrder], "6px,1px,none,normal");
            const supports = list => list.map(text => CSS.supports(text));
            same("valid", supports(["r: 5", "stroke-width: 2", "stroke-dasharray: 1 2%", "rx: auto",
              "fill: url(#a) none", "paint-order: markers"]), Array(6).fill(true));
            same("invalid", supports(["stroke-width: -1", "stroke-dasharray: 1,,2", "r: -5px", "fill: none none",
              "paint-order: stroke stroke", "vector-effect: other"]), Array(6).fill(false));
            """
        )
        #expect(result == "passed")
    }

    @Test func referencesToTheURLOfTheDocumentFindItsElements() async throws {
        let result = try await failures(
            """
            <svg><rect id="r" width="30" height="10"/><use href="#r"/><use href="/#r"/>
              <use href="https://example.com/#r"/><use href="/other#r"/><use href="/"/></svg>
            """,
            """
            const widths = [...document.querySelectorAll("use")].map(use => use.getBBox().width);
            same("widths", widths, "30,30,30,0,0");
            """
        )
        #expect(result == "passed")
    }

    @Test func elementsUseTheirInterfaces() async throws {
        let result = try await failures(
            "",
            """
            const groups = {
              SVGGraphicsElement: { svg: "SVG", g: "G", defs: "Defs", switch: "Switch", symbol: "Symbol",
                use: "Use", a: "A", image: "Image", foreignObject: "ForeignObject" },
              SVGGeometryElement: { path: "Path", rect: "Rect", circle: "Circle", ellipse: "Ellipse",
                line: "Line", polyline: "Polyline", polygon: "Polygon" },
              SVGTextContentElement: { textPath: "TextPath" },
              SVGTextPositioningElement: { text: "Text", tspan: "TSpan" },
              SVGGradientElement: { linearGradient: "LinearGradient", radialGradient: "RadialGradient" },
              SVGComponentTransferFunctionElement: { feFuncR: "FEFuncR", feFuncG: "FEFuncG",
                feFuncB: "FEFuncB", feFuncA: "FEFuncA" },
              SVGElement: { desc: "Desc", metadata: "Metadata", title: "Title", style: "Style",
                script: "Script", view: "View", stop: "Stop", pattern: "Pattern", marker: "Marker",
                clipPath: "ClipPath", mask: "Mask", filter: "Filter", feMergeNode: "FEMergeNode",
                feDistantLight: "FEDistantLight", fePointLight: "FEPointLight", feSpotLight: "FESpotLight" }
            };
            for (const name of ["Blend", "ColorMatrix", "ComponentTransfer", "Composite", "ConvolveMatrix",
                "DiffuseLighting", "DisplacementMap", "DropShadow", "Flood", "GaussianBlur", "Image", "Merge",
                "Morphology", "Offset", "SpecularLighting", "Tile", "Turbulence"])
              groups.SVGElement["fe" + name] = "FE" + name;
            for (const [parent, tags] of Object.entries(groups)) {
              for (const [tag, name] of Object.entries(tags)) {
                const type = window[`SVG${name}Element`], element = make(tag);
                check(tag, type && element.constructor === type && element instanceof SVGElement &&
                  Object.getPrototypeOf(type) === window[parent]);
              }
            }
            check("chain", make("text") instanceof SVGTextContentElement &&
              make("text") instanceof SVGGraphicsElement && make("path") instanceof SVGGraphicsElement);
            check("unknown", make("other").constructor === SVGElement);
            throws("constructor", "TypeError", () => new SVGRectElement());
            same("constants", [SVGLength.SVG_LENGTHTYPE_PC, SVGTransform.SVG_TRANSFORM_SKEWY,
              SVGUnitTypes.SVG_UNIT_TYPE_OBJECTBOUNDINGBOX, SVGTextPathElement.TEXTPATH_SPACINGTYPE_EXACT,
              make("marker").SVG_MARKER_ORIENT_ANGLE, SVGFEBlendElement.SVG_FEBLEND_MODE_COLOR_DODGE,
              SVGPreserveAspectRatio.SVG_PRESERVEASPECTRATIO_XMAXYMAX], "10,6,2,2,2,7,10");
            """
        )
        #expect(result == "passed")
    }

    @Test func reflectedAttributesUseInitialValuesAndWriteBack() async throws {
        let result = try await failures(
            """
            <svg width="200" height="100" viewBox="0 0 50 40" font-size="20"><rect width="50%" height="2em"/></svg>
            """,
            """
            const root = find("svg"), rect = find("rect");
            const width = rect.width.baseVal;
            same("percentage", [width.unitType, width.value, width.valueInSpecifiedUnits, width.valueAsString],
              "2,25,50,50%");
            near("em", rect.height.baseVal.value, 40);
            width.convertToSpecifiedUnits(SVGLength.SVG_LENGTHTYPE_NUMBER);
            same("converted", rect.getAttribute("width"), "25");
            width.newValueSpecifiedUnits(SVGLength.SVG_LENGTHTYPE_IN, 1.5);
            same("inches", [width.value, rect.getAttribute("width")], "144,1.5in");
            throws("unit", "NotSupportedError", () => width.convertToSpecifiedUnits(0));
            throws("length text", "SyntaxError", () => width.valueAsString = "wide");
            throws("animated length", "NoModificationAllowedError", () => rect.width.animVal.value = 1);
            const free = root.createSVGLength();
            free.valueAsString = "2em";
            throws("relative length", "NotSupportedError", () => free.value);
            same("initial lengths", [make("svg").width.baseVal.valueAsString,
              make("filter").x.baseVal.valueAsString, make("linearGradient").x2.baseVal.valueAsString,
              make("radialGradient").r.baseVal.valueAsString], "100%,-10%,100%,50%");

            const box = root.viewBox.baseVal;
            same("viewBox", [box.x, box.y, box.width, box.height, box === root.viewBox.baseVal], "0,0,50,40,true");
            box.width = 25;
            same("viewBox written", root.getAttribute("viewBox"), "0 0 25 40");
            root.setAttribute("viewBox", "1 2 3 4");
            same("viewBox read", [box.x, root.viewBox.animVal.height], "1,4");

            const ratio = make("image").preserveAspectRatio.baseVal;
            same("ratio", [ratio.align, ratio.meetOrSlice], "6,1");
            const symbol = make("symbol");
            symbol.preserveAspectRatio.baseVal.align = 1;
            same("ratio written", symbol.getAttribute("preserveAspectRatio"), "none meet");
            throws("ratio range", "NotSupportedError", () => ratio.align = 11);

            const blur = make("feGaussianBlur");
            blur.setAttribute("stdDeviation", "3");
            same("optional number", blur.stdDeviationY.baseVal, 3);
            blur.stdDeviationX.baseVal = 0.1;
            same("number pair", blur.getAttribute("stdDeviation"), "0.1 3");
            throws("finite", "TypeError", () => blur.stdDeviationX.baseVal = NaN);
            const kernel = make("feConvolveMatrix");
            kernel.preserveAlpha.baseVal = true;
            same("integers", [kernel.orderX.baseVal, kernel.divisor.baseVal, kernel.preserveAlpha.animVal,
              kernel.getAttribute("preserveAlpha")], "3,1,true,true");
            const pattern = make("pattern");
            kernel.setAttribute("order", "1e300 5");
            kernel.orderY.baseVal = 4;
            same("integer range", kernel.getAttribute("order"), "3 4");
            same("keyword", [pattern.patternUnits.baseVal, pattern.patternContentUnits.baseVal], "2,1");
            pattern.patternUnits.baseVal = 1;
            same("keyword written", pattern.getAttribute("patternUnits"), "userSpaceOnUse");
            const marker = make("marker"), angle = root.createSVGAngle();
            angle.newValueSpecifiedUnits(SVGAngle.SVG_ANGLETYPE_GRAD, 100);
            marker.setOrientToAngle(angle);
            same("orient", [marker.orientType.baseVal, marker.orientAngle.baseVal.value,
              marker.getAttribute("orient")], "2,90,100grad");
            marker.setOrientToAuto();
            same("automatic", [marker.orientType.baseVal, marker.orientAngle.baseVal.value], "1,0");
            const primitive = make("feBlend");
            primitive.in1.baseVal = "SourceGraphic";
            same("string", [primitive.getAttribute("in"), primitive.result.baseVal], "SourceGraphic,");
            same("anchor", [make("a").rel, make("a").relList.length, make("image").crossOrigin], ",0,");
            same("redraw", [root.suspendRedraw(5), root.forceRedraw()], "1,");
            """
        )
        #expect(result == "passed")
    }

    @Test func listsStayInStepWithTheirAttributes() async throws {
        let result = try await failures(
            """
            <svg><polygon points="0,0 10,0 10,10"/><g transform="translate(1 2) scale(3)"/>
            <text x="1 2em" rotate="4 5"/></svg>
            """,
            """
            const polygon = find("polygon"), points = polygon.points, root = find("svg");
            same("points", [points.numberOfItems, points.length, points[1].x, points === polygon.points,
              points[0] === points.getItem(0)], "3,3,10,true,true");
            const first = points[0];
            first.x = 7;
            same("item change", polygon.getAttribute("points"), "7 0 10 0 10 10");
            const added = root.createSVGPoint();
            added.x = 1.5;
            check("append", points.appendItem(added) === added);
            check("copy", points.appendItem(added) !== added);
            same("appended", [polygon.getAttribute("points"), [...points].length], "7 0 10 0 10 10 1.5 0 1.5 0,5");
            points.removeItem(0);
            first.x = 99;
            same("removed", polygon.getAttribute("points"), "10 0 10 10 1.5 0 1.5 0");
            polygon.setAttribute("points", "4 4");
            added.x = 50;
            same("replaced attribute", [points.length, points[0].x, polygon.getAttribute("points")], "1,4,4 4");
            throws("index", "IndexSizeError", () => points.getItem(1));
            throws("item type", "TypeError", () => points.appendItem({ x: 1, y: 2 }));
            throws("animated", "NoModificationAllowedError", () => polygon.animatedPoints.clear());
            throws("animated item", "NoModificationAllowedError", () => polygon.animatedPoints[0].x = 1);
            points.clear();
            same("cleared", polygon.getAttribute("points"), "");

            const group = find("g"), transforms = group.transform.baseVal, scale = transforms[1];
            same("transforms", [transforms.length, transforms[0].type, scale.type, scale.matrix.a], "2,2,3,3");
            scale.setRotate(90, 0, 0);
            same("rotation", [scale.angle, group.getAttribute("transform")], "90,translate(1 2) rotate(90)");
            transforms[0].matrix.e = 8;
            same("matrix write", [transforms[0].type, group.getAttribute("transform")],
              "1,matrix(1 0 0 1 8 2) rotate(90)");
            transforms[0].setTranslate(5, 6);
            same("matrix read", transforms[0].matrix.e, 5);
            scale.setScale(2, 4);
            const { a, d, e, f } = transforms.consolidate().matrix;
            same("consolidated", [a, d, e, f, group.getAttribute("transform")], "2,4,5,6,matrix(2 0 0 4 5 6)");
            transforms.initialize(root.createSVGTransformFromMatrix(new DOMMatrix([1, 0, 0, 1, 3, 4])));
            same("initialized", group.getAttribute("transform"), "matrix(1 0 0 1 3 4)");
            group.setAttribute("transform", "translate(oops");
            same("invalid", transforms.length, 0);

            const text = find("text"), x = text.x.baseVal, rotate = text.rotate.baseVal;
            same("lengths", [x.length, x[1].unitType, x[1].valueInSpecifiedUnits, rotate[1].value], "2,3,2,5");
            x[0] = root.createSVGLength();
            rotate[0].value = 8;
            same("written", [text.getAttribute("x"), text.getAttribute("rotate")], "0 2em,8 5");
            throws("list type", "TypeError", () => x.appendItem(root.createSVGNumber()));
            group.systemLanguage.appendItem("en");
            group.systemLanguage.insertItemBefore("no", 0);
            same("strings", [group.getAttribute("systemLanguage"), group.systemLanguage[1]], "no,en,en");
            """
        )
        #expect(result == "passed")
    }

    @Test func clientRectsAndPointerHitTestingWorkForInlineSVGElements() async throws {
        let result = try await failures(
            """
            <style>
              body { margin: 0; }
              #cssMoved { transform: translate(15px, 5px); }
            </style>
            <svg id="s" width="100" height="100" viewBox="0 0 50 50" style="margin-left: 20px; margin-top: 10px;">
              <defs>
                <rect id="defRect" x="0" y="0" width="10" height="10"/>
                <symbol id="sym" viewBox="0 0 10 10">
                  <rect width="10" height="10" fill="teal"/>
                </symbol>
              </defs>
              <rect id="plain" x="5" y="5" width="10" height="10" fill="red"/>
              <g id="grp" transform="translate(10, 0)">
                <circle id="circ" cx="20" cy="10" r="5" fill="blue"/>
              </g>
              <rect id="cssMoved" x="0" y="20" width="10" height="10" fill="green"/>
              <rect id="ghost" x="5" y="5" width="10" height="10" fill="purple" pointer-events="none"/>
              <rect id="hidden" x="0" y="0" width="10" height="10" style="display: none;"/>
              <use id="used" href="#defRect" x="30" y="30" fill="orange"/>
              <use id="usedSym" href="#sym" x="35" y="0" width="10" height="10"/>
            </svg>
            """,
            """
            const box = sel => {
              const r = find(sel).getBoundingClientRect();
              return [r.x, r.y, r.width, r.height];
            };
            // viewBox 0 0 50 50 in 100x100 scales by 2, offset by (20, 10).
            near("plain", box("#plain"), [30, 20, 20, 20]);
            same("plain clientRects length", find("#plain").getClientRects().length, 1);
            // circle at (20,10) r=5 inside translate(10,0) -> (25..35, 5..15) * 2 + (20,10) = (70, 20, 20, 20).
            near("circle", box("#circ"), [70, 20, 20, 20]);
            near("group", box("#grp"), [70, 20, 20, 20]);
            // cssMoved: (0,20,10,10) + translate(15,5) -> (15,25,10,10) * 2 + (20,10) = (50, 60, 20, 20).
            near("cssMoved", box("#cssMoved"), [50, 60, 20, 20]);
            // <use> referencing #defRect at (30,30) -> (30,30,10,10) * 2 + (20,10) = (80, 70, 20, 20).
            near("use", box("#used"), [80, 70, 20, 20]);
            // Unrendered <defs> child and display: none return empty rects.
            same("defRect count", find("#defRect").getClientRects().length, 0);
            near("defRect", box("#defRect"), [0, 0, 0, 0]);
            same("hidden count", find("#hidden").getClientRects().length, 0);
            near("hidden", box("#hidden"), [0, 0, 0, 0]);

            // Hit-testing skips #ghost (pointer-events: none) and hits #plain underneath.
            same("hit plain", document.elementFromPoint(40, 30)?.id, "plain");
            const stack = document.elementsFromPoint(40, 30).map(e => e.id);
            check("stack has plain", stack.includes("plain"));
            check("stack skips ghost", !stack.includes("ghost"));
            check("stack has svg", stack.includes("s"));
            same("hit circle", document.elementFromPoint(80, 30)?.id, "circ");
            same("hit cssMoved", document.elementFromPoint(60, 70)?.id, "cssMoved");
            same("hit use", document.elementFromPoint(90, 80)?.id, "used");
            same("hit symbol use", document.elementFromPoint(100, 20)?.id, "usedSym");
            """
        )
        #expect(result == "passed")
    }
}
