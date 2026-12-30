import CoreGraphics
import DOM
import Foundation
import Testing

@testable import CSS

@Suite("CSS cascade")
struct StyleSheetTests {
    @Test func marginAtRulesAreRecognizedOnlyWithinPages() throws {
        let source = #"""
            @right-top { color: red }
            @page {
              @left-middle { content: "a;b}" }
              @bottom-middle { color: green }
              @r\69ght-top { color: blue }
              margin: 1px
            }
            """#
        let rules = StyleSheet.cssRules(in: source, viewportWidth: 320)
        let page = try #require(rules.first)
        #expect(rules.count == 1)
        #expect(page.kind == .page)
        #expect(page.children.map(\.selectorText) == ["left-middle", "right-top"])
        #expect(page.children.first?.cssText == #"@left-middle { content: "a;b}"; }"#)
        #expect(page.style?.cssText == "margin: 1px;")
        let parsed = try #require(StyleSheet.cssRule(page.cssText, viewportWidth: 320))
        #expect(parsed.cssText == page.cssText)
    }

    @Test func mediaSerializationPreservesRangeTokens() throws {
        let rule = try #require(
            StyleSheet.cssRule("@media (width<=600px), (width < = 600px) {}", viewportWidth: 320)
        )
        #expect(rule.mediaText == "(width <= 600px), (width < = 600px)")
        #expect(rule.mediaQueries.map { MediaQuery($0).matches(viewportWidth: 320) } == [true, false])
    }

    @Test func animationListsCascadeAsLonghandsAfterVariableSubstitution() {
        let sheet = StyleSheet(
            """
            @keyframes Fade { from, to { opacity: 0 } 50% { opacity: 1 } }
            p {
                --cycle: 750ms linear Fade infinite;
                animation-delay: 5s;
                animation: var(--cycle), "phase two" 2s;
                animation-duration: -1s;
            }
            p:nth-child(even) { animation-delay: -125ms }
            """,
            viewportWidth: 320
        )
        let parent = Node(tag: "div")
        let first = Node(tag: "p")
        let second = Node(tag: "p")
        parent.append(first)
        parent.append(second)
        let style = sheet.style(for: first)
        #expect(style["animation-name"] == "Fade, \"phase two\"")
        #expect(style["animation-duration"] == "750ms, 2s")
        #expect(style["animation-delay"] == "0s, 0s")
        let shifted = sheet.style(for: second)
        #expect(shifted["animation-delay"] == "-125ms")
        let animation = sheet.cssAnimations(for: second, style: shifted).rules.first
        #expect(animation?.sampleOpacity(elapsed: 1, underlying: 0).opacity == 1)
    }

    @Test func transitionsUseTheLastMatchingPropertyAndRejectInvalidLists() {
        let sheet = StyleSheet(
            "p { transition: all 1s, opacity 90ms linear; transition: none, opacity 2s }",
            viewportWidth: 200
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["transition-property"] == "all, opacity")
        #expect(!StyleSheet.supports("transition-duration: -1ms"))
        #expect(
            sheet.cssTransition(for: "opacity", style: style)
                == CSSTransition(property: "opacity", duration: 0.09, timing: .linear)
        )
        let inline = Node(
            tag: "p",
            attributes: ["style": "transition: opacity 4s, all 3s; transition-delay: -2s"]
        )
        #expect(
            sheet.cssTransition(for: "opacity", style: sheet.style(for: inline))
                == CSSTransition(property: "opacity", duration: 3, delay: -2)
        )
        let invalid = Node(
            tag: "p",
            attributes: ["style": "--times: 1s, -2s; transition-duration: var(--times)"]
        )
        #expect(
            sheet.cssTransition(for: "opacity", style: sheet.style(for: invalid))
                == CSSTransition(property: "opacity", duration: 0, timing: .linear)
        )
        #expect(
            sheet.cssTransition(for: "opacity", style: [:])
                == CSSTransition(property: "opacity", duration: 0)
        )
        #expect(sheet.cssTransition(for: "opacity", style: ["transition-property": "none"]) == nil)
    }

    @Test func keyframesCascadeByOffsetAndUseTheAnimatedElementsVariables() throws {
        let sheet = StyleSheet(
            """
            @keyframes Tint {
                to, 25% { opacity: var(--shade) }
                25% { animation-timing-function: linear; opacity: 0 !important }
                100% { opacity: 60% }
                40%, 110% { opacity: 1 }
                from { color: red }
            }
            p {
                --shade: .3;
                animation: tint 5s, Tint 700ms alternate-reverse infinite both paused;
                animation-delay: 25ms;
            }
            """,
            viewportWidth: 240
        )
        func animations(_ inline: String) -> [CSSAnimationEffect] {
            let node = Node(tag: "p", attributes: ["style": inline])
            return sheet.cssAnimations(for: node, style: sheet.style(for: node)).rules
        }
        #expect(
            animations("") == [
                CSSAnimationEffect(
                    name: "Tint",
                    properties: [
                        "color": [CSSKeyframeStop(offset: 0, value: "red")],
                        "opacity": [
                            CSSKeyframeStop(offset: 0.25, value: "0.3", timing: .linear),
                            CSSKeyframeStop(offset: 1, value: "0.6"),
                        ],
                    ],
                    duration: 0.7,
                    delay: 0.025,
                    iterations: .infinity,
                    direction: .alternateReverse,
                    fill: .both,
                    paused: true
                )
            ]
        )
        let changed = try #require(animations("--shade: 75%").first)
        #expect(changed.properties["opacity"]?.first?.value == "0.75")
        let important = Node(tag: "p", attributes: ["style": "opacity: 1 !important"])
        let overridden = sheet.cssAnimations(for: important, style: sheet.style(for: important))
        #expect(overridden.importantProperties.contains("opacity") && overridden.rules == animations(""))
        #expect(animations("display: none").isEmpty)
    }

    @Test func keyframesFollowLayerOrderAcrossParsedSheetsAndMediaChanges() {
        let sources = [
            "@layer base, accent; p { animation: change 1s }",
            """
            @layer accent {
                @media (min-width: 450px) { @keyframes change { from { opacity: .4 } } }
            }
            @layer base {
                @keyframes change { from { opacity: 0 } }
                @keyframes change { to { opacity: 1 } }
            }
            """,
        ]
        let sheet = StyleSheet(
            authorSheets: sources.map { StyleSheet.parseAuthorSheet($0, viewportWidth: 320) },
            userAgent: "@keyframes change { from { opacity: .9 } }",
            viewportWidth: 320
        )
        let node = Node(tag: "p")
        func frames(_ sheet: StyleSheet) -> [CSSKeyframeStop]? {
            sheet.cssAnimations(for: node, style: sheet.style(for: node)).rules.first?.properties["opacity"]
        }
        #expect(frames(sheet) == [CSSKeyframeStop(offset: 1, value: "1")])
        #expect(!sheet.mediaChanges(at: 400))
        #expect(sheet.mediaChanges(at: 500))
        #expect(frames(sheet.resized(to: 500)) == [CSSKeyframeStop(offset: 0, value: "0.4")])
    }

    @Test func invalidQualifiedRuleDoesNotConsumeFollowingEscapedSelector() {
        let node = Node(tag: "p", attributes: ["class": "active active:state"])
        let sheet = StyleSheet(
            "; .active { color: red !important } .active\\:state { color: green }",
            viewportWidth: 320
        )

        #expect(sheet.style(for: node)["color"] == "green")
    }

    @Test func overflowResolvesBothAxesAfterTheCascade() {
        let sheet = StyleSheet(
            """
            p { --axes: clip visible; overflow: var(--axes); overflow-y: scroll }
            div { overflow-x: hidden; overflow: auto visible; overflow-y: invalid }
            span { overflow: visible clip; text-overflow: ELLIPSIS; text-overflow: invalid }
            """,
            viewportWidth: 100
        )
        func axes(_ tag: String) -> [String?] {
            let style = sheet.style(for: Node(tag: tag))
            return [style["overflow-x"], style["overflow-y"]]
        }
        #expect(axes("p") == ["hidden", "scroll"])
        #expect(axes("div") == ["auto", "auto"])
        #expect(axes("span") == ["visible", "clip"])
        #expect(sheet.style(for: Node(tag: "span"))["text-overflow"] == "ellipsis")
        #expect(!StyleSheet.supports("text-overflow: invalid"))
        #expect(!StyleSheet.supports("overflow: auto clip visible"))
        #expect(!StyleSheet.supports("overflow-y: visible hidden"))
    }

    @Test func boxDecorationBreakAcceptsOneKeyword() {
        let sheet = StyleSheet(
            "p { box-decoration-break: CLONE; box-decoration-break: clone slice }",
            viewportWidth: 100
        )
        #expect(sheet.style(for: Node(tag: "p"))["box-decoration-break"] == "clone")
        #expect(StyleSheet.supports("box-decoration-break: slice"))
        #expect(!StyleSheet.supports("box-decoration-break: none"))
    }

    @Test(arguments: [
        ("overflow-wrap", "ANYWHERE", "anywhere"), ("overflow-wrap", "break-all", ""),
        ("word-wrap", "break-word", "break-word"), ("word-break", "Keep-All", "keep-all"),
        ("word-break", "anywhere", ""), ("line-break", "loose", "loose"), ("line-break", "none", ""),
        ("hyphens", "none", "none"), ("hyphens", "normal", ""), ("hyphenate-character", "AUTO", "auto"),
        ("hyphenate-character", "'='", "\"=\""), ("hyphenate-character", "=", ""),
        ("hyphenate-character", "'a' 'b'", ""),
        ("hyphenate-limit-chars", "AUTO", "auto"),
        ("hyphenate-limit-chars", "6", "6"),
        ("hyphenate-limit-chars", "6 3", "6 3"),
        ("hyphenate-limit-chars", "6 3 4", "6 3 4"),
        ("hyphenate-limit-chars", "6 3 3", "6 3"),
        ("hyphenate-limit-chars", "6 auto", "6"),
        ("hyphenate-limit-chars", "auto auto", "auto"),
        ("hyphenate-limit-chars", "auto 3 4", "auto 3 4"),
        ("hyphenate-limit-chars", "auto 3 auto", "auto 3 auto"),
        ("hyphenate-limit-chars", "+6 +3", "6 3"),
        ("hyphenate-limit-chars", "0", ""),
        ("hyphenate-limit-chars", "-2", ""),
        ("hyphenate-limit-chars", "6 0", ""),
        ("hyphenate-limit-chars", "6.5", ""),
        ("hyphenate-limit-chars", "6 3 4 5", ""),
        ("hyphenate-limit-chars", "none", ""),
        ("text-align", "Justify", "justify"), ("text-align", "middle", ""),
        ("text-align", "match-parent", "left"), ("text-align", "-webkit-center", "-webkit-center"),
        ("text-align-last", "AUTO", "auto"), ("text-align-last", "match-parent", ""),
        ("text-justify", "inter-word", "inter-word"), ("text-justify", "justify", ""),
        ("text-justify", "Distribute", "inter-character"),
        ("text-transform", "Capitalize", "capitalize"), ("text-transform", "title-case", ""),
        ("text-indent", "0", "0px"), ("text-indent", "-3EM", "-3em"), ("text-indent", "hanging", ""),
        ("text-indent", "Each-Line 5% hanging", "5% hanging each-line"),
        ("text-indent", "hanging 1px hanging", ""), ("text-indent", "calc(1px + 5%)", "calc(1px + 5%)"),
    ])
    func linePropertiesInheritValidValues(property: String, value: String, expected: String) {
        let sheet = StyleSheet("p { \(property): \(value) }", viewportWidth: 100)
        let parent = Node(tag: "p")
        let child = Node(tag: "span")
        let style = sheet.style(for: child, inheriting: sheet.style(for: parent))
        #expect(style[property == "word-wrap" ? "overflow-wrap" : property] ?? "" == expected)
        #expect(StyleSheet.supports("\(property): \(value)") == !expected.isEmpty)
    }

    @Test(arguments: [
        ("-webkit-line-clamp", "3", "3"), ("-webkit-line-clamp", "NONE", "none"),
        ("-webkit-line-clamp", "0", nil), ("-webkit-line-clamp", "1.5", nil),
        ("-webkit-box-orient", "Vertical", "vertical"), ("-webkit-box-orient", "column", nil),
        ("-webkit-box-pack", "justify", "justify"), ("-webkit-box-pack", "stretch", nil),
        ("-webkit-box-align", "baseline", "baseline"), ("-webkit-box-align", "flex-end", nil),
        ("-webkit-box-flex", "1.5", "1.5"), ("-webkit-box-flex", "-1", nil),
        ("-webkit-box-ordinal-group", "2", "2"), ("-webkit-box-ordinal-group", "0", nil),
    ])
    func legacyBoxPropertiesAcceptValidValues(property: String, value: String, expected: String?) {
        let style = StyleSheet("p { \(property): \(value) }", viewportWidth: 100).style(for: Node(tag: "p"))
        #expect(style[property] == expected)
        #expect(StyleSheet.supports("\(property): \(value)") == (expected != nil))
    }

    /// One em is 20px, and one percent of the viewport is 2px.
    @Test(arguments: [
        ("text-indent", "2em", "40px"), ("text-indent", "calc(1em + 4px) hanging", "24px hanging"),
        ("text-indent", "max(1em, 2vw)", "20px"), ("text-indent", "10%", "10%"),
        ("text-indent", "calc(1.5em + 10%) each-line", "calc(30px + 10%) each-line"),
        ("text-indent", "min(1e1vw, 5%)", "min(20px, 5%)"), ("text-indent", "5cqw", "5cqw"),
        ("border-spacing", "2em", "40px"), ("border-spacing", "3px calc(1em + 1vw)", "3px 22px"),
    ])
    func inheritedLengthsAreAbsolute(property: String, value: String, expected: String) {
        var style: ComputedStyle = ["font-size": "20px", property: value]
        absolutizeInheritedLengths(
            in: &style,
            parentFontSize: "10px",
            rootFontSize: "10px",
            viewport: CGSize(width: 200, height: 100)
        )
        #expect(style[property] == expected)
    }

    @Test(arguments: [
        ("cqw", true), ("cqh", true), ("cqi", true), ("cqb", true), ("cqmin", true), ("cqmax", true),
        ("CQW", true), ("cQh", true), ("CqI", true), ("cQb", true), ("CqMin", true), ("CQMAX", true),
        ("calc(100% - 2cQw)", true), ("12.5cqmin", true), ("10CQmAx", true),
        ("ccqw", true), ("cqcqw", true), ("cqmcqw", true), ("cqmicqw", true),
        ("", false), ("c", false), ("cq", false), ("cqm", false), ("cqmi", false),
        ("cqx", false), ("cqma", false), ("cqmid", false), ("cqmad", false),
        ("16px", false), ("100vw", false), ("calc(1rem + 2em)", false),
        ("café", false), ("CQmXd", false), ("100vmin", false), ("vmax", false),
    ])
    func detectsContainerRelativeUnits(value: String, expected: Bool) {
        #expect(isContainerRelative(value) == expected, "Value: \(value)")
    }

    /// CSS Text Decoration 4 §2.6: the components come in any order, and an omitted one resets.
    @Test(arguments: [
        ("underline wavy red 2px", ["underline", "wavy", "red", "2px"]),
        ("10% DOTTED Line-Through UNDERLINE", ["underline line-through", "dotted", nil, "10%"]),
        ("rgb(1 2 3) from-font overline", ["overline", nil, "rgb(1 2 3)", "from-font"]),
        ("none", ["none", nil, nil, nil]), ("dashed", ["none", "dashed", nil, nil]),
        ("var(--line) double", ["overline", "double", nil, nil]),
        ("initial", [nil, nil, nil, nil]),
        // Invalid declarations leave the earlier one in place.
        ("underline none", ["blink", "wavy", "blue", "9px"]),
        ("underline underline", ["blink", "wavy", "blue", "9px"]),
        ("underline solid dotted", ["blink", "wavy", "blue", "9px"]),
        ("underline sample", ["blink", "wavy", "blue", "9px"]),
    ])
    func textDecorationExpandsIntoItsLonghands(value: String, expected: [String?]) {
        let sheet = StyleSheet(
            "p { --line: overline; text-decoration: blink wavy blue 9px; text-decoration: \(value) }",
            viewportWidth: 100
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(["line", "style", "color", "thickness"].map { style["text-decoration-\($0)"] } == expected)
        #expect(style["text-decoration"] == nil)
        // Decorations propagate through boxes instead of inheriting.
        #expect(sheet.style(for: Node(tag: "b"), inheriting: style)["text-decoration-line"] == nil)

        let later = StyleSheet(
            "p { text-decoration: underline; text-decoration-line: line-through }",
            viewportWidth: 100
        )
        #expect(later.style(for: Node(tag: "p"))["text-decoration-line"] == "line-through")
    }

    @Test func insetClipPathRejectsUnsupportedAndMalformedValues() {
        let sheet = StyleSheet(
            """
            div {
                clip-path: content-box inset(2px 15% 4px -1em);
                clip-path: inset(1px, 2px);
                clip-path: inset(2 1px);
                clip-path: inset(calc(2px + 1));
                clip-path: inset(0) margin-box padding-box;
                clip-path: circle(-20px);
            }
            """,
            viewportWidth: 80
        )
        #expect(sheet.style(for: Node(tag: "div"))["clip-path"] == "content-box inset(2px 15% 4px -1em)")
        #expect(StyleSheet.supports("clip-path: inset(0 calc(25% - 2px)) half-border-box"))
        #expect(StyleSheet.supports("clip-path: inset(0 round 4px)"))
        #expect(StyleSheet.supports("clip-path: inset(10px 20px round 4px 8px 12px 16px)"))
        #expect(StyleSheet.supports("clip-path: inset(5% round 10px 20px / 5px 15px 25px)"))
        #expect(StyleSheet.supports("clip-path: inset(0 round 8px/4px)"))
        #expect(StyleSheet.supports("clip-path: padding-box inset(4px round calc(10px / 2) / 25%)"))
        #expect(!StyleSheet.supports("clip-path: inset()"))
        #expect(!StyleSheet.supports("clip-path: inset(0 1px 2px 3px 4px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round)"))
        #expect(!StyleSheet.supports("clip-path: inset(round 4px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round -4px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 4px / -2px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 4px /)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round / 4px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 4px / 4px / 4px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 1px 2px 3px 4px 5px)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 4)"))
        #expect(!StyleSheet.supports("clip-path: inset(0 round 4px round 2px)"))
    }

    @Test(
        "Basic shapes keep their specified form and compute to absolute lengths",
        arguments: [
            (
                "CIRCLE(1em at right 10px top 5px)", "circle(1em at right 10px top 5px)",
                "circle(10px at calc(100% - 10px) 5px)"
            ),
            ("circle(5px at top left) border-box", "circle(5px at left top)", "circle(5px at 0% 0%)"),
            (
                "margin-box ellipse(closest-side 20%)", "ellipse(closest-side 20%) margin-box",
                "ellipse(closest-side 20%) margin-box"
            ),
            (
                "polygon(evenodd,0 0,100% 0,50% 1em)", "polygon(evenodd, 0px 0px, 100% 0px, 50% 1em)",
                "polygon(evenodd, 0px 0px, 100% 0px, 50% 10px)"
            ),
            (
                "path(evenodd,'m1 1h9v9z')", "path(evenodd, \"m 1 1 h 9 v 9 Z\")",
                "path(evenodd, \"M 1 1 H 10 V 10 Z\")"
            ),
            ("rect(1px 90% auto 1em)", "rect(1px 90% auto 1em)", "inset(1px 10% 0% 10px)"),
            (
                "xywh(1px 2px 50% 20px round 3px / 2px)", "xywh(1px 2px 50% 20px round 3px / 2px)",
                "inset(2px calc(50% - 1px) calc(100% - 22px) 1px round 3px / 2px)"
            ),
            (
                "shape(from 0 0,line to right 2em,vline to center,arc by 5px 5px of 3px 4px rotate 20deg cw large,close)",
                "shape(from 0px 0px, line to right 2em, vline to center, "
                    + "arc by 5px 5px of 3px 4px cw large rotate 20deg, close)",
                "shape(from 0px 0px, line to 100% 20px, vline to 50%, "
                    + "arc by 5px 5px of 3px 4px cw large rotate 20deg, close)"
            ),
            (
                "shape(from 0 0, curve by 9px 9px with 1px 2px from start / 3px 4px from end)",
                "shape(from 0px 0px, curve by 9px 9px with 1px 2px / 3px 4px from end)",
                "shape(from 0px 0px, curve by 9px 9px with 1px 2px / 3px 4px from end)"
            ),
        ]
    )
    func basicShapes(source: String, specified: String, computed: String) {
        let sheet = StyleSheet("div { font-size: 10px; clip-path: \(source) }", viewportWidth: 80)
        let style = sheet.style(for: Node(tag: "div"))
        #expect(CSSClipPath(source)?.text == specified)
        let resolved = CSSResolvedStyle(
            style: style,
            viewport: CGSize(width: 80, height: 80),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "clip-path") == computed)
    }

    @Test(
        "Invalid basic shapes and blend modes are not supported",
        arguments: [
            "clip-path: circle(closest-corner)", "clip-path: ellipse(1em)", "clip-path: polygon()",
            "clip-path: polygon(0 0,)", "clip-path: polygon(0 0 0)", "clip-path: path('')",
            "clip-path: path('M0 0x')", "clip-path: path('L1 1')", "clip-path: path()",
            "clip-path: rect(1px 2px 3px)", "clip-path: xywh(1px 2px -3px 4px)",
            "clip-path: shape(from 0 0)", "clip-path: shape(line to 0 0)",
            "clip-path: shape(from 0 0, arc to 1px 1px of 5px small cw small)",
            "clip-path: circle(5px) circle(5px)", "mix-blend-mode: dodge", "isolation: none",
            "mask-image: 1px",
        ]
    )
    func invalidCompositingValues(declaration: String) { #expect(!StyleSheet.supports(declaration)) }

    @Test func maskLonghandLayers() {
        for (name, first, second, invalid) in [
            ("mask-composite", "add", "exclude", "add subtract"),
            ("mask-mode", "match-source", "alpha", "alpha luminance"),
            ("mask-repeat", "repeat-x", "space round", "repeat-y repeat"),
            ("mask-size", "contain", "10px auto", "cover 10px"),
        ] {
            let pair = first + ", " + second
            for value in [first, pair, "inherit", "revert-layer"] {
                #expect(StyleSheet.supports("\(name): \(value)"))
            }
            for value in [
                "bogus", "inherit, inherit", invalid, "\(first),", ",\(first)", "\(first),, \(second)",
                "\(first), bogus",
            ] {
                #expect(!StyleSheet.supports("\(name): \(value)"))
                let sheet = StyleSheet("p { \(name): \(pair); \(name): \(value) }", viewportWidth: 80)
                #expect(sheet.style(for: Node(tag: "p"))[name] == pair, "\(name): \(value)")
            }
        }
        #expect(!StyleSheet.supports("mask-size: 20px -1px"))
        #expect(!StyleSheet.supports("-webkit-mask-size: 20px -1px"))
        #expect(!StyleSheet.supports("-webkit-mask-repeat: round, bogus"))
        #expect(!StyleSheet.supports("-webkit-mask-image: linear-gradient()"))
        #expect(StyleSheet.supports("mask-size: calc(100% - 5px) auto, cover"))
    }

    @Test("The mask shorthand sets each layer")
    func maskLayers() {
        let style = StyleSheet(
            "p { mask: linear-gradient(red, blue) 1px 2px / 3px no-repeat, none content-box }",
            viewportWidth: 80
        ).style(for: Node(tag: "p"))
        #expect(style["mask-image"] == "linear-gradient(red, blue), none")
        #expect(style["-webkit-mask-position-x"] == "1px, 0%")
        #expect(style["-webkit-mask-position-y"] == "2px, 0%")
        #expect(style["mask-size"] == "3px, auto")
        #expect(style["mask-repeat"] == "no-repeat, repeat")
        #expect(style["mask-clip"] == "border-box, content-box")
    }

    @Test func filterSupportsBlurAndDropShadowAndRejectsInvalidSyntax() {
        #expect(StyleSheet.supports("filter: blur()"))
        #expect(StyleSheet.supports("filter: blur(0)"))
        #expect(StyleSheet.supports("filter: blur(4px)"))
        #expect(StyleSheet.supports("filter: blur(0.5em)"))
        #expect(StyleSheet.supports("filter: blur(calc(2px + 1px))"))
        #expect(StyleSheet.supports("filter: drop-shadow(2px 4px)"))
        #expect(StyleSheet.supports("filter: drop-shadow(2px 4px 6px)"))
        #expect(StyleSheet.supports("filter: drop-shadow(-2px 4px 0px red)"))
        #expect(StyleSheet.supports("filter: drop-shadow(rgba(0, 0, 0, 0.5) 2px 4px 6px)"))
        #expect(StyleSheet.supports("filter: drop-shadow(2px 4px 6px rgb(255 0 0 / 50%))"))
        #expect(StyleSheet.supports("filter: drop-shadow(currentcolor 0 4px 8px)"))
        #expect(
            StyleSheet.supports(
                "filter: brightness(150%) blur(2px) drop-shadow(4px 4px 2px rgba(0, 0, 0, 0.5)) grayscale(50%)"
            )
        )

        #expect(!StyleSheet.supports("filter: blur(-2px)"))
        #expect(!StyleSheet.supports("filter: blur(50%)"))
        #expect(!StyleSheet.supports("filter: blur(calc(10% + 2px))"))
        #expect(!StyleSheet.supports("filter: blur(4)"))
        #expect(!StyleSheet.supports("filter: blur(2px 4px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow()"))
        #expect(!StyleSheet.supports("filter: drop-shadow(2px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(2px 4px 6px 8px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(inset 2px 4px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(2px 4px -2px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(10% 20%)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(2px red 4px)"))
        #expect(!StyleSheet.supports("filter: drop-shadow(red 2px 4px blue)"))
    }

    @Test func invalidDeclarationsLeaveThePreviousValueInTheCascade() {
        let sheet = StyleSheet(
            """
            p {
              filter: contrast(2); filter: invert(.25) opacity(-5%);
              width: calc(30% + 2px); width: -7em;
              z-index: 4; z-index: 2.0;
              object-position: bottom 2em left 15%; object-position: bottom 5px;
              object-position: left right; object-position: top 5px left;
              color: blue; color: rgb(0 0 1.e1);
            }
            """,
            viewportWidth: 320
        )
        let values = sheet.style(for: Node(tag: "p"))
        #expect(values["filter"] == "contrast(2)")
        #expect(values["width"] == "calc(30% + 2px)")
        #expect(values["z-index"] == "4")
        #expect(values["object-position"] == "left 15% bottom 2em")
        #expect(values["color"] == "blue")
        #expect(StyleSheet.supports("(margin-left: -7em)"))
        #expect(!StyleSheet.supports("width: -7em"))
        #expect(!StyleSheet.supports("z-index: 2.0"))
    }

    @Test("selectors cascade by origin order, specificity and inline declarations")
    func cascadePrecedence() {
        let root = Node(tag: "body", attributes: ["class": "theme"])
        let item = Node(
            tag: "a",
            attributes: ["id": "home", "class": "nav active", "style": "color: purple"]
        )
        root.append(item)
        let stylesheet = StyleSheet(
            "a { color: red } .nav { color: green } #home { color: blue } body .active { color: orange }",
            viewportWidth: 900
        )
        #expect(stylesheet.style(for: item)["color"] == "purple")
    }

    @Test("important wins over inline normal declarations")
    func importantPrecedence() {
        let node = Node(tag: "div", attributes: ["class": "banner", "style": "display: block"])
        let stylesheet = StyleSheet(".banner { display: none !important }", viewportWidth: 900)
        #expect(stylesheet.style(for: node)["display"] == "none")
    }

    @Test("author declarations override user-agent normal defaults")
    func userAgentOrigin() {
        let link = Node(tag: "a", attributes: ["class": "muted"])
        let stylesheet = StyleSheet(
            author: ".muted { color: inherit }",
            userAgent: "a { color: blue }",
            viewportWidth: 900
        )
        #expect(stylesheet.style(for: link, inheriting: ["color": "black"])["color"] == "black")
    }

    @Test("source order and CSS-wide keywords resolve against inheritance")
    func sourceOrderAndWideKeywords() {
        let parent = Node(tag: "main")
        // The order of class tokens must not break a specificity tie.
        let child = Node(tag: "a", attributes: ["class": "second first"])
        parent.append(child)
        let stylesheet = StyleSheet(
            """
            main { color: purple; font-weight: 700; text-wrap: nowrap pretty }
            a { color: red }
            .first { color: blue; margin: 2px }
            .second { color: green; margin: initial; font-weight: unset; white-space: pre-wrap }
            """,
            viewportWidth: 900
        )
        let inherited = stylesheet.style(for: parent)
        let style = stylesheet.style(for: child, inheriting: inherited)
        #expect(style["color"] == "green")
        #expect(style["margin-left"] == nil)
        #expect(style["font-weight"] == "700")
        #expect(inherited["text-wrap-mode"] == "nowrap")
        #expect(style["text-wrap-mode"] == "wrap")
        #expect(style["white-space-collapse"] == "preserve")
        #expect(style["text-wrap-style"] == "pretty")
        let resetColor = stylesheet.style(
            for: Node(tag: "a", attributes: ["style": "color: initial"]),
            inheriting: inherited
        )
        #expect(resetColor["color"] == "black")
        #expect(
            CSSResolvedStyle(
                style: resetColor,
                viewport: CGSize(width: 900, height: 600),
                rootFontSize: { 16 },
                box: nil
            ).value(for: "color") == "rgb(0, 0, 0)"
        )
        let inheritedColor = stylesheet.style(
            for: Node(tag: "a", attributes: ["style": "color: inherit"]),
            inheriting: inherited
        )
        #expect(inheritedColor["color"] == "purple")
        let unsetColor = stylesheet.style(
            for: Node(tag: "a", attributes: ["style": "color: unset"]),
            inheriting: inherited
        )
        #expect(unsetColor["color"] == "purple")
        let substitutedInitial = stylesheet.style(
            for: Node(tag: "a", attributes: ["style": "color: var(--absent, initial)"]),
            inheriting: inherited
        )
        #expect(substitutedInitial["color"] == "black")
    }

    @Test func allResetsEligiblePropertiesAtItsCascadePosition() {
        let sheet = StyleSheet(
            author: """
                #item { margin-top: 4px }
                .box { direction: rtl; unicode-bidi: isolate; --tone: blue;
                    margin: 8px; all: unset; margin-left: 2px; background-color: var(--tone) }
                span { color: orange; padding: 3px }
                """,
            userAgent: "span { display: block; color: black; border: 1px solid; width: 10px !important }",
            viewportWidth: 320
        )
        let element = Node(tag: "span", attributes: ["class": "box", "id": "item"])
        let style = sheet.style(for: element, inheriting: ["color": "purple", "display": "grid"])
        #expect(style["display"] == nil)
        #expect(style["border-left-style"] == nil)
        #expect(style["padding-top"] == nil)
        #expect(style["margin-top"] == "4px")
        #expect(style["margin-left"] == "2px")
        #expect(style["margin-bottom"] == nil)
        #expect(style["color"] == "purple")
        #expect(style["direction"] == "rtl")
        #expect(style["unicode-bidi"] == "isolate")
        #expect(style["background-color"] == "blue")
        #expect(style["width"] == "10px")
        #expect(style["all"] == nil)
    }

    @Test func inlineAllUsesParentValuesAndRejectsInvalidKeywords() {
        let sheet = StyleSheet("i { color: red !important; display: block }", viewportWidth: 320)
        let parent: ComputedStyle = [
            "color": "purple", "display": "flex", "width": "12px", "letter-spacing": "2px",
        ]
        func style(_ value: String) -> ComputedStyle {
            sheet.style(for: Node(tag: "i", attributes: ["style": "all: " + value]), inheriting: parent)
        }
        let inherited = style("inherit")
        #expect(inherited["width"] == "12px")
        #expect(inherited["display"] == "flex")
        #expect(inherited["color"] == "red")
        let reset = style("initial !important; color: green !important")
        #expect(reset["color"] == "green")
        #expect(reset["letter-spacing"] == nil)
        #expect(style("initial !important")["color"] == "black")
        #expect(style("var(--absent, initial) !important")["color"] == "black")
        #expect(style("unset !important")["color"] == "purple")
        #expect(style("var(--absent, inherit)")["width"] == "12px")
        #expect(style("var(--absent, auto)")["display"] == nil)
        #expect(style("unset initial")["display"] == "block")
        #expect(!StyleSheet.supports("all: none"))
        #expect(StyleSheet.inlineStyle("all: UNSET; all: auto").value(for: "all") == "unset")
    }

    @Test func allRollsBackOriginsAndLayers() {
        let sheet = StyleSheet(
            author: """
                @layer base { a { color: green } }
                @layer next { a { color: blue; all: revert-layer } }
                a { padding: 2px }
                """,
            userAgent: "a { color: purple; padding: 4px }",
            viewportWidth: 320
        )
        func style(_ inline: String) -> ComputedStyle {
            sheet.style(for: Node(tag: "a", attributes: ["style": inline]))
        }
        #expect(style("")["color"] == "green")
        #expect(style("all: revert")["color"] == "purple")
        #expect(style("padding: 8px; all: revert-layer")["padding-top"] == "2px")
    }

    @Test("Relative font weights use the inherited weight before face matching")
    func relativeFontWeights() {
        let sheet = StyleSheet(
            """
            i { --step: LIGHTER; font-weight: var(--step) }
            span { font: var(--step, bolder) 14px serif }
            """,
            viewportWidth: 320
        )
        for (weight, lighter, bolder) in [
            ("72.5", "72.5", "400"), ("349.75", "100", "400"), ("350", "100", "700"),
            ("549.75", "100", "700"), ("550", "400", "900"), ("749.75", "400", "900"),
            ("750", "700", "900"), ("926.5", "700", "926.5"),
        ] {
            let parent: ComputedStyle = ["font-weight": weight]
            #expect(sheet.style(for: Node(tag: "i"), inheriting: parent)["font-weight"] == lighter)
            #expect(sheet.style(for: Node(tag: "span"), inheriting: parent)["font-weight"] == bolder)
        }
    }

    @Test("custom properties inherit and variables use fallbacks")
    func variablesAndInheritance() {
        let parent = Node(tag: "main", attributes: ["class": "site"])
        let child = Node(tag: "a", attributes: ["class": "link"])
        parent.append(child)
        let stylesheet = StyleSheet(
            """
            .site { --Accent: rebeccapurple; --accent: #248; --inherited: var(--Accent); color: var(--ink, #111) }
            .link { --Accent: green; color: var(--inherited); border-color: var(--accent); font-size: var(--missing) }
            """,
            viewportWidth: 900
        )
        let parentStyle = stylesheet.style(for: parent, inheriting: ["font-size": "18px"])
        let childStyle = stylesheet.style(for: child, inheriting: parentStyle)
        #expect(parentStyle["color"] == "#111")
        #expect(parentStyle["--Accent"] == "rebeccapurple")
        #expect(childStyle["color"] == "rebeccapurple")
        #expect(childStyle["border-top-color"] == "#248")
        #expect(childStyle["--accent"] == "#248")
        #expect(childStyle["--Accent"] == "green")
        #expect(childStyle["font-size"] == "18px")
    }

    @Test("environment variables substitute safe-area values and selected fallbacks")
    func environmentVariablesSubstituteBeforePropertyUse() {
        let node = Node(tag: "div", attributes: ["class": "target"])
        let sheet = StyleSheet(
            """
            .target {
              --fallback: env(unknown-env, 12px);
              --invalid: env(unknown-env);
              width: var(--fallback);
              bottom: env(safe-area-inset-bottom);
              margin-left: calc(100px + env(safe-area-inset-top, 50px));
              margin-right: env(safe-area-inset-top 0, 17px);
            }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: node)
        #expect(style["--fallback"] == "12px")
        #expect(style["--invalid"] == nil)
        #expect(style["width"] == "12px")
        #expect(style["bottom"] == "0px")
        #expect(style["margin-left"] == "calc(100px + 0px)")
        #expect(style["margin-right"] == "17px")
    }

