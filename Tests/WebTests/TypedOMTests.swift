import Foundation
import JavaScript
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct TypedOMTests {
    /// Evaluates each JavaScript expression in a page and returns the results as text. An exception
    /// gives its name.
    private func evaluate(
        _ expressions: [String],
        body: String = "",
        setup: String = ""
    ) async throws -> [String] {
        let page = Page(
            html: """
                \(body)<script>
                \(setup)
                const text = value => Array.isArray(value) ? value.map(text).join() : String(value);
                document.title = [\(expressions.map { "() => \($0)" }.joined(separator: ",\n"))]
                  .map(run => { try { return text(run()) } catch (error) { return error.name } }).join(" | ");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 100))
        )
        #expect(page.diagnostics.isEmpty)
        return page.title.components(separatedBy: " | ")
    }

    private func check(
        _ cases: [(String, String)],
        body: String = "",
        setup: String = "",
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let results = try await evaluate(cases.map(\.0), body: body, setup: setup)
        try #require(results.count == cases.count, sourceLocation: sourceLocation)
        for ((expression, expected), result) in zip(cases, results) {
            #expect(result == expected, "\(expression)", sourceLocation: sourceLocation)
        }
    }

    @Test func numbersConvertAndCombine() async throws {
        try await check([
            ("CSS.in(1).to('px')", "96px"),
            ("CSS.turn(0.5).to('deg')", "180deg"),
            ("CSS.px(1).to('s')", "TypeError"),
            ("CSS.px(1).to('lumps')", "SyntaxError"),
            ("CSS.percent(5).unit", "percent"),
            ("CSS.Hz(5).unit + CSS.Q(2)", "hz2q"),
            ("CSS.px(1).add(CSS.px(2), CSS.px(3))", "6px"),
            ("CSS.px(1).add(CSS.em(2)).sub(CSS.percent(3))", "calc(1px + 2em + -3%)"),
            ("CSS.px(1).add(CSS.s(1))", "TypeError"),
            ("CSS.px(6).div(4)", "1.5px"),
            ("CSS.px(6).div(0)", "RangeError"),
            ("CSS.px(6).mul(CSS.px(2))", "calc(6px * 2px)"),
            ("CSS.px(6).max(CSS.px(9))", "9px"),
            ("CSS.px(6).min(CSS.em(9))", "min(6px, 9em)"),
            ("CSS.px(6).equals(CSS.px(6), CSS.px(6)) + '' + CSS.cm(1).equals(CSS.mm(10))", "truefalse"),
            ("CSS.in(1).add(CSS.px(4)).add(CSS.em(2)).toSum('em', 'px')", "calc(2em + 100px)"),
            ("CSS.em(1).add(CSS.px(4)).toSum('px')", "TypeError"),
            ("JSON.stringify(CSS.px(6).mul(CSS.px(2)).type())", "{\"length\":2}"),
            (
                "JSON.stringify(CSS.px(1).add(CSS.percent(2)).type())",
                "{\"length\":1,\"percentHint\":\"length\"}"
            ),
        ])
    }

    @Test func calculationsKeepTheirStructure() async throws {
        try await check(
            [
                ("sum.constructor.name + sum.operator + sum.values.length", "CSSMathSumsum3"),
                ("sum.values[1].value", "2em"),
                (
                    "[...sum.values].map(value => value.constructor.name)",
                    "CSSUnitValue,CSSMathNegate,CSSMathProduct"
                ),
                ("sum.values === sum.values", "true"),
                ("sum", "calc(1px - 2em + (3 * 4%))"),
                ("CSSNumericValue.parse('calc(8px / 2)').to('px')", "4px"),
                ("CSSNumericValue.parse('calc(1px)').constructor.name", "CSSMathSum"),
                ("CSSNumericValue.parse('1px 2px')", "SyntaxError"),
                ("CSSNumericValue.parse('calc(1px +2px)')", "SyntaxError"),
                ("new CSSMathClamp(CSS.px(1), CSS.px(9), CSS.px(5)).to('px')", "5px"),
                ("new CSSMathClamp(1, 2, 3).upper", "3"),
                ("new CSSMathNegate(CSS.px(1)).value + new CSSMathInvert(4)", "1pxcalc(1 / 4)"),
                ("new CSSMathSum()", "SyntaxError"),
                ("new CSSMathSum(CSS.px(1), 2)", "TypeError"),
                ("new CSSUnitValue(1, 'lumps')", "TypeError"),
                ("new CSSUnitValue(NaN, 'px')", "TypeError"),
                ("Object.assign(CSS.px(1), { value: 3 })", "3px"),
            ],
            setup: "const sum = CSSNumericValue.parse('calc(1px - 2em + 3 * 4%)');"
        )
    }

    private static let nesting = """
        const nest = (count, value, next) => {
          for (let index = 0; index < count; index++) value = next(value);
          return value;
        };
        const reference = value => new CSSVariableReferenceValue('--a', value);
        """

    @Test func nestedValuesDoNotRecurse() async throws {
        try await check(
            [
                ("deep().to('px')", "1px"),
                ("deep().toString().length", "150007"),
                ("deep().equals(deep())", "true"),
                ("shared.to('px')", "1099511627776px"),
                ("JSON.stringify(shared.type())", "{\"length\":1}"),
                ("shared.equals(shared)", "true"),
                ("shared.toString()", "RangeError"),
                ("nest(40, CSS.px(1), value => new CSSMathProduct(value, value))", "TypeError"),
                (
                    """
                    nest(50000, new CSSUnparsedValue(['b']),
                      value => new CSSUnparsedValue([reference(value)])).toString().length
                    """, "450001"
                ),
                (
                    """
                    nest(40, new CSSUnparsedValue(['b']),
                      value => new CSSUnparsedValue([reference(value), reference(value)])).toString()
                    """, "RangeError"
                ),
            ],
            setup: Self.nesting + """
                const deep = () => nest(50000, CSS.px(1), value => new CSSMathNegate(value));
                const shared = nest(40, CSS.px(1), value => new CSSMathSum(value, value));
                """
        )
    }

    @Test func serializationCanBeInterrupted() async throws {
        final class Polls: Sendable { let count = Mutex(0) }
        let page = Page(html: "<script></script>", url: URL(string: "https://example.test/")!)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let context = try #require(page.scripts?.context)
        _ = try context.evaluate(
            Self.nesting + "const value = nest(16, CSS.px(1), value => new CSSMathSum(value, value));"
        )
        let polls = Polls()
        let result = context.withInterruptionCheck({
            polls.count.withLock {
                $0 += 1
                return $0 > 3
            }
        }) {
            Result { try context.evaluate("value.toString()") }
        }
        #expect(throws: JSError.self) { try result.get() }
    }

    @Test func propertyValuesHaveTheirInterface() async throws {
        func name(_ property: String, _ value: String) -> String {
            "(value => value.constructor.name + ' ' + value)(CSSStyleValue.parse('\(property)', '\(value)'))"
        }
        try await check([
            (name("width", "AUTO"), "CSSKeywordValue auto"),
            (name("width", "0"), "CSSUnitValue 0px"),
            (name("opacity", "0"), "CSSUnitValue 0"),
            (name("width", "calc(1px + 2%)"), "CSSMathSum calc(1px + 2%)"),
            (name("width", "min(1px, 2%)"), "CSSMathMin min(1px, 2%)"),
            (name("color", "red"), "CSSRGB rgb(100% 0% 0%)"),
            (name("object-position", "10px 20%"), "CSSPositionValue 10px 20%"),
            (name("border", "1px solid red"), "CSSStyleValue 1px solid red"),
            (name("background-image", "url(\"a.png\")"), "CSSImageValue url(\"a.png\")"),
            (name("transform", "scale(2)"), "CSSTransformValue scale(2)"),
            (name("width", "var(--a)"), "CSSUnparsedValue var(--a)"),
            (name("--a", "1px"), "CSSUnparsedValue 1px"),
            ("CSSStyleValue.parse('width', 'red')", "TypeError"),
            ("CSSStyleValue.parse('unknown', '1px')", "TypeError"),
            ("CSSStyleValue.parseAll('transition-duration', '1s, 2ms')", "1s,2ms"),
            ("new CSSKeywordValue('')", "TypeError"),
            ("new CSSStyleValue()", "TypeError"),
        ])
    }

    @Test func unparsedValuesListTheirVariables() async throws {
        try await check(
            [
                ("value.length", "3"),
                ("value[0]", "calc("),
                ("value[1].variable + value[1].fallback[1].variable", "--a--b"),
                ("value[1].fallback", "1px var(--b)"),
                ("value[2]", "+ 2px)"),
                ("value", "calc(var(--a, 1px var(--b)) + 2px)"),
                ("(value[3] = ' 7', value.length + value[3])", "4 7"),
                ("value[9] = ''", "RangeError"),
                ("[...value].length", "4"),
                ("new CSSVariableReferenceValue('a')", "TypeError"),
                (
                    "(value[0] = new CSSVariableReferenceValue('--c', value), value.toString())",
                    "TypeError"
                ),
            ],
            setup: "const value = CSSStyleValue.parse('width', 'calc(var(--a, 1px var(--b)) + 2px)');"
        )
    }

    @Test func transformsConvertToMatrices() async throws {
        try await check([
            ("new CSSTranslate(CSS.px(1), CSS.percent(2))", "translate(1px, 2%)"),
            ("new CSSTranslate(CSS.px(1), CSS.px(2), CSS.px(3))", "translate3d(1px, 2px, 3px)"),
            ("new CSSTranslate(CSS.px(1), CSS.percent(2)).toMatrix()", "TypeError"),
            ("new CSSTranslate(1, 2)", "TypeError"),
            ("new CSSRotate(CSS.deg(90)).angle", "90deg"),
            ("new CSSRotate(1, 0, 0, CSS.deg(90)).is2D", "false"),
            ("new CSSScale(2, 3).toMatrix()", "matrix(2, 0, 0, 3, 0, 0)"),
            ("new CSSSkew(CSS.deg(1), CSS.deg(0))", "skew(1deg)"),
            ("new CSSSkewX(CSS.deg(1))", "skewX(1deg)"),
            ("new CSSPerspective(CSS.px(4)).toMatrix().m34", "-0.25"),
            ("new CSSPerspective('none')", "perspective(none)"),
            ("new CSSMatrixComponent(new DOMMatrix([1, 2, 3, 4, 5, 6]))", "matrix(1, 2, 3, 4, 5, 6)"),
            (
                "new CSSTransformValue([new CSSTranslate(CSS.px(5), CSS.px(6)), new CSSScale(2, 2)]).toMatrix()",
                "matrix(2, 0, 0, 2, 5, 6)"
            ),
            ("CSSStyleValue.parse('transform', 'rotateX(1deg) translateX(2px)').is2D", "false"),
            ("CSSStyleValue.parse('transform', 'rotateX(1deg) translateX(2px)')[1].x", "2px"),
            ("new CSSTransformValue([])", "TypeError"),
        ])
    }

    @Test func inlineStyleMapFollowsTheAttribute() async throws {
        try await check(
            [
                ("map.get('width') + map.get('margin-left')", "10px2px"),
                ("(map.set('width', CSS.px(20)), p.style.width)", "20px"),
                ("(map.set('width', CSS.px(-1)), p.style.width)", "calc(-1px)"),
                ("map.set('width', CSS.s(1))", "TypeError"),
                ("map.set('width', '1px', '2px')", "TypeError"),
                ("map.set('unknown', '1px')", "TypeError"),
                ("(map.set('height', 'auto'), p.getAttribute('style').includes('height: auto'))", "true"),
                ("(p.style.height = '4px', map.get('height'))", "4px"),
                (
                    "(map.append('transition-duration', '1s', CSS.ms(2)), map.getAll('transition-duration'))",
                    "1s,2ms"
                ),
                ("map.append('height', '1px')", "TypeError"),
                ("(map.delete('margin-left'), map.has('margin-left') + '' + p.style.marginTop)", "false2px"),
                ("map.get('color')", "undefined"),
                ("map === p.attributeStyleMap", "true"),
                ("(map.clear(), map.size + p.style.length)", "0"),
                (
                    """
                    (map.set('width', { toString() { p.style.color = 'red'; return '7px' } }),
                      p.style.color + p.style.width)
                    """, "red7px"
                ),
                ("(p.style = '--b: 1; top: 1px; --a: 2; left: 2px', [...map.keys()])", "left,top,--a,--b"),
                ("[...map].map(([name, values]) => name + values.length)", "left1,top1,--a1,--b1"),
                (
                    """
                    (names => {
                      p.style = 'top: 1px; left: 2px';
                      for (const [name] of map) { names.push(name); p.style.bottom = '3px' }
                      return names;
                    })([])
                    """, "left,top"
                ),
                ("(rule.styleMap.set('width', CSS.px(33)), getComputedStyle(p).width)", "33px"),
            ],
            body: "<style>p { width: 1px }</style><p style='width: 10px; margin: 2px'></p>",
            setup: """
                const p = document.querySelector("p"), map = p.attributeStyleMap;
                const rule = document.styleSheets[0].cssRules[0];
                """
        )
    }

    @Test func computedStyleMapHasAbsoluteValues() async throws {
        try await check(
            [
                ("map.get('width')", "50px"),
                ("map.get('height')", "calc(50% + 20px)"),
                ("map.get('font-size')", "20px"),
                ("map.get('margin-left')", "40px"),
                ("map.get('letter-spacing')", "10px"),
                ("map.get('transform')[0].x", "20px"),
                ("map.get('display')", "block"),
                ("map.get('--size')", "2em"),
                ("map.has('margin') || map.set", "undefined"),
                ("[...map.keys()].length === map.size", "true"),
                ("map.get('unknown')", "TypeError"),
                ("getComputedStyle(p).fontSize + ' ' + getComputedStyle(p.firstChild).fontSize", "20px 20px"),
                ("(p.style.width = '3px', map.get('width'))", "3px"),
                ("map instanceof StylePropertyMap", "false"),
            ],
            body: """
                <style>
                  section { font-size: 10px; letter-spacing: 1em }
                  p { width: 25vw; height: calc(1em + 50%); font-size: 2em; margin-left: 2em;
                    transform: translateX(1em); --size: 2em }
                </style><section><p><b></b></p></section>
                """,
            setup: "const p = document.querySelector('p'), map = p.computedStyleMap();"
        )
    }

    @Test func positionValueConstructsMutatesReifiesAndAppliesToStyleMap() async throws {
        try await check(
            [
                ("pos instanceof CSSPositionValue && pos instanceof CSSStyleValue", "true"),
                ("pos.x === x && pos.y === y", "true"),
                ("pos.toString()", "10px 20%"),
                ("(pos.x = CSS.percent(50), pos.y = CSS.px(8), pos.toString())", "50% 8px"),
                ("new CSSPositionValue(10, CSS.px(5))", "TypeError"),
                ("new CSSPositionValue(CSS.deg(10), CSS.px(5))", "TypeError"),
                ("(pos.x = CSS.s(1))", "TypeError"),
                ("CSSStyleValue.parse('object-position', 'center').toString()", "50% 50%"),
                ("CSSStyleValue.parse('object-position', 'left bottom').toString()", "0% 100%"),
                (
                    "CSSStyleValue.parse('object-position', 'right 10px bottom 20px').x.toString()",
                    "calc(100% - 10px)"
                ),
                (
                    "CSSStyleValue.parse('background-position', 'center bottom 20px').toString()",
                    "50% calc(100% - 20px)"
                ),
                (
                    "CSSStyleValue.parse('background-position', 'right 15px top').toString()",
                    "calc(100% - 15px) 0%"
                ),
                ("CSSStyleValue.parse('background-position', '12px 34px').y.toString()", "34px"),
                (
                    "(map.set('object-position', new CSSPositionValue(CSS.px(12), CSS.percent(25))), map.get('object-position').toString())",
                    "12px 25%"
                ),
                ("map.set('width', new CSSPositionValue(CSS.px(1), CSS.px(2)))", "TypeError"),
            ],
            body: "<div id='box'></div>",
            setup: """
                const x = CSS.px(10), y = CSS.percent(20);
                const pos = new CSSPositionValue(x, y);
                const map = document.getElementById('box').attributeStyleMap;
                """
        )
    }

    @Test func colorValuesConstructMutateSerializeParseConvertAndIntegrateWithStyleMap() async throws {
        try await check(
            [
                // Hierarchy and abstract base class
                ("new CSSColorValue()", "TypeError"),
                (
                    "rgb instanceof CSSRGB && rgb instanceof CSSColorValue && rgb instanceof CSSStyleValue",
                    "true"
                ),
                ("rgb.r.value + ',' + rgb.g.value + ',' + rgb.b.value + ',' + rgb.alpha.value", "1,0,0,1"),
                ("rgb.toString()", "rgb(100% 0% 0%)"),
                ("(rgb.g = 0.5, rgb.alpha = 0.25, rgb.toString())", "rgb(100% 50% 0% / 0.25)"),
                ("(rgb.r = 'none', rgb.toString())", "rgb(none 50% 0% / 0.25)"),
                ("(rgb.r = CSS.px(5))", "TypeError"),

                // All 7 subclasses
                (
                    "new CSSHSL(CSS.deg(120), CSS.percent(100), CSS.percent(50)).toString()",
                    "hsl(120deg 100% 50%)"
                ),
                (
                    "new CSSHWB(120, CSS.percent(10), CSS.percent(20), 0.5).toString()",
                    "hwb(120deg 10% 20% / 0.5)"
                ),
                ("new CSSLab(50, 20, -30).toString()", "lab(50 20 -30)"),
                ("new CSSLCH(50, 40, CSS.deg(120)).toString()", "lch(50 40 120deg)"),
                ("new CSSOKLab(0.6, 0.1, -0.1, 0.8).toString()", "oklab(0.6 0.1 -0.1 / 0.8)"),
                ("new CSSOKLCH(0.6, 0.15, 180).toString()", "oklch(0.6 0.15 180deg)"),
                ("new CSSHSL(CSS.px(10), 50, 50)", "TypeError"),
                ("new CSSLab(50, CSS.deg(10), 0)", "TypeError"),

                // CSSColorValue.parse
                ("CSSColorValue.parse('rgb(255, 0, 128)').constructor.name", "CSSRGB"),
                ("CSSColorValue.parse('#00ff00').g.value", "1"),
                ("CSSColorValue.parse('hsl(240deg 100% 50%)').constructor.name", "CSSHSL"),
                ("CSSColorValue.parse('hwb(120 10% 20%)').constructor.name", "CSSHWB"),
                ("CSSColorValue.parse('lab(50% 20 -30)').constructor.name", "CSSLab"),
                ("CSSColorValue.parse('lch(50% 40 120deg)').constructor.name", "CSSLCH"),
                ("CSSColorValue.parse('oklab(0.5 0.1 -0.1)').constructor.name", "CSSOKLab"),
                ("CSSColorValue.parse('oklch(0.6 0.15 180deg)').constructor.name", "CSSOKLCH"),
                ("CSSColorValue.parse('currentcolor').constructor.name", "CSSKeywordValue"),
                ("CSSColorValue.parse('not-a-color')", "SyntaxError"),

                // .to(colorSpace) conversions and round-trips
                (
                    "approx(new CSSRGB(1, 0, 0).to('hsl').h.value, 0) && approx(new CSSRGB(1, 0, 0).to('hsl').s.value, 100) && approx(new CSSRGB(1, 0, 0).to('hsl').l.value, 50)",
                    "true"
                ),
                ("approx(new CSSHSL(120, CSS.percent(100), CSS.percent(50)).to('rgb').g.value, 1)", "true"),
                ("approx(new CSSHWB(240, CSS.percent(0), CSS.percent(0)).to('rgb').b.value, 1)", "true"),
                (
                    "(() => { const orig = new CSSLab(60, 25, -35, 0.75); const rt = orig.to('lch').to('oklab').to('oklch').to('lab'); return approx(rt.l.value, 60, 1e-2) && approx(rt.a.value, 25, 1e-2) && approx(rt.b.value, -35, 1e-2) && approx(rt.alpha.value, 0.75, 1e-6); })()",
                    "true"
                ),
                ("new CSSRGB(0, 0, 1).to('unknown-space')", "TypeError"),

                // CSSStyleValue.parse & StylePropertyMap integration
                (
                    "CSSStyleValue.parse('background-color', 'oklch(0.6 0.15 180deg)').constructor.name",
                    "CSSOKLCH"
                ),
                (
                    "(map.set('color', new CSSHSL(120, CSS.percent(100), CSS.percent(25))), map.get('color').constructor.name)",
                    "CSSRGB"
                ),
                ("map.set('width', new CSSRGB(1, 0, 0))", "TypeError"),
            ],
            body: "<div id='swatch'></div>",
            setup: """
                const rgb = new CSSRGB(1, 0, 0);
                const map = document.getElementById('swatch').attributeStyleMap;
                const approx = (a, b, eps = 1e-3) => Math.abs(a - b) <= eps;
                """
        )
    }
}
