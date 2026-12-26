import Testing

@testable import CSS
@testable import DOM

@Suite("Timeline range keyframe selectors (CSS & CSSOM)")
struct TimelineRangeKeyframesTests {
    @Test("CSSKeyframeRule.parseKeyText parses, normalizes, and rejects range-named keyframe selectors")
    func cssomParseKeyTextAndRuleOps() throws {
        for (input, expected) in [
            ("cover 0%", "cover 0%"),
            ("CONTAIN   50%", "contain 50%"),
            ("entry 100%", "entry 100%"),
            ("exit 25.5%", "exit 25.5%"),
            ("entry-crossing 0%", "entry-crossing 0%"),
            ("EXIT-CROSSING 100%", "exit-crossing 100%"),
            ("from, entry 25%, exit 75%, to", "0%, entry 25%, exit 75%, 100%"),
        ] {
            #expect(CSSKeyframeRule.parseKeyText(input) == expected, "\(input)")
        }

        for invalid in [
            "entry",
            "cover 50px",
            "entry -10%",
            "exit 120%",
            "bogus 50%",
            "entry 50% 10%",
            "entry 50%, bogus",
            "",
        ] {
            #expect(CSSKeyframeRule.parseKeyText(invalid) == nil, "\(invalid)")
        }

        var kf = CSSKeyframesRule(
            name: "reveal",
            body: """
                ENTRY 0% { opacity: 0; }
                entry 100%, exit 0% { opacity: 1; }
                EXIT 100% { opacity: 0; }
                """
        )
        #expect(kf.cssRules.map(\.keyText) == ["entry 0%", "entry 100%, exit 0%", "exit 100%"])
        #expect(kf.findRule("entry 0%")?.style.value(for: "opacity") == "0")
        #expect(kf.findRule("ENTRY   100%, EXIT 0%")?.keyText == "entry 100%, exit 0%")

        kf.appendRule("entry 0% { opacity: 0.25; }")
        #expect(kf.findRule("ENTRY 0%")?.style.value(for: "opacity") == "0.25")
        kf.deleteRule("entry   0%")
        #expect(kf.findRule("entry 0%")?.style.value(for: "opacity") == "0")
    }

    @Test("StyleSheet parses named range stops onto CSSKeyframeStop and ignores invalid blocks")
    func stylesheetParsesNamedRangeStops() throws {
        let sheet = StyleSheet(
            """
            @keyframes fade-in-out {
                entry 0% { opacity: 0; }
                entry 100%, exit 0% { opacity: 1; }
                exit 100% { opacity: 0; }
                bogus 50% { opacity: 0.5; }
                entry { opacity: 0.5; }
            }
            .card {
                animation-name: fade-in-out;
                animation-timing-function: linear;
                animation-timeline: view();
            }
            """,
            viewportWidth: 400
        )
        let card = Node(tag: "div", attributes: ["class": "card"])
        let style = sheet.style(for: card)
        let effects = sheet.cssAnimations(for: card, style: style).rules
        let effect = try #require(effects.first)
        let stops = try #require(effect.properties["opacity"])
        #expect(stops.count == 4)
        #expect(stops[0].rangeName == .entry && stops[0].offset == 0 && stops[0].value == "0")
        #expect(stops[1].rangeName == .entry && stops[1].offset == 1 && stops[1].value == "1")
        #expect(stops[2].rangeName == .exit && stops[2].offset == 0 && stops[2].value == "1")
        #expect(stops[3].rangeName == .exit && stops[3].offset == 1 && stops[3].value == "0")
    }

    @Test(
        "CSSAnimationEffect resolves range stops against ViewTimelineMetrics + AnimationRange and ignores them on non-view timelines"
    )
    func effectResolvesAndFiltersRangeStops() throws {
        // Subject [400, 500] in 200px viewport:
        // cover = [200, 500] (300), entry = [200, 300] (100), contain = [300, 400] (100), exit = [400, 500] (100).
        let metrics = ViewTimelineMetrics(subjectStart: 400, subjectSize: 100, scrollportSize: 200)
        var effect = CSSAnimationEffect(
            name: "reveal",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, rangeName: .entry, value: "0"),
                    CSSKeyframeStop(offset: 1, rangeName: .entry, value: "1"),
                    CSSKeyframeStop(offset: 0, rangeName: .exit, value: "1"),
                    CSSKeyframeStop(offset: 1, rangeName: .exit, value: "0"),
                ]
            ],
            duration: 1,
            timing: .linear,
            fill: .both,
            timeline: .view(axis: .block, inset: .auto),
            range: .normal
        )

        // Without viewKeyframeMapping (non-view timeline), range-named stops are ignored.
        #expect(effect.resolvedStops(for: "opacity").isEmpty)
        #expect(effect.sampleOpacity(elapsed: 0.5, underlying: 0.42).opacity == nil)

        // With full cover range: entry 0% -> 0, entry 100% -> 1/3, exit 0% -> 2/3, exit 100% -> 1.
        effect.viewKeyframeMapping = AnimationRange.normal.viewKeyframeMapping(metrics: metrics)
        let fullStops = effect.resolvedStops(for: "opacity")
        #expect(fullStops.count == 4)
        #expect(abs(fullStops[0].offset - 0.0) < 1e-9)
        #expect(abs(fullStops[1].offset - (1.0 / 3.0)) < 1e-9)
        #expect(abs(fullStops[2].offset - (2.0 / 3.0)) < 1e-9)
        #expect(abs(fullStops[3].offset - 1.0) < 1e-9)
        #expect(abs((effect.sampleOpacity(elapsed: 1.0 / 6.0, underlying: 0).opacity ?? -1) - 0.5) < 1e-6)
        #expect(abs((effect.sampleOpacity(elapsed: 0.5, underlying: 0).opacity ?? -1) - 1.0) < 1e-6)
        #expect(abs((effect.sampleOpacity(elapsed: 5.0 / 6.0, underlying: 0).opacity ?? -1) - 0.5) < 1e-6)

        // Narrowed animation-range: entry 0% contain 100% ([200, 400], span 200):
        // entry 0% -> 0.0, entry 100% -> 0.5, exit 0% -> 1.0, exit 100% -> 1.5 (out of [0, 1], excluded).
        let narrowed = AnimationRange(
            start: .named(.entry, offset: .percentage(0)),
            end: .named(.contain, offset: .percentage(1))
        )
        effect.range = narrowed
        effect.viewKeyframeMapping = narrowed.viewKeyframeMapping(metrics: metrics)
        let narrowStops = effect.resolvedStops(for: "opacity")
        #expect(narrowStops.count == 3)
        #expect(abs(narrowStops[0].offset - 0.0) < 1e-9)
        #expect(abs(narrowStops[1].offset - 0.5) < 1e-9)
        #expect(abs(narrowStops[2].offset - 1.0) < 1e-9)

        // Mixed regular and range-named stops: on non-view timeline, regular stops still sample.
        let mixed = CSSAnimationEffect(
            name: "mixed",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, value: "0"),
                    CSSKeyframeStop(offset: 0.5, rangeName: .entry, value: "0.9"),
                    CSSKeyframeStop(offset: 1, value: "1"),
                ]
            ],
            duration: 1,
            timing: .linear,
            fill: .both,
            timeline: .auto
        )
        #expect(mixed.resolvedStops(for: "opacity").count == 2)
        #expect(abs((mixed.sampleOpacity(elapsed: 0.5, underlying: 0).opacity ?? -1) - 0.5) < 1e-6)
    }
}