    @Test("universal registered properties provide initial values and control inheritance")
    func registeredUniversalProperties() {
        let parent = Node(tag: "section", attributes: ["class": "parent"])
        let child = Node(tag: "div", attributes: ["class": "child"])
        parent.append(child)
        let sheet = StyleSheet(
            """
            @property --shadow {
              syntax: "*";
              inherits: false;
              initial-value: 1px 2px 3px navy, inset 4px 5px 6px maroon;
            }
            @property --ink { syntax: '*'; inherits: true; initial-value: teal; }
            .parent { --shadow: 4px 5px 6px maroon; --ink: purple; }
            .child { box-shadow: var(--shadow); color: var(--ink); }
            """,
            viewportWidth: 320
        )
        let parentStyle = sheet.style(for: parent)
        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        #expect(parentStyle["--shadow"] == "4px 5px 6px maroon")
        #expect(childStyle["box-shadow"] == "1px 2px 3px navy, inset 4px 5px 6px maroon")
        #expect(childStyle["color"] == "purple")
    }

    @Test("registered properties apply CSS-wide keywords and later valid registrations")
    func registeredPropertyCascade() {
        let parent = Node(tag: "section", attributes: ["class": "parent"])
        let inherited = Node(tag: "div", attributes: ["class": "inherit"])
        let initial = Node(tag: "div", attributes: ["class": "initial"])
        let reset = Node(tag: "div", attributes: ["class": "reset"])
        parent.append(inherited)
        parent.append(initial)
        parent.append(reset)
        let sheet = StyleSheet(
            """
            @property --tone { syntax: "<color>"; inherits: true; initial-value: red; }
            @property --tone { syntax: "*"; inherits: false; initial-value: teal; }
            .parent { --tone: purple; }
            .inherit { --tone: inherit; color: var(--tone); }
            .initial { --tone: initial; color: var(--tone); }
            .reset { --tone: unset; color: var(--tone); }
            """,
            viewportWidth: 320
        )
        let parentStyle = sheet.style(for: parent)
        #expect(sheet.style(for: inherited, inheriting: parentStyle)["color"] == "purple")
        #expect(sheet.style(for: initial, inheriting: parentStyle)["color"] == "teal")
        #expect(sheet.style(for: reset, inheriting: parentStyle)["color"] == "teal")
    }

