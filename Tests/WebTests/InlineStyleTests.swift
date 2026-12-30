import Foundation
import Networking
import Testing
import Web

@Suite struct InlineStyleTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func boxModelPropertiesAffectLayoutThroughInlineStyle() async throws {
        let page = Page(
            html: """
                <section style="width:32px"></section>
                <script>
                  const el = document.querySelector("section");
                  const style = getComputedStyle(el);
                  const initial = [style.paddingTop, style.getPropertyValue("padding-right")];
                  el.style.padding = "2px";
                  el.style.border = "1px solid";
                  const outer = el.offsetWidth;
                  el.style.boxSizing = "border-box";
                  const values = [...initial, style.paddingBottom, outer, el.offsetWidth, el.clientWidth];
                  el.style.writingMode = "vertical-rl";
                  el.style.inlineSize = "19px";
                  el.style.blockSize = "8px";
                  document.title = values.concat(["writing-mode", "inline-size", "block-size"].map(
                    name => el.style.getPropertyValue(name))).join();
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 120, height: 90))
        )
        #expect(page.title == "0px,0px,2px,38,32,30,vertical-rl,19px,8px")
    }

    @Test func setPropertyDefaultsPriorityAndTreatsNullAsEmpty() async throws {
        let page = Page(
            html: """
                <style>div { display: block }</style><div id=box></div><script>
                  const box = document.getElementById('box');
                  const style = box.style;
                  const computed = getComputedStyle(box);
                  style.setProperty('display', 'none', undefined);
                  const hidden = computed.display;
                  style.setProperty('display', 'inline', null);
                  const visible = computed.display;
                  style.setProperty('display', null);
                  document.title = [hidden, visible, computed.display].join('/');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "none/inline/block")
    }

    @Test func fontWidthAndStretchShareSpecifiedAndComputedValues() async throws {
        let page = Page(
            html: """
                <p style="font: semi-condensed 12px serif"><span></span></p>
                <script>
                const span = document.querySelector('span');
                const computed = getComputedStyle(span);
                const inherited = computed.fontStretch;
                span.style.fontWidth = 'expanded';
                span.style.fontStretch = '-10%';
                const values = [inherited, span.style.fontStretch, computed.fontWidth,
                  computed.getPropertyValue('font-stretch')];
                span.style.fontStretch = 'calc(60% + 15%)';
                span.style.fontWidth = 'calc(25px)';
                document.title = values.concat(computed.fontWidth).join('/');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "87.5%/expanded/125%/125%/75%")
    }

    @Test func wordWrapNamesTheOverflowWrapProperty() async throws {
        let page = Page(
            html: """
                <p style="word-wrap: anywhere"><span></span></p>
                <script>
                const { style } = document.querySelector('p');
                const computed = getComputedStyle(document.querySelector('span'));
                const values = [style.cssText, computed.wordWrap, computed.lineBreak, computed.hyphens,
                  computed.hyphenateCharacter];
                style.overflowWrap = 'break-word';
                document.title = values.concat(style.wordWrap, computed.overflowWrap).join('/');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "overflow-wrap: anywhere;/anywhere/auto/manual/auto/break-word/break-word")
    }

    @Test func boxDecorationBreakNamesKeepTheirDeclarationsAndShareAComputedValue() async throws {
        let page = Page(
            html: """
                <p></p>
                <script>
                const { style } = document.querySelector('p');
                const computed = getComputedStyle(document.querySelector('p'));
                const results = [];
                const record = () => results.push([style.cssText, computed.boxDecorationBreak,
                  computed.getPropertyValue('-webkit-box-decoration-break')].join('|'));
                record();
                style.boxDecorationBreak = 'slice';
                style.webkitBoxDecorationBreak = 'CLONE';
                style.webkitBoxDecorationBreak = 'none';
                record();
                style.cssText = '-webkit-box-decoration-break: clone; box-decoration-break: slice';
                record();
                style.setProperty('-webkit-box-decoration-break', 'clone', 'important');
                record();
                document.title = results.join('/');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: "/") == [
                "|slice|slice",
                "box-decoration-break: slice; -webkit-box-decoration-break: clone;|clone|clone",
                "-webkit-box-decoration-break: clone; box-decoration-break: slice;|slice|slice",
                "-webkit-box-decoration-break: clone !important; box-decoration-break: slice;|clone|clone",
            ]
        )
    }

    @Test func inlineStyleReflectsAttributeAndUpdatesTheCascade() async throws {
        let page = Page(
            html: """
                <style>.sample { color: green; }</style><p id=target class=sample></p>
                <script>
                  const element = document.getElementById('target');
                  const style = element.style;
                  const descriptor = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "style");
                  style.cssText = 'color: red; --Tone: quiet; margin-top: 2px !important';
                  const first = descriptor && descriptor.get.call(element) === style &&
                    style !== document.body.style && style === element.style && style.color === 'red' &&
                    style.getPropertyValue('--Tone') === 'quiet' &&
                    style.getPropertyPriority('margin-top') === 'important';
                  const removed = style.removeProperty('color');
                  style.backgroundColor = 'blue';
                  const direct = style.backgroundColor === 'blue' &&
                    element.getAttribute('style') ===
                    '--Tone: quiet; margin-top: 2px !important; background-color: blue;';
                  element.style = 'color: purple; --Tone: bright';
                  if (first && direct && removed === 'red' && element.getAttribute('style') ===
                    'color: purple; --Tone: bright;' && style === element.style &&
                    style.color === 'purple' && style.backgroundColor === '' &&
                    style.getPropertyValue('--Tone') === 'bright' &&
                    getComputedStyle(element).color === 'rgb(128, 0, 128)') document.title = 'ok';
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func computedStyleReportsInitialValuesForUnsetProperties() async throws {
        let page = Page(
            html: """
                <div id=plain></div><p id=set style="transform-style: preserve-3d; filter: invert(1)"></p>
                <script>
                  const plain = getComputedStyle(document.getElementById('plain'));
                  const set = getComputedStyle(document.getElementById('set'));
                  const keys = [];
                  for (const key in plain) keys.push(key);
                  const descriptor = Object.getOwnPropertyDescriptor(CSSStyleDeclaration.prototype, "animationName");
                  if (!keys.includes("animationName") || !keys.includes("animation-name") ||
                      descriptor.get.call(plain) !== "none") throw new Error("missing computed property");
                  try { plain.color = "red"; throw new Error("writable"); }
                  catch (e) { if (e.name !== "NoModificationAllowedError") throw e; }
                  document.title = [plain.animationName, plain.filter, plain.mixBlendMode, plain.clipPath,
                    plain.backgroundImage, plain.transformStyle, plain.perspective, plain.backfaceVisibility,
                    plain.isolation, plain.willChange, plain.getPropertyValue('mask-image'),
                    set.transformStyle, set.filter].join();
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "none,none,normal,none,none,flat,none,visible,auto,auto,none,preserve-3d,invert(1)"
        )
    }

    @Test func computedBoxDefaultsDistinguishAutomaticPlacementFromInlineStyles() async throws {
        let page = Page(
            html: """
                <div id=box></div>
                <script>
                  const box = document.getElementById('box');
                  const style = getComputedStyle(box);
                  const values = [style.top, style.left, style.bottom, style.getPropertyValue('right'),
                    style.maxWidth, style.maxHeight, style.marginTop, style.marginRight, style.marginBottom,
                    style.marginLeft, style.boxSizing, style.pointerEvents, box.style.top];
                  box.style.cssText = 'position: fixed; top: 7px; max-height: 31px; margin-bottom: calc(5px + env(unknown, 3px));' +
                    'box-sizing: border-box; pointer-events: none';
                  values.push(style.top, style.maxHeight, style.marginBottom, style.boxSizing,
                    style.pointerEvents, box.style.top);
                  document.title = values.join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "auto|auto|auto|auto|none|none|0px|0px|0px|0px|content-box|auto||7px|31px|8px|border-box|none|7px"
        )
    }

    @Test func rubyDisplayKeepsItsInsideModeWhenBlockified() async throws {
        let page = Page(
            html: """
                <style>@supports (display: block ruby) { span { color: blue } }</style>
                <div><span style="display:ruby block">A</span></div>
                <script>
                  const item = document.querySelector('span');
                  const style = getComputedStyle(item);
                  const values = [CSS.supports('display', 'ruby block'), item.style.display, style.display, style.color];
                  item.style.display = 'inline ruby';
                  values.push(style.display);
                  item.parentElement.style.display = 'flex';
                  values.push(item.style.display, style.display);
                  document.title = values.join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|block ruby|block ruby|rgb(0, 0, 255)|ruby|ruby|block ruby")
    }

    @Test(arguments: ["inline", "block"])
    func standaloneRubyTextFollowsThePrecedingText(display: String) async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0; font:16px/20px Menlo }
                p { margin:0; width:200px }
                span { display:\(display) }
                em { font:normal 8px/1 Menlo; display:ruby-text }
                </style>
                <p>A<span>Base<em>note</em></span><i>B</i></p>
                <p>A<span>Base<em>ok</em></span><i>B</i></p>
                <script>
                  const rows = Array.from(document.querySelectorAll('p'), p => {
                    const label = p.querySelector('em').getBoundingClientRect();
                    const next = p.querySelector('i').getBoundingClientRect();
                    const parent = p.querySelector('span');
                    const line = p.getBoundingClientRect();
                    return [label.left, label.top - line.top, label.width, label.height, next.left,
                            next.top - line.top, line.height, parent.getClientRects().length,
                            parent.getBoundingClientRect().height].map(Math.round);
                  });
                  document.title = rows.join('|');
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 320, height: 180))
        )
        #expect(page.diagnostics.isEmpty)
        let expected =
            display == "inline"
            ? "48,0,19,9,67,9,29,1,19|48,-1,10,9,58,8,28,1,19"
            : "39,19,19,9,0,48,68,1,28|39,19,10,9,0,48,68,1,28"
        #expect(page.title == expected)
    }

    @Test func computedRelativeInsetsResolveAgainstTheOppositeSideBeforeTransforms() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } section { width: 200px; height: 100px }</style>
                <section><div>Text</div></section>
                <script>
                  const target = document.querySelector('div'), rows = [];
                  function measure(css) {
                    target.style.cssText = 'position:relative;' + css;
                    const s = getComputedStyle(target), r = target.getBoundingClientRect();
                    rows.push([s.top, s.right, s.bottom, s.left, r.x, r.y].join());
                  }
                  measure('');
                  measure('right:12px; top:20%');
                  measure('left:12%; bottom:7px');
                  measure('left:8px; right:6px; top:10%; bottom:20%');
                  measure('display:none; right:12px');
                  measure('position:static; right:12px');
                  measure('display:inline; vertical-align:top; left:5px; padding-left:3%');
                  rows.push(getComputedStyle(target).paddingLeft);
                  measure('left:25%; transform:translate(10px, 10px)');
                  document.title = rows.join('|');
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 400, height: 300))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "0px,0px,0px,0px,0,0", "20px,12px,-20px,-12px,-12,20", "-7px,-24px,7px,24px,24,-7",
                    "10px,6px,20px,8px,8,10", "auto,12px,auto,auto,0,0", "auto,12px,auto,auto,0,0",
                    "0px,-5px,0px,5px,5,0", "3%", "0px,-50px,0px,50px,60,10",
                ].joined(separator: "|")
        )
    }

    @Test func computedLengthsAreTheUsedValuesOfTheBox() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } #outer { width: 200px; font: 20px/1.5 serif }</style>
                <div id=outer><div id=box style="width: 50%; margin: 1em 10%; padding: 5%; border: 2px none red">
                <span id=text style="width: 40px">a</span></div>
                <b id=placed style="position: absolute; left: 30px; width: 10px; height: 10px"></b></div>
                <i id=hidden style="display: none; width: 50%"></i>
                <script>
                  const style = id => getComputedStyle(document.getElementById(id));
                  const box = style('box');
                  document.title = [box.width, box.marginLeft, box.marginTop, box.paddingTop, box.lineHeight,
                    box.borderTopWidth, box.transformOrigin, style('text').width, style('placed').left,
                    style('placed').display, style('hidden').width,
                    document.getElementById('box').computedStyleMap().get('width')].join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 400, height: 300))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "100px|20px|20px|10px|30px|0px|60px 25px|40px|30px|block|50%|50%")
    }

    @Test(arguments: [
        ("margin: 1px 2px", "margin", "1px 2px"),
        ("margin: 1px 2px 3px 2px", "margin", "1px 2px 3px"),
        ("border: 1px solid red", "border", "1px solid rgb(255, 0, 0)"),
        ("border: 1px solid red; border-left-width: 2px", "border", ""),
        ("border-radius: 4px / 2px 3px", "border-radius", "4px / 2px 3px"),
        ("outline: 2px solid red", "outline", "rgb(255, 0, 0) solid 2px"),
        ("flex: 2", "flex", "2 1 0%"),
        ("font: italic bold 20px/1.5 serif", "font", "italic 700 20px / 30px serif"),
        ("font: oblique 18deg small-caps 20px serif", "font", "oblique 18deg small-caps 20px serif"),
        ("font: 20px serif; font-kerning: none", "font", ""),
        ("font-variant: super ordinal small-caps", "font-variant", "small-caps ordinal super"),
        ("font-synthesis: small-caps weight", "font-synthesis", "weight small-caps"),
        (
            "font-feature-settings: 'tnum', 'liga' 0, 'tnum' 2", "font-feature-settings",
            #""liga" 0, "tnum" 2"#
        ),
        ("overflow: hidden scroll", "overflow", "hidden scroll"),
        ("transition: opacity 0s 1s", "transition", "opacity 0s 1s"),
        ("animation: none", "animation", "none"),
        ("grid-area: a", "grid-area", "a"),
        ("grid: auto-flow dense 10px / 1fr 2fr", "grid", "auto-flow dense 10px / 1fr 2fr"),
        ("grid: 1fr / auto-flow", "grid", "1fr / auto-flow"),
        (
            "grid-template: [a] 'x x' 20px 'y .' / 1fr 2fr", "grid-template",
            #"[a] "x x" 20px "y ." / 1fr 2fr"#
        ),
        ("place-items: center", "place-items", "center"),
        ("color: red; text-shadow: 1px 2px", "text-shadow", "rgb(255, 0, 0) 1px 2px 0px"),
        ("background: linear-gradient(red, blue) no-repeat", "background-repeat", "no-repeat"),
        ("backdrop-filter: Blur(1em) SATURATE(50%)", "backdrop-filter", "blur(16px) saturate(0.5)"),
        ("position: STICKY", "position", "sticky"),
        ("overscroll-behavior: contain none", "overscroll-behavior", "contain none"),
        ("overscroll-behavior: contain", "overscroll-behavior", "contain"),
        ("scroll-margin: 1em -2px", "scroll-margin", "16px -2px"),
        ("scroll-margin-block: 1px 2px", "scroll-margin", "1px 0px 2px"),
        ("scroll-padding: 10% auto", "scroll-padding", "10% auto"),
        ("padding-left: calc(-5px)", "padding-left", "0px"),
        ("max-width: calc(1px - 1em)", "max-width", "0px"),
        ("text-shadow: calc(-1px) 2px calc(-3px) red", "text-shadow", "rgb(255, 0, 0) -1px 2px 0px"),
    ])
    func computedShorthandsCombineTheirLonghands(css: String, property: String, value: String) async throws {
        let page = Page(
            html: """
                <p id=box style="\(css)"></p>
                <script>
                  const style = getComputedStyle(document.getElementById('box'));
                  const names = [...style];
                  if (names.length !== style.length || names.includes('margin') || !names.includes('margin-top') ||
                      names.join() !== [...names].sort().join()) throw new Error('unexpected names');
                  document.title = 'value:' + style.getPropertyValue('\(property)');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "value:" + value)
    }

    @Test func dimensionAttributesMapToAnAspectRatio() async throws {
        let page = Page(
            html: """
                <video width=60 height=30.5></video><img width=4 height=3 style="aspect-ratio: auto">
                <img width=4 height=0><canvas width=2 height=1 style="aspect-ratio: 3 / 1"></canvas>
                <script>
                  document.title = [...document.querySelectorAll('video, img, canvas')]
                    .map(element => getComputedStyle(element).aspectRatio).join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "auto 60 / 30.5|auto|auto|3 / 1")
    }

    @Test func computedTransformResolvesToAMatrix() async throws {
        let page = Page(
            html: """
                <i id=a style="transform: translate(4px, 6px) scale(2)"></i>
                <i id=b style="transform: translateZ(10px)"></i><i id=c></i>
                <script>
                  const read = id => getComputedStyle(document.getElementById(id)).transform;
                  document.title = [read('a'), read('b'), read('c')].join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "matrix(2, 0, 0, 2, 4, 6)|matrix3d(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 10, 1)|none"
        )
    }

    @Test func inlineStyleRetainsCustomPropertyCaseAndRejectsInvalidPriorities() async throws {
        let page = Page(
            html: """
                <i id=target></i><script>
                  const style = document.getElementById('target').style;
                  style.setProperty('--tone', 'calm');
                  style.setProperty('--Tone', 'sharp', 'IMPORTANT');
                  style.setProperty('color', 'red', 'urgent');
                  if (style.length === 2 && style.getPropertyValue('--tone') === 'calm' &&
                    style.getPropertyValue('--Tone') === 'sharp' &&
                    style.getPropertyValue('color') === '' &&
                    style.getPropertyPriority('--Tone') === 'important') document.title = 'ok';
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func camelCaseSettersCoverAllCSSPropertiesAndClearOnNull() async throws {
        let page = Page(
            html: """
                <div id="grid"><span></span><span></span></div>
                <script>
                  const grid = document.getElementById('grid');
                  const cell = grid.firstElementChild;
                  grid.style.display = 'grid';
                  grid.style.gridTemplateColumns = 'repeat(2, 40px)';
                  grid.style.maxWidth = '80px';
                  cell.style.background = 'rgb(10, 20, 30)';
                  cell.style.aspectRatio = '1';
                  const beforeClear = [
                    grid.style instanceof CSSStyleDeclaration,
                    grid.style.gridTemplateColumns,
                    grid.style.maxWidth,
                    cell.style.background,
                    cell.offsetWidth,
                    cell.offsetHeight,
                    getComputedStyle(cell).backgroundColor,
                  ].join('|');
                  cell.style.background = null;
                  document.title = beforeClear + '|' + (cell.style.background === '');
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|repeat(2, 40px)|80px|rgb(10, 20, 30)|40|40|rgb(10, 20, 30)|true"
        )
    }

    @Test func styleDeclarationsExposeAllSupportedPropertiesForDetectionAndAssignment() async throws {
        let page = Page(
            html: """
                <style>.rule { gap: 4px; }</style>
                <div id=box></div>
                <script>
                  const el = document.getElementById('box');
                  const s = el.style;
                  const ruleStyle = document.styleSheets[0].cssRules[0].style;
                  const unset = s.flex === '' && s.flexDirection === '' && s.WebkitFlex === '' &&
                    s.webkitFlex === '' && s['-webkit-flex'] === '' && s.top === '' &&
                    s.gridTemplateColumns === '' && s.objectFit === '' && s.cssFloat === '' &&
                    'flex' in s && 'top' in s && 'gridTemplateColumns' in s && 'cssFloat' in s &&
                    !('notAProperty' in s) && s.notAProperty === undefined &&
                    s instanceof CSSStyleDeclaration && ruleStyle instanceof CSSStyleDeclaration &&
                    ruleStyle.gap === '4px' && ruleStyle.flex === '';
                  s.flex = '1 0 auto';
                  s.flexDirection = 'column';
                  s.top = '12px';
                  s['object-fit'] = 'cover';
                  s.cssFloat = 'left';
                  ruleStyle.justifyContent = 'center';
                  const assigned = s.flex === '1 0 auto' && s.getPropertyValue('flex') === '1 0 auto' &&
                    s.flexDirection === 'column' && s.top === '12px' && s.objectFit === 'cover' &&
                    s.float === 'left' && ruleStyle.getPropertyValue('justify-content') === 'center' &&
                    el.getAttribute('style').includes('flex: 1 0 auto;') &&
                    el.getAttribute('style').includes('top: 12px;');
                  s.flex = '2';
                  s.top = null;
                  const updated = s.flex === '2' && s.top === '' && !el.getAttribute('style').includes('top:');
                  const d1 = Object.getOwnPropertyDescriptor(CSSStyleDeclaration.prototype, 'color');
                  const d2 = Object.getOwnPropertyDescriptor(CSSStyleDeclaration.prototype, 'color');
                  const descriptorStable = d1.get === d2.get && d1.set === d2.set &&
                    Object.getOwnPropertyNames(CSSStyleDeclaration.prototype).includes('backgroundColor');
                  document.title = [unset, assigned, updated, descriptorStable].join(',');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true")
    }

    @Test func htmlElementTitleAndLangReflectOnPrototype() async throws {
        let page = Page(
            html: """
                <p id="sample"></p><script>
                  const el = document.getElementById('sample');
                  const hasOwn = Object.prototype.hasOwnProperty;
                  const titleDesc = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'title');
                  const langDesc = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'lang');
                  let symbolThrew = false;
                  try { el.title = Symbol('x'); } catch (e) { symbolThrew = e instanceof TypeError; }
                  let svgThrew = false;
                  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
                  try { titleDesc.get.call(svg); } catch (e) { svgThrew = e instanceof TypeError; }
                  el.title = 'greeting';
                  el.lang = 'en-GB';
                  document.title = [
                    !!titleDesc && typeof titleDesc.get === 'function' && typeof titleDesc.set === 'function',
                    !!langDesc && typeof langDesc.get === 'function' && typeof langDesc.set === 'function',
                    !hasOwn.call(el, 'title') && !hasOwn.call(el, 'lang'),
                    symbolThrew,
                    svgThrew,
                    el.getAttribute('title') === 'greeting' && el.getAttribute('lang') === 'en-GB',
                  ].join(',');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true")
    }

    @Test func listAndCounterStylesResolve() async throws {
        let page = Page(
            html: """
                <style>
                  li::before { content: counter(a) counters(b, '.', upper-roman) counter(c, decimal) }
                  li::marker { color: red }
                </style>
                <ul id=list style="list-style: square"><li id=item style="counter-increment: a b 2"></ul>
                <details id=details><summary>s</summary></details>
                <script>
                  const read = (element, property, pseudo) => getComputedStyle(element, pseudo)[property];
                  const results = [
                    read(list, 'listStyle'), read(item, 'counterIncrement'), read(item, 'counterSet'),
                    read(item, 'content', '::before'), read(item, 'content', '::marker'),
                    read(item, 'color', '::marker'), read(item, 'whiteSpace', '::marker'),
                    read(item, 'display'), read(details.firstChild, 'listStyle'),
                  ];
                  list.style.listStyle = 'none';
                  results.push(list.style.cssText, read(item, 'listStyleType'));
                  document.title = results.join(' | ');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 100))
        )
        #expect(
            page.title.components(separatedBy: " | ") == [
                "square", "a 1 b 2", "none",
                #"counter(a) counters(b, ".", upper-roman) counter(c)"#, "normal",
                "rgb(255, 0, 0)", "pre", "list-item", "inside disclosure-closed",
                "list-style: none;", "none",
            ]
        )
    }

    @Test func specifiedStyleSerializesShortestStandardFormsAndExpandsShorthands() async throws {
        let page = Page(
            html: """
                <style>
                  .box {
                    margin: 1px 2px 1px 2px;
                    inset: 0;
                    width: calc(1px + 2px);
                    background: url(a.png);
                    font: 12px/1.5 'Open Sans', serif;
                    color: color-mix(in srgb, red 50%, blue);
                    border-color: color(display-p3 1 0.5 0);
                    transition: 1s;
                    animation: 1s k infinite;
                  }
                </style>
                <div id=target></div>
                <script>
                  const rule = document.styleSheets[0].cssRules[0].style;
                  const el = document.getElementById('target');
                  el.style.margin = '1px';
                  const afterMargin = [el.style.marginTop, el.style.marginRight, el.style.margin].join(',');
                  el.style.setProperty('margin-top', '2px', 'important');
                  const mixed = [el.style.margin, el.style.getPropertyPriority('margin'),
                    el.style.getPropertyPriority('margin-top')].join(',');
                  const removed = el.style.removeProperty('margin');
                  const afterRemove = el.style.marginTop;

                  el.style.margin = 'var(--gap)';
                  const pending = [el.style.margin, el.style.marginTop, el.style.cssText].join(',');

                  document.title = [
                    rule.margin,
                    rule.marginTop,
                    rule.inset,
                    rule.top,
                    rule.width,
                    rule.backgroundImage,
                    rule.font,
                    rule.color,
                    rule.borderTopColor,
                    rule.transition,
                    rule.animation,
                    afterMargin,
                    mixed,
                    removed + ':' + afterRemove,
                    pending,
                  ].join(' | ');
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.components(separatedBy: " | ") == [
                "1px 2px",
                "1px",
                "0px",
                "0px",
                "calc(3px)",
                #"url("a.png")"#,
                #"12px / 1.5 "Open Sans", serif"#,
                "color-mix(in srgb, red, blue)",
                "color(display-p3 1 0.5 0)",
                "1s",
                "1s infinite k",
                "1px,1px,1px",
                ",,important",
                ":",
                "var(--gap),,margin: var(--gap);",
            ]
        )
    }

    @Test func computedGridTemplatesReturnUsedTrackSizes() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  #basic { display: grid; width: 400px; grid-template-columns: 100px 25% 1fr 1fr; grid-template-rows: 20px 40px }
                  #named { display: grid; width: 300px; grid-template-columns: [start] repeat(2, [a] 1fr [b]) [end] }
                  #autofit { display: grid; width: 300px; grid-template-columns: repeat(auto-fit, 100px); grid-auto-rows: 30px }
                  #implicit { display: grid; width: 200px; grid-template-columns: 80px; grid-auto-columns: 60px; grid-auto-rows: 25px }
                  #implicit > :nth-child(2) { grid-column: 3 }
                  #empty { display: grid; width: 200px }
                  #hidden { display: none; grid-template-columns: 20% 1fr }
                  #block { display: block; grid-template-columns: 1fr 2fr; grid-template-rows: 50% }
                  #flexview { display: grid; width: 100%; grid-template-columns: 1fr 1fr }
                </style>
                <div id="basic"><div></div><div></div><div></div><div></div><div></div></div>
                <div id="named"><div></div><div></div></div>
                <div id="autofit"><div></div></div>
                <div id="implicit"><div></div><div></div></div>
                <div id="empty"></div>
                <div id="hidden"></div>
                <div id="block"></div>
                <div id="flexview"><div></div><div></div></div>
                <script>
                  const col = id => getComputedStyle(document.getElementById(id)).gridTemplateColumns;
                  const row = id => getComputedStyle(document.getElementById(id)).gridTemplateRows;
                  window.readAll = () => ({
                    basicC: col("basic"),
                    basicR: row("basic"),
                    namedC: col("named"),
                    autofitC: col("autofit"),
                    autofitR: row("autofit"),
                    implicitC: col("implicit"),
                    implicitR: row("implicit"),
                    emptyC: col("empty"),
                    emptyR: row("empty"),
                    hiddenC: col("hidden"),
                    blockC: col("block"),
                    blockR: row("block"),
                    flexC: col("flexview"),
                  });
                  const first = window.readAll();
                  document.getElementById("basic").style.width = "500px";
                  const resized = col("basic");
                  window.onresize = () => {
                    document.title = col("flexview");
                  };
                  document.title = JSON.stringify({ ...first, resized });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 400, height: 300))
        )
        #expect(page.diagnostics.isEmpty)
        let data = Data(page.title.utf8)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(json["basicC"] == "100px 100px 100px 100px")
        #expect(json["basicR"] == "20px 40px")
        #expect(json["namedC"] == "[start a] 150px [b a] 150px [b end]")
        #expect(json["autofitC"] == "100px 0px 0px")
        #expect(json["autofitR"] == "30px")
        #expect(json["implicitC"] == "80px 60px 60px")
        #expect(json["implicitR"] == "25px")
        #expect(json["emptyC"] == "none")
        #expect(json["emptyR"] == "none")
        #expect(json["hiddenC"] == "20% 1fr")
        #expect(json["blockC"] == "1fr 2fr")
        #expect(json["blockR"] == "50%")
        #expect(json["flexC"] == "200px 200px")
        #expect(json["resized"] == "100px 125px 137.5px 137.5px")

        // Viewport resize updates resolved used sizes on next read.
        _ = page.layout(viewport: CGSize(width: 600, height: 300), scale: 1)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "300px 300px")
    }
}
