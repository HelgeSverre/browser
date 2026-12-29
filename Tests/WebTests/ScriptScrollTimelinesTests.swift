import CoreGraphics
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct ScriptScrollTimelinesTests {
    private let url = URL(string: "https://example.test/")!

    @Test(arguments: [false, true])
    func computedStyleFollowsExplicitTimelineAcrossBoxRemoval(initiallyHidden: Bool) async throws {
        let page = Page(
            html: """
                <!doctype html>
                <div id="port" style="height:100px;overflow:auto"><div style="height:300px"></div></div>
                <main><aside\(initiallyHidden ? " hidden" : "")></aside><i style="opacity:0.6"></i></main>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 160))
        _ = try await page.evaluateConsole(
            """
            const port = document.querySelector("#port"), parentBox = document.querySelector("main");
            const item = document.querySelector("aside"), control = document.querySelector("i");
            const motion = item.animate([{opacity:0},{opacity:1}], {
              timeline:new ScrollTimeline({source:port}), fill:"both"
            });
            const live = getComputedStyle(item), plain = getComputedStyle(control);
            const errors = [];
            function check(label, progress, connected = true) {
              const expected = connected ? String(progress) : "";
              if (!(Math.abs(motion.effect.getComputedTiming().progress - progress) < 1e-6) ||
                  live.opacity !== expected || getComputedStyle(item).opacity !== expected ||
                  (live.length > 0) !== connected || (plain.length > 0) !== connected ||
                  plain.getPropertyValue("opacity") !== (connected ? "0.6" : ""))
                errors.push(label + ":" + [live.opacity, plain.opacity, live.length]);
            }
            port.scrollTop = 50;
            check("initial", 0.25);
            item.hidden = false;
            parentBox.remove();
            check("detached", 0.25, false);
            document.body.append(parentBox);
            check("reattached", 0.25);
            item.style.display = "none";
            check("hidden", 0.25);
            port.scrollTop = 150;
            check("scrolled", 0.75);
            item.style.display = "block";
            check("restored", 0.75);
            parentBox.style.display = "none";
            port.scrollTop = 100;
            check("hidden ancestor", 0.5);
            parentBox.style.display = "block";
            check("visible", 0.5);
            document.title = errors.join("|") || "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test(arguments: [false, true])
    func timelineConstructorsConvertOptionsAndInheritTheSource(quirks: Bool) async throws {
        let page = Page(html: (quirks ? "" : "<!doctype html>") + "<div></div>", url: url)
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 200))
        _ = try await page.evaluateConsole(
            """
            const subject = document.querySelector("div"), reads = [], errors = [];
            const options = {
              get axis() { reads.push("axis"); return "y"; },
              get source() { reads.push("source"); return subject; },
              get inset() { reads.push("inset"); return "auto"; },
              get subject() { reads.push("subject"); return subject; }
            };
            const scroll = new ScrollTimeline(options), view = new ViewTimeline(options);
            if (reads.join() !== "axis,source,axis,inset,subject") errors.push(reads.join());
            if (ScrollTimeline.length !== 0 || ViewTimeline.length !== 1) errors.push("arity");
            if (Object.hasOwn(ViewTimeline.prototype, "source") || "inset" in view) errors.push("prototype");
            const source = Object.getOwnPropertyDescriptor(ScrollTimeline.prototype, "source").get;
            if (source.call(view) !== document.scrollingElement || scroll.source !== subject) errors.push("source");
            try {
              const defaults = new ScrollTimeline(null);
              if (defaults.source !== document.scrollingElement || defaults.axis !== "block") errors.push("defaults");
            } catch (e) { errors.push(e.name); }
            let touched = false;
            try {
              new ViewTimeline({axis:"bad", get subject(){ touched = true; return subject; }});
              errors.push("accepted invalid axis");
            }
            catch (e) { if (!(e instanceof TypeError)) errors.push(e.name); }
            if (touched) errors.push("read after failure");
            document.title = errors.length ? errors.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func animationTimelinesKeepDetachedElementsAliveAcrossCollection() async throws {
        let page = Page(
            html: """
                <!doctype html><script>
                  function makeAnimation(view) {
                    const element = document.createElement("div");
                    const timeline = view ? new ViewTimeline({subject:element}) : new ScrollTimeline({source:element});
                    element.ownerAnimation = new Animation(null, timeline);
                    return element.ownerAnimation;
                  }
                  window.scrollMotion = makeAnimation(false);
                  window.viewMotion = makeAnimation(true);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let context = try #require(page.scripts?.context)
        context.collectCycles()
        _ = try await page.evaluateConsole(
            """
            document.title = scrollMotion.timeline.source.ownerAnimation === scrollMotion &&
              viewMotion.timeline.subject.ownerAnimation === viewMotion ? "ok" : "failed";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func progressTimelinesExposeTypedTimesAndTrackElementScroll() async throws {
        let page = Page(
            html: """
                <style>
                  #scroller { width: 100px; height: 100px; overflow: scroll }
                  #spacer { height: 300px }
                  #subject { height: 20px }
                </style>
                <div id="scroller"><div id="subject"></div><div id="spacer"></div></div>
                <script>
                  const scroller = document.getElementById("scroller");
                  const subject = document.getElementById("subject");
                  window.scrollTimeline = new ScrollTimeline({ source: scroller, axis: "y" });
                  window.viewTimeline = new ViewTimeline({ subject, axis: "block" });
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 180, height: 140))
        _ = try await page.evaluateConsole(
            """
            scroller.scrollTop = 100;
            const time = scrollTimeline.currentTime;
            const timelineDuration = scrollTimeline.duration;
            const inactive = new ScrollTimeline({ source: null });
            const animation = subject.animate(
              [{ opacity: 0 }, { opacity: 1 }],
              { duration: 100, timeline: scrollTimeline, rangeStart: "10%", rangeEnd: "90%" }
            );
            const start = animation.rangeStart, end = animation.rangeEnd;
            document.title = [
              scrollTimeline instanceof AnimationTimeline,
              viewTimeline instanceof ScrollTimeline,
              viewTimeline.source === scroller,
              inactive.source === null && inactive.currentTime === null,
              time instanceof CSSUnitValue && time.unit === "percent" && time.value > 0,
              timelineDuration instanceof CSSUnitValue && timelineDuration.value === 100,
              animation.timeline === scrollTimeline,
              animation.currentTime instanceof CSSUnitValue,
              start.rangeName === "none" && start.offset.value === 10,
              end.rangeName === "none" && end.offset.value === 90,
              document.timeline.duration === null,
            ].every(Boolean) ? "ok" : "failed";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func viewOffsetsUseScrollportEdgesAndRemainRelativeToTheScrollOrigin() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  #port { width: 100px; height: 100px; border: 5px solid; overflow: auto }
                  #item { margin-left: 140px; margin-top: 120px; width: 20px; height: 40px }
                  #tail { width: 400px; height: 400px }
                </style>
                <div id=port><div id=item></div><div id=tail></div></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 240))
        _ = try await page.evaluateConsole(
            """
            const port = document.getElementById("port");
            const subject = document.getElementById("item");
            const x = new ViewTimeline({ subject, axis: "x", inset: "10px 20%" });
            const y = new ViewTimeline({ subject, inset: "10px 20%" });
            const detached = new ViewTimeline({ subject: document.createElement("div") });
            const edges = () => [x.startOffset, x.endOffset, y.startOffset, y.endOffset].map(String).join("/");
            const before = edges();
            const early = x.currentTime.value < 0;
            port.scrollLeft = 90;
            port.scrollTop = 80;
            const after = edges();
            const progress = Math.round(y.currentTime.value);
            port.style.height = "150px";
            document.title = [before, after, edges(), early, progress,
              y.startOffset instanceof CSSUnitValue, detached.startOffset === null,
              detached.endOffset === null].join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "60px/150px/40px/150px|60px/150px/40px/150px|60px/150px/0px/150px|true|36|true|true|true"
        )
    }

    @Test func automaticViewTimelineInsetsUseSourceScrollPadding() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  #port {
                    width: 200px; height: 100px; overflow: auto;
                    scroll-padding: 10% 20px 30% 40px;
                  }
                  #item { margin-left: 220px; margin-top: 120px; width: 20px; height: 40px }
                  #tail { width: 500px; height: 500px }
                </style>
                <div id=port><div id=item></div><div id=tail></div></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 260, height: 240))
        _ = try await page.evaluateConsole(
            """
            const port = document.getElementById("port");
            const subject = document.getElementById("item");
            const vertical = new ViewTimeline({ subject, axis: "y" });
            const horizontal = new ViewTimeline({ subject, axis: "x" });
            const mixed = new ViewTimeline({ subject, axis: "y", inset: "auto 25px" });
            const offsets = timeline => [timeline.startOffset, timeline.endOffset].map(String).join("/");
            const before = [offsets(vertical), offsets(horizontal), offsets(mixed)].join("|");
            port.style.height = "200px";
            const resized = [offsets(vertical), offsets(mixed)].join("|");
            document.title = before + "|" + resized;
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "50px/150px|40px/200px|45px/150px|-20px/140px|-55px/140px")
    }

    @Test func viewInsetGeometryAndAnimatedOpacityStayInSync() async throws {
        let page = Page(
            html: """
                <div id="port" style="overflow:auto;width:200px;height:100px;scroll-padding:10% 0 20%">
                  <div style="height:200px"></div>
                  <div id="item" style="height:50px"></div>
                  <div style="height:400px"></div>
                </div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 160))
        _ = try await page.evaluateConsole(
            """
            const port = document.querySelector("#port"), item = document.querySelector("#item");
            const errors = [];
            function check(inset, first, second) {
              try {
                const timeline = new ViewTimeline({subject:item, inset});
                const motion = item.animate([{opacity:0}, {opacity:1}], {timeline,fill:"both"});
                for (const [size, font, [start, end]] of [[100,10,first], [200,12,second]]) {
                  port.style.height = size + "px";
                  item.style.fontSize = font + "px";
                  port.scrollTop = 175;
                  const progress = (175 - start) / (end - start);
                  const actual = [timeline.currentTime.value / 100, motion.effect.getComputedTiming().progress,
                                  Number(getComputedStyle(item).opacity)];
                  if (timeline.startOffset.value !== start || timeline.endOffset.value !== end ||
                      !actual.every(v => Math.abs(v - progress) < .00001))
                    errors.push([timeline.startOffset, timeline.endOffset, ...actual].join(","));
                }
                motion.cancel();
              } catch (error) { errors.push(String(error)); }
            }
            check("auto", [120,240], [40,230]);
            check("auto calc(20% - 5px)", [115,240], [35,230]);
            check("calc(10% + 1em) calc(20% - 5px)", [115,230], [35,218]);
            check([CSS.percent(10).add(CSS.em(1)), CSS.percent(20).sub(CSS.px(5))], [115,230], [35,218]);
            document.title = errors.length ? errors.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func reversedTimelinesMeasureProgressFromTheScrollOrigin() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <div id=port style="width:100px;height:100px;overflow:auto;direction:rtl">
                  <div style="position:relative;width:400px;height:400px">
                    <div id=target style="position:absolute;left:150px;top:150px;width:50px;height:50px"></div>
                  </div>
                </div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 360, height: 360))
        _ = try await page.evaluateConsole(
            """
            const source = document.getElementById("port"), subject = document.getElementById("target");
            const check = (axis, property) => {
              const scroll = new ScrollTimeline({source, axis});
              const view = new ViewTimeline({subject, axis});
              const motion = subject.animate([{opacity:0}, {opacity:1}], {timeline:view, fill:"both"});
              const samples = [0, 125, 175].map(distance => {
                source[property] = -distance;
                return [view.startOffset.value, view.endOffset.value,
                  Math.round(scroll.currentTime.value), Math.round(view.currentTime.value),
                  Math.round(Number(getComputedStyle(subject).opacity) * 100)].join(",");
              });
              motion.cancel();
              return samples.join("|");
            };
            const horizontal = check("inline", "scrollLeft");
            source.scrollLeft = 0;
            source.style.writingMode = "vertical-lr";
            document.title = horizontal + ";" + check("y", "scrollTop");
            """,
            in: page.console,
            session: session
        )
        let expected = "50,200,0,-33,0|50,200,42,50,50|50,200,58,83,83"
        #expect(page.title == "\(expected);\(expected)")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func progressTimelinesDriveConstructedAndReassignedAnimations() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <div id=port style="width:100px;height:100px;overflow:auto">
                  <div style="height:400px;padding-top:150px;box-sizing:border-box">
                    <div id=subject style="height:50px"></div>
                  </div>
                </div>
                <div id=target></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 360, height: 360))
        _ = try await page.evaluateConsole(
            """
            const source = document.getElementById("port"), target = document.getElementById("target");
            const scroll = new ScrollTimeline({source});
            const view = new ViewTimeline({subject:document.getElementById("subject")});
            const frames = [{opacity:0}, {opacity:1}];
            const motion = new Animation(new KeyframeEffect(target, frames, {fill:"both"}), scroll);
            const errors = [];
            function checkIdle(anim) {
              if (anim.currentTime !== null || anim.playState !== "idle" || getComputedStyle(target).opacity !== "1")
                errors.push("idle " + anim.playState);
            }
            function check(anim, timeline, offset, expected) {
              anim.timeline = timeline;
              source.scrollTop = offset;
              const values = [anim.currentTime?.value / 100, anim.effect.getComputedTiming().progress,
                              Number(getComputedStyle(target).opacity)];
              if (anim.timeline !== timeline || !values.every(v => Math.abs(v - expected) < .00001))
                errors.push([offset, ...values].join(","));
            }
            checkIdle(motion);
            motion.play();
            function exercise(anim) {
              check(anim, scroll, 75, .25);
              check(anim, view, 125, .5);
              check(anim, view, 175, 5/6);
              anim.timeline = new ScrollTimeline({source:null});
              if (anim.currentTime !== null || anim.effect.getComputedTiming().progress !== null ||
                  anim.playState !== "running" || getComputedStyle(target).opacity !== "1")
                errors.push("inactive " + anim.playState);
              check(anim, scroll, 150, .5);
              anim.cancel();
              checkIdle(anim);
            }
            exercise(motion);
            exercise(target.animate(frames, {timeline:scroll, fill:"both"}));
            document.title = errors.length ? errors.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func logicalTimelineAxesFollowTheScrollerWritingMode() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  .port { position:relative; width:100px; height:100px; overflow:scroll }
                  #rl { writing-mode:vertical-rl }
                  #lr { writing-mode:vertical-lr }
                  .item { position:absolute; left:140px; top:80px; width:20px; height:30px }
                  .tail { width:300px; height:300px }
                </style>
                <div id=horizontal class=port><div class=item></div><div class=tail></div></div>
                <div id=rl class=port><div class=item></div><div class=tail></div></div>
                <div id=lr class=port><div class=item></div><div class=tail></div></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 360, height: 360))
        _ = try await page.evaluateConsole(
            """
            const matching = (actual, expected) => actual.currentTime.value === expected.currentTime.value;
            const offsetMatching = (actual, expected) =>
              String(actual.startOffset) === String(expected.startOffset) &&
              String(actual.endOffset) === String(expected.endOffset);
            function axes(id, vertical) {
              const source = document.getElementById(id), subject = source.querySelector(".item");
              source.scrollLeft = 100;
              source.scrollTop = 40;
              const scroll = axis => new ScrollTimeline({ source, axis });
              const view = axis => new ViewTimeline({ subject, axis });
              const block = vertical ? "x" : "y", inline = vertical ? "y" : "x";
              return matching(scroll("block"), scroll(block)) &&
                matching(scroll("inline"), scroll(inline)) &&
                offsetMatching(view("block"), view(block)) &&
                offsetMatching(view("inline"), view(inline));
            }
            document.title = [axes("horizontal", false), axes("rl", true), axes("lr", true)].every(Boolean)
              ? "ok" : "failed";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func animationRangeAcceptsRangeObjectsWithTypedOffsets() async throws {
        let page = Page(
            html: "<div id=target></div><script>window.animation = new Animation()</script>",
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            """
            animation.rangeStart = { rangeName: "entry", offset: CSS.percent(25) };
            animation.rangeEnd = "exit 75%";
            document.title = [
              animation.rangeStart.rangeName,
              animation.rangeStart.offset.unit,
              animation.rangeStart.offset.value,
              animation.rangeEnd.rangeName,
              animation.rangeEnd.offset.value,
            ].join(":");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "entry:percent:25:exit:75")
    }

    @Test func progressTimelineRangeUsesTimeRelativeToItsStart() async throws {
        let page = Page(
            html: """
                <style>
                  #scroller { width: 200px; height: 100px; overflow: auto }
                  #animated, #tail { height: 200px }
                </style>
                <div id="scroller"><div id="animated"></div><div id="tail"></div></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 160))
        _ = try await page.evaluateConsole(
            """
            const source = document.getElementById("scroller");
            const target = document.getElementById("animated");
            source.scrollTop = 150;
            const animation = target.animate(
              [{ opacity: 0 }, { opacity: 1 }],
              { timeline: new ScrollTimeline({ source }), rangeStart: "10%", rangeEnd: "70%", fill: "both" }
            );
            const near = (actual, expected) => Math.abs(Number(actual) - expected) < 0.00001;
            const firstTime = String(animation.currentTime);
            const first = animation.effect.getComputedTiming().progress;
            const firstOpacity = getComputedStyle(target).opacity;
            source.scrollTop = 210;
            const second = animation.effect.getComputedTiming().progress;
            const secondOpacity = getComputedStyle(target).opacity;
            document.title = [
              firstTime === "40%",
              String(animation.currentTime) === "60%",
              near(first, 2 / 3),
              near(firstOpacity, 2 / 3),
              near(second, 1),
              near(secondOpacity, 1),
            ].every(Boolean) ? "ok" : [firstTime, String(animation.currentTime), first, firstOpacity, second, secondOpacity].join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
        #expect(page.scripts?.animations.nextDeadline == nil)
    }

    @Test func namedRangesTrackSubjectSizeAndScrollPosition() async throws {
        let page = Page(
            html: """
                <div id="port" style="height:100px;overflow:auto">
                  <div style="height:200px"></div>
                  <div id="item" style="height:50px"></div>
                  <div style="height:400px"></div>
                </div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 160))
        _ = try await page.evaluateConsole(
            """
            const port = document.querySelector("#port"), item = document.querySelector("#item");
            port.scrollTop = 175;
            const motion = item.animate([{opacity:0}, {opacity:1}], {
              timeline: new ViewTimeline({subject:item}), fill:"both",
              rangeStart:"entry 50%", rangeEnd:"exit 50%"
            });
            const checks = [];
            function sample(time, progress) {
              const actual = [motion.currentTime.value, motion.effect.getComputedTiming().progress,
                              Number(getComputedStyle(item).opacity)];
              if (!actual.every((v,i) => Math.abs(v - (i ? progress : time)) < 0.00001))
                checks.push(actual.join(","));
            }
            // The active interval is 125..225 in a cover interval of 100..250.
            sample(100 / 3, .5);
            item.style.height = "200px";
            port.scrollTop = 175;
            // The oversized subject now covers 100..400, with the active interval 150..350.
            sample(100 / 12, .125);
            port.scrollTop = 300;
            sample(50, .75);
            motion.rangeStart = "entry-crossing";
            motion.rangeEnd = {rangeName:"entry-crossing"};
            if (motion.rangeStart.offset.value !== 0 || motion.rangeEnd.offset.value !== 100)
              checks.push("offsets");
            port.scrollTop = 175;
            sample(25, .375);
            motion.rangeStart = "contain";
            motion.rangeEnd = "contain";
            sample(-100 / 12, 0);
            document.title = checks.length ? checks.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func lengthRangesResolveAgainstLiveTargetStyles() async throws {
        let page = Page(
            html: """
                <div id="port" style="height:100px;overflow:auto">
                  <div style="height:200px"></div>
                  <div id="subject" style="height:50px"></div>
                  <div style="height:400px"></div>
                </div>
                <div id="item" style="font-size:10px"></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 160))
        _ = try await page.evaluateConsole(
            """
            const port = document.querySelector("#port"), item = document.querySelector("#item");
            const scroll = new ScrollTimeline({source:port}), view = new ViewTimeline({subject:document.querySelector("#subject")});
            const checks = [];
            function animate(timeline, rangeStart, rangeEnd) {
              return item.animate([{opacity:0}, {opacity:1}], {timeline, rangeStart, rangeEnd, fill:"both"});
            }
            function sample(anim, start, end, time, progress) {
              const result = [anim.currentTime.value, anim.effect.getComputedTiming().progress,
                              Number(getComputedStyle(item).opacity)];
              if (String(anim.rangeStart.offset) !== start || String(anim.rangeEnd.offset) !== end ||
                  !result.every((n,i) => Math.abs(n - (i ? progress : time)) < 0.00001))
                checks.push([anim.rangeStart.offset,anim.rangeEnd.offset,...result].join(","));
            }
            try {
              port.scrollTop = 175;
              const end = CSS.px(20);
              const a = animate(view, "entry 10px", {rangeName:"exit",offset:end});
              end.value = 40;
              // Cover is 100..250. Entry starts at 100 and exit at 200.
              sample(a, "10px", "20px", 100 * 65 / 150, 65 / 110);
              a.rangeStart = "entry 1em";
              a.rangeEnd = {rangeName:"exit", offset:CSS.em(2)};
              item.style.fontSize = "12px";
              sample(a, "12px", "24px", 42, 63 / 112);
              a.rangeStart = "entry calc(20% + 1em)";
              a.rangeEnd = {rangeName:"exit", offset:CSS.percent(100).sub(CSS.px(10))};
              sample(a, "calc(20% + 12px)", "calc(100% - 10px)", 100 * 53 / 150, 53 / 118);
              item.style.fontSize = "10px";
              sample(a, "calc(20% + 10px)", "calc(100% - 10px)", 100 * 55 / 150, 55 / 120);
              item.style.fontSize = "12px";
              a.cancel();
              const b = animate(scroll, "10em", {offset:CSS.px(360)});
              sample(b, "120px", "360px", 10, 55 / 240);
              b.rangeEnd = "30em";
              item.style.fontSize = "10px";
              sample(b, "100px", "300px", 100 * 75 / 550, 75 / 200);
              b.rangeStart = {offset:CSS.percent(10).add(CSS.px(20))};
              b.rangeEnd = "calc(80% - 40px)";
              sample(b, "calc(10% + 20px)", "calc(80% - 40px)", 100 * 100 / 550, 100 / 325);
              for (const bad of ["entry 5deg", {offset:CSS.s(2)}, "calc(50% + 2s)", "calc(2 + 4)"]) {
                try { b.rangeStart = bad; checks.push("accepted invalid unit"); }
                catch (e) { if (!(e instanceof TypeError)) checks.push(String(e)); }
              }
            } catch (error) { checks.push(String(error)); }
            document.title = checks.length ? checks.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func viewSourcesFollowScrollContainersWhileExplicitSourcesStayBound() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <div id=outer style="height:100px;overflow:auto">
                  <div id=inner style="height:300px">
                    <div id=subject style="height:40px"></div>
                    <div id=target></div>
                  </div>
                </div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 360, height: 360))
        _ = try await page.evaluateConsole(
            """
            const outer = document.getElementById("outer"), inner = document.getElementById("inner");
            const subject = document.getElementById("subject"), target = document.getElementById("target");
            outer.scrollTop = 50;
            const view = new ViewTimeline({subject}), scroll = new ScrollTimeline({source:inner});
            const fixed = new ScrollTimeline({source:outer});
            target.animate([{opacity:0}, {opacity:1}], {timeline:fixed, fill:"both"});
            const errors = [];
            function check(source, height, offset) {
              const expected = 100 * (height + offset) / (height + 40);
              if (view.source !== source || view.startOffset?.value !== -height || view.endOffset?.value !== 40 ||
                  !(Math.abs(view.currentTime?.value - expected) < .00001) || scroll.currentTime !== null ||
                  getComputedStyle(target).opacity !== "0.25")
                errors.push([inner.style.overflow, view.currentTime?.value, getComputedStyle(target).opacity].join(","));
            }
            for (const value of ["auto", "scroll", "hidden", "visible", "clip"]) {
              inner.style.overflow = value;
              if (value === "visible" || value === "clip") check(outer, 100, 50);
              else check(inner, 300, 0);
            }
            subject.remove();
            if (view.source !== null || view.currentTime !== null) errors.push("detached");
            inner.append(subject);
            check(outer, 100, 50);
            subject.style.display = "none";
            if (view.source !== null || view.startOffset !== null) errors.push("hidden");
            document.title = errors.length ? errors.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func samplesExplicitScrollSourcesAndSeparateViewSubjects() async throws {
        let page = Page(
            html: """
                <style>
                  #source, #viewport { width: 200px; height: 100px; overflow: auto }
                  #source-content { height: 300px }
                  #before { height: 100px }
                  #subject { height: 100px }
                  #after { height: 200px }
                </style>
                <div id=source><div id=source-content></div></div>
                <div id=viewport><div id=before></div><div id=subject></div><div id=after></div></div>
                <div id=scroll-target></div><div id=view-target></div>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.makeLayout(viewport: CGSize(width: 240, height: 360))
        _ = try await page.evaluateConsole(
            """
            const source = document.getElementById("source");
            const viewport = document.getElementById("viewport");
            const subject = document.getElementById("subject");
            const scrollTarget = document.getElementById("scroll-target");
            const viewTarget = document.getElementById("view-target");
            source.scrollTop = 100;
            viewport.scrollTop = 100;
            const scrollAnimation = scrollTarget.animate(
              [{ opacity: 0 }, { opacity: 1 }],
              { timeline: new ScrollTimeline({ source }), fill: "both" }
            );
            const view = new ViewTimeline({ subject, inset: "10px 20%" });
            const symmetric = new ViewTimeline({ subject, inset: "20%" });
            const endInset = CSS.percent(20);
            const typed = new ViewTimeline({ subject, inset: new Set([CSS.px(10), endInset]) });
            endInset.value = 70;
            const single = new ViewTimeline({ subject, inset: [CSS.percent(20)] });
            const automatic = new ViewTimeline({ subject, inset: [new CSSKeywordValue("auto")] });
            const invalid = [
              null, 10, ["10px"], [], [CSS.deg(1)], [new CSSKeywordValue("none")], [CSS.px(1), CSS.px(2), CSS.px(3)],
            ];
            const rejectsInvalid = invalid.every(inset => {
              try { new ViewTimeline({ subject, inset }); return false; }
              catch (e) { return e instanceof TypeError; }
            });
            let rejected = false;
            try { new ViewTimeline({ subject, inset: "10px 20% auto" }); }
            catch (e) { rejected = e instanceof TypeError; }
            const viewAnimation = viewTarget.animate(
              [{ opacity: 0 }, { opacity: 1 }],
              { timeline: view, fill: "both" }
            );
            const near = (actual, expected) => Math.abs(Number(actual) - expected) < 0.00001;
            const first = [
              near(scrollAnimation.effect.getComputedTiming().progress, .5),
              near(getComputedStyle(scrollTarget).opacity, .5),
              rejected, rejectsInvalid,
              [0, "0 0px", ["auto"], {toString(){ return "0%"; }}].every(inset => {
                try { return new ViewTimeline({subject, inset}).startOffset.value === automatic.startOffset.value; }
                catch { return false; }
              }),
              near(typed.currentTime.value, 100 * 80 / 170),
              near(view.currentTime.value, 100 * 80 / 170),
              near(viewAnimation.effect.getComputedTiming().progress, 80 / 170),
              near(getComputedStyle(viewTarget).opacity, 80 / 170),
            ];
            source.scrollTop = 140;
            viewport.scrollTop = 150;
            const second = [
              near(scrollAnimation.effect.getComputedTiming().progress, .7),
              near(getComputedStyle(scrollTarget).opacity, .7),
              near(single.currentTime.value, symmetric.currentTime.value),
              near(symmetric.currentTime.value, 100 * 130 / 160),
              near(view.currentTime.value, 100 * 130 / 170),
              near(viewAnimation.effect.getComputedTiming().progress, 130 / 170),
              near(getComputedStyle(viewTarget).opacity, 130 / 170),
            ];
            viewport.style.height = "200px";
            viewport.scrollTop = 100;
            const resized = [
              near(typed.currentTime.value, 64),
              near(automatic.currentTime.value, 100 * 200 / 300),
              near(view.currentTime.value, 100 * 160 / 250),
              near(viewAnimation.effect.getComputedTiming().progress, 160 / 250),
              near(getComputedStyle(viewTarget).opacity, 160 / 250),
              near(new ViewTimeline({ subject, inset: "auto" }).currentTime.value, 100 * 200 / 300),
            ];
            document.title = first.concat(second, resized).every(Boolean) ? "ok" : [
              first.join(","), second.join(","), resized.join(","),
              view.currentTime.value,
              scrollAnimation.effect.getComputedTiming().progress,
              getComputedStyle(scrollTarget).opacity,
              viewAnimation.effect.getComputedTiming().progress,
              getComputedStyle(viewTarget).opacity,
            ].join(":");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }
}