    @Test("typed registered properties validate values, normalize zero lengths, and control inheritance")
    func registeredTypedProperties() {
        let parent = Node(tag: "section", attributes: ["class": "parent"])
        let child = Node(tag: "div", attributes: ["class": "child"])
        let invalid = Node(tag: "div", attributes: ["class": "invalid"])
        parent.append(child)
        parent.append(invalid)
        let sheet = StyleSheet(
            """
            @property --offset { syntax: "<length>"; inherits: false; initial-value: 0; }
            @property --alpha { syntax: "<percentage>"; inherits: false; initial-value: 100%; }
            @property --stop { syntax: "<length-percentage>"; inherits: true; initial-value: 50%; }
            @property --accent { syntax: "<color>"; inherits: false; initial-value: red; }
            @property --turn { syntax: "<angle>"; inherits: false; initial-value: 0; }
            @property --size { syntax: "<length> | auto"; inherits: false; initial-value: auto; }
            .parent {
              --offset: 4px;
              --stop: 25%;
              --accent: purple;
              width: calc(1px + var(--offset));
            }
            .child {
              --ring: inset 0 0 0 calc(1px + var(--offset)) var(--accent);
              box-shadow: var(--ring);
              color: var(--accent);
              opacity: var(--alpha);
              left: var(--stop);
              width: var(--size);
              --angle-out: var(--turn);
            }
            .invalid {
              --offset: not-a-length;
              --stop: invalid-token;
              --bad-source: not-a-color;
              --accent: var(--bad-source);
              width: calc(2px + var(--offset));
              left: var(--stop);
              color: var(--accent);
            }
            """,
            viewportWidth: 320
        )
        let parentStyle = sheet.style(for: parent)
        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        let invalidStyle = sheet.style(for: invalid, inheriting: parentStyle)
        #expect(parentStyle["width"] == "calc(1px + 4px)")
        #expect(childStyle["box-shadow"] == "inset 0 0 0 calc(1px + 0px) rgb(255, 0, 0)")
        #expect(childStyle["color"] == "rgb(255, 0, 0)")
        #expect(childStyle["opacity"] == "100%")
        #expect(childStyle["left"] == "25%")
        #expect(childStyle["width"] == "auto")
        #expect(childStyle["--angle-out"] == "0deg")
        #expect(invalidStyle["width"] == "calc(2px + 0px)")
        #expect(invalidStyle["left"] == "25%")
        #expect(invalidStyle["color"] == "rgb(255, 0, 0)")
    }

    @Test("registered properties compute calculations and hand on the color of the declaring element")
    func registeredCalculations() {
        let sheet = StyleSheet(
            """
            @property --turn { syntax: "<angle>"; inherits: true; initial-value: calc(1turn / 4); }
            @property --wait { syntax: "<time>"; inherits: true; initial-value: 0s; }
            @property --count { syntax: "<integer>"; inherits: true; initial-value: 0; }
            @property --share { syntax: "<percentage>+"; inherits: true; initial-value: 0%; }
            @property --tone { syntax: "<color>"; inherits: true; initial-value: black; }
            @property --raw { syntax: "*"; inherits: true; }
            section { --wait: calc(1s * 2 + 500ms); --count: calc(5 / 2); --share: calc(5% * 2) 1%;
                --ink: light-dark(red, lime); --tone: var(--ink); --raw: light-dark(red, lime);
                rotate: var(--turn) }
            div { color-scheme: dark; background-color: var(--tone); color: var(--raw) }
            p { --wait: calc(1px * 2); --tone: light-dark(red, lime); color-scheme: dark }
            """,
            viewportWidth: 320
        )
        let section = sheet.style(for: Node(tag: "section"))
        #expect(section["rotate"] == "90deg")
        #expect(section["--wait"] == "2.5s")
        #expect(section["--count"] == "3")
        #expect(section["--share"] == "10% 1%")
        let div = sheet.style(for: Node(tag: "div"), inheriting: section)
        #expect(div["background-color"] == "rgb(255, 0, 0)")
        #expect(div["color"] == "lime")
        let p = sheet.style(for: Node(tag: "p"), inheriting: section)
        #expect(p["--wait"] == "2.5s")
        #expect(p["--tone"] == "rgb(0, 255, 0)")
    }

    @Test("invalid and initial-less registrations leave normal variables usable")
    func invalidAndMissingRegisteredProperties() {
        let parent = Node(tag: "section", attributes: ["class": "parent"])
        let child = Node(tag: "div", attributes: ["class": "child"])
        parent.append(child)
        let sheet = StyleSheet(
            """
            @property --unknown-type { syntax: "<unknown>"; inherits: false; initial-value: red; }
            @property --relative-initial { syntax: "<length>"; inherits: false; initial-value: 1em; }
            @property --typed-no-initial { syntax: "<color>"; inherits: false; }
            @property --missing-inherits { syntax: "*"; initial-value: red; }
            @property--not-a-rule { syntax: "*"; inherits: false; initial-value: red; }
            @property --optional { syntax: "*"; inherits: false; }
            .parent {
              --unknown-type: purple;
              --relative-initial: 12px;
              --typed-no-initial: green;
              --missing-inherits: navy;
              --not-a-rule: olive;
            }
            .child {
              color: var(--unknown-type);
              width: var(--relative-initial);
              caret-color: var(--typed-no-initial);
              outline-color: var(--missing-inherits);
              background-color: var(--not-a-rule);
              border-color: var(--optional, teal);
            }
            """,
            viewportWidth: 320
        )
        let childStyle = sheet.style(for: child, inheriting: sheet.style(for: parent))
        #expect(childStyle["color"] == "purple")
        #expect(childStyle["width"] == "12px")
        #expect(childStyle["caret-color"] == "green")
        #expect(childStyle["outline-color"] == "navy")
        #expect(childStyle["background-color"] == "olive")
        #expect(childStyle["border-top-color"] == "teal")
    }

    @Test("conditional property registrations change with the viewport")
    func conditionalRegisteredProperties() {
        let parent = Node(tag: "section", attributes: ["class": "parent"])
        let child = Node(tag: "div", attributes: ["class": "child"])
        parent.append(child)
        let css = """
            @property --accent { syntax: "*"; inherits: false; initial-value: teal; }
            @media (max-width: 500px) {
              @property --accent { syntax: "*"; inherits: true; initial-value: navy; }
            }
            .parent { --accent: purple; }
            .child { color: var(--accent); }
            """
        let narrow = StyleSheet(css, viewportWidth: 500)
        let wide = narrow.resized(to: 501)
        #expect(narrow.mediaChanges(at: 501))
        #expect(narrow.style(for: child, inheriting: narrow.style(for: parent))["color"] == "purple")
        #expect(wide.style(for: child, inheriting: wide.style(for: parent))["color"] == "teal")
    }

    @Test("media rules select the configured viewport")
    func mediaQueries() {
        let node = Node(tag: "div", attributes: ["class": "layout"])
        let narrow = StyleSheet(
            ".layout { display:grid } @media (max-width: 700px) { .layout { display:block } }",
            viewportWidth: 700
        )
        let wide = StyleSheet(
            ".layout { display:grid } @media (max-width: 700px) { .layout { display:block } }",
            viewportWidth: 701
        )
        #expect(narrow.style(for: node)["display"] == "block")
        #expect(wide.style(for: node)["display"] == "grid")
    }

    @Test("supports rules apply only when their condition holds", arguments: [400.0, 600.0])
    func supportsRules(viewportWidth: Double) {
        let sheet = StyleSheet(
            """
            p { display: none; color: red; float: left; visibility: visible }
            @supports (display: grid) { p { display: grid } }
            @supports not (display: grid) { p { color: blue } }
            @supports (no-such-property: 1) or ((color: green) and selector(a > b)) { p { color: green } }
            @media (min-width: 500px) { @supports (float: right) { p { float: right } } }
            @supports (unknown) { p { visibility: hidden } }
            @supports display: grid { p { visibility: collapse } }
            p { @supports not (unknown) { margin-left: 3px } }
            """,
            viewportWidth: viewportWidth
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["display"] == "grid")
        #expect(style["color"] == "green")
        #expect(style["float"] == (viewportWidth > 500 ? "right" : "left"))
        #expect(style["visibility"] == "visible")
        #expect(style["margin-left"] == "3px")
        #expect(StyleSheet.supports("(display: grid) and (not (selector(:unknown-pseudo)))"))
        #expect(!StyleSheet.supports("(display: grid) and (color: red) or (float: left)"))
    }

    @Test("supports font-format(), font-tech(), and at-rule() evaluate honestly")
    func supportsLevel5Functions() {
        for format in ["truetype", "opentype", "collection", "woff", "woff2", "WOFF2", "/*c*/ woff2"] {
            #expect(StyleSheet.supports("font-format(\(format))"), "\(format)")
        }
        for format in [
            "embedded-opentype", "svg", "woff2-variations", "unknown", "'woff2'", "\"opentype\"",
            "woff2, opentype", "woff2 extra", "wo/*c*/ff2", "",
        ] {
            #expect(!StyleSheet.supports("font-format(\(format))"), "\(format)")
        }

        for tech in [
            "features-opentype", "features-aat", "variations", "color-colrv0", "color-COLRv0",
            "color-sbix", "color-svg",
        ] {
            #expect(StyleSheet.supports("font-tech(\(tech))"), "\(tech)")
        }
        for tech in [
            "color-colrv1", "features-graphite", "palettes", "incremental", "unknown",
            "'variations'", "variations, features-opentype", "",
        ] {
            #expect(!StyleSheet.supports("font-tech(\(tech))"), "\(tech)")
        }

        for rule in [
            "@import", "@namespace", "@layer", "@media", "@MEDIA", "@container", "@supports",
            "@scope", "@starting-style", "@font-face", "@keyframes", "@-webkit-keyframes", "@property",
            "@position-try",
        ] {
            #expect(StyleSheet.supports("at-rule(\(rule))"), "\(rule)")
        }
        for rule in [
            "@charset", "@page", "@unknown",
            "media", "@ media", "@media; foo: bar", "@", "\"@media\"", "",
        ] {
            #expect(!StyleSheet.supports("at-rule(\(rule))"), "\(rule)")
        }

        #expect(StyleSheet.supports("font-format(woff2) and font-tech(variations) and at-rule(@layer)"))
        #expect(StyleSheet.supports("font-format(svg) or at-rule(@container)"))
        #expect(StyleSheet.supports("not (font-format('woff2'))"))
        #expect(StyleSheet.supports("not at-rule(@page)"))
        #expect(!StyleSheet.supports("font-format(woff2) and at-rule(@page)"))

        let sheet = StyleSheet(
            """
            p { color: red; background-color: white; border-top-style: none; }
            @supports font-format(woff2) and font-tech(variations) { p { color: green; } }
            @supports at-rule(@container) and (not font-tech(palettes)) { p { background-color: blue; } }
            @supports at-rule(@position-try) or font-format(embedded-opentype) {
                p { border-top-style: solid; }
            }
            """,
            viewportWidth: 640
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["color"] == "green")
        #expect(style["background-color"] == "blue")
        #expect(style["border-top-style"] == "solid")
    }

    @Test("@position-try keeps only valid descriptors and the last rule of a name per viewport")
    func positionTryRules() {
        let sheet = StyleSheet(
            """
            @position-try --a { top: 1px; inset-inline-start: 2px; block-size: 3px; position-area: top;
                color: red; width: 5px !important; position-area: nonsense; margin: 4px; }
            @position-try --a { left: 9px; justify-self: anchor-center; }
            @position-try --wide { top: 7px }
            @media (min-width: 800px) { @position-try --wide { top: 8px } }
            @position-try nodash { top: 1px }
            @position-try --b { bogus: 1; }
            """,
            viewportWidth: 640
        )
        #expect(
            sheet.positionTryRules["--a"]?.declarations == ["left": "9px", "justify-self": "anchor-center"]
        )
        #expect(sheet.positionTryRules["--wide"]?.declarations == ["top": "7px"])
        #expect(sheet.positionTryRules["nodash"] == nil)
        #expect(sheet.positionTryRules["--b"]?.declarations == [:])
        #expect(sheet.resized(to: 900).positionTryRules["--wide"]?.declarations == ["top": "8px"])

