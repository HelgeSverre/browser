import Foundation
import Layout
import Networking
import Synchronization
import Testing
import Web

@Suite struct IntersectionObserverTests {
    let session = BrowserSession()
    let url = URL(string: "https://example.org/")!
    let viewport = CGSize(width: 100, height: 100)

    @Test func tableCellOffsetParentDependsOnPositioning() async throws {
        let page = Page(
            html: """
                <!doctype html><table><tr><td><div></div></td></tr></table>
                <script>
                  const cell = document.querySelector("td"), box = document.querySelector("div");
                  const parents = [cell.offsetParent, box.offsetParent];
                  box.setAttribute("style", "position: relative");
                  parents.push(box.offsetParent);
                  cell.setAttribute("style", "position: relative");
                  parents.push(box.offsetParent);
                  document.title = parents.map(node => node.tagName).join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.title == "TABLE,TD,BODY,TD")
    }

    @Test func aSettlingPageNotifiesObserversThatAppearInLaterTasks() async throws {
        let page = Page(
            html: """
                <!doctype html><p>first</p><i style="position: absolute; top: 5000px">far</i>
                <script>
                  const seen = [];
                  const observer = new IntersectionObserver(entries => {
                    for (const entry of entries) if (entry.isIntersecting) seen.push(entry.target.textContent);
                    document.title = seen.join();
                  });
                  observer.observe(document.querySelector("p"));
                  observer.observe(document.querySelector("i"));
                  setTimeout(() => {
                    const added = document.createElement("p");
                    added.textContent = "second";
                    document.body.prepend(added);
                    observer.observe(added);
                  }, 20);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let clock = ContinuousClock()
        let limit = clock.now + .seconds(10)
        while page.title != "first,second", clock.now < limit {
            try await page.settle(evaluating: [], for: .milliseconds(50), session: session)
        }
        #expect(page.title == "first,second")
    }

    @Test(arguments: [false, true])
    func scrollPositionsUseTheCurrentViewportAndElement(quirks: Bool) async throws {
        let page = Page(
            html: """
                \(quirks ? "" : "<!doctype html>")
                <style>body{height:300px} section{width:40px;height:25px;overflow:auto}
                  div{width:80px;height:60px}</style>
                <section><div></div></section>
                <script>
                  const box = document.querySelector('section');
                  function read() {
                    return [scrollX, pageXOffset, scrollY, pageYOffset, document.documentElement.scrollTop,
                      document.body.scrollTop, box.scrollLeft, box.scrollTop].join();
                  }
                  document.title = read();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0,0,0,0,0,0,0,0")
        let layout = page.makeLayout(viewport: viewport, scale: 2)
        _ = layout.paint(scroll: 0)
        let container = try #require(page.document.descendants.first { $0.tag == "section" })
        #expect(layout.scroll(at: ObjectIdentifier(container), by: CGVector(dx: 12.5, dy: 7)) == .zero)
        _ = layout.paint(scroll: 9.25)
        _ = try await page.evaluateConsole(
            """
            const after = read();
            const scroller = document.scrollingElement?.tagName;
            box.setAttribute('style', 'width:100px');
            const clamped = box.scrollLeft;
            box.remove();
            document.documentElement.style.overflow = "auto";
            document.body.style.overflow = "auto";
            const separate = document.scrollingElement;
            const empty = document.implementation.createDocument(null, null);
            document.title = [after, clamped, box.scrollTop, document.body.scrollTop,
              scroller, separate === null ? "none" : separate?.tagName,
              empty.scrollingElement === null].join();
            """,
            in: page.console,
            session: session
        )
        let root = quirks ? "0,9.25" : "9.25,0"
        let scrollers = quirks ? "BODY,none" : "HTML,HTML"
        #expect(page.title == "0,0,9.25,9.25,\(root),12.5,7,0,0,0,\(scrollers),true")
    }

    @Test func propagatedBodyOverflowDoesNotScrollItsZeroHeightBox() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  html { overflow: visible }
                  body { margin: 0; height: 0; overflow-y: scroll }
                  section { position: absolute; inset: 0 }
                </style><section><button>Press</button></section><script>
                  const body = document.body;
                  const section = document.querySelector("section");
                  const button = document.querySelector("button");
                  button.focus();
                  body.scrollTop = innerHeight;
                  document.title = [
                    body.scrollTop,
                    body.clientHeight,
                    section.getBoundingClientRect().top,
                    scrollY,
                    document.elementFromPoint(10, 10) === button
                  ].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0,0,0,0,true")
    }

    @Test func bodyScrollsWhenRootOverflowDoesNotPropagateIt() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  html { overflow: auto }
                  body { margin: 0; position: relative; height: 60px; overflow-y: scroll }
                  section { height: 180px }
                </style><section></section><script>
                  const body = document.body;
                  const section = document.querySelector("section");
                  body.scrollTop = 100;
                  document.title = [body.scrollTop, section.getBoundingClientRect().top, scrollY].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "100,-100,0")
    }

    @Test func verticalBlockProgressionAndInlineDirectionDetermineScrollOrigins() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  section { width:100px; height:120px; overflow:auto }
                  div { width:70px; height:60px }
                  aside { width:80px; height:160px }
                </style><section><div></div><aside></aside></section>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: viewport))
        _ = try await page.evaluateConsole(
            """
            const port = document.querySelector("section"), first = port.firstElementChild;
            const errors = [];
            function check(mode, direction, right, bottom) {
              port.style.writingMode = mode;
              port.style.direction = direction;
              port.scrollLeft = port.scrollTop = 0;
              const bounds = port.getBoundingClientRect();
              const a = first.getBoundingClientRect(), b = first.nextElementSibling.getBoundingClientRect();
              if (a.x - bounds.x !== (right ? 30 : 0) || b.x - bounds.x !== (right ? -50 : 70) ||
                  a.y - bounds.y !== (bottom ? 60 : 0) || b.y - bounds.y !== (bottom ? -40 : 0) ||
                  port.scrollWidth !== 150 || port.scrollHeight !== 160)
                errors.push([mode,direction,a.x-bounds.x,b.x-bounds.x,a.y-bounds.y,b.y-bounds.y].join());
              const dx = right ? -50 : 50, dy = bottom ? -40 : 40;
              port.scrollLeft = dx;
              port.scrollTop = dy;
              const moved = first.getBoundingClientRect();
              if (port.scrollLeft !== dx || port.scrollTop !== dy || moved.x !== a.x-dx || moved.y !== a.y-dy)
                errors.push(mode + " scroll " + direction);
            }
            check("vertical-lr", "rtl", false, true);
            check("vertical-rl", "ltr", true, false);
            check("vertical-rl", "rtl", true, true);
            check("sideways-lr", "ltr", false, true);
            check("sideways-lr", "rtl", false, false);
            document.title = errors.length ? errors.join("|") : "ok";
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test(arguments: ["ltr", "rtl"])
    func scrollWritesClampToThePaddedExtentAndSurviveReflow(direction: String) async throws {
        let dx = direction == "rtl" ? -12.5 : 12.5
        let applied = direction == "rtl" ? -12 : 13
        let x = direction == "rtl" ? -11 : -6
        let page = Page(
            html: """
                <!doctype html><style>
                  body{margin:0}
                  section{overflow:auto;width:50px;height:40px;padding:0 5px;border:2px solid;direction:\(direction)}
                  div{width:80px;height:100px}
                </style><section><div></div></section><script>
                  "use strict";
                  const box = document.querySelector("section"), child = box.firstElementChild;
                  box.addEventListener("scroll", event => { document.title += "/" + event.target.scrollTop });
                  box.scrollTop = box.scrollHeight;
                  box.scrollLeft = \(dx);
                  box.scrollTop = 60;
                  const rect = child.getBoundingClientRect();
                  document.title = [box.clientHeight, box.scrollHeight, box.scrollWidth, box.scrollTop,
                    box.scrollLeft, rect.x, rect.y].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        let initial = "40,100,90,60,\(applied),\(x),-58"
        #expect(page.title == initial)
        let layout = page.makeLayout(viewport: viewport, scale: 2)
        let child = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "div" }))
        #expect(layout.paint(scroll: 0).frames[child]?.origin == CGPoint(x: x, y: -58))
        layout.resize(to: CGSize(width: 150, height: 90))
        #expect(layout.paint(scroll: 0).frames[child]?.origin == CGPoint(x: x, y: -58))
        _ = try await page.runDueTask(session: session)
        #expect(page.title == initial + "/60")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test(arguments: [1.0, 2.0])
    func fractionalScrollWritesUseTheBackingPixelGrid(scale: Double) async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body { margin:0 }
                  section { width:40.375px; height:40px; overflow:auto }
                  div { width:47.625px; height:47.625px }
                </style><section><div></div></section><script>
                  const port = document.querySelector("section"), child = port.firstElementChild;
                  const log = [];
                  for (const sign of [1, -1]) {
                    port.style.setProperty("direction", sign === 1 ? "ltr" : "rtl");
                    port.scrollLeft = sign * 0.5;
                    log.push(port.scrollLeft);
                    port.scrollLeft = sign * 100;
                    port.scrollTop = 100;
                    const rect = child.getBoundingClientRect();
                    log.push(port.scrollLeft, port.scrollTop, rect.x, rect.y, rect.width);
                  }
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport, scale: scale))
        #expect(page.diagnostics.isEmpty)
        let expected =
            scale == 1
            ? "1,8,8,-8,-8,47.625,0,-7,8,-0.25,-8,47.625"
            : "0.5,7,7.5,-7,-7.5,47.625,-0.5,-7,7.5,-0.25,-7.5,47.625"
        #expect(page.title == expected)
    }

    @Test func scrollWritesRepaintRetainedBoxesOnlyWhenMoved() async throws {
        let page = Page(
            html: """
                <!doctype html><style>body{margin:0} section{overflow:hidden;height:30px} div{height:65px}</style>
                <section><div></div></section>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        _ = try await page.evaluateConsole(
            """
            "use strict";
            const box = document.querySelector("section"), child = box.firstElementChild;
            child.scrollTop = 7;
            document.createElement("div").scrollTop = 9;
            box.scrollTop = Infinity;
            box.scrollTop = -1;
            document.title = [box.scrollTop, child.scrollTop].join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "0,0")
        #expect(page.nextTaskDeadline == nil)
        let update = try #require(
            try await page.evaluateConsole(
                "box.scrollTop = 100",
                in: page.console,
                session: session
            )
        )
        var retained: LayoutEngine? = layout
        #expect(update.applyLayout(to: &retained))
        #expect(retained === layout)
        let child = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "div" }))
        #expect(layout.paint(scroll: 0).frames[child]?.minY == -35)
        let changed = try #require(
            try await page.evaluateConsole(
                "box.dataset.state = 'open'; box.scrollTop = 15",
                in: page.console,
                session: session
            )
        )
        #expect(changed.applyLayout(to: &retained))
        let next = retained ?? page.makeLayout(viewport: viewport)
        #expect(next.paint(scroll: 0).frames[child]?.minY == -15)
    }

    @Test func windowScrollConvertsOptionsBeforeMovingTheViewport() async throws {
        let page = Page(
            html: """
                <!doctype html><style>body{margin:0;height:180px}</style><body><script>
                  const positions = [];
                  window.onscroll = () => document.title += "/event";
                  scrollTo(0, "25");
                  scroll({left: 8});
                  positions.push(scrollY, document.body.getBoundingClientRect().top);
                  scrollTo({top: Infinity});
                  positions.push(pageYOffset);
                  const done = scroll({
                    get behavior() { positions.push("behavior"); return "instant" },
                    get left() { positions.push("left"); return 0 },
                    get top() { positions.push("top"); return 120 }
                  });
                  positions.push(document.documentElement.scrollTop);
                  done.then(result => document.title = positions.join() + "/" + result.interrupted);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let expected = "25,-25,0,behavior,left,top,80/false"
        #expect(page.title == expected)
        let body = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "body" }))
        #expect(page.layout(viewport: viewport).frames[body]?.minY == -80)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == expected + "/event")
    }

    @Test func invalidWindowScrollOptionsRejectWithoutMoving() async throws {
        let page = Page(
            html: """
                <!doctype html><style>body{height:200px}</style><body><script>
                  const marker = {};
                  const a = scrollTo({behavior: "invalid", top: 40});
                  const b = scroll({get left() { throw marker }, top: 50});
                  Promise.all([a.catch(e => e.name), b.catch(e => e === marker)]).then(values => {
                    document.title = values.concat(scrollY).join();
                  });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.title == "TypeError,true,0")
    }

    @Test func elementScrollMethodsAndClientLeft() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body{margin:0;height:200px}
                  section{overflow:auto;width:50px;height:40px;border-left:4px solid;border-top:2px solid}
                  div{width:90px;height:120px}
                </style><section><div></div></section><script>
                  const box = document.querySelector("section");
                  let scrollEvents = 0;
                  box.addEventListener("scroll", event => {
                    if (event.target === box) scrollEvents++;
                  });
                  const proto = [
                    Element.prototype.hasOwnProperty("scroll"),
                    Element.prototype.hasOwnProperty("scrollTo"),
                    Element.prototype.hasOwnProperty("scrollBy"),
                    Element.prototype.hasOwnProperty("clientLeft"),
                    typeof Element.prototype.scroll,
                    typeof Element.prototype.scrollTo,
                    typeof Element.prototype.scrollBy,
                    Element.prototype.scroll.length,
                    Element.prototype.scrollTo.length,
                    Element.prototype.scrollBy.length,
                    box.clientLeft,
                    document.createElement("div").clientLeft,
                  ].join();
                  const log = [];
                  box.scrollTo(15, 25);
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scroll({left: 20, top: 30, behavior: "instant"});
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollBy(10, -12);
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollBy({top: Infinity, left: -5});
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollTo(500, 500);
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollTo({top: Infinity});
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollBy(-500, -500);
                  log.push(box.scrollLeft, box.scrollTop);
                  let invalid = "none", badReceiver = "none";
                  try { box.scrollBy({behavior: "invalid", top: 10}); }
                  catch (e) { invalid = e.name; }
                  try { Element.prototype.scrollTo.call({}, 0, 10); }
                  catch (e) { badReceiver = e.name; }
                  document.createElement("div").scrollTo(10, 10);
                  document.title = [proto, ...log, invalid, badReceiver].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        let expected =
            "true,true,true,true,function,function,function,0,0,0,4,0|15|25|20|30|30|18|25|18|40|80|40|0|0|0|TypeError|TypeError"
        #expect(page.title == expected)
        _ = try await page.runDueTask(session: session)
        _ = try await page.evaluateConsole(
            "document.title = String(scrollEvents)",
            in: page.console,
            session: session
        )
        #expect(page.title == "1")
    }

    @Test func elementScrollByClampsAndFiresScrollInRTL() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body{margin:0}
                  section{overflow:auto;width:50px;height:40px;direction:rtl}
                  div{width:90px;height:100px}
                </style><section><div></div></section><script>
                  const box = document.querySelector("section");
                  const log = [];
                  box.addEventListener("scroll", () => document.title += "/s");
                  box.scrollBy(-15, 20);
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scrollBy(-100, 100);
                  log.push(box.scrollLeft, box.scrollTop);
                  box.scroll(0, 0);
                  log.push(box.scrollLeft, box.scrollTop);
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "-15,20,-40,60,0,0")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "-15,20,-40,60,0,0/s")
    }

    @Test(arguments: [100, 132])
    func horizontalViewportScrollMovesContentAndHitTargets(width: Int) async throws {
        let size = CGSize(width: width, height: 100)
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin:0 }
                  main { width:280px; height:200px }
                  article { position:absolute; left:145px; top:30px; width:35px; height:35px }
                  aside { position:fixed; left:70px; top:8px; width:20px; height:10px }
                  header { position:sticky; left:4px; width:8px; height:20px }
                </style>
                <main><header></header><article></article></main><aside></aside>
                <script>
                  const root = document.documentElement, item = document.querySelector('article');
                  const read = () => [scrollX, pageXOffset, root.scrollLeft, visualViewport.pageLeft, scrollY,
                    item.getBoundingClientRect().left, item.offsetLeft, document.elementFromPoint(30, 30) === item,
                    document.querySelector('aside').getBoundingClientRect().left,
                    document.querySelector('header').getBoundingClientRect().left].join();
                  scrollTo(30, 8);
                  scrollBy({left: 90, behavior: 'instant'});
                  const first = read();
                  scrollTo({left: 1000});
                  const right = scrollX;
                  scrollBy(-1000, 6);
                  const left = scrollX;
                  root.scrollLeft = 120;
                  document.title = [first, right, left, read()].join('/');
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: size))
        #expect(page.diagnostics.isEmpty)
        let last = "120,120,120,120,14,25,145,true,70,4"
        #expect(page.title == "120,120,120,120,8,25,145,true,70,4/\(280 - width)/0/\(last)")
        let result = page.layout(viewport: size)
        let node = try #require(page.document.descendants.first { $0.tag == "article" })
        #expect(result.frames[ObjectIdentifier(node)]?.origin == CGPoint(x: 25, y: 16))
        _ = try await page.evaluateConsole("document.title = read()", in: page.console, session: session)
        #expect(page.title == last)

        // A synchronous read and a relative move both use the new reachable edge.
        _ = try await page.evaluateConsole(
            """
            document.querySelector("main").style.width = "200px";
            const clamped = [visualViewport.pageLeft, scrollX, root.scrollLeft];
            scrollBy({ left: -12 });
            document.title = [...clamped, scrollX, scrollY].join();
            """,
            in: page.console,
            session: session
        )
        let edge = 200 - width
        #expect(page.title == "\(edge),\(edge),\(edge),\(edge - 12),14")

        // Overflow to the left must not create a positive range on the right.
        _ = try await page.evaluateConsole(
            """
            root.style.direction = 'rtl';
            scrollTo(30, 0);
            const start = scrollX;
            root.scrollLeft = -500;
            document.title = [start, scrollX, document.querySelector("main").getBoundingClientRect().left].join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "0,\(-edge),0")
    }

    @Test func windowScrollByCoordinatesAndOptions() async throws {
        let page = Page(
            html: """
                <!doctype html><style>body{margin:0;height:180px}</style><body><script>
                  const hasOwn = window.hasOwnProperty("scrollBy") && typeof scrollBy === "function" && scrollBy.length === 0;
                  const log = [hasOwn];
                  window.onscroll = () => document.title += "/event";
                  scrollBy(0, "30");
                  log.push(scrollY);
                  scrollBy({behavior: "instant", left: 5, top: 25});
                  log.push(scrollY);
                  scrollBy({top: Infinity});
                  log.push(scrollY);
                  scrollBy({left: 10});
                  log.push(scrollY);
                  const clamped = scrollBy(0, 500);
                  log.push(scrollY);
                  const bad = scrollBy({behavior: "invalid", top: 10}).catch(e => e.name);
                  scrollBy(0, -1000);
                  log.push(scrollY);
                  document.scrollingElement.scrollBy(0, 20);
                  log.push(scrollY);
                  Promise.all([clamped, bad]).then(([result, err]) => {
                    document.title = [...log, result.interrupted, err].join();
                  });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.diagnostics.isEmpty)
        let expected = "true,30,55,55,55,80,0,20,false,TypeError"
        #expect(page.title == expected)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == expected + "/event")
    }

    @Test(arguments: [false, true])
    func scrollWritesToTheViewportReachTheNextFrame(quirks: Bool) async throws {
        let page = Page(
            html: """
                \(quirks ? "" : "<!doctype html>")
                <style>body{margin:0;height:180px}</style><body><script>
                  "use strict";
                  const root = \(quirks ? "document.body" : "document.documentElement");
                  window.onscroll = event => { if (event.target === document) document.title += "/event" };
                  root.scrollTop = root.scrollHeight;
                  document.title = [scrollY, root.scrollTop, root.scrollHeight].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.title == "80,80,180")
        let body = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "body" }))
        #expect(page.layout(viewport: viewport).frames[body]?.minY == -80)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "80,80,180/event")
    }

    @Test func offsetParentWalkUsesUnscrolledPaddingEdges() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body { margin: 9px }
                  section { position: relative; padding: 7px 4px; border: 3px solid; left: 2px }
                  div { padding: 1px 6px; height: 15px; overflow: auto }
                  article { position: relative; left: 2.75px; top: 3.25px; height: 64px; translate: 15px 8px }
                  p { position: absolute; margin: 0; left: 2px; top: 4px }
                  aside { position: fixed; left: 6px; top: 7px }
                </style><section><div><article><p></p></article></div><aside></aside></section>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport, scale: 2)
        _ = layout.paint(scroll: 0)
        let container = try #require(page.document.descendants.first { $0.tag == "div" })
        #expect(layout.scroll(at: ObjectIdentifier(container), by: CGVector(dx: 0, dy: 12)) == .zero)
        _ = layout.paint(scroll: 5)
        _ = try await page.evaluateConsole(
            """
            const item = document.querySelector("p"), section = document.querySelector("section");
            function path(el) {
                const parts = [];
                while (el !== null) {
                    parts.push([el.tagName, el.offsetLeft, el.offsetTop].join("/"));
                    el = el.offsetParent;
                }
                return parts.join(" ");
            }
            const results = [path(item), path(document.querySelector("aside")), path(document.documentElement)];
            const otherBody = document.createElement("body");
            section.appendChild(otherBody);
            results.push(path(otherBody));
            section.setAttribute("style", "display: none");
            results.push(path(item));
            section.removeAttribute("style");
            item.remove();
            results.push(path(item));
            document.title = results.join(",");
            """,
            in: page.console,
            session: session
        )
        #expect(
            page.title == "P/2/4 ARTICLE/13/11 SECTION/11/9 BODY/0/0,ASIDE/6/7,HTML/0/0,BODY/0/0,P/0/0,P/0/0"
        )
    }

    @Test func clientRectsSnapshotBorderBoxesWithoutDeliveringObservers() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  section { position: relative; left: 4px; translate: 2px 3px;
                    width: 30px; height: 10px; padding: 1px; border: 2px solid }
                  i { display: block; width: 0; height: 0 }
                </style><section><i></i></section>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 5)
        _ = try await page.evaluateConsole(
            """
            const section = document.querySelector('section'), child = section.firstElementChild;
            const io = new IntersectionObserver(() => { document.title = "unexpected" });
            io.observe(section);
            const list = section.getClientRects(), rect = list.item(0), zero = child.getBoundingClientRect();
            section.setAttribute("style", "width: 42px");
            const next = section.getBoundingClientRect();
            section.setAttribute("style", "display: none");
            document.title = [list instanceof DOMRectList, list.length, list[0] === rect, list.item(-1),
                rect instanceof DOMRect, rect instanceof DOMRectReadOnly, rect.x, rect.y, rect.width, rect.height,
                zero.x, zero.y, zero.width, zero.height, next.width, section.getClientRects().length,
                section.getBoundingClientRect().x, io.takeRecords().length].join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true,1,true,,true,true,6,-2,36,16,9,1,0,0,48,0,0,0")
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func clientRectsIncludeConnectedShadowTreeElements() async throws {
        let page = Page(
            html: """
                <!doctype html><body style="margin:0"><div id="host"></div><script>
                  const host = document.getElementById("host");
                  host.style.cssText = "display:block;position:relative;width:100px;height:80px";
                  const root = host.attachShadow({mode:"open"});
                  const item = document.createElement("div");
                  item.style.cssText = "display:block;position:absolute;left:7px;top:11px;width:30px;height:12px;border:2px solid;transform:translate(5px,3px)";
                  root.appendChild(item);
                  const read = () => {
                    const rect = item.getBoundingClientRect();
                    return [item.offsetParent === host, item.offsetWidth, item.offsetHeight,
                      item.getClientRects().length, rect.x, rect.y, rect.width, rect.height].join("/");
                  };
                  const before = read();
                  item.style.width = "40px";
                  const after = read();
                  item.remove();
                  const detached = read();
                  document.title = [before, after, detached].join(",");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(
            page.title
                == "true/34/16/1/12/14/34/16,true/44/16/1/12/14/44/16,false/0/0/0/0/0/0/0"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [false, true])
    func elementDimensionsDistinguishViewportPaddingAndBorderBoxes(quirks: Bool) async throws {
        let page = Page(
            html: """
                \(quirks ? "" : "<!doctype html>")
                <style>
                  body { width: 60px; height: 30px }
                  section { width: 15.75px; height: 6px; padding: 2px; border: 1px solid; translate: 5px }
                </style>
                <section><span>text</span></section>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: CGSize(width: 120, height: 90))
        _ = layout.paint(scroll: 0)
        _ = try await page.evaluateConsole(
            """
            const root = \(quirks ? "document.body" : "document.documentElement");
            const box = document.querySelector("section");
            const client = el => [el.clientWidth, el.clientHeight].join("x");
            const offset = el => [el.offsetWidth, el.offsetHeight].join("x");
            const initial = [client(root), client(box), offset(box), client(box.firstElementChild)];
            box.setAttribute("style", "width: 23px");
            initial.push(client(box), offset(box));
            box.remove();
            document.title = initial.concat(client(box), offset(box)).join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "120x90,20x10,22x12,0x0,27x10,29x12,0x0,0x0")
    }

    @Test func clientRectsFollowLinesAndDetachments() async throws {
        let page = Page(html: "<div style=width:1px><span>one two</span></div>", url: url)
        try await page.prepare(session: session)
        _ = page.layout(viewport: viewport)
        _ = try await page.evaluateConsole(
            """
            const span = document.querySelector('span'), lines = span.getClientRects();
            const box = span.getBoundingClientRect();
            const spansLines = span.offsetHeight === Math.round(lines[1].bottom - lines[0].top);
            const startsAtFirst = span.offsetParent === document.body &&
                span.offsetLeft === Math.round(lines[0].left) && span.offsetTop === Math.round(lines[0].top);
            let rejected = false;
            try { Element.prototype.getClientRects.call(document) } catch (e) { rejected = e instanceof TypeError }
            span.remove();
            lines[0].width = -2;
            document.title = [lines.length, lines[0].top < lines[1].top, lines[0].left === lines[0].x - 2,
                box.top === lines[0].top, box.bottom === lines[1].bottom, spansLines, startsAtFirst,
                span.getClientRects().length,
                span.getBoundingClientRect().width, rejected, lines.item(2) === null, lines[2] === undefined].join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "2,true,true,true,true,true,true,0,0,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func firstObserversRegisteredAfterPaintUseTheRetainedLayout() async throws {
        let page = Page(
            html: """
                <!doctype html><style>body{margin:0} section{height:10px;overflow:hidden} div{height:20px}</style>
                <section><div></div></section>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        var retained: LayoutEngine? = layout
        for (observer, property, expected) in [
            ("IntersectionObserver", "intersectionRatio", "0.5"),
            ("ResizeObserver", "contentRect.height", "20"),
        ] {
            let update = try #require(
                try await page.evaluateConsole(
                    """
                    new \(observer)(entries => document.title = String(entries[0].\(property)))
                      .observe(document.querySelector("div"));
                    """,
                    in: page.console,
                    session: session
                )
            )
            #expect(update.applyLayout(to: &retained))
            #expect(retained === layout)
            #expect(page.nextTaskDeadline == nil)
            _ = layout.paint(scroll: 0)
            #expect(try await page.runDueTask(session: session)?.title == expected)
        }
    }

    @Test func continuedScrollingDoesNotStarvePendingIntersections() async throws {
        let page = Page(
            html: """
                <style>body { margin:0; height:400px } div { height:20px }</style>
                <title>waiting</title><div></div>
                <script>
                window.addEventListener("scroll", () => {});
                new IntersectionObserver(() => document.title = "seen")
                  .observe(document.querySelector("div"));
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let layout = page.makeLayout(viewport: viewport)
        for position in [10.0, 20, 30] {
            _ = layout.paint(scroll: position)
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "seen")
    }

    @Test func continuedScrollingRunsDueFramesAfterScrollHandlers() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <style>body { margin:0; height:400px }</style><title>start</title><body>
                <script>
                window.addEventListener("scroll", () => {
                  document.title += "/scroll";
                  queueMicrotask(() => document.title += scrollY);
                });
                function tick() {
                  document.title += "/frame" + scrollY;
                  requestAnimationFrame(tick);
                }
                requestAnimationFrame(tick);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: viewport),
            now: { clock.withLock { $0 } }
        )
        let layout = page.makeLayout(viewport: viewport)
        for position in [10.0, 20] {
            clock.withLock { $0 += .milliseconds(20) }
            _ = layout.paint(scroll: position)
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "start/scroll10/frame10/scroll20/frame20")
    }

    @Test(arguments: ["rootMargin", "scrollMargin"])
    func reportsEdgesAndThresholdsAfterPaintingScrollAndResize(margin: String) async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } header { height: 120px } div { width: 40px; height: 40px }</style>
                <title>initial</title><header></header><div></div>
                <script>
                  const target = document.querySelector("div");
                  const initial = target.getClientRects();
                  const observer = new IntersectionObserver(function(entries, self) {
                    const e = entries[0];
                    if (self === this && self === observer && entries.length === 1 &&
                        e instanceof IntersectionObserverEntry && e.target === target && e.time >= 0 &&
                        initial.length === 0 && e.boundingClientRect instanceof DOMRectReadOnly &&
                        e.boundingClientRect.top === target.getBoundingClientRect().top &&
                        document.body.getClientRects()[0].width === e.rootBounds.width)
                      document.title = [e.boundingClientRect.top, e.rootBounds.bottom, e.isIntersecting,
                        e.intersectionRect.height, e.intersectionRatio].join();
                  }, { \(margin): "0px 0px 10%", threshold: [1, 0.5, 0] });
                  observer.observe(target);
                  observer.observe(target);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.nextTaskDeadline == nil)
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        #expect(page.title == "initial")
        let bottom = margin == "rootMargin" ? 110 : 100
        #expect(try await page.runDueTask(session: session)?.title == "120,\(bottom),false,0,0")
        _ = layout.paint(scroll: 10)
        #expect(try await page.runDueTask(session: session)?.title == "110,\(bottom),true,0,0")
        _ = layout.paint(scroll: 11)
        #expect(page.nextTaskDeadline == nil)
        _ = layout.paint(scroll: 30)
        #expect(try await page.runDueTask(session: session)?.title == "90,\(bottom),true,20,0.5")
        layout.resize(to: CGSize(width: 200, height: 110))
        _ = layout.paint(scroll: 30)
        // Both margins use the original width for vertical percentages.
        let resizedBottom = margin == "rootMargin" ? 130 : 110
        #expect(try await page.runDueTask(session: session)?.title == "90,\(resizedBottom),true,40,1")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [false, true])
    func scrollMarginsClipAtEachScrollPortUpToTheElementRoot(nested: Bool) async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body { margin:0 }
                  section { height:6px; overflow:hidden }
                  main { width:80px; height:30px; border:3px solid; overflow:auto }
                  aside { \(nested ? "height:30px; overflow:auto" : "") }
                  header { height:35px }
                  div { width:20px; height:20px }
                </style>
                <section><main><aside><header></header><div></div></aside></main></section>
                <script>
                  const root = document.querySelector('main'), target = document.querySelector('div');
                  const observers = [10, -5].map(bottom => {
                    const io = new IntersectionObserver(() => {}, {
                      root, rootMargin:'2px', scrollMargin:'0px 0px ' + bottom + 'px', threshold:0.5
                    });
                    io.observe(target);
                    return io;
                  });
                  function read() {
                    document.title = observers.map(io => io.takeRecords().map(e => [
                      io.root === root, e.rootBounds.top, e.rootBounds.height, e.boundingClientRect.top,
                      e.intersectionRect.height, e.isIntersecting, e.intersectionRatio
                    ].join()).join()).join('/');
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport)
        func read() async throws -> String {
            _ = try await page.evaluateConsole("read()", in: page.console, session: session)
            return page.title
        }
        // Only the root receives the extra 2px. An intervening scrollport
        // ends 2px earlier, and clipping outside the root has no effect.
        let visible = nested ? "5,true,0.25" : "7,true,0.35"
        _ = layout.paint(scroll: 0)
        #expect(try await read() == "true,1,34,38,\(visible)/true,1,34,38,0,false,0")
        let tag = nested ? "aside" : "main"
        _ = try await page.evaluateConsole(
            "document.querySelector('\(tag)').scrollTop = 15",
            in: page.console,
            session: session
        )
        _ = layout.paint(scroll: 0)
        #expect(try await read() == "true,1,34,23,20,true,1/true,1,34,23,\(visible)")
        _ = try await page.evaluateConsole("root.remove()", in: page.console, session: session)
        _ = page.layout(viewport: viewport)
        #expect(try await read() == "true,0,0,0,0,false,0/true,0,0,0,0,false,0")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func recordsKeepPaintOrderAndCanBeDrainedBeforeDelivery() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } section { height: 20px; overflow: hidden } div { height: 40px }</style>
                <section><div id=a></div></section><div id=b></div>
                <script>
                  const a = document.getElementById('a'), b = document.getElementById('b');
                  const io = new IntersectionObserver(entries => {
                    document.title = entries.map(e => e.target.id).join();
                  }, {root: document});
                  io.observe(b);
                  io.observe(a);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport)
        let (signal, wake) = AsyncStream<Void>.makeStream()
        let state = page.observeTasks(wake, waitForPaint: true)
        #expect(state.deadline == nil && state.fetching)
        _ = layout.paint(scroll: 0)
        _ = layout.paint(scroll: 45)
        wake.finish()
        var signals = signal.makeAsyncIterator()
        #expect(await signals.next() != nil)
        #expect(await signals.next() == nil)
        _ = try await page.evaluateConsole(
            """
            io.unobserve(a);
            document.title = io.takeRecords().map(e => e.target.id + e.intersectionRatio).join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "b1,a0.5,a0")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "b1,a0.5,a0")
        _ = layout.paint(scroll: 80)
        #expect(try await page.runDueTask(session: session)?.title == "b")
        _ = try await page.evaluateConsole("io.disconnect()", in: page.console, session: session)
        _ = layout.paint(scroll: 0)
        #expect(page.nextTaskDeadline == nil)
        _ = try await page.evaluateConsole("io.observe(a)", in: page.console, session: session)
        _ = layout.paint(scroll: 0)
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(try await page.runDueTask(session: session) == nil)
    }

    @Test func emptyAndDetachedTargetsDifferAndObserverExceptionsDoNotBlockDelivery() async throws {
        let page = Page(
            html: """
                <title>start</title><div style="height:0"></div><script>
                  const target = document.querySelector("div");
                  new IntersectionObserver(() => {
                    queueMicrotask(() => document.title += "A");
                    throw new Error("sample");
                  }).observe(target);
                  const second = new IntersectionObserver(entries => {
                    document.title += entries.map(e => [e.isIntersecting, e.intersectionRatio].join()).join("/");
                  });
                  second.observe(target);
                  second.observe(document.createElement("div"));
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session)?.title == "startAtrue,1/false,0")
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func convertsAndValidatesObserverOptionsAndTargets() async throws {
        let page = Page(
            html: """
                <script>
                  const observe = options => new IntersectionObserver(() => {}, options);
                  const io = observe({threshold:[1, .25], rootMargin:"1px 5%"});
                  const errors = [];
                  for (const call of [
                    () => observe({threshold:-1}),
                    () => observe({threshold:NaN}),
                    () => observe({rootMargin:"1em"}),
                    () => observe({scrollMargin:"1em"}),
                    () => io.observe(document),
                    () => io.disconnect.call({})
                  ]) try { call() } catch (e) { errors.push(e.name) }
                  if (io.root === null && Object.isFrozen(io.thresholds) && observe({threshold:[]}).thresholds[0] === 0)
                    document.title = [io.rootMargin, io.thresholds.join(), errors.join()].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "1px 5% 1px 5%|0.25,1|RangeError,TypeError,SyntaxError,SyntaxError,TypeError,TypeError"
        )
    }
}
