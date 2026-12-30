import Foundation
import JavaScript
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct WebAnimationsTests {
    private let url = URL(string: "https://example.test/")!

    @Test func animationPrototypesAndWebIDLShape() async throws {
        let page = Page(
            html: """
                <script>
                  const a = new Animation();
                  let errors = 0;
                  for (const fn of [
                    () => new CSSAnimation(),
                    () => new CSSTransition(),
                    () => Object.getOwnPropertyDescriptor(CSSAnimation.prototype, "animationName").get.call(a),
                    () => Object.getOwnPropertyDescriptor(CSSTransition.prototype, "transitionProperty").get.call(a),
                    () => { a.playbackRate = NaN; },
                    () => { a.currentTime = Infinity; },
                    () => { a.startTime = -Infinity; },
                    () => { a.updatePlaybackRate(NaN); },
                  ]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) errors++; }
                  }

                  let eventFired = false;
                  a.addEventListener("custom", () => { eventFired = true; });
                  a.dispatchEvent(new Event("custom"));
                  a.id = "idle-one";

                  if (Animation.length === 0 &&
                      Object.getPrototypeOf(Animation.prototype) === EventTarget.prototype &&
                      Object.getPrototypeOf(CSSAnimation.prototype) === Animation.prototype &&
                      Object.getPrototypeOf(CSSAnimation) === Animation &&
                      Object.getPrototypeOf(CSSTransition.prototype) === Animation.prototype &&
                      Object.getPrototypeOf(CSSTransition) === Animation &&
                      a instanceof Animation && a instanceof EventTarget &&
                      a.id === "idle-one" && a.playState === "idle" &&
                      a.currentTime === null && a.startTime === null && a.playbackRate === 1 &&
                      a.onfinish === null && a.oncancel === null && a.onremove === null &&
                      a.ready instanceof Promise && a.ready === a.ready &&
                      a.finished instanceof Promise && a.finished === a.finished &&
                      eventFired && errors === 8) {
                    document.title = "ok";
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func elementAnimateLifecycleAndControlledClockCompletion() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <section id="parent"><div id="box"></div></section>
                <div id="host"></div>
                <script>
                  const parent = document.getElementById("parent");
                  const box = document.getElementById("box");
                  const host = document.getElementById("host");
                  const shadow = host.attachShadow({ mode: "open" });
                  const inner = document.createElement("span");
                  shadow.appendChild(inner);

                  const log = [];
                  const anim = box.animate(
                    [{ opacity: 0 }, { opacity: 1 }],
                    { duration: 1000, id: "fade", fill: "forwards" }
                  );
                  anim.onfinish = e => log.push("onfinish:" + (e instanceof AnimationPlaybackEvent) + ":" + e.currentTime);
                  anim.addEventListener("finish", e => log.push("listener:" + e.currentTime));
                  anim.ready.then(resolved => log.push("ready:" + (resolved === anim)));
                  anim.finished.then(resolved => log.push("finished:" + (resolved === anim)));

                  const shadowAnim = inner.animate({ opacity: [0, 1], backgroundColor: ["red", "blue"] }, 500);

                  const checks1 = [
                    anim instanceof Animation,
                    anim.id === "fade",
                    anim.playState === "running",
                    anim.currentTime === 0,
                    anim.startTime === 0,
                    box.getAnimations().length === 1 && box.getAnimations()[0] === anim,
                    parent.getAnimations().length === 0,
                    parent.getAnimations({ subtree: true }).length === 1 && parent.getAnimations({ subtree: true })[0] === anim,
                    document.getAnimations().length === 1 && document.getAnimations()[0] === anim,
                    shadow.getAnimations().length === 1 && shadow.getAnimations()[0] === shadowAnim,
                  ].every(Boolean);
                  log.push("c1:" + checks1);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.diagnostics.isEmpty)

        // Advance 400ms, pause, verify time freezes and no premature finish.
        clock.withLock { $0 = start + .milliseconds(400) }
        _ = try await page.evaluateConsole(
            """
            const t1 = anim.currentTime;
            anim.pause();
            log.push("paused:" + anim.playState + ":" + t1 + ":" + (anim.startTime === null));
            """,
            in: page.console,
            session: session
        )

        // Advance 500ms while paused; shadowAnim completes at 500ms total.
        clock.withLock { $0 = start + .milliseconds(900) }
        _ = try await page.runDueTask(session: session)
        _ = try await page.evaluateConsole(
            """
            log.push("held:" + anim.currentTime + ":" + shadowAnim.playState + ":" + shadow.getAnimations().length);
            anim.play();
            log.push("resumed:" + anim.playState + ":" + anim.currentTime);
            """,
            in: page.console,
            session: session
        )

        // Remaining 600ms of anim finishes at start + 1500ms.
        #expect(page.nextTaskDeadline == start + .milliseconds(1500))
        clock.withLock { $0 = start + .milliseconds(1500) }
        _ = try await page.runDueTask(session: session)
        #expect(page.nextTaskDeadline == nil)

        _ = try await page.evaluateConsole(
            """
            log.push("after:" + anim.playState + ":" + anim.currentTime + ":" + box.getAnimations().length);
            document.title = log.join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "c1:true|ready:true|paused:paused:400:true|held:400:finished:0|resumed:running:400|finished:true|onfinish:true:1000|listener:1000|after:finished:1000:1"
        )
    }

    @Test func scriptSeesOneAnimationTimeThroughItsMicrotaskCheckpoint() async throws {
        let clock = Mutex((instant: ContinuousClock.now, ticking: false))
        let page = Page(html: "<div style='position: relative'></div>", url: url)
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            now: {
                clock.withLock { state in
                    if state.ticking { state.instant += .milliseconds(1) }
                    return state.instant
                }
            }
        )
        clock.withLock { $0.ticking = true }
        _ = try await page.evaluateConsole(
            """
            const box = document.querySelector('div');
            const running = box.animate([{ left: '10px' }, { left: '210px' }], 1000);
            const held = box.animate([{ opacity: 0 }, { opacity: 1 }], 1000);
            held.pause();
            held.currentTime = 250;
            running.currentTime = 500;
            const start = document.timeline.currentTime;
            const mark = performance.now();
            function stable() {
              return running.currentTime === 500 && document.timeline.currentTime === start &&
                getComputedStyle(box).left === '110px' && held.currentTime === 250;
            }
            const first = stable();
            queueMicrotask(() => {
              document.title = [first, stable(), performance.now() > mark].join();
            });
            requestAnimationFrame(time => {
              document.title += '|' + [time === document.timeline.currentTime, time > start,
                running.currentTime > 500, held.currentTime === 250].join();
            });
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true,true,true")
        clock.withLock { $0.instant += .milliseconds(100) }
        while !page.title.contains("|"), try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "true,true,true|true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func cancelRejectsFinishedPromiseAndFinishRejectsInvalidStates() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  const log = [];
                  const a = box.animate([{ opacity: 0 }, { opacity: 1 }], 1000);
                  const oldFinished = a.finished;
                  oldFinished.catch(err => log.push("abort:" + (err instanceof DOMException) + ":" + err.name));
                  a.oncancel = e => log.push("oncancel:" + (e instanceof AnimationPlaybackEvent) + ":" + (e.currentTime === null));
                  a.cancel();
                  log.push("idle:" + a.playState + ":" + (a.finished !== oldFinished) + ":" + box.getAnimations().length);

                  const inf = box.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 100, iterations: Infinity });
                  try { inf.finish(); } catch (e) { log.push("inf:" + e.name); }
                  inf.cancel();

                  const zeroRate = box.animate([{ opacity: 0 }, { opacity: 1 }], 100);
                  zeroRate.playbackRate = 0;
                  try { zeroRate.finish(); } catch (e) { log.push("zero:" + e.name); }
                  zeroRate.cancel();

                  const fast = box.animate([{ opacity: 0 }, { opacity: 1 }], 500);
                  fast.onfinish = e => log.push("fast:" + e.currentTime);
                  fast.finish();

                  let badArgs = 0;
                  for (const fn of [
                    () => box.animate(),
                    () => box.animate(42),
                    () => box.animate([{ opacity: 0 }], -1),
                    () => box.animate([{ opacity: 0 }], { duration: NaN }),
                    () => box.animate([{ offset: 1.5, opacity: 1 }], 100),
                    () => box.animate([{ offset: 0.8 }, { offset: 0.2 }], 100),
                    () => box.animate([{ opacity: 0 }], { direction: "sideways" }),
                  ]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) badArgs++; }
                  }
                  log.push("bad:" + badArgs);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        // Web Animations 1 queues cancel and finish AnimationPlaybackEvents asynchronously
        // rather than dispatching them synchronously inside cancel() / finish().
        #expect(
            page.title
                == "idle:idle:true:0|inf:InvalidStateError|zero:InvalidStateError|bad:7|abort:true:AbortError"
        )

        while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
            _ = try await page.runDueTask(session: session)
        }
        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "idle:idle:true:0|inf:InvalidStateError|zero:InvalidStateError|bad:7|abort:true:AbortError|oncancel:true:true|fast:500"
        )
    }

    @Test func discardedAnimationsReleaseCyclicHandlersAndPromises() throws {
        let context = JSContext()
        let clock = PerformanceClock()
        let events = EventInterfaces(context: context, clock: clock)
        let animations = ScriptAnimations(context: context, events: events, clock: clock)
        defer {
            animations.close()
            withExtendedLifetime((events, animations)) { context.invalidate() }
        }
        weak var tracked: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { tracked = object }
            return .undefined
        }
        try autoreleasepool {
            _ = try context.evaluate(
                """
                (() => {
                  const anim = new Animation();
                  anim.onfinish = () => anim;
                  anim.addEventListener("cancel", () => anim);
                  const r = anim.ready;
                  const f = anim.finished;
                  anim.finish();
                  track(anim);
                  return r && f;
                })()
                """
            )
            try animations.deliverDue()
            #expect(tracked != nil)
        }
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test func cssKeyframesRuleAndKeyframeRuleCSSOMBindings() async throws {
        let page = Page(
            html: """
                <style>
                  @keyframes fade {
                    from { opacity: 0; }
                    50% { opacity: 0.5; }
                    to { opacity: 1; }
                  }
                </style>
                <script>
                  const sheet = document.styleSheets[0];
                  const kf = sheet.cssRules[0];
                  const spreadRules = [...sheet.cssRules];
                  const spreadKeyframes = [...kf.cssRules];
                  const initialKeys = spreadKeyframes.map(r => r.keyText);
                  const foundFrom = kf.findRule("from");
                  const found0 = kf.findRule("0%");
                  const found50 = kf.findRule("50%");

                  // appendRule appends without re-sorting; invalid syntax is ignored.
                  kf.appendRule("75% { opacity: 0.75; }");
                  kf.appendRule("not a rule");
                  const afterAppend = Array.from({ length: kf.cssRules.length }, (_, i) => kf.cssRules[i].keyText);

                  // Duplicate selector: findRule and deleteRule target the last matching rule.
                  kf.appendRule("50% { opacity: 0.9; }");
                  const last50Opacity = kf.findRule("50%").style.opacity;
                  kf.deleteRule("50%");
                  const remaining50Opacity = kf.findRule("50%").style.opacity;
                  kf.deleteRule("50%");
                  const afterDelete = Array.from({ length: kf.cssRules.length }, (_, i) => kf.cssRules[i].keyText);

                  // Mutating keyText, style (ignoring !important), and name updates cssText.
                  foundFrom.style.setProperty("opacity", "0.2");
                  foundFrom.style.setProperty("opacity", "0.9", "important");
                  foundFrom.keyText = "10%";
                  let badKeyError = "";
                  try { foundFrom.keyText = "bogus"; } catch (e) { badKeyError = e.name; }
                  kf.name = "fade-renamed";

                  // insertRule with @keyframes creates a CSSKeyframesRule.
                  const insertedIndex = sheet.insertRule("@keyframes spin { to { transform: rotate(360deg); } }", 1);
                  const inserted = sheet.cssRules[insertedIndex];

                  if (kf instanceof CSSKeyframesRule && kf instanceof CSSRule &&
                      spreadRules.length === 1 && spreadRules[0] === kf &&
                      spreadKeyframes.length === 3 &&
                      kf.type === CSSRule.KEYFRAMES_RULE && CSSRule.KEYFRAMES_RULE === 7 &&
                      CSSRule.KEYFRAME_RULE === 8 &&
                      foundFrom instanceof CSSKeyframeRule && foundFrom instanceof CSSRule &&
                      foundFrom.type === 8 && foundFrom === found0 && foundFrom === kf[0] &&
                      foundFrom.parentRule === kf && foundFrom.parentStyleSheet === sheet &&
                      found50.keyText === "50%" &&
                      initialKeys.join(",") === "0%,50%,100%" &&
                      afterAppend.join(",") === "0%,50%,100%,75%" &&
                      last50Opacity === "0.9" && remaining50Opacity === "0.5" &&
                      afterDelete.join(",") === "0%,100%,75%" &&
                      kf.length === 3 &&
                      foundFrom.keyText === "10%" && foundFrom.style.opacity === "0.2" &&
                      badKeyError === "SyntaxError" &&
                      kf.name === "fade-renamed" && kf.cssText.includes("@keyframes fade-renamed") &&
                      inserted instanceof CSSKeyframesRule && inserted.name === "spin" &&
                      inserted.findRule("to").keyText === "100%") {
                    document.title = "ok";
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func cssAnimationAndTransitionLifecycleEventsDispatchWithExactElapsedTime() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes pulse { from { opacity: 0 } to { opacity: 1 } }
                  #iter { animation: pulse 200ms linear 2 }
                  #neg { animation: pulse 200ms linear -50ms }
                  #cancel { animation: pulse 400ms linear }
                  #pseudo::before { content: "x"; animation: pulse 100ms linear }
                  #trans { opacity: 1; transition: opacity 200ms linear 50ms }
                  #trans-cancel { opacity: 1; transition: opacity 200ms linear 100ms }
                </style>
                <div id="iter"></div>
                <div id="neg"></div>
                <div id="cancel"></div>
                <div id="pseudo"></div>
                <div id="trans"></div>
                <div id="trans-cancel"></div>
                <script>
                  const log = [];
                  function fmt(n) { return Math.round(n * 1000) / 1000; }
                  for (const type of ["animationstart", "animationiteration", "animationend", "animationcancel"]) {
                    document.addEventListener(type, e => {
                      if (e instanceof AnimationEvent && e.bubbles && !e.cancelable && e.isTrusted) {
                        log.push(e.target.id + ":" + e.type + ":" + e.animationName + ":" + fmt(e.elapsedTime) + ":" + e.pseudoElement);
                      }
                    });
                  }
                  for (const type of ["transitionrun", "transitionstart", "transitionend", "transitioncancel"]) {
                    document.addEventListener(type, e => {
                      if (e instanceof TransitionEvent && e.bubbles && !e.cancelable && e.isTrusted) {
                        log.push(e.target.id + ":" + e.type + ":" + e.propertyName + ":" + fmt(e.elapsedTime));
                      }
                    });
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        var layout: LayoutEngine? = page.makeLayout(viewport: CGSize(width: 200, height: 100))
        _ = layout?.paint(scroll: 0)

        func drainDue() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                if let update = try await page.runDueTask(session: session) {
                    _ = update.applyLayout(to: &layout)
                } else {
                    break
                }
            }
        }

        // t=0: animationstart fires for iter (0), neg (0.05), cancel (0), pseudo (0, ::before).
        try await drainDue()

        // Trigger both transitions at t=0.
        _ = try await page.evaluateConsole(
            """
            document.getElementById("trans").style.opacity = "0";
            document.getElementById("trans-cancel").style.opacity = "0";
            getComputedStyle(document.getElementById("trans")).opacity;
            getComputedStyle(document.getElementById("trans-cancel")).opacity;
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        // t=50ms: trans enters active (transitionstart:0), trans-cancel is still in delay -> cancel it via display:none (no transitionstart!).
        clock.withLock { $0 = start + .milliseconds(50) }
        try await drainDue()
        _ = try await page.evaluateConsole(
            """
            document.getElementById("trans-cancel").style.display = "none";
            getComputedStyle(document.getElementById("trans-cancel")).display;
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        // t=100ms: pseudo ends (0.1); cancel #cancel via display:none mid-flight (0.1).
        clock.withLock { $0 = start + .milliseconds(100) }
        try await drainDue()
        _ = try await page.evaluateConsole(
            """
            document.getElementById("cancel").style.display = "none";
            getComputedStyle(document.getElementById("cancel")).display;
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        // t=150ms: neg ends (0.2).
        clock.withLock { $0 = start + .milliseconds(150) }
        try await drainDue()

        // t=200ms: iter fires animationiteration (0.2).
        clock.withLock { $0 = start + .milliseconds(200) }
        try await drainDue()

        // t=250ms: trans ends (0.2).
        clock.withLock { $0 = start + .milliseconds(250) }
        try await drainDue()

        // t=400ms: iter ends (0.4).
        clock.withLock { $0 = start + .milliseconds(400) }
        try await drainDue()

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        let entries = Set(page.title.split(separator: "|").map(String.init))
        #expect(page.diagnostics.isEmpty)
        #expect(entries.contains("iter:animationstart:pulse:0:"))
        #expect(entries.contains("iter:animationiteration:pulse:0.2:"))
        #expect(entries.contains("iter:animationend:pulse:0.4:"))
        #expect(entries.contains("neg:animationstart:pulse:0.05:"))
        #expect(entries.contains("neg:animationend:pulse:0.2:"))
        #expect(entries.contains("cancel:animationstart:pulse:0:"))
        #expect(entries.contains("cancel:animationcancel:pulse:0.1:"))
        #expect(entries.contains("pseudo:animationstart:pulse:0:::before"))
        #expect(entries.contains("pseudo:animationend:pulse:0.1:::before"))
        #expect(entries.contains("trans:transitionrun:opacity:0"))
        #expect(entries.contains("trans:transitionstart:opacity:0"))
        #expect(entries.contains("trans:transitionend:opacity:0.2"))
        #expect(entries.contains("trans-cancel:transitionrun:opacity:0"))
        #expect(entries.contains("trans-cancel:transitioncancel:opacity:0"))
        #expect(!entries.contains("trans-cancel:transitionstart:opacity:0"))
    }

    @Test func liveGetAnimationsCompositeOrderPlaybackControlAndKeyframesMutation() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                  #box {
                    background-color: rgb(255, 0, 0);
                    transition: background-color 1s linear;
                    animation: fade 2s linear forwards;
                  }
                </style>
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  getComputedStyle(box).backgroundColor;
                  box.style.backgroundColor = "rgb(0, 0, 255)";
                  getComputedStyle(box).backgroundColor;
                  const webAnim = box.animate([{ transform: "translateX(0px)" }, { transform: "translateX(100px)" }], { duration: 1000 });
                  const list1 = box.getAnimations();
                  const list2 = box.getAnimations();
                  const types = list1.map(a =>
                    a instanceof CSSTransition ? "T:" + a.transitionProperty :
                    a instanceof CSSAnimation ? "A:" + a.animationName :
                    "W"
                  );
                  const stable = list1.length === 3 && list1.every((a, i) => a === list2[i]) && list1[2] === webAnim;
                  const cssAnim = list1[1];
                  cssAnim.pause();
                  cssAnim.currentTime = 1000;
                  const pausedAtHalf = cssAnim.playState === "paused" && cssAnim.currentTime === 1000;
                  // Mutate @keyframes via CSSOM and verify the live animation picks up the updated stop.
                  const kfRule = document.styleSheets[0].cssRules[0];
                  kfRule.findRule("to").style.opacity = "0.5";
                  const computedOpacity = getComputedStyle(box).opacity;
                  list1[0].cancel();
                  const afterCancelCount = box.getAnimations().length;
                  cssAnim.play();
                  const resumed = cssAnim.playState === "running";
                  cssAnim.finish();
                  const finished = cssAnim.playState === "finished" && cssAnim.currentTime === 2000;
                  if (stable && pausedAtHalf && resumed && finished &&
                      types.join(",") === "T:background-color,A:fade,W" &&
                      afterCancelCount === 2 && computedOpacity === "0.25") {
                    document.title = "ok";
                  } else {
                    document.title = [stable, pausedAtHalf, resumed, finished, types.join(","), afterCancelCount, computedOpacity].join("|");
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test(arguments: ["replace", "add", "accumulate"])
    func animatedPositionsUpdateBothAxesAndRestoreOnCancel(_ composite: String) async throws {
        let page = Page(
            html: """
                <div style="background-position: 10px 20px; mask-position: 5px 6px"></div>
                <script>
                  const box = document.querySelector('div');
                  const frame = { backgroundPosition: '2px 3px, 4px 5px', maskPosition: '7px 8px' };
                  const animation = box.animate([frame, frame], { duration: 1000, composite: '\(composite)' });
                  animation.pause();
                  animation.currentTime = 500;
                  const style = getComputedStyle(box);
                  const values = [style.backgroundPosition, style.backgroundPositionX, style.backgroundPositionY,
                    style.maskPosition, style.getPropertyValue('-webkit-mask-position-x'),
                    style.getPropertyValue('-webkit-mask-position-y')];
                  animation.cancel();
                  values.push(getComputedStyle(box).backgroundPosition, getComputedStyle(box).maskPosition);
                  document.title = values.join('|');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let animated =
            composite == "replace"
            ? "2px 3px, 4px 5px|2px, 4px|3px, 5px|7px 8px|7px|8px"
            : "12px 23px, 14px 25px|12px, 14px|23px, 25px|12px 14px|12px|14px"
        #expect(page.title == animated + "|10px 20px|5px 6px")
    }

    @Test func animatedVariablesUpdateComputedAndUsedLonghands() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  div { position: relative; --space: 4px; left: var(--space); top: var(--missing, 6px);
                        width: calc(30px + var(--space)); height: 10px }
                  @keyframes shift { from { --space: 20px } to { --space: 100px } }
                </style>
                <div></div>
                <script>
                  const box = document.querySelector('div'), samples = [];
                  function read() {
                    const style = getComputedStyle(box), bounds = box.getBoundingClientRect();
                    samples.push([style.left, style.width, style.top, bounds.x, bounds.width].join());
                  }
                  function sample(effect) {
                    effect.pause();
                    for (const time of [250, 750]) {
                      effect.currentTime = time;
                      read();
                    }
                    effect.cancel();
                    read();
                  }
                  read();
                  sample(box.animate({'--space': ['20px', '100px']}, 1000));
                  CSS.registerProperty({ name:'--space', syntax:'<length>', inherits:false, initialValue:'0px' });
                  box.style.animation = 'shift 1s linear paused';
                  sample(box.getAnimations()[0]);
                  document.title = samples.join('|');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        let expected = [4, 20, 100, 4, 40, 80, 4].map { "\($0)px,\($0 + 30)px,6px,\($0),\($0 + 30)" }
        #expect(page.title == expected.joined(separator: "|"))
    }

    @Test func inheritedAnimatedVariablesReachDescendantsUntilOverridden() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  div { margin-left: var(--step); padding-left: var(--own); height: 4px }
                </style>
                <section><div></div><div style="--step:6px"></div><article><div></div></article></section>
                <div></div>
                <script>
                  CSS.registerProperty({name:'--step', syntax:'<length>', inherits:true, initialValue:'6px'});
                  CSS.registerProperty({name:'--own', syntax:'<length>', inherits:false, initialValue:'3px'});
                  const host = document.querySelector('section'), samples = [];
                  function read() {
                    for (const child of document.querySelectorAll('div')) {
                      const s = getComputedStyle(child);
                      samples.push([s.getPropertyValue('--step'), s.marginLeft, s.paddingLeft,
                                    child.getBoundingClientRect().x].join());
                    }
                  }
                  read();
                  const effect = host.animate({'--step':['10px','90px'], '--own':['10px','90px']}, 1000);
                  effect.pause();
                  for (const ms of [250, 750]) {
                    effect.currentTime = ms;
                    read();
                  }
                  effect.cancel();
                  read();
                  host.style.transition = '--step 1s -500ms linear';
                  host.style.setProperty('--step', '106px');
                  read();
                  document.title = samples.join('|');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        let expected = [6, 30, 70, 6, 56].flatMap { [$0, 6, $0, 6] }.map { "\($0)px,\($0)px,3px,\($0)" }
        #expect(page.title == expected.joined(separator: "|"))
    }

    @Test func animatedVariablesRespectWinningLonghandsAndOtherEffects() async throws {
        let page = Page(
            html: """
                <style>
                  div { --gap: 7px; margin: var(--gap); margin-left: 2px; padding: var(--gap) }
                </style>
                <div></div>
                <script>
                  const box = document.querySelector('div'), samples = [];
                  function read() {
                    const style = getComputedStyle(box);
                    samples.push(style.marginLeft, style.marginRight, style.paddingTop);
                  }
                  const gap = box.animate({'--gap': ['14px', '9px red']}, 1000);
                  gap.pause();
                  gap.currentTime = 250;
                  const padding = box.animate({paddingTop: ['20px', '40px']}, 1000);
                  padding.pause();
                  padding.currentTime = 500;
                  read();
                  padding.cancel();
                  read();
                  gap.currentTime = 750;
                  read();
                  gap.cancel();
                  read();
                  document.title = samples.join();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2px,14px,30px,2px,14px,14px,2px,0px,0px,2px,7px,7px")
    }

    @Test func registeredLengthsInterpolateWhileUnregisteredPropertiesRemainDiscrete() async throws {
        let page = Page(
            html: """
                <style>
                  @property --Size { syntax: "<length>"; inherits: false; initial-value: 0px }
                  @keyframes grow { from { --Size: 1em } to { --Size: 100px } }
                  div { font-size: 20px; --Size: 1em; --size: 1em }
                </style>
                <div></div>
                <script>
                  const box = document.querySelector("div");
                  const samples = [];
                  function sample(effect, name) {
                    const read = () => getComputedStyle(box).getPropertyValue(name);
                    if (!effect) { samples.push('missing'); return; }
                    effect.pause();
                    for (const time of [250, 500]) {
                      effect.currentTime = time;
                      samples.push(read());
                    }
                    effect.cancel();
                    samples.push(read());
                  }
                  box.style.animation = "grow 1s linear paused";
                  sample(box.getAnimations()[0], '--Size');
                  box.style.animation = "none";
                  for (const name of ['--Size', '--size']) {
                    sample(box.animate({ [name]: ['1em', '100px'] }, 1000), name);
                  }
                  CSS.registerProperty({ name:'--shift', syntax:'<length>', inherits:false, initialValue:'-8px' });
                  box.style.transition = '--shift 1s linear';
                  getComputedStyle(box).getPropertyValue('--shift');
                  box.style.setProperty('--shift', '24px');
                  sample(box.getAnimations()[0], '--shift');
                  document.title = samples.join();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "40px,60px,20px,40px,60px,20px,1em,100px,1em,0px,8px,24px")
    }

    @Test func effectEasingPrecedesKeyframeSelectionAndEndpointComposition() async throws {
        let page = Page(
            html: """
                <style>
                @keyframes drift {
                    from { left: 40px; animation-composition: add }
                    to { left: 120px; animation-composition: replace }
                }
                div { position: relative; left: 25px }
                #css { animation: drift 1s linear -0.5s paused both; animation-composition: accumulate }
                </style>
                <div id="css"></div><div id="script"></div>
                <script>
                const css = document.getElementById('css');
                const box = document.getElementById('script');
                const effect = css.getAnimations()[0].effect;
                const values = [getComputedStyle(css).left, effect.composite,
                    ...effect.getKeyframes().map(frame => frame.composite)];
                function sample(frames, easing) {
                    const animation = box.animate(frames, { duration: 1000, easing });
                    animation.pause();
                    animation.currentTime = 500;
                    values.push(getComputedStyle(box).left, animation.effect.getComputedTiming().progress);
                    animation.cancel();
                }
                const pair = [{ left: '40px' }, { left: '120px' }];
                sample(pair, 'linear');
                sample(pair, 'cubic-bezier(0.2,-0.5,0.8,-0.5)');
                sample(pair, 'cubic-bezier(0.2,1.5,0.8,1.5)');
                sample([{ left: '0px', easing: 'steps(3, end)' }, { left: '90px', offset: 0.25 },
                    { left: '120px' }], 'cubic-bezier(0.2,0,0.8,0)');
                document.title = values.join("|");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "92.5px|accumulate|add|replace|80px|0.5|20px|-0.25|140px|1.25|30px|0.125")
    }

    @Test func percentageTransformAnimationResolvesReferenceBoxBeforeGeometryRead() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>
                  @keyframes shift {
                    from { transform: translate(0%, 0%); }
                    to { transform: translate(100%, 100%); }
                  }
                  #box { width: 50px; height: 25px; animation: shift 1s linear -0.5s paused; }
                </style>
                <div id="box"></div>
                <script>
                  document.title = getComputedStyle(document.getElementById("box")).transform;
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: LayoutViewport(size: CGSize(width: 200, height: 100)),
            now: { clock.withLock { $0 } }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "matrix(1, 0, 0, 1, 25, 12.5)")
    }

    @Test func headlessStyleChangeResumesAnimationWithoutAnotherLayoutRead() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                  div { animation: fade 100ms linear paused both }
                </style>
                <title>events</title><div id="resumed"></div><div id="still"></div>
                <script>
                  const resumed = document.getElementById('resumed');
                  document.documentElement.offsetHeight;
                  document.addEventListener('animationend', e => document.title += '|' + e.target.id);
                  resumed.style.animationPlayState = 'running';
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 200, height: 100)),
            now: { clock.withLock { $0 } }
        )
        let (_, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        func drain() async throws {
            while let deadline = page.observeTasks(wake).deadline, deadline <= clock.withLock({ $0 }) {
                guard try await page.runDueTask(session: session) != nil else { break }
            }
        }
        try await drain()
        #expect(page.title == "events")
        clock.withLock { $0 = start + .milliseconds(150) }
        try await drain()
        #expect(page.title == "events|resumed")
        clock.withLock { $0 = start + .seconds(1) }
        try await drain()
        #expect(page.title == "events|resumed")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func settleFlushesTimerDrivenStyleMutationsToStartTransitions() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  #box { opacity: 1; transition: opacity 15ms linear; width: 40px; height: 20px; }
                </style>
                <div id="box"></div>
                <script>
                  const log = [];
                  const box = document.getElementById("box");
                  for (const type of ["transitionrun", "transitionstart", "transitionend"]) {
                    box.addEventListener(type, e => log.push(e.type + ":" + e.propertyName));
                  }
                  setTimeout(() => { box.style.opacity = "0"; }, 0);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 200, height: 100))
        )
        let limit = ContinuousClock.now + eventWaitLimit
        while ContinuousClock.now < limit {
            try await page.settle(evaluating: [], for: .milliseconds(50), session: session)
            _ = try await page.evaluateConsole(
                "document.title = log.join('|')",
                in: page.console,
                session: session
            )
            if page.title == "transitionrun:opacity|transitionstart:opacity|transitionend:opacity" {
                break
            }
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "transitionrun:opacity|transitionstart:opacity|transitionend:opacity")
    }

    @Test func realClockAnimateCompletionAndLargeDurationDoNotSpinOrCrash() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  const log = [];
                  const huge = box.animate([{ opacity: 0 }, { opacity: 1 }], 9.223372036854774e21);
                  const hugeState = huge.playState;
                  huge.cancel();

                  const anim = box.animate([{ opacity: 0 }, { opacity: 1 }], 20);
                  anim.finished.then(resolved => log.push("finished:" + (resolved === anim)));
                  anim.onfinish = e => log.push("onfinish:" + (e instanceof AnimationPlaybackEvent) + ":" + e.currentTime);
                  log.push("huge:" + hugeState);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 200, height: 100))
        )
        let limit = ContinuousClock.now + eventWaitLimit
        while ContinuousClock.now < limit {
            try await page.settle(evaluating: [], for: .milliseconds(50), session: session)
            _ = try await page.evaluateConsole(
                "document.title = log.join('|')",
                in: page.console,
                session: session
            )
            if page.title == "huge:running|finished:true|onfinish:true:20" {
                break
            }
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "huge:running|finished:true|onfinish:true:20")
    }

    @Test func cssKeyframesRuleReleasesOnPageCloseAndRoundTripsSpacedName() async throws {
        weak var weakRule: JSObject?
        weak var weakList: JSObject?
        weak var weakFrame: JSObject?
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade {
                    from { opacity: 0; }
                    to { opacity: 1; }
                  }
                </style>
                <script>
                  const sheet = document.styleSheets[0];
                  const kf = sheet.cssRules[0];
                  const isRuleList = kf.cssRules instanceof CSSRuleList;
                  kf.cssRules.tag = 42;
                  const preservesSameObject = kf.cssRules.tag === 42;
                  kf.name = "fade in";
                  const insertedIndex = sheet.insertRule(kf.cssText, 1);
                  const roundTripped = sheet.cssRules[insertedIndex];
                  window.__kfRef = [kf, kf.cssRules, kf.cssRules[0]];
                  if (isRuleList && preservesSameObject && kf.name === "fade in" &&
                      roundTripped instanceof CSSKeyframesRule && roundTripped.name === "fade in") {
                    document.title = "ok";
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
        autoreleasepool {
            if let scripts = page.scripts,
                case .object(let arr) = try? scripts.context.evaluate("window.__kfRef")
            {
                if case .object(let rule) = try? scripts.context.property("0", of: .object(arr)) {
                    weakRule = rule
                }
                if case .object(let list) = try? scripts.context.property("1", of: .object(arr)) {
                    weakList = list
                }
                if case .object(let frame) = try? scripts.context.property("2", of: .object(arr)) {
                    weakFrame = frame
                }
            }
            #expect(weakRule != nil)
            #expect(weakList != nil)
            #expect(weakFrame != nil)
            page.close()
        }
        #expect(weakRule == nil)
        #expect(weakList == nil)
        #expect(weakFrame == nil)
    }

    @Test func replayingCanceledAndFinishedCSSAnimationPreservesIdentityAndFiresOnfinish() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0; } to { opacity: 1; } }
                  #box { animation: fade 200ms linear; }
                </style>
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  const log = [];
                  const anim = box.getAnimations()[0];
                  anim.oncancel = () => log.push("cancel");
                  anim.onfinish = e => log.push("finish:" + e.currentTime);
                  anim.cancel();
                  log.push("afterCancel:" + box.getAnimations().length);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })

        func drainDue() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                _ = try await page.runDueTask(session: session)
            }
        }

        try await drainDue()
        _ = try await page.evaluateConsole(
            """
            anim.play();
            const sameAfterCancel = box.getAnimations().length === 1 && box.getAnimations()[0] === anim;
            log.push("replay1:" + sameAfterCancel);
            """,
            in: page.console,
            session: session
        )

        clock.withLock { $0 = start + .milliseconds(200) }
        try await drainDue()

        _ = try await page.evaluateConsole(
            """
            log.push("afterFinish1:" + box.getAnimations().length);
            anim.play();
            const sameAfterFinish = box.getAnimations().length === 1 && box.getAnimations()[0] === anim;
            log.push("replay2:" + sameAfterFinish);
            """,
            in: page.console,
            session: session
        )

        clock.withLock { $0 = start + .milliseconds(400) }
        try await drainDue()

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "afterCancel:0|cancel|replay1:true|finish:200|afterFinish1:0|replay2:true|finish:200"
        )
    }

    @Test func webAnimationsSpecEdgeCasesSubtreePlaybackKeyframesAndGeometry() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes pulse { from { opacity: 0; } to { opacity: 1; } }
                  #pseudo::before { content: "x"; animation: pulse 500ms linear; }
                  #removed { animation: pulse 500ms linear; }
                  #sized { width: 40px; height: 20px; }
                </style>
                <div id="pseudo"></div>
                <div id="removed"></div>
                <div id="sized"></div>
                <div id="vary"></div>
                <div id="shorthand"></div>
                <script>
                  const pseudo = document.getElementById("pseudo");
                  const noSubtree = pseudo.getAnimations().length;
                  const withSubtree = pseudo.getAnimations({ subtree: true }).length;

                  const removed = document.getElementById("removed");
                  const beforeRemove = removed.getAnimations().length;
                  removed.remove();
                  const afterRemove = removed.getAnimations().length;

                  // Reversing running infinite animation at currentTime > 0 succeeds; at 0 throws InvalidStateError.
                  const inf = pseudo.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 1000, iterations: Infinity });
                  let infAtZeroError = "";
                  try { inf.reverse(); } catch (e) { infAtZeroError = e.name; }
                  inf.currentTime = 250;
                  inf.reverse();
                  const infReversed = inf.playbackRate === -1 && inf.playState === "running";
                  inf.cancel();

                  // pause() on a finished animation resets .finished to a fresh pending promise.
                  const fin = pseudo.animate([{ opacity: 0 }, { opacity: 1 }], 100);
                  const oldFinished = fin.finished;
                  fin.finish();
                  fin.pause();
                  const pausedReset = fin.playState === "paused" && fin.finished !== oldFinished;
                  fin.cancel();

                  // startTime = undefined pauses; reverse() at playbackRate === 0 is a no-op.
                  const ctrl = pseudo.animate([{ opacity: 0 }, { opacity: 1 }], 500);
                  ctrl.startTime = undefined;
                  const pausedByUndefined = ctrl.playState === "paused" && ctrl.startTime === null;
                  ctrl.playbackRate = 0;
                  ctrl.reverse();
                  const zeroReverseNoop = ctrl.playState === "paused" && ctrl.playbackRate === 0;
                  ctrl.cancel();

                  // Property-indexed keyframes with differing array lengths distribute independently.
                  const vary = document.getElementById("vary");
                  const varyAnim = vary.animate(
                    { opacity: [0, 1], transform: ["translateX(0px)", "translateX(50px)", "translateX(100px)"] },
                    { duration: 1000, fill: "both" }
                  );
                  varyAnim.pause();
                  varyAnim.currentTime = 500;
                  const varyOpacity = getComputedStyle(vary).opacity;
                  const varyTransform = getComputedStyle(vary).transform;

                  // Hyphenated non-custom keys and "float" are ignored; shorthands expand; invalid easing throws TypeError.
                  const sh = document.getElementById("shorthand");
                  const shAnim = sh.animate(
                    [
                      { "background-color": "rgb(255, 0, 0)", float: "left", margin: "0px" },
                      { "background-color": "rgb(0, 0, 255)", float: "right", margin: "20px" }
                    ],
                    { duration: 1000, fill: "both" }
                  );
                  shAnim.pause();
                  shAnim.currentTime = 500;
                  const shMarginTop = getComputedStyle(sh).marginTop;
                  const shBg = getComputedStyle(sh).backgroundColor;
                  const shFloat = getComputedStyle(sh).cssFloat;
                  let easingErrors = 0;
                  for (const fn of [
                    () => sh.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 100, easing: "not-an-easing" }),
                    () => sh.animate([{ opacity: 0, easing: "not-an-easing" }, { opacity: 1 }], 100),
                  ]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) easingErrors++; }
                  }

                  // Synchronous getBoundingClientRect reflects Element.animate() immediately.
                  const sized = document.getElementById("sized");
                  const widthBefore = sized.getBoundingClientRect().width;
                  const sizeAnim = sized.animate([{ width: "200px" }, { width: "200px" }], { duration: 1000, fill: "forwards" });
                  const widthAfter = sized.getBoundingClientRect().width;
                  sizeAnim.cancel();
                  const widthAfterCancel = sized.getBoundingClientRect().width;

                  if (noSubtree === 0 && withSubtree === 1 &&
                      beforeRemove === 1 && afterRemove === 0 &&
                      infAtZeroError === "InvalidStateError" && infReversed &&
                      pausedReset && pausedByUndefined && zeroReverseNoop &&
                      varyOpacity === "0.5" && varyTransform === "matrix(1, 0, 0, 1, 50, 0)" &&
                      shMarginTop === "10px" && shBg === "rgba(0, 0, 0, 0)" && shFloat === "none" &&
                      easingErrors === 2 &&
                      widthBefore === 40 && widthAfter === 200 && widthAfterCancel === 40) {
                    document.title = "ok";
                  } else {
                    document.title = [
                      noSubtree, withSubtree, beforeRemove, afterRemove,
                      infAtZeroError, infReversed, pausedReset, pausedByUndefined, zeroReverseNoop,
                      varyOpacity, varyTransform, shMarginTop, shBg, shFloat, easingErrors,
                      widthBefore, widthAfter, widthAfterCancel
                    ].join("|");
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 150)),
            now: { clock.withLock { $0 } }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func finishedPromiseReentrancySupportsReplayAndCancelWithoutStaleFinish() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <div id="replay"></div>
                <div id="abort"></div>
                <script>
                  const log = [];
                  const replay = document.getElementById("replay");
                  const r = replay.animate([{ opacity: 0 }, { opacity: 1 }], 100);
                  let rPlays = 0;
                  r.onfinish = e => log.push("r:finish:" + e.currentTime);
                  r.finished.then(() => {
                    log.push("r:settled");
                    if (rPlays === 0) {
                      rPlays = 1;
                      r.play();
                    }
                  });

                  const abort = document.getElementById("abort");
                  const c = abort.animate([{ opacity: 0 }, { opacity: 1 }], 100);
                  c.onfinish = () => log.push("c:finish");
                  c.oncancel = () => log.push("c:cancel");
                  c.finished.then(() => {
                    log.push("c:settled");
                    c.cancel();
                  });
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })

        func drainDue() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                _ = try await page.runDueTask(session: session)
            }
        }

        clock.withLock { $0 = start + .milliseconds(100) }
        try await drainDue()

        clock.withLock { $0 = start + .milliseconds(200) }
        try await drainDue()

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        let entries = page.title.split(separator: "|").map(String.init)
        #expect(page.diagnostics.isEmpty)
        #expect(entries.filter { $0 == "r:finish:100" }.count == 2)
        #expect(entries.contains("r:settled"))
        #expect(entries.contains("c:settled"))
        #expect(entries.contains("c:cancel"))
        #expect(!entries.contains("c:finish"))
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func terminatedTimelineHandlesSettleTransitionFinishAndRejectCanceledCSSAnimation() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0; } to { opacity: 1; } }
                  #tr { opacity: 1; transition: opacity 200ms linear; }
                  #anim { animation: fade 400ms linear; }
                </style>
                <div id="tr"></div>
                <div id="anim"></div>
                <script>
                  const trEl = document.getElementById("tr");
                  const animEl = document.getElementById("anim");
                  const log = [];
                  getComputedStyle(trEl).opacity;
                  trEl.style.opacity = "0";
                  getComputedStyle(trEl).opacity;
                  const tr = trEl.getAnimations()[0];
                  tr.finished.then(resolved => log.push("tr:finished:" + (resolved === tr)));
                  tr.onfinish = e => log.push("tr:onfinish:" + e.currentTime);

                  const anim = animEl.getAnimations()[0];
                  anim.finished.catch(err => log.push("anim:reject:" + err.name));
                  anim.oncancel = () => log.push("anim:oncancel");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })

        func drainDue() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                _ = try await page.runDueTask(session: session)
            }
        }

        // Cancel CSS animation via animation-name: none while running.
        clock.withLock { $0 = start + .milliseconds(50) }
        _ = try await page.evaluateConsole(
            """
            animEl.style.animationName = "none";
            getComputedStyle(animEl).opacity;
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        // Let the CSSTransition finish naturally and run getAnimations()/resolve() BEFORE deliverDue().
        clock.withLock { $0 = start + .milliseconds(200) }
        _ = try await page.evaluateConsole(
            """
            log.push("trCount:" + trEl.getAnimations().length);
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        let entries = page.title.split(separator: "|").map(String.init)
        #expect(page.diagnostics.isEmpty)
        #expect(entries.contains("anim:reject:AbortError"))
        #expect(entries.contains("anim:oncancel"))
        #expect(entries.contains("trCount:0"))
        #expect(entries.contains("tr:finished:true"))
        #expect(entries.contains("tr:onfinish:200"))
    }

    @Test func elementAnimateSurvivesDisconnectAndReconnect() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  const log = [];
                  const anim = box.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 200, fill: "forwards" });
                  anim.finished.then(resolved => log.push("finished:" + (resolved === anim)));
                  anim.onfinish = e => log.push("onfinish:" + e.currentTime);
                  box.remove();
                  log.push("detachedDoc:" + document.getAnimations().length);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = page.makeLayout(viewport: CGSize(width: 100, height: 100))

        _ = try await page.evaluateConsole(
            """
            log.push("detachedEl:" + box.getAnimations().length);
            document.body.append(box);
            anim.pause();
            anim.currentTime = 50;
            anim.play();
            log.push("reconnected:" + anim.playState + ":" + document.getAnimations().length);
            """,
            in: page.console,
            session: session
        )

        clock.withLock { $0 = start + .milliseconds(150) }
        while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
            _ = try await page.runDueTask(session: session)
        }

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "detachedDoc:0|detachedEl:1|reconnected:running:1|finished:true|onfinish:200"
        )
    }

    @Test func cssAnimationReplayEmitsLifecycleEventsAndPlayStateDoesNotResurrectCanceled() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0; } to { opacity: 1; } }
                  #replay { animation: fade 200ms linear; }
                  #stay { animation: fade 400ms linear; }
                </style>
                <div id="replay"></div>
                <div id="stay"></div>
                <script>
                  const replay = document.getElementById("replay");
                  const stay = document.getElementById("stay");
                  const log = [];
                  for (const type of ["animationstart", "animationend", "animationcancel"]) {
                    replay.addEventListener(type, e => log.push(e.type));
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = page.makeLayout(viewport: CGSize(width: 100, height: 100))

        func drainDue() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                _ = try await page.runDueTask(session: session)
            }
        }

        try await drainDue()

        clock.withLock { $0 = start + .milliseconds(50) }
        _ = try await page.evaluateConsole(
            """
            const r = replay.getAnimations()[0];
            r.cancel();
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        _ = try await page.evaluateConsole(
            """
            r.play();
            const s = stay.getAnimations()[0];
            s.cancel();
            stay.style.animationPlayState = "paused";
            getComputedStyle(stay).opacity;
            log.push("afterPaused:" + s.playState + ":" + stay.getAnimations().length);
            stay.style.animationPlayState = "running";
            getComputedStyle(stay).opacity;
            log.push("afterRunning:" + s.playState + ":" + stay.getAnimations().length);
            """,
            in: page.console,
            session: session
        )
        try await drainDue()

        clock.withLock { $0 = start + .milliseconds(250) }
        try await drainDue()

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "animationstart|animationcancel|afterPaused:idle:0|afterRunning:idle:0|animationstart|animationend"
        )
    }

    @Test func standaloneAnimationSeekAndRateChangeAdvanceAndPageCloseClearsDeadlines() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes tint {
                    from { background-color: rgb(255, 0, 0); }
                    to { background-color: rgb(0, 0, 255); }
                  }
                  #box { width: 40px; height: 20px; animation: tint 1s linear infinite; }
                </style>
                <div id="box"></div>
                <script>
                  const log = [];
                  const a = new Animation();
                  a.play();
                  a.currentTime = -100;
                  a.finished.then(() => log.push("a:finished"));

                  const b = new Animation();
                  b.playbackRate = 0;
                  b.play();
                  b.currentTime = -100;
                  b.playbackRate = 1;
                  b.finished.then(() => log.push("b:finished"));
                  log.push("t0:" + a.playState + ":" + a.currentTime + ":" + b.playState + ":" + b.currentTime);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let layout = page.makeLayout(viewport: CGSize(width: 100, height: 100))
        _ = layout.paint(scroll: 0)

        clock.withLock { $0 = start + .milliseconds(50) }
        _ = try await page.evaluateConsole(
            """
            log.push("t50:" + a.playState + ":" + a.currentTime + ":" + b.playState + ":" + b.currentTime);
            """,
            in: page.console,
            session: session
        )

        clock.withLock { $0 = start + .milliseconds(100) }
        while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
            _ = try await page.runDueTask(session: session)
        }
        _ = try await page.evaluateConsole(
            """
            log.push("t100:" + a.playState + ":" + a.currentTime + ":" + b.playState + ":" + b.currentTime);
            document.title = log.join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "t0:running:-100:running:-100|t50:running:-50:running:-50|a:finished|b:finished|t100:finished:0:finished:0"
        )
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func keyframeEffectAnimationEffectAndDocumentTimelinePrototypes() async throws {
        let page = Page(
            html: """
                <div id="box"></div>
                <script>
                  const box = document.getElementById("box");
                  const checks = [];
                  const ok = (name, cond) => checks.push(name + ":" + Boolean(cond));

                  // Prototype chains and standard member placement.
                  ok("effectBase", Object.getPrototypeOf(KeyframeEffect.prototype) === AnimationEffect.prototype &&
                    Object.getPrototypeOf(KeyframeEffect) === AnimationEffect &&
                    KeyframeEffect.length === 1);
                  ok("effectMembers", ["getTiming", "getComputedTiming", "updateTiming"]
                    .every(m => Object.prototype.hasOwnProperty.call(AnimationEffect.prototype, m)));
                  ok("kfMembers", ["target", "pseudoElement", "composite", "getKeyframes", "setKeyframes"]
                    .every(m => Object.prototype.hasOwnProperty.call(KeyframeEffect.prototype, m)));
                  ok("animMembers", ["effect", "timeline", "persist", "commitStyles"]
                    .every(m => Object.prototype.hasOwnProperty.call(Animation.prototype, m)));
                  ok("timelineBase", Object.getPrototypeOf(DocumentTimeline.prototype) === AnimationTimeline.prototype &&
                    document.timeline instanceof DocumentTimeline &&
                    document.timeline instanceof AnimationTimeline &&
                    Object.prototype.hasOwnProperty.call(AnimationTimeline.prototype, "currentTime"));

                  // Direct constructor and validation errors.
                  let typeErrors = 0;
                  for (const fn of [
                    () => new AnimationEffect(),
                    () => new AnimationTimeline(),
                    () => new KeyframeEffect(),
                    () => new KeyframeEffect(42, []),
                    () => new KeyframeEffect(box, [], { composite: "auto" }),
                    () => new Animation({}),
                    () => new Animation(null, {}),
                  ]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) typeErrors++; }
                  }
                  ok("typeErrors", typeErrors === 7);

                  let syntaxErr = "";
                  try { new KeyframeEffect(box, [], { pseudoElement: "not-a-pseudo" }); }
                  catch (e) { syntaxErr = e.name; }
                  ok("pseudoSyntax", syntaxErr === "SyntaxError");

                  // Default options, getTiming, getComputedTiming, getKeyframes, and copy constructor.
                  const eff = new KeyframeEffect(
                    box,
                    [{ opacity: 0 }, { opacity: 0.5, easing: "ease-in" }, { opacity: 1 }],
                    { duration: 1000, delay: 100, iterations: 2, fill: "forwards", pseudoElement: ":before" }
                  );
                  const timing = eff.getTiming();
                  const computed = eff.getComputedTiming();
                  const frames = eff.getKeyframes();
                  ok("defaultsAndCopy",
                    eff.target === box &&
                    eff.pseudoElement === "::before" &&
                    eff.composite === "replace" &&
                    timing.duration === 1000 &&
                    timing.delay === 100 &&
                    timing.iterations === 2 &&
                    timing.fill === "forwards" &&
                    computed.activeDuration === 2000 &&
                    computed.endTime === 2100 &&
                    computed.localTime === null &&
                    computed.progress === null &&
                    computed.currentIteration === null &&
                    frames.length === 3 &&
                    frames[0].offset === null &&
                    frames[0].computedOffset === 0 &&
                    frames[1].computedOffset === 0.5 &&
                    frames[1].easing === "ease-in" &&
                    frames[2].computedOffset === 1 &&
                    frames[0].opacity === "0");

                  const blank = new KeyframeEffect(null, []);
                  ok("autoDuration", blank.getTiming().duration === "auto" && blank.getComputedTiming().duration === 0);

                  const copy = new KeyframeEffect(eff);
                  copy.updateTiming({ duration: 500, direction: "alternate" });
                  copy.composite = "add";
                  ok("copyIsolated",
                    copy !== eff &&
                    copy.target === box &&
                    copy.pseudoElement === "::before" &&
                    copy.composite === "add" &&
                    copy.getTiming().duration === 500 &&
                    copy.getTiming().direction === "alternate" &&
                    eff.getTiming().duration === 1000 &&
                    eff.composite === "replace" &&
                    copy.getKeyframes().length === 3);

                  // Reassigning pseudoElement empty string normalizes to null.
                  copy.pseudoElement = "";
                  ok("pseudoEmpty", copy.pseudoElement === null);

                  document.title = checks.filter(c => c.endsWith(":false")).join(",") || "ok";
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func animationBuiltFromKeyframeEffectPlaysLikeElementAnimate() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes fade { from { opacity: 0; } to { opacity: 1; } }
                  #a, #b { width: 40px; height: 20px; opacity: 0; }
                  #css { width: 40px; height: 20px; animation: fade 1000ms linear forwards; }
                </style>
                <div id="a"></div>
                <div id="b"></div>
                <div id="c"></div>
                <div id="css"></div>
                <script>
                  const a = document.getElementById("a");
                  const b = document.getElementById("b");
                  const c = document.getElementById("c");
                  const css = document.getElementById("css");
                  const eff = new KeyframeEffect(
                    a,
                    [{ opacity: 0 }, { opacity: 1 }],
                    { duration: 1000, fill: "forwards" }
                  );
                  const anim = new Animation(eff, document.timeline);
                  const ref = b.animate(
                    [{ opacity: 0 }, { opacity: 1 }],
                    { duration: 1000, fill: "forwards" }
                  );
                  const initialIdle = anim.playState === "idle" &&
                    anim.effect === eff &&
                    anim.timeline === document.timeline &&
                    ref.timeline === document.timeline &&
                    ref.effect instanceof KeyframeEffect &&
                    ref.effect === ref.effect &&
                    ref.effect.target === b &&
                    a.getAnimations().length === 0;
                  anim.play();

                  // Custom timeline with shifted originTime.
                  const shifted = new DocumentTimeline({ originTime: 200 });
                  const sEff = new KeyframeEffect(null, [{ opacity: 0 }, { opacity: 1 }], { duration: 1000 });
                  const sAnim = new Animation(sEff, shifted);
                  sAnim.play();

                  // CSS animation exposes a live KeyframeEffect.
                  const cssAnim = css.getAnimations()[0];
                  const cssOk = cssAnim.timeline === document.timeline &&
                    cssAnim.effect instanceof KeyframeEffect &&
                    cssAnim.effect.target === css &&
                    cssAnim.effect.getTiming().duration === 1000 &&
                    cssAnim.effect.getTiming().fill === "forwards" &&
                    cssAnim.effect.getKeyframes().length === 2;

                  window.__state = { a, b, c, eff, anim, ref, shifted, sAnim, cssAnim, initialIdle, cssOk };
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.diagnostics.isEmpty)

        clock.withLock { $0 = start + .milliseconds(500) }
        _ = try await page.evaluateConsole(
            """
            (() => {
              const { a, b, c, eff, anim, ref, shifted, sAnim, cssAnim, initialIdle, cssOk } = window.__state;
              const midOpacityA = getComputedStyle(a).opacity;
              const midOpacityB = getComputedStyle(b).opacity;
              const midComputed = eff.getComputedTiming();
              const listMatch = a.getAnimations().length === 1 && a.getAnimations()[0] === anim;
              const shiftedStart = sAnim.startTime;
              const shiftedCurrent = sAnim.currentTime;
              const shiftedNow = shifted.currentTime;

              // setKeyframes and updateTiming on live effect update playback.
              eff.setKeyframes([{ opacity: 0.2 }, { opacity: 0.6 }]);
              const updatedOpacity = getComputedStyle(a).opacity;
              eff.updateTiming({ duration: 2000 });
              const retimedOpacity = getComputedStyle(a).opacity;

              // Setting currentTime on an idle animation with a target keeps it paused.
              const seekIdle = new Animation(new KeyframeEffect(c, [{ opacity: 0 }, { opacity: 1 }], 1000));
              seekIdle.currentTime = 400;
              const seekPausedOk = seekIdle.playState === "paused" &&
                seekIdle.startTime === null &&
                seekIdle.currentTime === 400 &&
                getComputedStyle(c).opacity === "0.4";

              // Reassigning effect to another animation detaches it from the first.
              const other = new Animation(eff);
              const detached = anim.effect === null && other.effect === eff;

              // Detaching effect from a CSS animation does not re-materialize it on read.
              cssAnim.effect = null;
              const cssDetached = cssAnim.effect === null;

              // Setting timeline to null pauses and preserves currentTime.
              ref.timeline = null;
              const nullTlOk = ref.timeline === null && ref.playState === "paused" && ref.currentTime === 500;

              document.title = [
                initialIdle,
                cssOk,
                midOpacityA === midOpacityB && midOpacityA === "0.5",
                midComputed.localTime === 500 && midComputed.progress === 0.5 && midComputed.currentIteration === 0,
                listMatch,
                shiftedStart === -200 && shiftedCurrent === 500 && shiftedNow === 300,
                updatedOpacity === "0.4",
                retimedOpacity === "0.3",
                seekPausedOk,
                detached,
                cssDetached,
                nullTlOk,
              ].join("|");
            })();
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|true|true|true|true|true|true|true")
    }

    @Test func animationPersistAndCommitStyles() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  #box { width: 40px; height: 20px; opacity: 0; }
                  #hidden { display: none; }
                  #pseudo::before { content: "x"; opacity: 0; }
                </style>
                <div id="box"></div>
                <div id="hidden"></div>
                <div id="pseudo"></div>
                <script>
                  const box = document.getElementById("box");
                  const hidden = document.getElementById("hidden");
                  const pseudo = document.getElementById("pseudo");
                  const detached = document.createElement("div");

                  const anim = box.animate(
                    [{ opacity: 0, backgroundColor: "rgb(255, 0, 0)" }, { opacity: 1, backgroundColor: "rgb(0, 0, 255)" }],
                    { duration: 1000, fill: "forwards" }
                  );
                  const beforePersist = anim.replaceState;
                  anim.persist();
                  const afterPersist = anim.replaceState;

                  anim.pause();
                  anim.currentTime = 500;
                  anim.commitStyles();
                  anim.cancel();

                  // commitStyles error cases.
                  let detachedErr = "";
                  try {
                    const da = new Animation(new KeyframeEffect(detached, [{ opacity: 1 }], 100));
                    da.commitStyles();
                  } catch (e) { detachedErr = e.name; }

                  let hiddenErr = "";
                  try {
                    const ha = new Animation(new KeyframeEffect(hidden, [{ opacity: 1 }], 100));
                    ha.commitStyles();
                  } catch (e) { hiddenErr = e.name; }

                  let pseudoErr = "";
                  try {
                    const pa = new Animation(new KeyframeEffect(pseudo, [{ opacity: 1 }], { duration: 100, pseudoElement: "::before" }));
                    pa.commitStyles();
                  } catch (e) { pseudoErr = e.name; }

                  document.title = [
                    beforePersist,
                    afterPersist,
                    box.style.opacity,
                    box.style.backgroundColor,
                    getComputedStyle(box).opacity,
                    detachedErr,
                    hiddenErr,
                    pseudoErr,
                  ].join("|");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "active|persisted|0.5|rgb(128, 0, 128)|0.5|InvalidStateError|InvalidStateError|NoModificationAllowedError"
        )
    }
}