        let single = StyleSheet(
            """
            @position-try --x { top: 1px; inset-inline-start: 2px; block-size: 3px; margin: 4px;
                color: red; width: 5px !important; position-area: nonsense; position-area: top; }
            """,
            viewportWidth: 640
        )
        #expect(
            single.positionTryRules["--x"]?.declarations == [
                "top": "1px", "left": "2px", "height": "3px", "margin-top": "4px",
                "margin-right": "4px", "margin-bottom": "4px", "margin-left": "4px", "position-area": "top",
            ]
        )
    }

    @Test("grid placement shorthands cascade as line longhands")
    func gridPlacementShorthands() {
        let sheet = StyleSheet(
            """
            .a { grid-row-start: 3; grid-area: 1 / 2 }
            .b { grid-area: main }
            .c { grid-area: 2 / main / span 2; grid-column-end: 4 }
            .d { grid-column: 1 / -1; grid-row: auto }
            .e { grid-area: 1 / 2 / 3 / 4 / 5; grid-row: 1 / 2 / 3 }
            """,
            viewportWidth: 320
        )
        func lines(_ name: String) -> [String?] {
            let style = sheet.style(for: Node(tag: "b", attributes: ["class": name]))
            return ["grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end"].map {
                style[$0]
            }
        }
        #expect(lines("a") == ["1", "2", "auto", "auto"])
        #expect(lines("b") == ["main", "main", "main", "main"])
        #expect(lines("c") == ["2", "main", "span 2", "4"])
        #expect(lines("d") == ["auto", "1", "auto", "-1"])
        #expect(lines("e").allSatisfy { $0 == nil || $0 == "auto" })
        let gaps = StyleSheet(
            ".a { grid-gap: 4px 8px } .b { grid-row-gap: 10px; grid-column-gap: 12px }",
            viewportWidth: 320
        )
        let firstGap = gaps.style(for: Node(tag: "b", attributes: ["class": "a"]))
        let secondGap = gaps.style(for: Node(tag: "b", attributes: ["class": "b"]))
        #expect(firstGap["row-gap"] == "4px" && firstGap["column-gap"] == "8px")
        #expect(secondGap["row-gap"] == "10px" && secondGap["column-gap"] == "12px")
    }

    @Test(
        "Alignment shorthands set a value for each axis",
        arguments: [
            ("content", "center", "center", "center"),
            ("content", "SPACE-between Right", "space-between", "right"),
            ("content", "safe center unsafe end", "safe center", "unsafe end"),
            ("content", "first baseline", "baseline", "start"),
            ("content", "auto", nil, nil),
            ("content", "left", nil, nil),
            ("content", "center baseline", nil, nil),
            ("content", "center end start", nil, nil),
            ("items", "stretch", "stretch", "stretch"),
            ("items", "last baseline center", "last baseline", "center"),
            ("items", "center left legacy", "center", "legacy left"),
            ("items", "auto", nil, nil),
            ("self", "auto end", "auto", "end"),
            ("self", "center legacy", nil, nil),
            ("self", "center inherit", nil, nil),
        ] as [(String, String, String?, String?)]
    )
    func alignmentShorthands(name: String, value: String, align: String?, justify: String?) {
        let sheet = StyleSheet("b { place-\(name): \(value) }", viewportWidth: 320)
        let style = sheet.style(for: Node(tag: "b"))
        #expect([style["align-\(name)"], style["justify-\(name)"]] == [align, justify])
        #expect(StyleSheet.supports("(place-\(name): \(value))") == (align != nil))
    }

    /// The expected values are rows, columns, areas and, for `grid`, flow, automatic rows and columns.
    @Test(
        "grid and grid-template set tracks, areas and automatic placement",
        arguments: [
            ("grid-template: none", ["none", "none", "none"]),
            (
                "grid-template: [a] 10px / repeat(2, [b] 1FR) [c]",
                ["[a] 10px", "repeat(2, [b] 1fr) [c]", "none"]
            ),
            (
                "grid-template: [w] 'a a' 10px [x] [y] 'b ...' [z] / 1fr minmax(0,2fr)",
                ["[w] 10px [x y] auto [z]", "1fr minmax(0, 2fr)", "\"a a\" \"b .\""]
            ),
            ("grid-template: 'a'20px'b'", ["20px auto", "none", "\"a\" \"b\""]),
            ("grid: 10px / 20%", ["10px", "20%", "none", "row", "auto", "auto"]),
            ("grid: auto-flow / 1fr 1fr", ["none", "1fr 1fr", "none", "row", "auto", "auto"]),
            ("grid: dense auto-flow 5px 6px / none", ["none", "none", "none", "dense", "5px 6px", "auto"]),
            ("grid: 10px / auto-flow dense 5px", ["10px", "none", "none", "column dense", "auto", "5px"]),
            ("--t: auto-flow; grid: var(--t) / 1fr", ["none", "1fr", "none", "row", "auto", "auto"]),
            ("grid: inherit", ["none", "none", "none", "row", "auto", "auto"]),
        ]
    )
    func gridShorthands(css: String, expected: [String]) {
        let names = [
            "grid-template-rows", "grid-template-columns", "grid-template-areas", "grid-auto-flow",
            "grid-auto-rows", "grid-auto-columns",
        ]
        let sheet = StyleSheet("b { grid-auto-rows: 9px; \(css) }", viewportWidth: 320)
        let style = sheet.style(for: Node(tag: "b"))
        let initial = ["none", "none", "none", "row", "auto", "auto"]
        let values = zip(names, initial).map { style[$0] ?? $1 }
        #expect(Array(values.prefix(expected.count)) == expected)
        if expected.count == 3 { #expect(values[4] == "9px") }
    }

    @Test(
        "Invalid grid shorthands are dropped",
        arguments: [
            "10px", "10px / 20px / 30px", "-1px / 1fr", "minmax(1fr, 2px) / 1fr", "repeat(0, 1px) / 1fr",
            "[a] / 1fr", "[a] [b] 1px / 1fr", "repeat(auto-fill, 1fr) / 1px",
            "repeat(auto-fit, 1px) 1fr / 1px",
            "'a b' 'c'", "'a b' 'b a'", "'a' / repeat(2, 1px)", "''", "auto-flow", "dense / 1px",
            "auto-flow / auto-flow", "auto-flow [a] 1px / 1px", "[span] 1px / 1px", "none none",
        ]
    )
    func invalidGridShorthands(value: String) {
        #expect(!StyleSheet.supports("(grid: \(value))"))
    }

    @Test("Unlayered declarations take precedence and expand box shorthands")
    func unlayeredShorthands() {
        let node = Node(tag: "section", attributes: ["class": "card"])
        let stylesheet = StyleSheet(
            "@layer reset { .card { margin: 1px 2px; color: red } } .card { color: blue; padding: 3px 4px 5px; border: 1px solid black; gap: 6px 7px; inset-inline: 8px 9px }",
            viewportWidth: 900
        )
        let style = stylesheet.style(for: node)
        #expect(style["color"] == "blue")
        #expect(style["padding-top"] == "3px")
        #expect(style["padding-right"] == "4px")
        #expect(style["padding-bottom"] == "5px")
        #expect(style["padding-left"] == "4px")
        #expect(style["border-style"] == "solid")
        #expect(style["border-width"] == "1px")
        #expect(style["border-color"] == "black")
        #expect(style["row-gap"] == "6px")
        #expect(style["column-gap"] == "7px")
        #expect(style["left"] == "8px")
        #expect(style["right"] == "9px")
    }

    @Test("outline shorthand expands and CSS-wide keywords clear its longhands")
    func outlineShorthand() {
        let node = Node(tag: "button")
        let styled = StyleSheet(
            "button { outline: thin solid currentColor; outline-offset: 2px }",
            viewportWidth: 400
        )
        let style = styled.style(for: node)
        #expect(style["outline-width"] == "thin")
        #expect(style["outline-style"] == "solid")
        #expect(style["outline-color"] == "currentColor")
        #expect(style["outline-offset"] == "2px")

        let variable = StyleSheet(
            "button { --ring: 2px solid blue; outline: var(--ring) }",
            viewportWidth: 400
        )
        #expect(variable.style(for: node)["outline-style"] == "solid")
        #expect(variable.style(for: node)["outline-width"] == "2px")
        #expect(variable.style(for: node)["outline-color"] == "blue")

        let reset = StyleSheet(
            "button { outline: solid red } button { outline: initial }",
            viewportWidth: 400
        )
        #expect(reset.style(for: node)["outline-style"] == nil)
        #expect(reset.style(for: node)["outline-width"] == nil)
        #expect(reset.style(for: node)["outline-color"] == nil)
    }

    @Test("Layer order follows first declaration and reverses for important declarations")
    func layerOrder() {
        let name = String(repeating: "group.", count: 70) + "end"
        let layered = StyleSheet("@layer \(name) { p { color: red } }", viewportWidth: 320)
        #expect(layered.style(for: Node(tag: "p"))["color"] == "red")
        let sheet = StyleSheet(
            """
            @layer base {
              @layer first, second;
              @layer second { p { color: navy !important; border-color: blue !important } }
              @layer first { p { color: teal !important; border-color: red !important } }
              p { color: gold !important; background: red }
            }
            @layer late, base;
            @layer late { p { color: maroon !important; background: blue } }
            p { color: black !important }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["color"] == "teal")
        #expect(style["background-color"] == "blue")
        #expect(style["border-top-color"] == "red")
        let inline = Node(tag: "p", attributes: ["style": "color: purple !important"])
        #expect(sheet.style(for: inline)["color"] == "purple")

        // Empty declarations still establish precedence. Named layers from separate
        // sheets reopen their original slots, while anonymous layers remain distinct.
        let sources = [
            "@layer base.first, base.last, theme; @layer { p { top: 1px !important } }",
            "@layer theme { p { color: teal } } @layer base.last { p { width: 3px !important } }",
            """
            @layer base { @layer first { p { width: 7px !important; color: navy } } }
            @layer { p { top: 2px !important } }
            """,
        ]
        let parsed = sources.map { StyleSheet.parseAuthorSheet($0, viewportWidth: 320) }
        let target = Node(tag: "p")
        let initial = StyleSheet(authorSheets: parsed, userAgent: "", viewportWidth: 320).style(for: target)
        #expect(initial["color"] == "teal")
        #expect(initial["width"] == "7px")
        #expect(initial["top"] == "1px")
        let reordered = StyleSheet(
            authorSheets: [parsed[1], parsed[2], parsed[0]],
            userAgent: "",
            viewportWidth: 320
        ).style(for: target)
        #expect(reordered["color"] == "navy")
        #expect(reordered["width"] == "3px")
        #expect(reordered["top"] == "2px")
    }

    @Test(
        "Imports are valid only before other rules",
        arguments: [
            ("@charset 'utf-8'; @layer base, top; @import 'a'; @import url(b) screen;", ["a", "b"]),
            ("<!-- @import/**/url( \"a;b\" )layer; --> @import\"c\"", ["a;b", "c"]),
            ("@unknown { p {} } $ { } @import bad; @import 'a';", ["a"]),
            ("p {} @import 'a';", []),
            ("@media print {} @import 'a';", []),
            ("@namespace url(x); @import 'a';", []),
            ("@import 'a'; @layer base; @import 'b';", ["a"]),
            ("@layer base { @import 'a'; }", []),
            ("@import 'a' { } p {}", []),
        ]
    )
    func importPlacement(css: String, urls: [String]) {
        #expect(ImportPrelude(css: css).imports.map(\.url) == urls)
        #expect(ImportPrelude.hasImports(in: css) == !urls.isEmpty)
    }

    @Test(
        "ImportPrelude fast-reject and mayRevertLayer follow ASCII case-insensitivity",
        arguments: [
            ("p { color: red; }", false, false),
            ("@media screen { p { color: red; } }", false, false),
            ("@IMPORT 'a.css';", true, false),
            ("@/*comment*/import 'a.css';", false, false),
            ("p { color: revert-layer; }", false, false),
            ("p { color: revert-layer !important; }", false, true),
            ("p { color: ReVeRt-LaYeR !important; }", false, true),
            ("p { color: VAR(--x) !important; }", false, true),
            ("p { padding: Env(safe-area-inset-top) !important; }", false, true),
            ("p { color: red !important; }", false, false),
            ("p { color: \\72 evert-layer !important; }", false, true),
            ("p { content: '\u{212A}var('; color: red !important; }", false, true),
            ("p { content: '\u{017F}var'; color: red !important; }", false, false),
        ]
    )
    func importPreludeFastPaths(css: String, hasImports: Bool, mayRevertLayer: Bool) {
        let prelude = ImportPrelude(css: css)
        #expect(ImportPrelude.hasImports(in: css) == hasImports)
        #expect(!prelude.imports.isEmpty == hasImports)
        #expect(prelude.mayRevertLayer == mayRevertLayer)
    }

    @Test("Imported rules take the layer, conditions and position of their import")
    func importedRulesFollowTheirImport() throws {
        func style(_ css: String, _ sheets: [String: String], width: Double = 320) throws -> ComputedStyle {
            try importing(css, sheets, width: width).style(for: Node(tag: "p"))
        }
        let red = "p { color: red }"
        let blue = "p { color: blue }"
        // Position, then layer order. Unlayered rules win over any layer.
        #expect(try style("@import 'a'; @import 'b';", ["a": red, "b": blue])["color"] == "blue")
        #expect(try style("@import 'a'; p { color: teal }", ["a": red])["color"] == "teal")
        #expect(try style("@import 'a'; @import 'b' layer;", ["a": red, "b": blue])["color"] == "red")
        #expect(
            try style(
                "@layer x, y; @import 'a' layer(y); @import 'b' LAYER( x );",
                ["a": red, "b": blue]
            )["color"] == "red"
        )
        // A nested sheet's layers stay inside the layer of its import.
        #expect(
            try style(
                "@import 'a' layer(outer); @layer outer.inner { p { color: teal } }",
                ["a": "@layer inner { p { color: red; width: 2px } } @layer last { p { color: blue } }"]
            )["color"] == "blue"
        )
        // A failed sheet still establishes its layer. An unsupported import does not.
        let layers = "@layer late { p { color: red } } @layer early { p { color: blue } }"
        #expect(try style("@import 'a' layer(early); " + layers, [:])["color"] == "red")
        #expect(
            try style("@import 'a' layer(early) supports(unknown-property: 1); " + layers, [:])["color"]
                == "blue"
        )
        // Conditions combine with those inside the imported sheet.
        let conditional = "@import 'a' supports(display: block) (min-width: 400px);"
        let nested = "@media (max-width: 600px) { p { color: red } }"
        #expect(
            try [300.0, 500, 700].map { try style(conditional, ["a": nested], width: $0)["color"] } == [
                nil, "red", nil,
            ]
        )
        #expect(try style("@import 'a' layer(a b);", ["a": red])["color"] == nil)
        // Without loaded sheets, imports are ignored.
        let ignored = StyleSheet.parseAuthorSheet("@import 'a' layer(early); " + layers, viewportWidth: 320)
        #expect(
            StyleSheet(authorSheets: [ignored], userAgent: "", viewportWidth: 320)
                .style(for: Node(tag: "p"))["color"] == "blue"
        )
    }

    @Test("Repeated and circular imports keep the occurrences that decide the cascade")
    func repeatedImports() throws {
        func color(_ css: String, _ sheets: [String: String]) throws -> String? {
            try importing(css, sheets).style(for: Node(tag: "p"))["color"]
        }
        let normal = ["a": "p { color: red }", "b": "p { color: blue }"]
        let important = normal.mapValues { $0.replacingOccurrences(of: " }", with: " !important }") }
        #expect(try color("@import 'a'; @import 'b'; @import 'a';", normal) == "red")
        // The first occurrence orders a named layer.
        let named = "@import 'a' layer(x); @import 'b' layer(y); @import 'a' layer(x);"
        #expect(try color(named, normal) == "blue")
        // Each anonymous layer is distinct, and important declarations reverse their order.
        let anonymous = "@import 'a' layer; @import 'b' layer; @import 'a' layer;"
        #expect(try color(anonymous, normal) == "red")
        #expect(try color(anonymous, important) == "red")
        // The last occurrence inside each anonymous layer decides that layer.
        #expect(
            try color(
                "@import 'c' layer; @import 'a' layer;",
                important.merging(["c": "@import 'a'; @import 'b'; @import 'a';"]) { $1 }
            ) == "red"
        )
        // A middle anonymous layer wins when an important revert-layer rolls back later layers.
        #expect(
            try color(
                "@import 'a' layer; @import 'b' layer; @import 'a' layer; @import 'c' layer; @import 'a' layer;",
                [
                    "a": "p { color: red }",
                    "b": "p { color: blue }",
                    "c": "p { color: revert-layer !important }",
                ]
            ) == "red"
        )
        // Multiple important revert-layer sheets preserve each preceding middle occurrence.
        #expect(
            try color(
                "@import 'a' layer; @import 'b' layer; @import 'a' layer; @import 'c' layer; @import 'a' layer; @import 'd' layer; @import 'a' layer;",
                [
                    "a": "p { color: red }",
                    "b": "p { color: blue }",
                    "c": "p { color: var(--missing, revert-layer) !important }",
                    "d": "p { top: 1px }",
                ]
            ) == "red"
        )
        // Mixing anonymous and named layers at each of 30 levels allows 2^30 distinct layer paths.
        var mixedChain = Dictionary(
            uniqueKeysWithValues: (0..<30).map {
                (
                    "\($0)",
                    "@import '\($0 + 1)' layer; @import '\($0 + 1)' layer(x); p { top: \($0)px !important; left: \($0)px }"
                )
            }
        )
        mixedChain["30"] = "p { top: 30px !important; left: 30px }"
        let mixedStyle = try importing(mixedChain["0"]!, mixedChain).style(for: Node(tag: "p"))
        #expect(mixedStyle["top"] == "30px")
        #expect(mixedStyle["left"] == "0px")
        // Same 30-level mixed chain remains bounded even when every sheet contains revert-layer !important.
        var revertChain = Dictionary(
            uniqueKeysWithValues: (0..<30).map {
                (
                    "\($0)",
                    "@import '\($0 + 1)' layer; @import '\($0 + 1)' layer(x); p { color: revert-layer !important }"
                )
            }
        )
        revertChain["30"] = "p { color: red }"
        #expect(try color(revertChain["0"]!, revertChain) == "red")
        // Isolated layers opened in only one pass still keep their opposite-pass descendants.
        #expect(
            try color(
                "@import 'a' layer; @import 'b' layer; @import 'a' layer;",
                [
                    "a": "@import 'x'; @import 'y'; @import 'x';",
                    "b": "p { color: green !important }",
                    "x": "p { color: red !important }",
                    "y": "p { color: blue !important }",
                ]
            ) == "red"
        )
        #expect(
            try color(
                "@import 'a' layer; @import 'b' layer; @import 'a' layer;",
                [
                    "a": "@import 'x'; @import 'y'; @import 'x';",
                    "b": "p { color: blue }",
                    "x": "@import 'r' layer(one);",
                    "y": "@import 'g' layer(two);",
                    "r": "p { color: red }",
                    "g": "p { color: green }",
                ]
            ) == "green"
        )
        // Named layers shared with @layer statements or unlayered imports are not isolated.
        #expect(
            try color(
                "@layer x; @import 'b' layer(y); @import 'a' layer; @import 'a' layer(x); @import 'a' layer;",
                [
                    "a": "p { color: red !important }",
                    "b": "p { color: blue !important }",
                ]
            ) == "red"
        )
        #expect(
            try color(
                "@import 'b'; @import 'a' layer; @import 'a' layer(x); @import 'a' layer;",
                [
                    "b": "@import 'c' layer(x);",
                    "c": "p { color: blue !important }",
                    "a": "p { color: red !important }",
                ]
            ) == "red"
        )
        // A reopened named layer merges sublayer declarations across distinct sheets.
        #expect(
            try color(
                "@import '1' layer(a); @import '2' layer(b); @import '3' layer(a);",
                [
                    "1": "@import 'z' layer(m); @import 'r' layer(n); @import 'y' layer(n);",
                    "2": "@import 'y' layer(z);",
                    "3": "@import 'y' layer(m);",
                    "z": "",
                    "r": "p { color: red !important }",
                    "y": "p { color: blue !important }",
                ]
            ) == "blue"
        )
        // Two anonymous layers at each of 30 levels allow 2^30 distinct layers.
        var chain = Dictionary(
            uniqueKeysWithValues: (0..<30).map {
                (
                    "\($0)",
                    "@import '\($0 + 1)' layer; @import '\($0 + 1)' layer; p { top: \($0)px !important }"
                )
            }
        )
        chain["30"] = "p { top: 30px !important }"
        #expect(try importing(chain["0"]!, chain).style(for: Node(tag: "p"))["top"] == "30px")
        // A cycle ends at an enclosing sheet. The import of 'b' alone still reaches 'a'.
        #expect(
            try color(
                "@import 'a'; @import 'b' layer(x); @import 'a'; p { color: teal !important }",
                ["a": "@import 'b' layer(x); " + important["a"]!, "b": "@import 'a';"]
            ) == "red"
        )
        // Every sheet that imports all the others allows factorially many chains.
        let names = (0..<12).map { "s\($0)" }
        let imports = names.map { "@import '\($0)';" }.joined()
        let mutual = Dictionary(
            uniqueKeysWithValues: names.map { ($0, imports + "p { top: \($0.count)px }") }
        )
        #expect(try importing(imports, mutual).style(for: Node(tag: "p"))["top"] == "3px")
    }

    @Test("Import chains need no native stack and stop when cancelled")
    func deepImports() async throws {
        let depth = 2_000
        let sheets = (0...depth).map { level in
            ImportGraph.Sheet(
                ImportPrelude(css: level == depth ? "" : "@import 'next';"),
                addresses: [level],
                targets: level == depth ? [] : [level + 1]
            )
        }
        let graph = ImportGraph(sheets)
        let (sequence, order) = try graph.sequence(of: 0)
        #expect(order == Array((1...depth).reversed()))
        let parsed = order.map { StyleSheet.parseAuthorSheet("p { width: \($0)px }", viewportWidth: 320) }
        let sheet = StyleSheet.parseAuthorSheet("", imports: (sequence, parsed), viewportWidth: 320)
        let style = StyleSheet(authorSheets: [sheet], userAgent: "", viewportWidth: 320)
        #expect(style.style(for: Node(tag: "p"))["width"] == "1px")

        await #expect(throws: CancellationError.self) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try graph.sequence(of: 0)
            }.value
        }
    }

    /// Resolves the imports of a sheet by name. A name without a sheet fails to load.
    private func importing(
        _ css: String,
        _ sheets: [String: String],
        width: Double = 320
    ) throws -> StyleSheet {
        let names = sheets.keys.sorted()
        let sources = [css] + names.map { sheets[$0]! }
        let graph = ImportGraph(
            sources.enumerated().map { index, source in
                let prelude = ImportPrelude(css: source)
                return ImportGraph.Sheet(
                    prelude,
                    addresses: [index],
                    targets: prelude.imports.map { names.firstIndex(of: $0.url).map { $0 + 1 } }
                )
            }
        )
        let (sequence, order) = try graph.sequence(of: 0)
        let parsed = order.map { StyleSheet.parseAuthorSheet(sources[$0], viewportWidth: 320) }
        let owner = StyleSheet.parseAuthorSheet(css, imports: (sequence, parsed), viewportWidth: 320)
        return StyleSheet(authorSheets: [owner], userAgent: "", viewportWidth: width)
    }

    @Test("descendant, child, attribute, ID, class and tag selectors")
    func selectors() {
        let root = Node(tag: "article", attributes: ["class": "article-content"])
        let container = Node(tag: "div")
        let link = Node(tag: "a", attributes: ["id": "post", "class": "tag external", "href": "/post"])
        root.append(container)
        container.append(link)
        let stylesheet = StyleSheet(
            "article > a { color: red } article .tag[href='/post']#post { color: teal }",
            viewportWidth: 900
        )
        #expect(stylesheet.style(for: link)["color"] == "teal")
    }

    @Test("font and background shorthands produce useful longhands")
    func fontAndBackground() {
        let node = Node(tag: "h1")
        let stylesheet = StyleSheet(
            "h1 { font: italic 700 16px/1.5 Helvetica, Arial; background: #123 linear-gradient(red, blue) }",
            viewportWidth: 900
        )
        let style = stylesheet.style(for: node)
        #expect(style["font-style"] == "italic")
        #expect(style["font-weight"] == "700")
        #expect(style["font-size"] == "16px")
        #expect(style["line-height"] == "1.5")
        #expect(style["font-family"] == "Helvetica, Arial")
        #expect(style["background-color"] == "#123")
    }

    @Test("layered background substitution respects longhands and invalid overrides")
    func layeredBackgrounds() {
        let layered = StyleSheet(
            """
            .surface {
              --layers: url(a.svg) left top / 20px 30px no-repeat fixed content-box,
                        linear-gradient(red, blue) center / cover repeat-y local padding-box border-box;
              background: var(--layers) gold;
              background: url(invalid.svg) sideways / 1px;
            }
            """,
            viewportWidth: 900
        )
        .style(for: Node(tag: "div", attributes: ["class": "surface"]))
        #expect(layered["background-image"] == "url(a.svg), linear-gradient(red, blue)")
        #expect(layered["background-position-x"] == "left, center")
        #expect(layered["background-position-y"] == "top, center")
        #expect(layered["background-size"] == "20px 30px, cover")
        #expect(layered["background-repeat"] == "no-repeat, repeat-y")
        #expect(layered["background-attachment"] == "fixed, local")
        #expect(layered["background-origin"] == "content-box, padding-box")
        #expect(layered["background-clip"] == "content-box, border-box")
        #expect(layered["background-color"] == "gold")
    }

    @Test("logical geometry resolves to physical horizontal LTR properties")
    func logicalGeometry() {
        let node = Node(tag: "div", attributes: ["class": "panel"])
        let stylesheet = StyleSheet(
            ".panel { inline-size: 12rem; block-size: 5rem; min-inline-size: 2rem; max-block-size: 8rem; margin-inline: 1px 2px; padding-block-start: 3px; padding-inline-end: 4px; inset-block-start: 5px; inset-inline-end: 6px }",
            viewportWidth: 900
        )
        let style = stylesheet.style(for: node)
        #expect(style["width"] == "12rem")
        #expect(style["height"] == "5rem")
        #expect(style["min-width"] == "2rem")
        #expect(style["max-height"] == "8rem")
        #expect(style["margin-left"] == "1px")
        #expect(style["margin-right"] == "2px")
        #expect(style["padding-top"] == "3px")
        #expect(style["padding-right"] == "4px")
        #expect(style["top"] == "5px")
        #expect(style["right"] == "6px")
    }

    @Test("logical borders and border zero reset all physical sides")
    func logicalBordersAndZeroReset() {
        let node = Node(tag: "div", attributes: ["class": "panel"])
        let stylesheet = StyleSheet(
            ".panel { border: 0; border-inline: 2px solid red; border-block-start: 3px dashed blue; border-inline-end-color: green }",
            viewportWidth: 900
        )
        let style = stylesheet.style(for: node)
        #expect(style["border-left-width"] == "2px")
        #expect(style["border-left-style"] == "solid")
        #expect(style["border-left-color"] == "red")
        #expect(style["border-right-width"] == "2px")
        #expect(style["border-right-color"] == "green")
        #expect(style["border-top-width"] == "3px")
        #expect(style["border-top-style"] == "dashed")
        #expect(style["border-top-color"] == "blue")
        #expect(style["border-bottom-width"] == "0")
        #expect(style["border-bottom-style"] == "none")

        let twoSide = StyleSheet(
            """
            .sides {
                --b: 3px solid red;
                --w: 2px 6px;
                border-inline: var(--b);
                border-inline-width: var(--w);
                border-inline-style: solid dashed;
                border-inline-color: navy teal;
                border-block-width: 4px 8px;
                border-block-style: dotted;
                border-block-color: orange purple;
                border-block-start: var(--b);
                border-inline-width: 1px 2px 3px;
                border-block-color: 10px;
                border-inline-style: auto;
                border-inline: bogus;
            }
            """,
            viewportWidth: 900
        ).style(for: Node(tag: "div", attributes: ["class": "sides"]))
        #expect(twoSide["border-left-width"] == "2px")
        #expect(twoSide["border-right-width"] == "6px")
        #expect(twoSide["border-left-style"] == "solid")
        #expect(twoSide["border-right-style"] == "dashed")
        #expect(twoSide["border-left-color"] == "navy")
        #expect(twoSide["border-right-color"] == "teal")
        #expect(twoSide["border-top-width"] == "3px")
        #expect(twoSide["border-top-style"] == "solid")
        #expect(twoSide["border-top-color"] == "red")
        #expect(twoSide["border-bottom-width"] == "8px")
        #expect(twoSide["border-bottom-style"] == "dotted")
        #expect(twoSide["border-bottom-color"] == "purple")

        let parent: ComputedStyle = [
            "border-left-width": "5px", "border-right-width": "7px",
            "border-top-style": "solid", "border-bottom-style": "dashed",
            "border-top-color": "green", "border-bottom-color": "blue",
        ]
        let keywords = StyleSheet(
            """
            .kw {
                border-inline: 2px solid red;
                border-inline: initial;
                border-inline-width: inherit;
                border-block-style: unset;
                border-block-color: inherit;
                border-block-end: 9px solid black;
                border-block-end: revert;
            }
            """,
            viewportWidth: 900
        )
        let kwStyle = keywords.style(
            for: Node(tag: "div", attributes: ["class": "kw"]),
            inheriting: parent
        )
        #expect(kwStyle["border-left-width"] == "5px")
        #expect(kwStyle["border-right-width"] == "7px")
        #expect(kwStyle["border-left-style"] == nil)
        #expect(kwStyle["border-left-color"] == nil)
        #expect(kwStyle["border-top-style"] == nil)
        #expect(kwStyle["border-top-color"] == "green")
        #expect(kwStyle["border-bottom-style"] == nil)
        #expect(kwStyle["border-bottom-color"] == nil)
        #expect(kwStyle["border-bottom-width"] == nil)
        let blockColorInherit = keywords.style(
            for: Node(
                tag: "div",
                attributes: ["style": "border-block-color: inherit"]
            ),
            inheriting: parent
        )
        #expect(blockColorInherit["border-top-color"] == "green")
        #expect(blockColorInherit["border-bottom-color"] == "blue")

        #expect(StyleSheet.supports("border-inline: 3px solid red"))
        #expect(StyleSheet.supports("border-inline: var(--b)"))
        #expect(StyleSheet.supports("border-inline: initial"))
        #expect(StyleSheet.supports("border-inline-width: 2px 4px"))
        #expect(StyleSheet.supports("border-block-style: solid dashed"))
        #expect(StyleSheet.supports("border-block-color: red blue"))
        #expect(!StyleSheet.supports("border-inline: bogus"))
        #expect(!StyleSheet.supports("border-inline-width: 1px 2px 3px"))
        #expect(!StyleSheet.supports("border-inline-width: 50%"))
        #expect(!StyleSheet.supports("border-inline-style: auto"))
        #expect(!StyleSheet.supports("border-block-color: 10px"))
    }

    @Test("function-heavy compact shorthands retain each value")
    func compactFunctionShorthands() {
        let node = Node(tag: "div", attributes: ["class": "hero"])
        let stylesheet = StyleSheet(
            ".hero { padding:clamp(1rem,2vw,3rem)clamp(2rem,3vw,4rem); font:700 clamp(1rem,2vw,3rem)/.95 var(--display-font, sans-serif) }",
            viewportWidth: 900
        )
        let style = stylesheet.style(for: node, inheriting: ["--display-font": "Variable Test Face"])
        #expect(style["padding-top"] == "clamp(1rem,2vw,3rem)")
        #expect(style["padding-left"] == "clamp(2rem,3vw,4rem)")
        #expect(style["font-weight"] == "700")
        #expect(style["font-size"] == "clamp(1rem,2vw,3rem)")
        #expect(style["line-height"] == ".95")
        #expect(style["font-family"] == "Variable Test Face")

        let reset = StyleSheet("p { font: 17px system-ui }", viewportWidth: 320)
            .style(
                for: Node(tag: "p"),
                inheriting: ["line-height": "1", "font-style": "italic", "font-weight": "700"]
            )
        #expect(reset["line-height"] == "normal")
        #expect(reset["font-weight"] == "400")
        #expect(reset["font-style"] == "normal")
    }
    @Test("Only evaluated references participate in custom property cycles")
    func variableCyclesTerminateAndUseFallback() {
        let sheet = StyleSheet(
            """
            div {
              --a: var(--b, navy); --b: var(--a, olive);
              --ok: var(--a, teal); --safe: var(--ok, var(--safe));
              --loop: var(--missing, var(--loop, green));
              --empty: var(--missing,); --literal: "var(--literal)";
              color: VAR(--loop, red); content: var(--literal);
            }
            """,
            viewportWidth: 400
        )
        let style = sheet.style(for: Node(tag: "div"))
        #expect(style["--a"] == nil)
        #expect(style["--b"] == nil)
        #expect(style["--safe"] == "teal")
        #expect(style["--loop"] == nil)
        #expect(style["--empty"] == "")
        #expect(style["content"] == #""var(--literal)""#)
        #expect(style["color"] == "red")

        // Each entry point traverses the two overlapping cycles in a different order.
        let links = [
            "--base": "var(--up) var(--side)",
            "--up": "var(--base, 5px)",
            "--side": "var(--up, 7px)",
            "--outside": "var(--side, 9px)",
        ]
        for entry in links.keys {
            var resolver = CustomPropertyResolver(values: links)
            _ = resolver.resolve(entry)
            #expect(resolver.resolve("--side") == nil)
            #expect(resolver.resolve("--outside") == "9px")
        }
    }

    @Test("custom-property substitution preserves adjacent token boundaries")
    func customPropertySubstitutionSeparatesRetokenizedValues() {
        var resolver = CustomPropertyResolver(values: [
            "--part": "x", "--many": String(repeating: "var(--part) ", count: 150),
        ])
        #expect(resolver.resolve("--many") == String(repeating: "x ", count: 150))
        let node = Node(tag: "div", attributes: ["class": "sample"])
        let sheet = StyleSheet(
            """
            .sample {
              --word: north; --number: 12; --unit: px; --symbol: /;
              --combined: var(--word)var(--number); --dimension: var(--number)var(--unit);
              --comment: var(--symbol)*; --string: 'north'var(--word); --hash: #;
              --hash-number: var(--hash)var(--number); --hash-percent: var(--hash)12%;
              --arrow-left: -; --arrow-right: >; --arrow: var(--arrow-left)var(--arrow-right);
            }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: node)

        #expect(style["--combined"] == "north/**/12")
        #expect(style["--dimension"] == "12/**/px")
        #expect(style["--comment"] == "//**/*")
        #expect(style["--string"] == "'north'north")
        #expect(style["--hash-number"] == "#/**/12")
        #expect(style["--hash-percent"] == "#/**/12%")
        #expect(style["--arrow"] == "-/**/>")
    }

    @Test("custom-property substitution ignores var-like text in comments and strings")
    func customPropertySubstitutionKeepsLexicalContexts() {
        var resolver = CustomPropertyResolver(
            values: [
                "--value": "b",
                "--leading-comment": "a/* interior */var(--value)",
                "--trailing-comment": "var(--trailing-value)b",
                "--trailing-value": "a/* interior */",
                "--quoted": "'var(--value)'",
                "--commented": "/* var(--value) */ z",
            ]
        )

        #expect(resolver.resolve("--leading-comment") == "a/**/b")
        #expect(resolver.resolve("--trailing-comment") == "a/**/b")
        #expect(resolver.resolve("--quoted") == "'var(--value)'")
        #expect(resolver.resolve("--commented") == "/* var(--value) */ z")
    }

    @Test("property-level revert and revert-layer preserve earlier lower-origin and lower-layer winners")
    func propertyLevelRevertFallsBackPastPriorAuthorRulesAndLayers() {
        let sheet = StyleSheet(
            author: """
                @layer base, theme;
                @layer base { a { padding-top: 4px; color: green } }
                @layer theme { a { padding-top: 9px; padding-top: revert-layer } }
                a { color: orange; margin-top: 8px }
                a.reset { color: revert; margin-top: revert }
                """,
            userAgent: "a { color: navy }",
            viewportWidth: 800
        )
        let link = Node(tag: "a", attributes: ["class": "reset"])
        let style = sheet.style(for: link, inheriting: ["color": "gray"])
        #expect(style["color"] == "navy")
        #expect(style["padding-top"] == "4px")
        #expect(style["margin-top"] == nil)

        // When no user-agent rule declares an inherited property, author revert inherits from parent.
        let noUA = StyleSheet(
            author: "p { color: red } p.reset { color: revert }",
            userAgent: "",
            viewportWidth: 800
        )
        let paragraph = Node(tag: "p", attributes: ["class": "reset"])
        #expect(noUA.style(for: paragraph, inheriting: ["color": "teal"])["color"] == "teal")

        // CSS Cascade 5 §6.5. Only revert counts SVG presentation attributes as author declarations.
        for (keyword, fill, stroke) in [
            ("revert", "navy", nil), ("revert-layer", "red", "red"), ("revert-rule", "red", "red"),
        ] as [(String, String, String?)] {
            for value in [keyword, "var(--none, \(keyword))"] {
                let shapes = StyleSheet(
                    author: "rect { fill: \(value); stroke: \(value) }",
                    userAgent: "rect { fill: navy }",
                    viewportWidth: 800
                )
                let rect = Node(tag: "rect", namespace: .svg, attributes: ["fill": "red", "stroke": "red"])
                let style = shapes.style(for: rect)
                #expect(style["fill"] == fill, "\(value)")
                #expect(style["stroke"] == stroke, "\(value)")
            }
        }
    }

    @Test(
        "revert-rule rolls back to the next lower declaration of another style rule",
        arguments: [
            // Every declaration and selector of the rule is ignored, not only the last one.
            ("a { color: green } a { color: red; color: revert-rule }", "green"),
            ("a { color: green } a, .item { color: red; color: REVERT-RULE }", "green"),
            // Cascade order decides which rule comes next, not source order.
            ("a { color: red } .item.item { color: revert-rule } .item { color: green }", "green"),
            ("a { color: green } a { color: revert-rule } a { color: revert-rule }", "green"),
            ("a { color: revert-rule !important } a { color: green }", "green"),
            // It stays in the layer when that has another rule, unlike revert-layer.
            ("@layer { a { color: red } } @layer { a { color: green } a { color: revert-rule } }", "green"),
            ("@layer { a { color: green } } @layer { a { color: red; color: revert-rule } }", "green"),
            (
                """
                @layer { a { color: green } }
                @layer { a { color: red } a { color: revert-layer } }
                @layer { a { color: revert-rule } }
                """, "green"
            ),
            // Without another author rule, continue with the user agent.
            ("a { color: red; color: revert-rule }", "navy"),
            ("a { color: green } a { color: red; all: revert-rule }", "green"),
            (
                "a { color: green } a { color: red; all: var(--none, revert-rule) }",
                "green"
            ),
        ]
    )
    func revertRuleSkipsTheStyleRule(css: String, expected: String) {
        let sheet = StyleSheet(author: css, userAgent: "a { color: navy }", viewportWidth: 800)
        let link = Node(tag: "a", attributes: ["class": "item"])
        #expect(sheet.style(for: link, inheriting: ["color": "gray"])["color"] == expected)
    }

    @Test func revertRuleCoversInlineShorthandAndCustomProperties() {
        let sheet = StyleSheet(
            author: """
                a { padding: 1px 2px; --size: 3px }
                a { padding: 9px; padding: revert-rule; --size: 4px; --size: revert-rule }
                a { margin-top: var(--size) }
                """,
            userAgent: "",
            viewportWidth: 800
        )
        let link = Node(tag: "a", attributes: ["style": "margin-top: 7px; margin-top: revert-rule"])
        let style = sheet.style(for: link)
        #expect(style["padding-top"] == "1px")
        #expect(style["padding-left"] == "2px")
        #expect(style["--size"] == "3px")
        #expect(style["margin-top"] == "3px")
        #expect(StyleSheet.supports("color: revert-rule"))
        #expect(StyleSheet.supports("margin: revert-rule"))
        #expect(StyleSheet.inlineStyle("color: Revert-Rule").value(for: "color") == "revert-rule")
    }

    /// revert-layer can return to an important declaration of a lower layer. If that one
    /// reverts its rule, each depends on the other and the property is unset.
    @Test func revertCyclesAreUnset() {
        let sheet = StyleSheet(
            author: """
                @layer base { a { color: red; margin-top: 5px } }
                @layer first { a { color: revert-rule !important; margin-top: revert-rule !important } }
                @layer second { a { color: revert-layer; margin-top: revert-layer } }
                """,
            userAgent: "",
            viewportWidth: 800
        )
        let style = sheet.style(for: Node(tag: "a"), inheriting: ["color": "green", "margin-top": "9px"])
        #expect(style["color"] == "green")
        #expect(style["margin-top"] == nil)
    }

    @Test(
        "a CSS-wide keyword produced by substitution acts as if it were declared",
        arguments: [
            ("inherit", "teal", "8px", "outer"),
            ("initial", "black", nil, nil),
            ("unset", "teal", nil, "outer"),
            ("revert", "navy", "1px", "outer"),
            ("revert-layer", "olive", "2px", "low"),
            ("revert-rule", "green", "3px", "near"),
        ] as [(String, String?, String?, String?)]
    )
    func substitutedWideKeywords(keyword: String, color: String?, padding: String?, custom: String?) {
        let parent: ComputedStyle = ["color": "teal", "padding-top": "8px", "--text": "outer"]
        // Use a var() fallback, an env() fallback and a custom property chain.
        for value in [
            "var(--none, \(keyword))", "env(none, \(keyword) )", "var(--none, var(--none, \(keyword)))",
        ] {
            let sheet = StyleSheet(
                author: """
                    @layer low { a { color: olive; padding: 2px; --text: low } }
                    a { color: green; padding: 3px; --text: near }
                    a { color: red; color: \(value); padding: \(value); --text: \(value); --copy: var(--text) }
                    """,
                userAgent: "a { color: navy; padding: 1px }",
                viewportWidth: 800
            )
            let style = sheet.style(for: Node(tag: "a"), inheriting: parent)
            #expect(style["color"] == color)
            #expect(style["padding-top"] == padding)
            #expect(style["--text"] == custom)
            #expect(style["--copy"] == custom)
        }
    }

    @Test func substitutedRollbackContinuesThroughPendingDeclarations() {
        let sheet = StyleSheet(
            author: """
                a { --step: 6px; color: green; margin: 1px }
                a { color: var(--none, revert-rule); margin: var(--step) }
                a { color: revert-rule; margin-top: var(--none, revert-rule) }
                a { color: env(none, revert-rule); margin: var(--none, revert-rule) }
                """,
            userAgent: "",
            viewportWidth: 800
        )
        let style = sheet.style(for: Node(tag: "a"))
        #expect(style["color"] == "green")
        #expect(style["margin-top"] == "6px")
        #expect(style["margin-left"] == "6px")
    }

    @Test("CSSOM serialization round-trips ::slotted, ::part, and @container rules")
    func cssomRoundTripsSlottedPartAndContainerRules() {
        let source = """
            ::slotted(:is([closed], [closed="true"])) { display: none; }
            x-widget::part(action primary):hover { color: red; }
            @container card (min-width: 400px) {
                .body { padding-top: 12px; }
            }
            @container panel {
                .body { margin-left: 6px; }
            }
            @layer high, low;
            @layer low { .body { color: blue; } }
            @supports (color: red) { @layer high { .body { color: red; } } }
            @supports (unknown: 1) { .body { color: green; } }
            """
        let rules = StyleSheet.cssRules(in: source, viewportWidth: 800)
        #expect(
            rules.map(\.kind) == [
                .style, .style, .container, .container, .layerStatement, .layerBlock, .supports, .supports,
            ]
        )
        #expect(rules[0].selectorText == "::slotted(:is([closed], [closed=\"true\"]))")
        #expect(rules[1].selectorText == "x-widget::part(action primary):hover")
        #expect(rules[2].kind == .container)
        #expect(rules[2].containerName == "card")
        #expect(rules[2].containerQuery == "(min-width: 400px)")
        #expect(rules[2].children.count == 1)
        #expect(rules[3].kind == .container)
        #expect(rules[3].containerName == "panel")
        #expect(rules[3].containerQuery == "")
        #expect(rules[3].selectorText == "panel")
        #expect(rules[3].cssText == "@container panel {\n  .body { margin-left: 6px; }\n}")

        // Reserializing (as CSSStyleSheet.replaceSync() does) preserves every rule for the cascade.
        let roundTripped = rules.map(\.cssText).joined(separator: "\n")
        let reparsed = StyleSheet(roundTripped, viewportWidth: 800)
        let body = Node(tag: "div", attributes: ["class": "body"])
        let wideCard = [ContainerSnapshot(names: ["card"], width: 500, height: nil)]
        let narrowCard = [ContainerSnapshot(names: ["card"], width: 300, height: nil)]
        let namedPanel = [ContainerSnapshot(names: ["panel"], width: nil, height: nil)]
        #expect(reparsed.style(for: body, containers: wideCard)["padding-top"] == "12px")
        #expect(reparsed.style(for: body, containers: narrowCard)["padding-top"] == nil)
        #expect(reparsed.style(for: body, containers: namedPanel)["margin-left"] == "6px")
        #expect(reparsed.style(for: body, containers: wideCard)["margin-left"] == nil)
        #expect(reparsed.style(for: body)["color"] == "blue")
    }

    @Test("@container queries evaluate named, range, axis-specific, and nested rules")
    func containerQueriesEvaluateNamesRangesAndAxes() {
        let sheet = StyleSheet(
            """
            .item { color: black; }
            @container (min-width: 500px) { .item { color: green; } }
            @container outer (height >= 300px) { .item { background-color: blue; } }
            @container (300px <= inline-size <= 700px) {
                .item {
                    padding-top: 8px;
                    @container (orientation: landscape) { margin-top: 4px; }
                }
            }
            """,
            viewportWidth: 800
        )
        let item = Node(tag: "div", attributes: ["class": "item"])
        let inlineOnly = ContainerSnapshot(names: ["inner"], width: 520, height: nil)
        let outerSize = ContainerSnapshot(names: ["outer"], width: 800, height: 400)

        // Nearest inline container satisfies width/inline-size; outer size container satisfies height & orientation.
        let style = sheet.style(for: item, containers: [inlineOnly, outerSize])
        #expect(style["color"] == "green")
        #expect(style["background-color"] == "blue")
        #expect(style["padding-top"] == "8px")
        #expect(style["margin-top"] == "4px")

        // Without any size container, height and orientation queries do not match.
        let inlineStyle = sheet.style(for: item, containers: [inlineOnly])
        #expect(inlineStyle["color"] == "green")
        #expect(inlineStyle["background-color"] == nil)
        #expect(inlineStyle["margin-top"] == nil)

        // Name-only queries match normal containers, and unknown/missing axes obey Kleene logic.
        #expect(ContainerQuery("none") == nil)
        #expect(ContainerQuery("not") == nil)
        #expect(ContainerQuery("initial") == nil)
        let kleeneSheet = StyleSheet(
            """
            @container panel { .item { border-top-width: 2px; } }
            @container (min-width: 400px) or (min-height: 900px) { .item { border-right-width: 3px; } }
            @container (min-width: 900px) or (min-height: 900px) { .item { border-bottom-width: 4px; } }
            @container (min-width: 400px) and (unknown-feature) { .item { border-left-width: 5px; } }
            @container not (unknown-feature) { .item { outline-width: 6px; } }
            @container not ((max-width: 200px) and (min-height: 900px)) { .item { margin-left: 7px; } }
            @container (unknown-feature) or (min-width: 400px) { .item { margin-right: 8px; } }
            """,
            viewportWidth: 800
        )
        let normalPanel = ContainerSnapshot(names: ["panel"], width: nil, height: nil)
        let normalStyle = kleeneSheet.style(for: item, containers: [normalPanel])
        #expect(normalStyle["border-top-width"] == "2px")
        #expect(normalStyle["border-right-width"] == nil)
        #expect(normalStyle["margin-right"] == nil)

        let inlineKleene = kleeneSheet.style(for: item, containers: [inlineOnly])
        #expect(inlineKleene["border-top-width"] == nil)
        #expect(inlineKleene["border-right-width"] == "3px")
        #expect(inlineKleene["border-bottom-width"] == nil)
        #expect(inlineKleene["border-left-width"] == nil)
        #expect(inlineKleene["outline-width"] == nil)
        #expect(inlineKleene["margin-left"] == "7px")
        #expect(inlineKleene["margin-right"] == "8px")
        #expect(!StyleSheet.supports("(unknown-feature: 1)"))
        #expect(StyleSheet.supports("not (unknown-fn(1))"))
    }

    @Test("@container queries evaluate math functions, font-relative units, and negative lengths")
    func containerQueriesEvaluateMathAndNegativeLengths() {
        let sheet = StyleSheet(
            """
            @container (min-width: calc(100px + 10em)) { .a { color: green; } }
            @container (max-width: min(350px, 20rem)) { .b { color: blue; } }
            @container (calc(5em + 5rem) <= inline-size <= clamp(200px, 15em, 400px)) { .c { color: teal; } }
            @container (min-width: -10px) { .d { color: lime; } }
            @container (max-width: -1px) { .e { color: red; } }
            @container not (max-width: -1px) { .f { color: navy; } }
            @container (min-width: calc(10px + 50%)) { .g { color: red; } }
            @container not (min-width: calc(10px + 50%)) { .h { color: red; } }
            """,
            viewportWidth: 800
        )
        let match = ContainerSnapshot(names: [], width: 300, height: nil, fontSize: 20)
        // container fontSize = 20, rootFontSize = 16:
        // calc(100px + 10em) = 300px; min(350px, 20rem) = 320px;
        // calc(5em + 5rem) = 180px; clamp(200px, 15em, 400px) = 300px.
        func color(_ cls: String) -> String? {
            sheet.style(for: Node(tag: "div", attributes: ["class": cls]), containers: [match])["color"]
        }
        #expect(color("a") == "green")
        #expect(color("b") == "blue")
        #expect(color("c") == "teal")
        #expect(color("d") == "lime")
        #expect(color("e") == nil)
        #expect(color("f") == "navy")
        #expect(color("g") == nil)
        #expect(color("h") == nil)
    }

    @Test("@container lengths use the viewport and the selected container's ancestors on each axis")
    func containerQueryLengthBases() {
        let sheet = StyleSheet(
            """
            @container panel (width: 50cqw) and (height: 50cqh) { div { color: blue } }
            @container panel (width > calc(30vw + 10px)) { div { margin-top: 2px } }
            @container panel (height < 40vh) { div { margin-left: 3px } }
            @container panel not (width > calc(10vw + 10%)) { div { width: 1px } }
            """,
            viewportWidth: 800,
            viewportHeight: 600
        )
        let node = Node(tag: "div")
        let panel = ContainerSnapshot(names: ["panel"], width: 300, height: 200)
        let inline = ContainerSnapshot(names: [], width: 600, height: nil)
        let outer = ContainerSnapshot(names: [], width: 700, height: 400)
        let snapshots = [panel, inline, outer]
        let initial = sheet.style(for: node, containers: snapshots)
        #expect(initial["color"] == "blue")
        #expect(initial["margin-top"] == "2px")
        #expect(initial["margin-left"] == "3px")
        #expect(initial["width"] == nil)
        let resized = sheet.resized(to: CGSize(width: 1200, height: 400))
        let updated = resized.style(for: node, containers: snapshots)
        #expect(updated["color"] == "blue")
        #expect(updated["margin-top"] == nil)
        #expect(updated["margin-left"] == nil)

        let fallback = sheet.resized(to: CGSize(width: 600, height: 400))
        #expect(sheet.style(for: node, containers: [panel])["color"] == nil)
        #expect(fallback.style(for: node, containers: [panel])["color"] == "blue")

        // With only a viewport width, min/max across both axes remain unknown
        // unless ancestors supply both sizes.
        let widthOnly = StyleSheet(
            """
            @container (width > 10vmin) { div { margin-top: 1px } }
            @container (width > 10cqmax) { div { margin-left: 1px } }
            """,
            viewportWidth: 800
        )
        let unknown = widthOnly.style(for: node, containers: [panel])
        #expect(unknown["margin-top"] == nil)
        #expect(unknown["margin-left"] == nil)
        #expect(widthOnly.style(for: node, containers: snapshots)["margin-left"] == "1px")
    }

    @Test("@container style() queries check custom property existence, value, casing, booleans, and names")
    func containerStyleQueriesEvaluateCustomProperties() {
        let sheet = StyleSheet(
            """
            @container style(--theme: dark) { .eq { color: white; } }
            @container style(--theme:   dark  ) { .ws { background-color: black; } }
            @container style(--empty: ) { .empty-eq { padding-top: 2px; } }
            @container style(--flag) { .exists { display: block; } }
            @container style(--empty) { .empty-exists { margin-top: 3px; } }
            @container style(--missing) { .missing { color: red; } }
            @container style(--Theme: Dark) { .case-match { border-top-width: 1px; } }
            @container style(--theme: Dark) { .case-val-miss { border-right-width: 2px; } }
            @container style(--Theme: dark) { .case-name-miss { border-bottom-width: 3px; } }
            @container not style(--theme: light) { .neg-outer { outline-width: 4px; } }
            @container style(not (--theme: light)) { .neg-inner { margin-left: 5px; } }
            @container style((--theme: dark) and (--flag)) { .and-inner { margin-right: 6px; } }
            @container style((--theme: light) or (--flag)) { .or-inner { padding-left: 7px; } }
            @container style(--theme: dark) and style(--flag) { .and-outer { padding-right: 8px; } }
            @container style(--theme: light) or style(--flag) { .or-outer { padding-bottom: 9px; } }
            @container STYLE(--Theme: Dark) AND (MIN-WIDTH: 400PX) { .mixed-upper { border-left-width: 10px; } }
            @container style(--phrase: black and white) { .value-and { z-index: 11; } }
            @container style(--ratio: 16:9) { .value-colon { z-index: 12; } }
            @container card style(--theme: light) { .named { color: teal; } }
            @container style(--theme: dark) and (min-width: 400px) { .mixed { color: green; } }
            @container style(--theme: dark) and style(color: red) { .unknown-and { color: red; } }
            @container style(--theme: dark) or style(color: red) { .unknown-or { color: lime; } }
            @container not style(color: red) { .unknown-not { color: red; } }
            """,
            viewportWidth: 800
        )

        let inner = ContainerSnapshot(
            names: [],
            width: nil,
            height: nil,
            customProperties: [
                "--theme": "dark",
                "--flag": "1",
                "--empty": "",
                "--Theme": "Dark",
                "--phrase": "black and white",
                "--ratio": "16:9",
            ]
        )
        let card = ContainerSnapshot(
            names: ["card"],
            width: 500,
            height: nil,
            customProperties: ["--theme": "light"]
        )
        let wideDark = ContainerSnapshot(
            names: [],
            width: 500,
            height: nil,
            customProperties: ["--theme": "dark", "--Theme": "Dark"]
        )

        func prop(_ cls: String, _ name: String, in containers: [ContainerSnapshot]) -> String? {
            sheet.style(for: Node(tag: "div", attributes: ["class": cls]), containers: containers)[name]
        }

        // Direct unnamed style container (width: nil, height: nil) satisfies pure style() queries.
        #expect(prop("eq", "color", in: [inner, card]) == "white")
        #expect(prop("ws", "background-color", in: [inner, card]) == "black")
        #expect(prop("empty-eq", "padding-top", in: [inner, card]) == "2px")
        #expect(prop("exists", "display", in: [inner, card]) == "block")
        #expect(prop("empty-exists", "margin-top", in: [inner, card]) == "3px")
        #expect(prop("missing", "color", in: [inner, card]) == nil)

        // Custom property names and values are case-sensitive.
        #expect(prop("case-match", "border-top-width", in: [inner]) == "1px")
        #expect(prop("case-val-miss", "border-right-width", in: [inner]) == nil)
        #expect(prop("case-name-miss", "border-bottom-width", in: [inner]) == nil)

        // Boolean not/and/or both inside style(...) and across outer terms.
        #expect(prop("neg-outer", "outline-width", in: [inner]) == "4px")
        #expect(prop("neg-inner", "margin-left", in: [inner]) == "5px")
        #expect(prop("and-inner", "margin-right", in: [inner]) == "6px")
        #expect(prop("or-inner", "padding-left", in: [inner]) == "7px")
        #expect(prop("and-outer", "padding-right", in: [inner]) == "8px")
        #expect(prop("or-outer", "padding-bottom", in: [inner]) == "9px")

        // Values containing `and` or `:` remain single feature values.
        #expect(prop("value-and", "z-index", in: [inner]) == "11")
        #expect(prop("value-colon", "z-index", in: [inner]) == "12")

        // Named style query skips unnamed nearer container and matches `card`.
        #expect(prop("named", "color", in: [inner, card]) == "teal")

        // Mixed style + size skips unnamed width:nil snapshot and matches nearest size container.
        #expect(prop("mixed", "color", in: [inner, card]) == nil)
        #expect(prop("mixed", "color", in: [inner, wideDark]) == "green")
        #expect(prop("mixed-upper", "border-left-width", in: [inner, wideDark]) == "10px")

        // Unsupported style features evaluate to unknown under Kleene logic.
        #expect(prop("unknown-and", "color", in: [inner]) == nil)
        #expect(prop("unknown-or", "color", in: [inner]) == "lime")
        #expect(prop("unknown-not", "color", in: [inner]) == nil)

        // Round-tripping preserves original custom property casing.
        let rules = StyleSheet.cssRules(
            in: "@container card STYLE(--Theme: Dark) { .x { color: blue; } }",
            viewportWidth: 800
        )
        #expect(rules.count == 1)
        #expect(rules[0].containerName == "card")
        #expect(rules[0].containerQuery == "STYLE(--Theme: Dark)")
    }

    @Test func topLevelAndPseudoElementNestedAmpersandRules() {
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        let paragraph = Node(tag: "p")
        let block = Node(tag: "div")
        document.append(root)
        root.append(paragraph)
        root.append(block)

        let css = """
            & { color: green; }
            p::before { & { background-color: red; } }
            p::before, div { & { border-top-width: 3px; } }
            """
        let sheet = StyleSheet(css, viewportWidth: 800)
        #expect(sheet.style(for: root)["color"] == "green")
        #expect(sheet.style(for: paragraph)["color"] == nil)
        #expect(sheet.style(for: paragraph)["background-color"] == nil)
        #expect(sheet.style(for: paragraph)["border-top-width"] == nil)
        #expect(sheet.style(for: block)["border-top-width"] == "3px")

        let rules = StyleSheet.cssRules(in: css, viewportWidth: 800)
        #expect(rules.first?.selectorText == "&")
    }

    /// The bound is far from both sides: copying the values to each element takes about 100 times longer.
    @Test func inheritedCustomPropertiesCostTheSameInAnyNumber() {
        let sheet = StyleSheet(":root { color: teal } p { margin-top: 1px }", viewportWidth: 320)
        let child = Node(tag: "p")
        func cost(count: Int) -> Duration {
            var css = ":root { color: teal;"
            for index in 0..<count { css += "--size-\(index): \(index)px;" }
            let root = Node(tag: "html")
            let document = Node(tag: "#document")
            document.append(root)
            let parent = StyleSheet(css + "}", viewportWidth: 320).style(for: root)
            #expect(sheet.style(for: child, inheriting: parent)["--size-1"] == "1px")
            return (0..<5).map { _ in
                ContinuousClock().measure { _ = sheet.style(for: child, inheriting: parent) }
            }.min()!
        }
        #expect(cost(count: 5000) < cost(count: 5) * 10)
    }

    @Test func namespaceSelectorsRespectDefaultPrefixesAndAttributes() {
        let htmlLink = Node(tag: "a", namespace: .html, attributes: ["data-k": "1"])
        let svgLink = Node(tag: "a", namespace: .svg, attributes: ["data-k": "1"])
        let nullLink = Node(tag: "a", namespace: .other(nil), attributes: ["data-k": "1"])
        let sheet = StyleSheet(
            """
            @namespace "http://www.w3.org/2000/svg";
            @namespace html "http://www.w3.org/1999/xhtml";
            a { color: green }
            html|a { color: blue }
            |a { color: purple }
            *|a[data-k="1"] { margin-top: 7px }
            unknown|a { color: red }
            """,
            viewportWidth: 320
        )
        #expect(sheet.style(for: svgLink)["color"] == "green")
        #expect(sheet.style(for: htmlLink)["color"] == "blue")
        #expect(sheet.style(for: nullLink)["color"] == "purple")
        #expect(sheet.style(for: svgLink)["margin-top"] == "7px")
        #expect(sheet.style(for: htmlLink)["margin-top"] == "7px")
        #expect(sheet.style(for: nullLink)["margin-top"] == "7px")
    }

    @Test func scopeProximityAndDonutLimitsControlCascade() {
        let outer = Node(tag: "div", attributes: ["class": "outer"])
        let inner = Node(tag: "div", attributes: ["class": "inner"])
        let hole = Node(tag: "div", attributes: ["class": "hole"])
        let deep = Node(tag: "p")
        let excluded = Node(tag: "p")
        outer.append(inner)
        inner.append(deep)
        inner.append(hole)
        hole.append(excluded)

        // `.inner` is declared before `.outer` and before unscoped `p`, yet closer proximity wins.
        let sheet = StyleSheet(
            """
            @scope (.inner) to (.hole) {
              :scope { padding-top: 2px }
              p { color: green }
            }
            @scope (.outer) { p { color: red } }
            p { color: gray }
            """,
            viewportWidth: 320
        )
        #expect(sheet.style(for: inner)["padding-top"] == "2px")
        #expect(sheet.style(for: deep)["color"] == "green")
        // Inside `.hole`, the `.inner` donut excludes `excluded`, so `.outer` wins over unscoped `p`.
        #expect(sheet.style(for: excluded)["color"] == "red")
    }

    @Test func scriptPropertyRegistrationsOverrideAtPropertyAndSurviveResize() throws {
        let base = StyleSheet(
            """
            @property --gap { syntax: "<length>"; inherits: true; initial-value: 4px; }
            .parent { --gap: 12px; }
            """,
            viewportWidth: 400
        )
        let parent = Node(tag: "div", attributes: ["class": "parent"])
        let child = Node(tag: "div")
        let parentStyle = base.style(for: parent)
        #expect(base.style(for: child, inheriting: parentStyle)["--gap"] == "12px")

        let override = try #require(
            PropertyRegistration(unquotedSyntax: "<length>", inherits: false, initialValue: "8px")
        )
        let updated = base.registering(["--gap": override]).resized(to: 800)
        let updatedParent = updated.style(for: parent)
        #expect(updatedParent["--gap"] == "12px")
        #expect(updated.style(for: child, inheriting: updatedParent)["--gap"] == "8px")
    }

    @Test("registered custom properties compute absolute values on the declaring element")
    func registeredCustomPropertiesComputeValues() {
        let sheet = StyleSheet(
            """
            @property --space { syntax: "<length>"; inherits: true; initial-value: 0px; }
            @property --root-space { syntax: "<length>"; inherits: true; initial-value: 0px; }
            @property --mixed { syntax: "<length-percentage>"; inherits: true; initial-value: 0px; }
            @property --neg-mixed { syntax: "<length-percentage>"; inherits: true; initial-value: 0px; }
            @property --angle { syntax: "<angle>"; inherits: true; initial-value: 0deg; }
            @property --delay { syntax: "<time>"; inherits: true; initial-value: 0s; }
            @property --ink { syntax: "<color>"; inherits: true; initial-value: black; }
            @property --scheme-init { syntax: "<color>"; inherits: true; initial-value: light-dark(red, blue); }
            @property --raw { syntax: "*"; inherits: true; initial-value: 1em; }
            .root { font-size: 20px; }
            .parent {
                font-size: 10px;
                color: rgb(10, 20, 200);
                color-scheme: dark;
                --space: 2em;
                --root-space: calc(1rem + 4px);
                --mixed: calc(2em + 10%);
                --neg-mixed: calc(-2em + 10%);
                --angle: 0.5turn;
                --delay: 250ms;
                --ink: currentColor;
                --raw: 2em;
            }
            .child {
                font-size: 30px;
                color: red;
            }
            """,
            viewportWidth: 800
        )
        let rootStyle = sheet.style(for: Node(tag: "html", attributes: ["class": "root"]))
        let parentStyle = sheet.style(
            for: Node(tag: "div", attributes: ["class": "parent"]),
            inheriting: rootStyle,
            containers: [],
            rootFontSize: 20
        )
        let childStyle = sheet.style(
            for: Node(tag: "div", attributes: ["class": "child"]),
            inheriting: parentStyle,
            containers: [],
            rootFontSize: 20
        )
        #expect(parentStyle["--space"] == "20px")
        #expect(childStyle["--space"] == "20px")
        #expect(parentStyle["--root-space"] == "24px")
        #expect(childStyle["--root-space"] == "24px")
        #expect(parentStyle["--mixed"] == "calc(20px + 10%)")
        #expect(childStyle["--mixed"] == "calc(20px + 10%)")
        #expect(parentStyle["--neg-mixed"] == "calc(-20px + 10%)")
        #expect(childStyle["--neg-mixed"] == "calc(-20px + 10%)")
        #expect(parentStyle["--angle"] == "180deg")
        #expect(childStyle["--angle"] == "180deg")
        #expect(parentStyle["--delay"] == "0.25s")
        #expect(childStyle["--delay"] == "0.25s")
        #expect(parentStyle["--ink"] == "rgb(10, 20, 200)")
        #expect(childStyle["--ink"] == "rgb(10, 20, 200)")
        // `light-dark(...)` initial-value resolves per element rather than freezing to light mode at registration.
        #expect(rootStyle["--scheme-init"] == "rgb(255, 0, 0)")
        #expect(
            sheet.style(for: Node(tag: "div", attributes: ["class": "parent"]))["--scheme-init"]
                == "rgb(0, 0, 255)"
        )
        // Universal `"*"` stays uncomputed.
        #expect(parentStyle["--raw"] == "2em")
        #expect(childStyle["--raw"] == "2em")
    }

    @Test func counterStyleRulesAndSystems() {
        let css = """
            @counter-style cyc { system: cyclic; symbols: "ab" "cd"; }
            @counter-style fix { system: fixed 3; symbols: "X" "Y"; prefix: "["; suffix: "] "; fallback: decimal; }
            @counter-style sym { system: symbolic; symbols: "*" "+"; }
            @counter-style alpha { system: alphabetic; symbols: "aa" "bb"; range: -5 5; negative: "(" ")"; }
            @counter-style num { system: numeric; symbols: "0" "1"; pad: 3 "0"; }
            @counter-style add { system: additive; additive-symbols: 5 "V", 1 "I", 0 "N"; }
            @counter-style ext { system: extends ext-base; prefix: "<"; }
            @counter-style ext-base { system: fixed; symbols: "p" "q"; suffix: "> "; }
            @counter-style pad-neg { system: numeric; symbols: "0" "1" "2" "3" "4" "5" "6" "7" "8" "9"; pad: 4 "0"; negative: "(" ")"; }
            @counter-style multi-range { system: fixed; symbols: "A" "B" "C" "D"; range: 1 1, 3 infinite; fallback: decimal; }
            @counter-style loop-a { system: fixed; symbols: "a"; fallback: loop-b; }
            @counter-style loop-b { system: fixed; symbols: "b"; fallback: loop-a; }
            @counter-style ext-a { system: extends ext-b; }
            @counter-style ext-b { system: extends ext-a; }
            @counter-style none { system: cyclic; symbols: "!"; }
            @counter-style bad-alpha { system: alphabetic; symbols: "only-one"; }
            @counter-style bad-ext { system: extends ext-base; symbols: "x"; }
            @counter-style bad-add { system: additive; additive-symbols: 1 "I", 5 "V"; }
            @counter-style CaseTest { system: cyclic; symbols: "U"; }
            @counter-style casetest { system: cyclic; symbols: "L"; }
            @counter-style over { system: cyclic; symbols: "1"; }
            @counter-style over { system: cyclic; symbols: "2"; }
            @counter-style extreme-fix { system: fixed -9223372036854775808; symbols: "Z"; }
            @media (min-width: 500px) { @counter-style wide-only { system: cyclic; symbols: "W"; } }
            """
        let sheet = StyleSheet(css, viewportWidth: 400)
        let custom = sheet.counterStyles

        // All 7 systems + multi-codepoint symbols.
        #expect(CounterStyle.text(for: 1, in: "cyc", custom: custom) == "ab")
        #expect(CounterStyle.text(for: 3, in: "cyc", custom: custom) == "ab")
        #expect(CounterStyle.text(for: 0, in: "cyc", custom: custom) == "cd")
        #expect(CounterStyle.text(for: 2, in: "fix", custom: custom) == "2")
        #expect(CounterStyle.text(for: 3, in: "fix", custom: custom) == "X")
        #expect(CounterStyle.text(for: 4, in: "fix", custom: custom) == "Y")
        #expect(CounterStyle.text(for: 5, in: "fix", custom: custom) == "5")
        #expect(CounterStyle.affixes(for: "fix", custom: custom) == ("[", "] "))
        #expect(CounterStyle.text(for: 1, in: "sym", custom: custom) == "*")
        #expect(CounterStyle.text(for: 2, in: "sym", custom: custom) == "+")
        #expect(CounterStyle.text(for: 3, in: "sym", custom: custom) == "**")
        #expect(CounterStyle.text(for: 4, in: "sym", custom: custom) == "++")
        #expect(CounterStyle.text(for: 1, in: "alpha", custom: custom) == "aa")
        #expect(CounterStyle.text(for: 3, in: "alpha", custom: custom) == "aaaa")
        #expect(CounterStyle.text(for: -2, in: "alpha", custom: custom) == "(bb)")
        #expect(CounterStyle.text(for: 6, in: "alpha", custom: custom) == "6")
        #expect(CounterStyle.text(for: 0, in: "num", custom: custom) == "000")
        #expect(CounterStyle.text(for: 5, in: "num", custom: custom) == "101")
        #expect(CounterStyle.text(for: 0, in: "add", custom: custom) == "N")
        #expect(CounterStyle.text(for: 6, in: "add", custom: custom) == "VI")
        #expect(CounterStyle.text(for: 1, in: "ext", custom: custom) == "p")
        #expect(CounterStyle.text(for: 2, in: "ext", custom: custom) == "q")
        #expect(CounterStyle.affixes(for: "ext", custom: custom) == ("<", "> "))
        #expect(CounterStyle.text(for: -1, in: "pad-neg", custom: custom) == "(01)")
        #expect(CounterStyle.text(for: 1, in: "multi-range", custom: custom) == "A")
        #expect(CounterStyle.text(for: 2, in: "multi-range", custom: custom) == "2")
        #expect(CounterStyle.text(for: 3, in: "multi-range", custom: custom) == "C")

        // Fallback and extends cycles terminate safely in decimal; extreme fixed offset does not trap.
        #expect(CounterStyle.text(for: 5, in: "loop-a", custom: custom) == "5")
        #expect(CounterStyle.text(for: 1, in: "ext-a", custom: custom) == "1")
        #expect(CounterStyle.text(for: 1, in: "extreme-fix", custom: custom) == "1")

        // Invalid rules rejected; case sensitivity, override order, media gating, and @supports.
        #expect(custom["none"] == nil)
        #expect(custom["bad-alpha"] == nil)
        #expect(custom["bad-ext"] == nil)
        #expect(custom["bad-add"] == nil)
        #expect(CounterStyle.text(for: 1, in: "CaseTest", custom: custom) == "U")
        #expect(CounterStyle.text(for: 1, in: "casetest", custom: custom) == "L")
        #expect(CounterStyle.text(for: 1, in: "over", custom: custom) == "2")
        #expect(custom["wide-only"] == nil)
        #expect(sheet.resized(to: CGSize(width: 600, height: 400)).counterStyles["wide-only"] != nil)
        #expect(StyleSheet.supportsCondition("at-rule(@counter-style)") == true)

        // CSSOM rule emission for valid @counter-style rules.
        let cssomRules = StyleSheet.cssRules(in: css, viewportWidth: 400).compactMap(\.counterStyleRule)
        #expect(cssomRules.contains { $0.name == "CaseTest" && $0.system == "cyclic" })
        #expect(!cssomRules.contains { $0.name == "none" })
        #expect(!cssomRules.contains { $0.name == "bad-alpha" })
    }

    @Test func nestedLayersInsideStyleRulesAndMediaOrder() {
        let card = Node(tag: "div", attributes: ["class": "card active"])
        let title = Node(tag: "span", attributes: ["class": "title"])
        card.append(title)

        // Named nested layers preserve parent selectors, reopen existing layers,
        // nest inside outer layers, and compose with & and @scope/@media.
        let nestedSheet = StyleSheet(
            """
            @layer base, theme;
            .card {
              background-color: white;
              @layer theme {
                color: blue;
                &.active { border-top-color: green; }
                .title { font-weight: 700; }
                @media (min-width: 200px) {
                  margin-top: 8px;
                }
                @scope (.card) {
                  .title { padding-left: 4px; }
                }
              }
              @layer base {
                color: red;
                background-color: black;
              }
            }
            @layer outer {
              .card {
                @layer inner { opacity: 0.5; }
              }
            }
            @layer outer.inner {
              .card { opacity: 0.8; }
            }
            """,
            viewportWidth: 320
        )
        let cardStyle = nestedSheet.style(for: card)
        let titleStyle = nestedSheet.style(for: title, inheriting: cardStyle)
        #expect(cardStyle["background-color"] == "white")
        #expect(cardStyle["color"] == "blue")
        #expect(cardStyle["border-top-color"] == "green")
        #expect(cardStyle["margin-top"] == "8px")
        #expect(cardStyle["opacity"] == "0.8")
        #expect(titleStyle["font-weight"] == "700")
        #expect(titleStyle["padding-left"] == "4px")

        // Anonymous @layer blocks inside style rules get distinct IDs.
        let anonNode = Node(tag: "div", attributes: ["class": "box"])
        let anonSheet = StyleSheet(
            """
            .box {
              @layer { color: green; }
              @layer { color: red; color: revert-layer; }
            }
            """,
            viewportWidth: 320
        )
        #expect(anonSheet.style(for: anonNode)["color"] == "green")

        // @layer statements are invalid inside style rules (ignored),
        // while valid @layer block rules still apply in declaration order.
        let stmtSheet = StyleSheet(
            """
            .box {
              @layer high, low;
              @layer low { color: blue; }
              @layer high { color: red; }
            }
            """,
            viewportWidth: 320
        )
        #expect(stmtSheet.style(for: anonNode)["color"] == "red")

        // Per CSS Cascade 5 §6.4.3, layer declarations inside a non-matching @media block
        // do NOT establish layer order; resizing to match @media flips layer order.
        let mediaSource = """
            @media (min-width: 9999px) {
              @layer high, low;
              @layer high { .box { color: yellow; } }
            }
            @layer low { .box { color: blue; } }
            @layer high { .box { color: red; } }
            """
        let directMedia = StyleSheet(mediaSource, viewportWidth: 320)
        #expect(directMedia.style(for: anonNode)["color"] == "red")
        #expect(directMedia.mediaChanges(at: 10000))
        let directWide = directMedia.resized(to: 10000)
        #expect(directWide.style(for: anonNode)["color"] == "blue")

        let parsed = StyleSheet.parseAuthorSheet(mediaSource, viewportWidth: 320)
        let resolvedMedia = StyleSheet(
            authorSheets: [parsed],
            userAgent: "",
            viewportWidth: 320
        )
        #expect(resolvedMedia.style(for: anonNode)["color"] == "red")
        #expect(resolvedMedia.mediaChanges(at: 10000))
        let resolvedWide = resolvedMedia.resized(to: 10000)
        #expect(resolvedWide.style(for: anonNode)["color"] == "blue")

        // Nested @media inside a style rule containing @layer also defers layer ordering.
        let nestedMediaSheet = StyleSheet(
            """
            .box {
              @media (min-width: 9999px) {
                @layer first { color: yellow; }
              }
              @layer second { color: blue; }
              @layer first { color: red; }
            }
            """,
            viewportWidth: 320
        )
        #expect(nestedMediaSheet.style(for: anonNode)["color"] == "red")
        #expect(nestedMediaSheet.mediaChanges(at: 10000))
        #expect(nestedMediaSheet.resized(to: 10000).style(for: anonNode)["color"] == "blue")
    }

    @Test func startingStyleParsesTopLevelAndNestedWithoutAffectingNormalCascade() {
        let css = """
            .box { opacity: 1; background-color: blue; }
            @starting-style { .box { opacity: 0; } }
            .nested {
              opacity: 1;
              @starting-style {
                opacity: 0.2;
                margin-left: 10px;
              }
            }
            .media-box { opacity: 1; }
            @starting-style {
              @media (min-width: 500px) {
                .media-box { opacity: 0.3; }
              }
            }
            """
        let sheet = StyleSheet(css, viewportWidth: 800)
        #expect(sheet.hasStartingStyle)
        #expect(StyleSheet.supports("at-rule(@starting-style)"))

        let box = Node(tag: "div", attributes: ["class": "box"])
        #expect(sheet.style(for: box)["opacity"] == "1")
        #expect(sheet.startingStyle(for: box)["opacity"] == "0")
        #expect(sheet.startingStyle(for: box)["background-color"] == "blue")

        let nested = Node(tag: "div", attributes: ["class": "nested"])
        #expect(sheet.style(for: nested)["opacity"] == "1")
        #expect(sheet.style(for: nested)["margin-left"] == nil)
        #expect(sheet.startingStyle(for: nested)["opacity"] == "0.2")
        #expect(sheet.startingStyle(for: nested)["margin-left"] == "10px")

        // Nested @media inside @starting-style respects viewport width.
        let mediaBox = Node(tag: "div", attributes: ["class": "media-box"])
        #expect(sheet.startingStyle(for: mediaBox)["opacity"] == "0.3")
        let narrow = StyleSheet(css, viewportWidth: 400)
        #expect(narrow.startingStyle(for: mediaBox)["opacity"] == "1")

        // CSSOM preserves @starting-style rule kind and serializes cleanly.
        let rules = StyleSheet.cssRules(in: "@starting-style { .box { opacity: 0; } }", viewportWidth: 800)
        #expect(rules.count == 1)
        #expect(rules[0].kind == .startingStyle)
        #expect(rules[0].cssText.hasPrefix("@starting-style {"))
        #expect(rules[0].children.count == 1)
    }

    @Test func positionTryCSSOMParsesFiltersDescriptorsAndRejectsInvalidPreludes() {
        let css = """
            @position-try --flip {
              top: 10px;
              color: red;
              left: 20px !important;
              margin: 4px 8px;
              position-area: bottom span-right;
              position-anchor: --card;
              --custom: 1px;
            }
            @position-try invalid-name { top: 5px; }
            @position-try { top: 5px; }
            @position-try --a --b { top: 5px; }
            @position-try --empty { }
            """
        let rules = StyleSheet.cssRules(in: css, viewportWidth: 800)
        #expect(rules.count == 2)
        #expect(rules[0].kind == .positionTry)
        #expect(rules[0].kind.type == 0)
        #expect(rules[0].selectorText == "--flip")
        #expect(rules[0].style?.value(for: "top") == "10px")
        #expect(rules[0].style?.value(for: "color") == "")
        #expect(rules[0].style?.value(for: "left") == "")
        #expect(rules[0].style?.value(for: "margin") == "4px 8px")
        #expect(rules[0].style?.value(for: "position-area") == "bottom span-right")
        #expect(rules[0].style?.value(for: "position-anchor") == "--card")
        #expect(rules[0].style?.value(for: "--custom") == "")
        #expect(rules[1].kind == .positionTry)
        #expect(rules[1].selectorText == "--empty")
        #expect(rules[1].cssText == "@position-try --empty { }")

        #expect(StyleSheet.propertyValue("12px", for: "top", in: .positionTry) == "12px")
        #expect(StyleSheet.propertyValue("12px", for: "inline-size", in: .positionTry) == "12px")
        #expect(StyleSheet.propertyValue("red", for: "color", in: .positionTry) == nil)
        #expect(StyleSheet.propertyValue("1px", for: "--custom", in: .positionTry) == nil)
        #expect(StyleSheet.propertyValue("12px !important", for: "top", in: .positionTry) == nil)
        #expect(
            StyleSheet.cssRule("@position-try --nested { top: 1px; }", viewportWidth: 800, nestingDepth: 1)
                == nil
        )
        #expect(StyleSheet.cssRule("@position-try bad { top: 1px; }", viewportWidth: 800) == nil)
    }

    @Test func pseudoElementContentIndexSkipsResetRulesAndTracksAll() {
        let css = """
            *, ::before, ::after { box-sizing: border-box; border-width: 0; }
            .badge::before { content: "!"; color: green; }
            .reset::after { all: inherit; }
            @media (min-width: 900px) { .wide::before { content: "W"; } }
            """
        let narrow = StyleSheet(css, viewportWidth: 400)
        #expect(narrow.pseudoElementsWithContent == Set(["before", "after"]))

        let plain = Node(tag: "div")
        let badge = Node(tag: "div", attributes: ["class": "badge"])
        let reset = Node(tag: "div", attributes: ["class": "reset"])
        let wide = Node(tag: "div", attributes: ["class": "wide"])

        // No content-setting rule matches `plain`, so box generation skips it,
        // while full pseudo-element matching for CSSOM still sees reset rules.
        #expect(narrow.matchGeneratedContent(plain, pseudoElement: "before") == nil)
        #expect(narrow.matchGeneratedContent(plain, pseudoElement: "after") == nil)
        #expect(narrow.matchGeneratedContent(plain, pseudoElement: "marker") == nil)
        #expect(
            narrow.style(for: narrow.match(plain, pseudoElement: "before"), inheriting: [:])["box-sizing"]
                == "border-box"
        )

        // A matching `content` rule returns the full matched rule set including resets.
        let badgeBefore = narrow.matchGeneratedContent(badge, pseudoElement: "before")
        #expect(badgeBefore != nil)
        if let badgeBefore {
            let computed = narrow.style(for: badgeBefore, inheriting: [:])
            #expect(computed["content"] == "\"!\"")
            #expect(computed["box-sizing"] == "border-box")
        }

        // `all: inherit` can set `content`, so it stays indexed as content-capable.
        #expect(narrow.matchGeneratedContent(reset, pseudoElement: "after") != nil)

        // Media-gated content rule activates across resize without reparsing.
        #expect(narrow.matchGeneratedContent(wide, pseudoElement: "before") == nil)
        let expanded = narrow.resized(to: 1000)
        #expect(expanded.matchGeneratedContent(wide, pseudoElement: "before") != nil)
    }

    @Test func incrementalRuleInsertAndDeleteUpdateBucketsAndContentIndex() throws {
        var sheet = StyleSheet("p { color: black; }", viewportWidth: 400)
        let paragraph = Node(tag: "p")
        let plain = Node(tag: "div")
        let tag = Node(tag: "div", attributes: ["class": "tag"])

        #expect(sheet.style(for: paragraph)["color"] == "black")
        #expect(!sheet.pseudoElementsWithContent.contains("before"))

        let maybeRedID = sheet.appendAuthorRule("p { color: red; }")
        let redID = try #require(maybeRedID)
        #expect(sheet.style(for: paragraph)["color"] == "red")

        let maybeBeforeID = sheet.appendAuthorRule(".tag::before { content: 'ok'; }")
        let beforeID = try #require(maybeBeforeID)
        #expect(sheet.pseudoElementsWithContent.contains("before"))
        #expect(sheet.matchGeneratedContent(plain, pseudoElement: "before") == nil)
        #expect(sheet.matchGeneratedContent(tag, pseudoElement: "before") != nil)

        let deletedBefore = sheet.deleteAuthorRule(id: beforeID)
        #expect(deletedBefore)
        #expect(!sheet.pseudoElementsWithContent.contains("before"))
        #expect(sheet.matchGeneratedContent(tag, pseudoElement: "before") == nil)
        let deletedBeforeAgain = sheet.deleteAuthorRule(id: beforeID)
        #expect(!deletedBeforeAgain)

        let deletedRed = sheet.deleteAuthorRule(id: redID)
        #expect(deletedRed)
        #expect(sheet.style(for: paragraph)["color"] == "black")

        // Rules with media or layers fall back to full rebuild.
        let mediaRuleID = sheet.appendAuthorRule("@media (min-width: 500px) { p { color: blue; } }")
        #expect(mediaRuleID == nil)
        let layerRuleID = sheet.appendAuthorRule("@layer base { p { color: blue; } }")
        #expect(layerRuleID == nil)
    }
}

@Test func zeroWeightAndScopeOfWhere() {
    let container = Node(tag: "div", attributes: ["class": "page"])
    let body = Node(tag: "div", attributes: ["class": "inner"])
    let title = Node(tag: "h2")
    container.append(body)
    body.append(title)
    let sheet = StyleSheet(".inner{padding:24px}.page :where(h2,p){padding:0}", viewportWidth: 1280)
    #expect(sheet.style(for: body)["padding-top"] == "24px")
    #expect(sheet.style(for: title)["padding-top"] == "0")
}

@Test func typedComputedStyleSharesInheritedRecordsAndRoundTripsValues() {
    let sheet = StyleSheet(
        """
        section { color: #336699; font-size: 14px; font-weight: 600; line-height: 1.5; --accent: teal; }
        div { display: block; margin: 8px 0; padding: 4px 12px; background-color: rgb(240, 244, 248); border: 1px solid #ccc; }
        span { display: inline; }
        """,
        viewportWidth: 800
    )
    let parent = sheet.style(for: Node(tag: "section"))
    let childA = sheet.style(for: Node(tag: "div"), inheriting: parent)
    let childB = sheet.style(for: Node(tag: "div"), inheriting: parent)
    let plainBlockA = StyleSheet("div { display: block }", viewportWidth: 800).style(for: Node(tag: "div"))
    let plainBlockB = StyleSheet("div { display: block }", viewportWidth: 800).style(for: Node(tag: "div"))

    // Non-inherited declarations keep parent inherited storage and custom properties shared by pointer.
    #expect(childA.sharesInheritedStorage(with: parent))
    #expect(childB.sharesInheritedStorage(with: parent))
    #expect(plainBlockA.sharesNonInheritedStorage(with: plainBlockB))

    // StylePool deduplicates identical non-inherited records across unrelated elements.
    var pooledA = childA
    var pooledB = childB
    let pool = StylePool()
    pooledA.intern(in: pool)
    pooledB.intern(in: pool)
    #expect(pooledA.sharesNonInheritedStorage(with: pooledB))
    #expect(pooledA == pooledB)

    // Copy-on-write mutation isolates mutated child from parent and sibling.
    var mutated = pooledA
    mutated["color"] = "crimson"
    mutated["margin-top"] = "16px"
    #expect(!mutated.sharesInheritedStorage(with: parent))
    #expect(!mutated.sharesNonInheritedStorage(with: pooledB))
    #expect(parent["color"] == "#336699")
    #expect(pooledB["margin-top"] == "8px")
    #expect(mutated.changedNames(from: pooledA) == ["color", "margin-top"])

    // Exact CSS text round-trip for canonical typed values and non-canonical / complex fallbacks.
    var probe: ComputedStyle = [
        "display": "flex",
        "margin-top": "0",
        "margin-bottom": "0px",
        "padding-left": "13.333333333333329px",
        "padding-right": "10.0px",
        "width": "calc(100% - 12px)",
        "color": "currentColor",
        "background-color": "#fff",
        "border-top-color": "rgb(10, 20, 30)",
        "border-bottom-color": "rgba(10, 20, 30, 0.5)",
        "opacity": "0.5",
        "z-index": "-3",
        "order": "2",
        "background-clip": "border-box, content-box",
    ]
    #expect(probe["display"] == "flex")
    #expect(probe["margin-top"] == "0")
    #expect(probe["margin-bottom"] == "0px")
    #expect(probe["padding-left"] == "13.333333333333329px")
    #expect(probe["padding-right"] == "10.0px")
    #expect(probe["width"] == "calc(100% - 12px)")
    #expect(probe["color"] == "currentColor")
    #expect(probe["background-color"] == "#fff")
    #expect(probe["border-top-color"] == "rgb(10, 20, 30)")
    #expect(probe["border-bottom-color"] == "rgba(10, 20, 30, 0.5)")
    #expect(probe["opacity"] == "0.5")
    #expect(probe["z-index"] == "-3")
    #expect(probe["order"] == "2")
    #expect(probe["background-clip"] == "border-box, content-box")
    probe.setFontSizePixels(13.333333333333329)
    let serializedFontSize = probe["font-size"]
    var roundTripped = ComputedStyle()
    roundTripped["font-size"] = serializedFontSize
    #expect(roundTripped["font-size"] == "13.333333333333329px")
    #expect(roundTripped.fontSizeDimension == probe.fontSizeDimension)
}

@Test func computedStyleTypedGettersPreserveRawFallbacksAndClears() {
    var style = ComputedStyle()
    // Unrelated extra properties must leave typed defaults intact.
    style["cursor"] = "pointer"
    style["--accent"] = "teal"
    #expect(style.floatSideValue == .none)
    #expect(!style.hasExplicitFloat)
    #expect(style.textWrapModeValue == .wrap)
    #expect(!style.hasUnnormalizedFontWeight)

    // Non-canonical raw values resolve accurately through typed getters.
    style["float"] = "LEFT"
    style["text-wrap-mode"] = "NOWRAP"
    style["font-weight"] = "bolder"
    style["background-clip"] = "border-box, content-box"
    #expect(style.floatSideValue == .left)
    #expect(style.hasExplicitFloat)
    #expect(style.textWrapModeValue == .nowrap)
    #expect(style.hasUnnormalizedFontWeight)
    #expect(style["background-clip"] == "border-box, content-box")

    // Copying preserves fallback values; text-only inheritance preserves text-wrap-mode.
    let copy = style
    #expect(copy.floatSideValue == .left)
    #expect(copy.textWrapModeValue == .nowrap)
    #expect(copy.hasUnnormalizedFontWeight)
    let textInherited = style.textInherited(includeBlock: false)
    #expect(textInherited.textWrapModeValue == .nowrap)
    #expect(textInherited["text-wrap-mode"] == "NOWRAP")

    // Canonical assignment replaces the fallback cleanly.
    style["float"] = "right"
    style["font-weight"] = "700"
    #expect(style.floatSideValue == .right)
    #expect(!style.hasUnnormalizedFontWeight)
    #expect(style.fontWeightValue == 700)

    // Clearing to nil restores defaults.
    style["float"] = nil
    style["text-wrap-mode"] = nil
    style["font-weight"] = nil
    #expect(style.floatSideValue == .none)
    #expect(!style.hasExplicitFloat)
    #expect(style.textWrapModeValue == .wrap)
    #expect(!style.hasUnnormalizedFontWeight)
}

@Test func computedStyleExtraFlagsTrackPresenceAcrossGroupEdits() {
    var style = ComputedStyle()
    #expect(!style.hasCounterProperties)
    #expect(!style.hasTransformProperties)
    #expect(!style.hasFilterProperty)
    #expect(!style.hasBackdropFilterProperty)
    #expect(!style.hasTextDecorationLine)
    #expect(!style.hasContainIntrinsicSize)
    #expect(!style.hasCursorProperty)
    #expect(!style.hasTextFillColor)
    #expect(!style.hasTextStrokeWidth)
    #expect(!style.hasTextIndentProperty)
    #expect(!style.hasPercentagePadding)

    style["counter-reset"] = "item 0"
    style["counter-increment"] = "item 1"
    style["transform"] = "translateX(10px)"
    style["filter"] = "blur(2px)"
    style["backdrop-filter"] = "blur(4px)"
    style["text-decoration-line"] = "underline"
    style["contain-intrinsic-height"] = "auto 40px"
    style["cursor"] = "pointer"
    style["-webkit-text-fill-color"] = "red"
    style["-webkit-text-stroke-width"] = "1px"
    style["text-indent"] = "2em"
    style["padding-left"] = "12.5%"

    #expect(style.hasCounterProperties)
    #expect(style.hasTransformProperties)
    #expect(style.hasFilterProperty)
    #expect(style.hasBackdropFilterProperty)
    #expect(style.hasTextDecorationLine)
    #expect(style.hasContainIntrinsicSize)
    #expect(style.hasCursorProperty)
    #expect(style.hasTextFillColor)
    #expect(style.hasTextStrokeWidth)
    #expect(style.hasTextIndentProperty)
    #expect(style.hasPercentagePadding)

    // Removing one key in a grouped flag must keep the flag set while another key remains.
    style["counter-reset"] = nil
    #expect(style.hasCounterProperties)
    style["counter-increment"] = nil
    #expect(!style.hasCounterProperties)

    style["padding-left"] = "8px"
    #expect(!style.hasPercentagePadding)
    style["cursor"] = nil
    #expect(!style.hasCursorProperty)
    style["filter"] = nil
    #expect(!style.hasFilterProperty)
}

@Test func styleSheetHasPseudoElementRulesReflectsOwnAndShadowSheets() throws {
    let base = StyleSheet(author: "p { color: black; }", userAgent: "", viewportWidth: 800)
    #expect(!base.hasPseudoElementRules("first-letter"))
    #expect(!base.hasPseudoElementRules("first-line"))
    #expect(!base.hasPseudoElementRules("selection"))
    #expect(!base.hasPseudoElementRules("details-content"))
    #expect(!base.hasSelectionRules)

    let withPseudos = StyleSheet(
        author:
            "p::first-letter { font-size: 2em; } ::selection { background: yellow; } details::details-content { color: blue; }",
        userAgent: "",
        viewportWidth: 800
    )
    #expect(withPseudos.hasPseudoElementRules("first-letter"))
    #expect(!withPseudos.hasPseudoElementRules("first-line"))
    #expect(withPseudos.hasPseudoElementRules("selection"))
    #expect(withPseudos.hasPseudoElementRules("details-content"))
    #expect(withPseudos.hasSelectionRules)

    let shadowHost = Node(tag: "div")
    let shadowSheet = StyleSheet(
        author: "p::first-line { color: red; } ::highlight(mark) { color: green; }",
        userAgent: "",
        viewportWidth: 800
    )
    let combined = base.withShadowSheets([ObjectIdentifier(shadowHost): shadowSheet])
    #expect(combined.hasPseudoElementRules("first-line"))
    #expect(combined.hasPseudoElementRules("highlight(mark)"))
    #expect(!combined.hasPseudoElementRules("first-letter"))
    #expect(!base.hasPseudoElementRules("first-line"))

    // Replacing shadow sheets clears pseudo-elements contributed only by the previous shadow sheet.
    let cleared = combined.withShadowSheets([:])
    #expect(!cleared.hasPseudoElementRules("first-line"))
    #expect(!cleared.hasPseudoElementRules("highlight(mark)"))
    #expect(combined.hasPseudoElementRules("first-line"))

    // Incremental insert/delete updates both own and shadow-combined pseudo-element caches.
    var mutated = combined
    let beforeIDRaw = mutated.appendAuthorRule("p::before { content: 'x'; }")
    let beforeID = try #require(beforeIDRaw)
    let lineIDRaw = mutated.appendAuthorRule("p::first-line { color: navy; }")
    let lineID = try #require(lineIDRaw)
    #expect(mutated.hasPseudoElementRules("before"))
    #expect(!combined.hasPseudoElementRules("before"))
    let removedBefore = mutated.deleteAuthorRule(id: beforeID)
    #expect(removedBefore)
    #expect(!mutated.hasPseudoElementRules("before"))
    let removedLine = mutated.deleteAuthorRule(id: lineID)
    #expect(removedLine)
    #expect(mutated.hasPseudoElementRules("first-line"))
}

@Test func styleSheetCopyOnWriteIsolatesMutations() throws {
    let original = StyleSheet(
        author: "p { color: rgb(1, 2, 3); } @media (min-width: 900px) { p { color: rgb(4, 5, 6); } }",
        userAgent: "",
        viewportWidth: 800
    )
    let p = Node(tag: "p")

    var appended = original
    let addedIDRaw = appended.appendAuthorRule("p { color: rgb(7, 8, 9); }")
    let addedID = try #require(addedIDRaw)
    #expect(appended.style(for: p)["color"] == "rgb(7, 8, 9)")
    #expect(original.style(for: p)["color"] == "rgb(1, 2, 3)")

    var deleted = appended
    let removedAdded = deleted.deleteAuthorRule(id: addedID)
    #expect(removedAdded)
    #expect(deleted.style(for: p)["color"] == "rgb(1, 2, 3)")
    #expect(appended.style(for: p)["color"] == "rgb(7, 8, 9)")

    let dark = original.preferring(dark: true)
    #expect(dark.prefersDark)
    #expect(!original.prefersDark)

    let wide = original.resized(to: 1000)
    #expect(wide.style(for: p)["color"] == "rgb(4, 5, 6)")
    #expect(original.style(for: p)["color"] == "rgb(1, 2, 3)")

    let sameWidth = original.resized(to: 800)
    #expect(sameWidth.style(for: p)["color"] == "rgb(1, 2, 3)")
    #expect(!original.hasRegisteredProperties)
    let reg = try #require(
        PropertyRegistration(unquotedSyntax: "<color>", inherits: false, initialValue: "red")
    )
    let registered = original.registering(["--x": reg])
    #expect(registered.hasRegisteredProperties)
    #expect(!original.hasRegisteredProperties)
}

@Test func startingStyleIfMatchedSkipsNonMatchingAndHandlesMediaContainersAndShadow() throws {
    let css = """
        .plain { opacity: 1; }
        .target { opacity: 1; background-color: blue; }
        @starting-style { .target { opacity: 0; } }
        .pseudo::before { content: "x"; opacity: 1; }
        @starting-style { .pseudo::before { opacity: 0.25; } }
        .media-target { opacity: 1; }
        @starting-style {
            @media (min-width: 700px) {
                .media-target { opacity: 0.4; }
            }
        }
        .container-target { opacity: 1; }
        @starting-style {
            @container card (min-width: 400px) {
                .container-target { opacity: 0.5; }
            }
        }
        """
    let sheet = StyleSheet(css, viewportWidth: 800)

    let plain = Node(tag: "div", attributes: ["class": "plain"])
    let target = Node(tag: "div", attributes: ["class": "target"])
    let pseudo = Node(tag: "div", attributes: ["class": "pseudo"])
    let mediaTarget = Node(tag: "div", attributes: ["class": "media-target"])
    let containerTarget = Node(tag: "div", attributes: ["class": "container-target"])

    // Non-matching element returns nil without running the full cascade.
    #expect(sheet.startingStyleIfMatched(for: plain) == nil)
    #expect(sheet.startingStyleIfMatched(for: plain, pseudoElement: "before") == nil)

    // Matching element returns the exact same style as startingStyle(for:).
    let matchedTarget = try #require(sheet.startingStyleIfMatched(for: target))
    #expect(matchedTarget == sheet.startingStyle(for: target))
    #expect(matchedTarget["opacity"] == "0")
    #expect(matchedTarget["background-color"] == "blue")

    // Pseudo-element starting style matches only the targeted pseudo-element.
    #expect(sheet.startingStyleIfMatched(for: pseudo) == nil)
    #expect(sheet.startingStyleIfMatched(for: pseudo, pseudoElement: "after") == nil)
    let matchedPseudo = try #require(sheet.startingStyleIfMatched(for: pseudo, pseudoElement: "before"))
    #expect(matchedPseudo["opacity"] == "0.25")

    // @media mismatch returns nil; matching viewport returns the starting style.
    #expect(sheet.startingStyleIfMatched(for: mediaTarget)?["opacity"] == "0.4")
    let narrow = sheet.resized(to: 500)
    #expect(narrow.startingStyleIfMatched(for: mediaTarget) == nil)

    // @container mismatch returns nil; matching container returns the starting style.
    let smallCard = [ContainerSnapshot(names: ["card"], width: 200, height: nil)]
    let wideCard = [ContainerSnapshot(names: ["card"], width: 500, height: nil)]
    #expect(sheet.startingStyleIfMatched(for: containerTarget, containers: smallCard) == nil)
    #expect(sheet.startingStyleIfMatched(for: containerTarget, containers: wideCard)?["opacity"] == "0.5")

    // Shadow DOM `:host` starting-style rule is detected across shadowSheets.
    let host = Node(tag: "x-card")
    let shadow = try #require(host.attachShadow(.init(mode: .open)))
    let shadowSheet = StyleSheet("@starting-style { :host { opacity: 0.1; } }", viewportWidth: 800)
    let withShadow = StyleSheet(".plain { opacity: 1; }", viewportWidth: 800)
        .withShadowSheets([ObjectIdentifier(shadow): shadowSheet])
    #expect(withShadow.startingStyleIfMatched(for: plain) == nil)
    #expect(withShadow.startingStyleIfMatched(for: host)?["opacity"] == "0.1")
}

@Test func variableResolutionMemoizationMatchesRollbackShorthandAndCycleSemantics() {
    let sheet = StyleSheet(
        author: """
            @layer base {
                .item { color: green; padding: 2px 4px; font-size: 14px; }
            }
            .item {
                --fg: oklch(0.6 0.2 250);
                --pad: 8px 12px;
                --bad-pad: 8px bogus;
                --size: 20px;
                --cycle-a: var(--cycle-b);
                --cycle-b: var(--cycle-a);
                color: var(--fg);
                padding: var(--pad);
                font-size: var(--size);
                background-color: var(--cycle-a, oklch(0.8 0.1 120));
            }
            .bad-shorthand {
                --pad: 8px invalidtoken;
                padding: var(--pad);
            }
            .rollback {
                color: var(--missing, revert-layer);
                padding: var(--missing, revert-layer);
            }
            .initial-size {
                font-size: var(--missing, initial);
            }
            """,
        userAgent: "",
        viewportWidth: 800
    )

    // Repeated elements hit memoized substitution and shorthand caches cleanly.
    let parent = ComputedStyle(dictionaryLiteral: ("color", "red"), ("font-size", "16px"))
    for _ in 0..<4 {
        let item = Node(tag: "div", attributes: ["class": "item"])
        let style = sheet.style(for: item, inheriting: parent)
        #expect(style["color"] == "oklch(0.6 0.2 250)")
        #expect(style["padding-top"] == "8px")
        #expect(style["padding-right"] == "12px")
        #expect(style["padding-bottom"] == "8px")
        #expect(style["padding-left"] == "12px")
        #expect(style["font-size"] == "20px")
        #expect(style.declaredFontSize == "20px")
        #expect(style["background-color"] == "oklch(0.8 0.1 120)")
    }

    // One invalid component invalidates the entire pending shorthand.
    let bad = Node(tag: "div", attributes: ["class": "item bad-shorthand"])
    let badStyle = sheet.style(for: bad, inheriting: parent)
    #expect(badStyle["padding-top"] == nil)
    #expect(badStyle["padding-right"] == nil)

    // Substituted revert-layer rolls back through pending declarations to @layer base.
    let rolled = Node(tag: "div", attributes: ["class": "item rollback"])
    let rolledStyle = sheet.style(for: rolled, inheriting: parent)
    #expect(rolledStyle["color"] == "green")
    #expect(rolledStyle["padding-top"] == "2px")
    #expect(rolledStyle["padding-right"] == "4px")

    // Substituted `initial` on font-size resets to initial medium (16px) and updates declaredFontSize.
    let resetSize = Node(tag: "div", attributes: ["class": "item initial-size"])
    let resetStyle = sheet.style(
        for: resetSize,
        inheriting: ComputedStyle(dictionaryLiteral: ("font-size", "24px"))
    )
    #expect(resetStyle["font-size"] == "16px")
    #expect(resetStyle.declaredFontSize == "16px")
}
