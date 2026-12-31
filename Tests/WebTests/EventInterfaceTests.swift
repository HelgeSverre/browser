import DOM
import Foundation
import JavaScript
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct EventInterfaceTests {
    private let url = URL(string: "https://example.org/")!

    @Test func messageAndErrorEventsExposeReadOnlyFieldsFromTheirInitializers() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const blank = new MessageEvent("message");
            const payload = {};
            const msg = new MessageEvent("message", {data: payload, lastEventId: 7, origin: "here"});
            const failure = new ErrorEvent("error", {error: payload, lineno: -1, message: "bad"});
            const legacy = new MessageEvent("first", {origin: "other"});
            legacy.initMessageEvent("next", true, false, payload);
            msg.data = null;
            failure.message = "changed";
            !("event" in self) &&
            typeof InputEvent === "undefined" && typeof MouseEvent === "undefined" &&
              typeof ClipboardEvent === "undefined" && typeof DataTransfer === "undefined" &&
              typeof CompositionEvent === "undefined" && typeof KeyboardEvent === "undefined" &&
              blank.data === null && blank.source === null && blank.origin === "" && blank.lastEventId === "" &&
              Array.isArray(blank.ports) && Object.isFrozen(blank.ports) && blank.ports === blank.ports &&
              msg instanceof Event && msg.data === payload && msg.lastEventId === "7" && msg.origin === "here" &&
              legacy.type === "next" && legacy.bubbles && legacy.data === payload && legacy.origin === "" &&
              failure instanceof Event && failure.message === "bad" && failure.error === payload &&
              failure.filename === "" && failure.lineno === 4294967295 && failure.colno === 0
            """
        )
        #expect(result == .value("true"))
    }

    @Test func messageEventsAcceptRelatedWindowProxiesAsSources() async throws {
        let page = Page(
            html: """
                <title>waiting</title>
                <script>
                  addEventListener("message", event => {
                    const child = document.querySelector("iframe").contentWindow;
                    const fromChild = new MessageEvent("message", {source: child});
                    document.title = event.data + "/" + (fromChild.source === child);
                  });
                </script>
                <iframe srcdoc="
                  <script>
                    function rejects(make) {
                      try { make(); return false; }
                      catch (error) { return error instanceof TypeError; }
                    }
                    const constructed = new MessageEvent('message', {source: parent});
                    const legacy = new MessageEvent('message');
                    legacy.initMessageEvent('message', false, false, null, '', '', parent, []);
                    const rejected = rejects(() => new MessageEvent('message', {source: {}})) &&
                      rejects(() => new MessageEvent('message').initMessageEvent(
                        'message', false, false, null, '', '', {}, []));
                    parent.postMessage([
                      constructed.source === parent,
                      legacy.source === parent,
                      rejected,
                    ].join('/'), '*');
                  </script>
                "></iframe>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "true/true/true/true")
    }

    @Test func syntheticClipboardEventsShareOnlyTheSuppliedStringStore() async throws {
        let page = Page(
            html: """
                <script>
                  const data = new DataTransfer(), other = new DataTransfer();
                  const event = new ClipboardEvent("paste", {clipboardData: data, bubbles: true});
                  event.clipboardData = other;
                  data.setData("TeXt", "first");
                  data.setData("text/HTML", "second");
                  const types = data.types;
                  document.onpaste = e => {
                    if (e === event && e.clipboardData === data) e.clipboardData.setData("TEXT/PLAIN", 3);
                    return false;
                  };
                  if (event instanceof Event && Object.getPrototypeOf(ClipboardEvent) === Event &&
                      !event.isTrusted && !event.cancelable && !event.composed && event.bubbles &&
                      new ClipboardEvent("copy").clipboardData === null &&
                      new InputEvent("input", {dataTransfer: data}).dataTransfer === data &&
                      document.dispatchEvent(event) && !event.defaultPrevented &&
                      data.getData("text") === "3" && other.getData("text") === "" &&
                      Object.isFrozen(types) && types.join() === "text/plain,text/html") {
                    data.clearData("Text");
                    document.title = data.types.join() + ":" + data.getData("text/html");
                    data.clearData();
                    if (data.types.length) document.title = "not cleared";
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "text/html:second")
    }

    @Test func nativeClipboardEventsLimitDataToTheCurrentDispatch() async throws {
        let page = Page(
            html: """
                <input><script>
                  const input = document.querySelector("input");
                  const held = [];
                  input.oncopy = input.oncut = input.onpaste = e => {
                    const data = e.clipboardData;
                    if (!(e instanceof ClipboardEvent && e.isTrusted && e.bubbles && e.composed &&
                          e.cancelable && data instanceof DataTransfer)) return;
                    held.push(data);
                    data.clearData();
                    data.setData("Text", e.type === "cut" ? "" : "replacement");
                    if (held.length > 1) e.preventDefault();
                  };
                  window.onpaste = e => {
                    if (e.clipboardData === held[3] && e.defaultPrevented)
                      document.title = e.clipboardData.types.join() + "/" + e.clipboardData.getData("text");
                  };
                  input.onchange = () => {
                    for (const data of held) {
                      data.setData("text/plain", "late");
                      if (data.types.length || data.getData("text")) document.title = "stale";
                    }
                  };
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let input = try #require(page.document.descendants.first { $0.tag == "input" })
        let copy = try input.dispatchClipboardEvent(.copy)
        #expect(copy.allowed && copy.text == nil)
        let overridden = try input.dispatchClipboardEvent(.copy)
        #expect(!overridden.allowed && overridden.text == "replacement")
        let cut = try input.dispatchClipboardEvent(.cut)
        #expect(!cut.allowed && cut.text == "")
        let paste = try input.dispatchClipboardEvent(.paste("café"))
        #expect(!paste.allowed && paste.text == nil)
        try input.dispatchEvent(DOMEvent(type: "change"))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "text/plain/café")
    }

    @Test func inputEventsExposeReadOnlyEditingDataAndUIEventDefaults() async throws {
        let page = Page(
            html: """
                <script>
                  const plain = new Event("input"), blank = new InputEvent("input");
                  const edit = new InputEvent("beforeinput", {
                    data: 42, inputType: "insertText", isComposing: true, view: window,
                    bubbles: true, composed: true, cancelable: true, isTrusted: true
                  });
                  edit.data = "changed";
                  if (!(plain instanceof InputEvent) && !("data" in plain) &&
                      blank instanceof UIEvent && blank instanceof Event &&
                      blank.data === null && blank.inputType === "" && !blank.isComposing &&
                      !blank.bubbles && !blank.composed && !blank.cancelable &&
                      blank.view === null && blank.detail === 0 &&
                      blank.dataTransfer === null && blank.getTargetRanges().length === 0 &&
                      edit.data === "42" && edit.inputType === "insertText" && edit.isComposing &&
                      edit.view === window && edit.bubbles && edit.composed && edit.cancelable &&
                      !edit.isTrusted && new InputEvent("input", { data: "" }).data === "")
                    document.title = "ok";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func handlerOnlyDocumentsRespectScriptPolicyAndSandboxing() async throws {
        let markup = """
            <title>x</title><input onfocus="document.title += 'f'"
                oninput="document.title += 'i'" onchange="document.title += 'c'">
            """
        func result(scripting: Bool = true, headers: [String] = []) async throws -> String {
            let page = Page(html: markup, url: url)
            try await page.prepare(session: BrowserSession(), scripting: scripting, policyHeaders: headers)
            let control = try #require(page.document.descendants.first { $0.tag == "input" })
            try control.dispatchEvent(DOMEvent(type: "focus"))
            try control.dispatchInputAndChange()
            return page.title
        }

        #expect(try await result() == "xfic")
        #expect(try await result(scripting: false) == "x")
        #expect(try await result(headers: ["sandbox allow-same-origin"]) == "x")
        #expect(try await result(headers: ["default-src 'none'"]) == "x")
        #expect(try await result(headers: ["script-src 'none'; script-src-attr 'unsafe-inline'"]) == "xfic")
    }

    @Test func contentHandlersShareTheIDLSlotAndElementScope() async throws {
        let page = Page(
            html: """
                <form><input value="a" onbeforeinput="record(this, event, value + suffix + marker); return false"></form>
                <script>
                  const control = document.querySelector("input"), log = [];
                  function record(target, e, text) {
                    if (target === control && e.target === target) log.push(text);
                  }
                  document.marker = "c";
                  document.querySelector("form").suffix = "b";
                  window.Function = () => { throw "unexpected" };
                  const code = control.getAttribute("onbeforeinput"), original = control.onbeforeinput;
                  if (original === control.onbeforeinput) log.push(original.name);
                  control.addEventListener("beforeinput", e => log.push(e.defaultPrevented));
                  function send() {
                    control.dispatchEvent(new Event("beforeinput", {cancelable: true}));
                  }
                  send();
                  control.onbeforeinput = () => log.push("idl");
                  if (control.getAttribute("onbeforeinput") === code) send();
                  control.setAttribute("onbeforeinput", "log.push(event.type)");
                  send();
                  control.removeAttribute("onbeforeinput");
                  if (control.onbeforeinput === null) send();
                  control.setAttribute("onbeforeinput", "log.push('last')");
                  send();
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "onbeforeinput,abc,true,idl,false,beforeinput,false,false,false,last")
    }

    @Test func bodyAttributesReflectTheWindowAndErrorsAreCompiledLazily() async throws {
        let page = Page(
            html: """
                <title>x</title><body onload="document.title += 'old'" onclick="const =">
                <script>
                  const body = document.body;
                  if (body.onload === window.onload) document.title += "w";
                  window.onload = () => { document.title += "new"; };
                  body.onclick = null;
                  body.setAttribute("onload", "if (this === window) document.title += event.type");
                  document.write('<form onreset="document.title += event.type"></form>');
                  document.querySelector("form").reset();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "xwresetload")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func callbackExceptionsPreserveTheirValuesAndCanBeCanceled() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>x</title><script>
                  const marker = new TypeError("sample");
                  window.onerror = function(message, file, line, column, error) {
                    if (this === window && error === marker && message.includes("TypeError: sample") &&
                        file === location.href && line > 0 && column > 0) document.title += "h";
                    return error === marker;
                  };
                  addEventListener("error", event => {
                    if (event instanceof ErrorEvent && event.isTrusted && event.cancelable &&
                        event.target === window && !event.bubbles && !event.composed) {
                      if (event.defaultPrevented && event.error === marker) document.title += "e";
                      if (event.error === null) {
                        event.preventDefault();
                        document.title += "n";
                      }
                    }
                  });
                  queueMicrotask(() => { throw null });
                  setTimeout(() => { throw marker });
                  setTimeout(() => document.title += "t");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "xnhet")
        #expect(page.diagnostics.isEmpty)
        #expect(page.console.snapshot.isEmpty)
    }

    @Test func errorsDuringErrorReportingDoNotRedispatchOrReplaceTheOriginal() async throws {
        let page = Page(
            html: """
                <title>x</title><script>
                  window.onerror = () => { document.title += "e"; throw new Error("inner"); };
                  document.addEventListener("check", () => { throw new RangeError("outer"); });
                  document.addEventListener("check", () => document.title += "c");
                  document.dispatchEvent(new Event("check"));
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "xec")
        #expect(page.console.snapshot.map(\.message) == ["inner", "outer"])
        #expect(page.console.snapshot.map(\.position?.line) == [2, 3])
    }

    @Test func invalidHandlerCanBeReplacedWhileReportingItsSyntaxError() async throws {
        let page = Page(
            html: """
                <title>x</title><button onclick="}"></button><script>
                  const button = document.querySelector("button");
                  button.addEventListener("click", () => document.title += "b");
                  window.onerror = (message, url, line, column, error) => {
                    if (error instanceof SyntaxError && button.onclick === null) document.title += "e";
                    button.onclick = () => document.title += "a";
                    return true;
                  };
                  if (button.onclick === null) button.click();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "xeab")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func fragmentAndDetachedHandlersUseTheOwnerDocument() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [], box = document.createElement("div");
                  box.innerHTML = '<input oninput="log.push(event.type)" onchange="log.push(this.value)">';
                  const input = box.firstChild;
                  input.value = "a";
                  input.dispatchEvent(new Event("change"));
                  input.cloneNode().dispatchEvent(new Event("input"));
                  input.setAttribute("ONKEYDOWN", "log.push('key')");
                  box.removeChild(input);
                  input.dispatchEvent(new Event("keydown"));
                  const parsed = new DOMParser().parseFromString('<p onclick="log.push(1)">', "text/html");
                  const p = parsed.querySelector("p");
                  p.dispatchEvent(new Event("click"));
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "a,input,key")
    }

    @Test func attributePolicyCoversMarkupAndMutationsWithoutReplacingIDLHandlers() async throws {
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy" content="script-src-attr 'none'">
                <button onclick="document.title += 'a'"></button><script>
                  const button = document.querySelector("button");
                  button.click();
                  button.onclick = () => { document.title += 'b'; };
                  button.setAttribute("onclick", "document.title += 'c'");
                  button.click();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "b")
        #expect(page.diagnostics.contains(.scriptPolicyRejected))
    }

    @Test func syntheticCompositionAndKeyboardEventsExposeUIDataWithoutEditing() async throws {
        let page = Page(
            html: """
                <input value="old"><script>
                  const field = document.querySelector("input");
                  const start = new CompositionEvent("compositionstart", {
                    bubbles: true, composed: true, cancelable: true, data: 7, detail: 2, view: window
                  });
                  const key = new KeyboardEvent("keydown", {
                    key: "a", code: "KeyA", repeat: true, isComposing: true, altKey: true,
                    modifierCapsLock: true, location: KeyboardEvent.DOM_KEY_LOCATION_LEFT
                  });
                  start.data = "changed";
                  key.isComposing = false;
                  if (new CompositionEvent("compositionend").data === "" &&
                      new CompositionEvent("compositionupdate", {data: null}).data === "null" &&
                      Object.getPrototypeOf(CompositionEvent) === UIEvent && start instanceof UIEvent &&
                      start.view === window && start.detail === 2 && start.data === "7" &&
                      start.bubbles && start.composed && start.cancelable && !start.isTrusted &&
                      key instanceof UIEvent && key.key === "a" && key.code === "KeyA" &&
                      !new KeyboardEvent("keyup").isComposing && key.isComposing && key.repeat &&
                      key.location === 1 && key.getModifierState("Alt") && key.getModifierState("CapsLock") &&
                      !key.getModifierState("Control") && !key.getModifierState("alt") &&
                      key.altKey && !key.ctrlKey && !key.isTrusted &&
                      field.dispatchEvent(start) && field.dispatchEvent(key))
                    document.title = field.value;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "old")
    }

    @Test func nativeCompositionPhasesBubbleAndOnlyStartCanBeCanceled() async throws {
        let page = Page(
            html: """
                <input><script>
                  const field = document.querySelector("input"), seen = [];
                  field.oncompositionstart = document.oncompositionupdate = window.oncompositionend = e => {
                    if (e instanceof CompositionEvent && e.isTrusted && e.view === window &&
                        e.detail === 0 && e.bubbles && e.composed && e.target === field)
                      seen.push([e.type, e.data, e.cancelable].join("/"));
                    document.title = seen.join();
                    return e.type === "compositionstart" && e.data !== "blocked";
                  };
                  field.addEventListener("keydown", e => {
                    if (e instanceof KeyboardEvent && e.isTrusted && e.view === window &&
                        e.code === "KeyA" && e.getModifierState("Shift") && e.repeat)
                      seen.push([e.key, e.isComposing].join("/"));
                  });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        #expect(try !field.dispatchComposition(.start, data: "blocked"))
        #expect(try field.dispatchComposition(.start, data: ""))
        var details = KeyboardEventDetails(key: "Process", code: "KeyA")
        details.isComposing = true
        details.modifiers.shiftKey = true
        details.isRepeat = true
        let key = DOMEvent(type: "keydown", bubbles: true, cancelable: true)
        key.keyboard = details
        try field.dispatchEvent(key)
        #expect(try field.dispatchComposition(.update, data: "a"))
        #expect(try field.dispatchComposition(.end, data: "あ"))
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "compositionstart/blocked/true,compositionstart//true,Process/true,compositionupdate/a/false,compositionend/あ/false"
        )
    }

    @Test func formHandlersKeepListenerOrderAndCanCancelOnlyCancelableEvents() async throws {
        let page = Page(
            html: """
                <input><script>
                  const control = document.querySelector("input");
                  const log = [];
                  if (control.oninput === null && document.onchange === null && window.onbeforeinput === null)
                    log.push("empty");
                  control.onbeforeinput = () => log.push("old");
                  control.addEventListener("beforeinput", e => log.push(e.defaultPrevented));
                  control.onbeforeinput = function (e) {
                    if (this === control && e.target === this) log.push(e.data);
                    return false;
                  };
                  document.onbeforeinput = e => log.push(e.eventPhase);
                  window.onbeforeinput = e => log.push(e.isTrusted);
                  log.push(control.dispatchEvent(new InputEvent("beforeinput", {
                    bubbles: true, cancelable: true, data: "x"
                  })));
                  control.onbeforeinput = null;
                  control.dispatchEvent(new InputEvent("beforeinput"));
                  control.oninput = () => false;
                  log.push(control.dispatchEvent(new Event("input")));
                  control.onchange = e => log.push(e.type);
                  control.dispatchEvent(new Event("change"));
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "empty,x,true,3,false,false,false,true,change")
    }

    @Test func mouseClickConstructorsAndHandlersPreserveUntrustedActivation() async throws {
        let page = Page(
            html: """
                <button></button><script>
                  const button = document.querySelector("button");
                  button.onclick = e => e.isTrusted;
                  const event = new MouseEvent("click", {
                    bubbles: true, cancelable: true, detail: 2, shiftKey: true, clientX: 2.5
                  });
                  if (event instanceof UIEvent && event.button === 0 && event.detail === 2 &&
                      event.shiftKey && event.clientX === 2.5 &&
                      !button.dispatchEvent(event) && event.defaultPrevented)
                    document.title = "ok";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func nativeFormEventsDistinguishChoicesFromTextEdits() async throws {
        let page = Page(
            html: """
                <select></select><textarea></textarea><script>
                  const seen = [];
                  document.onbeforeinput = document.oninput = document.onchange = function (e) {
                    if (e.isTrusted && e.bubbles && e.composed === (e.type !== "change")) {
                      if (e.constructor === Event && e.target.localName === "select")
                        seen.push(e.type);
                      if (e instanceof InputEvent && e.view === window && e.target.localName === "textarea")
                        seen.push([e.type, e.inputType, e.data, e.isComposing].join("/"));
                    }
                    e.preventDefault();
                    if (e.defaultPrevented) seen.push("canceled");
                    document.title = seen.join();
                  };
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let choice = try #require(page.document.descendants.first { $0.tag == "select" })
        let text = try #require(page.document.descendants.first { $0.tag == "textarea" })
        try choice.dispatchInputAndChange()
        let insertion = InputEventDetails(data: "a", inputType: "insertText")
        #expect(try !text.dispatchBeforeInput(insertion))
        let composition = InputEventDetails(data: "é", inputType: "insertCompositionText", isComposing: true)
        #expect(try text.dispatchBeforeInput(composition))
        try text.dispatchInput(composition)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "input,change,beforeinput/insertText/a/false,canceled,"
                + "beforeinput/insertCompositionText/é/true,input/insertCompositionText/é/true"
        )
    }

    @Test func windowEventFollowsNestedListenersAndCanBeReplaced() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const seen = ['event' in window && window.event === undefined];
                  document.addEventListener('inner', inner => seen.push(window.event === inner));
                  onmessage = outer => {
                    seen.push(window.event === outer);
                    document.dispatchEvent(new Event('inner'));
                    seen.push(window.event === outer);
                    queueMicrotask(() => seen.push(window.event === outer));
                    setTimeout(() => {
                      seen.push(window.event === undefined);
                      window.event = 'custom';
                      document.dispatchEvent(new Event('inner'));
                      document.title = seen.join() + '/' + window.event;
                    }, 0);
                  };
                  postMessage('hello', '*');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "true,true,true,true,true,true,false/custom")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nativeEventsKeepTheirPropertiesAndLoseTrustOnlyOnSuccessfulRedispatch() async throws {
        let page = Page(
            html: """
                <script>
                  document.addEventListener("DOMContentLoaded", e => { e.note = "ready" }, { once: true });
                  document.addEventListener("DOMContentLoaded", e => {
                    try { dispatchEvent(e) }
                    catch (error) {
                      if (error.name === "InvalidStateError" && e.isTrusted)
                        addEventListener("load", () => {
                          if (dispatchEvent(e) && !e.isTrusted && e.target === window)
                            document.title = e.note;
                        });
                    }
                  }, { once: true });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ready")
    }

    @Test func independentTargetsCanShareLargeSetsOfEventTypes() async throws {
        let page = Page(
            html: """
                <script>
                  const targets = [];
                  const record = event => { document.title += event.target.id };
                  for (let i = 0; i < 64; ++i) {
                    const node = document.createElement("div");
                    node.id = String(i);
                    targets.push(node);
                    for (let j = 0; j < 80; ++j)
                      node.addEventListener("item" + j, record, { once: true });
                  }
                  targets[0].removeEventListener("item79", record);
                  for (const index of [0, 1, 63, 1]) {
                    targets[index].dispatchEvent(new Event("item79"));
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "163")
    }

    @Test func defaultEventsCaptureWithoutBubblingOrCanceling() async throws {
        let page = Page(
            html: """
                <p></p><script>
                  const node = document.querySelector("p");
                  const event = new CustomEvent("note", { detail: undefined });
                  const path = [];
                  addEventListener("note", e => path.push(e.eventPhase), true);
                  document.addEventListener("note", () => path.push("bubble"));
                  node.addEventListener("note", e => { path.push(e.eventPhase); e.preventDefault(); });
                  if (event.detail === null && !event.composed && !event.isTrusted &&
                      Object.getPrototypeOf(CustomEvent) === Event && event instanceof Event &&
                      EventTarget.prototype.dispatchEvent.call(node, event) && !event.defaultPrevented)
                    document.title = path.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1,2")
    }

    @Test(arguments: ["open", "closed"])
    func shadowHostsReceiveComposedEventsAtTarget(mode: String) async throws {
        let page = Page(
            html: """
                <section></section><script>
                  const host = document.querySelector("section");
                  const root = host.attachShadow({mode:"\(mode)"}), inner = document.createElement("button");
                  root.append(inner);
                  const log = [], visible = root.mode === "open" ? inner : host;
                  function record(e) {
                    const outside = this === host;
                    const first = outside ? visible : inner;
                    if (window.event !== (outside ? e : undefined)) log.push("wrong current event");
                    if (e.currentTarget === this && e.target === (outside ? host : inner) &&
                        e.srcElement === e.target && e.composedPath()[0] === first)
                      log.push((outside ? "host" : "root") + e.eventPhase);
                  }
                  for (const capture of [true,false]) {
                    host.addEventListener("note", record, capture);
                    root.addEventListener("note", record, capture);
                  }
                  const local = new Event("note", {bubbles:true});
                  inner.dispatchEvent(local);
                  const crossing = new Event("note", {composed:true});
                  inner.dispatchEvent(crossing);
                  host.addEventListener("click", record);
                  inner.click();
                  if (local.target === null && crossing.target === host && !crossing.composedPath().length)
                    document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "root1,root3,host2,root1,host2,host2")
    }

    @Test func slottedEventsKeepTheirLightTargetAndOriginalPath() async throws {
        let page = Page(
            html: """
                <section><i></i></section><script>
                  const host = document.querySelector("section"), child = host.firstChild;
                  const root = host.attachShadow({mode:"closed"}), slot = document.createElement("slot");
                  root.append(slot);
                  const log = [];
                  child.addEventListener("note", e => {
                    if (e.composedPath()[1] === host) log.push("child");
                    slot.remove();
                  });
                  root.addEventListener("note", e => {
                    const path = e.composedPath();
                    if (e.target === child && path[1] === slot && path[2] === root) log.push("inside");
                  });
                  host.addEventListener("note", e => {
                    if (e.target === child && e.eventPhase === 3 && e.composedPath()[1] === host) log.push("outside");
                  });
                  child.dispatchEvent(new Event("note", {bubbles:true}));
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "child,inside,outside")
    }

    @Test func mouseTransitionsStopWhenTheAdjustedTargetsCoincide() async throws {
        let page = Page(
            html: """
                <section></section><script>
                  const host = document.querySelector("section"), root = host.attachShadow({mode:"closed"});
                  const a = document.createElement("i"), b = document.createElement("b");
                  root.append(a,b);
                  const log = [];
                  root.addEventListener("out", e => {
                    if (e.target === a && e.relatedTarget === b) log.push("inside");
                  });
                  document.addEventListener("out", e => log.push(e.relatedTarget === host ? "host" : "leak"));
                  const move = () => new MouseEvent("out", {bubbles:true, composed:true, relatedTarget:b});
                  const local = move();
                  a.dispatchEvent(local);
                  host.dispatchEvent(move());
                  document.body.dispatchEvent(move());
                  if (local.target === null && local.relatedTarget === null) document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "inside,host")
    }

    @Test func legacyUIEventsAreCreatedAndInitializedThenDispatched() async throws {
        let page = Page(
            html: """
                <p id=target>x</p><script>
                  const seen = [];
                  const target = document.getElementById("target");
                  target.addEventListener("probe", e => seen.push(e.detail + ":" + e.bubbles + ":" + (e.view === window)));
                  const event = document.createEvent("UIEvents");
                  const fresh = event instanceof UIEvent && event.detail === 0 && event.view === null;
                  let early = "";
                  try { target.dispatchEvent(event); } catch (e) { early = e.name; }
                  event.initUIEvent("probe", true, false, window, 6);
                  document.body.addEventListener("probe", e => seen.push("body"));
                  target.dispatchEvent(event);
                  const again = document.createEvent("uievent");
                  again.initUIEvent("probe", false, false, null, -3);
                  target.dispatchEvent(again);
                  let bad = "";
                  try { again.initUIEvent("probe", false, false, {}, 0); } catch (e) { bad = e.name; }
                  let wrongBrand = "";
                  try { UIEvent.prototype.initUIEvent.call(new Event("x"), "a"); } catch (e) { wrongBrand = e.name; }
                  document.title = [fresh, early, seen.join(), again.detail, bad, wrongBrand].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|InvalidStateError|6:true:true,body,-3:false:false|-3|TypeError|TypeError")
    }

    @Test func dispatchRejectsImpostorsAndUninitializedEvents() async throws {
        let page = Page(
            html: """
                <script>
                  const e = document.createEvent("Event");
                  const invalid = [
                    () => document.dispatchEvent(e),
                    () => document.dispatchEvent(Object.create(Event.prototype)),
                    () => document.dispatchEvent.call({}, new Event("ok")),
                    () => document.addEventListener("note", 1),
                    () => document.removeEventListener("note", "invalid"),
                    () => Event.prototype.preventDefault.call({}),
                    () => Object.getOwnPropertyDescriptor(CustomEvent.prototype, "detail").get.call(e),
                    () => new CustomEvent("bad", 3),
                    () => Object.getOwnPropertyDescriptor(InputEvent.prototype, "data").get.call(e),
                    () => new InputEvent("bad", { view: {} }),
                    () => Object.getOwnPropertyDescriptor(CompositionEvent.prototype, "data").get.call(e),
                    () => Object.getOwnPropertyDescriptor(KeyboardEvent.prototype, "isComposing").get.call(e),
                    () => new ClipboardEvent("copy", {clipboardData: {}}),
                    () => Object.getOwnPropertyDescriptor(ClipboardEvent.prototype, "clipboardData").get.call(e),
                    () => DataTransfer.prototype.clearData.call({}),
                    () => new DataTransfer().setData("text"),
                    () => Object.getOwnPropertyDescriptor(HTMLElement.prototype, "oninput").get.call(document)
                  ];
                  document.title = invalid.every((check, index) => {
                    try { check() } catch (error) {
                      return error.name === (index === 0 ? "InvalidStateError" : "TypeError");
                    }
                    return false;
                  }) ? "rejected" : "unexpected";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "rejected")
    }

    @Test func listenerObjectsUseLiveMethodsAndOriginalIdentity() async throws {
        let page = Page(
            html: """
                <script>
                  const target = new EventTarget(), log = [];
                  const listener = {};
                  target.addEventListener("note", listener);
                  target.addEventListener("note", listener, {once:true});
                  target.addEventListener("note", listener, true);
                  target.removeEventListener("note", listener, true);
                  listener.handleEvent = function(e) {
                    if (this === listener && e.currentTarget === target) log.push(e.type);
                  };
                  target.dispatchEvent(new Event("note"));
                  listener.handleEvent = () => log.push("changed");
                  target.dispatchEvent(new Event("note"));
                  target.removeEventListener("note", listener);
                  function callback() { if (this === target) log.push("function"); }
                  callback.handleEvent = () => log.push("wrong");
                  target.addEventListener("note", callback);
                  target.dispatchEvent(new Event("note"));
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "note,changed,function")
    }

    @Test func listenerLookupAndInvocationReportFailuresWithoutStoppingDispatch() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const log = [], lookup = {}, call = {};
            self.onerror = (message, file, line, column, error) => {
              log.push(error === lookup ? "lookup" : error === call ? "call" : error.name);
              return true;
            };
            addEventListener("note", { get handleEvent() { throw lookup; } }, {once:true});
            addEventListener("note", { handleEvent() { throw call; } }, {once:true});
            addEventListener("note", {}, {once:true});
            addEventListener("note", () => log.push("next"));
            dispatchEvent(new Event("note"));
            dispatchEvent(new Event("note"));
            log.join()
            """
        )
        #expect(result == .value("lookup,call,TypeError,next,next"))
    }

    @Test func workerGlobalReceivesTheOriginalEventAndCanStopFurtherListeners() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const payload = {};
            const event = new CustomEvent("note", { detail: payload, composed: true });
            let seen = false;
            let caught = false;
            self.onerror = (message, file, line, column, error) => { caught = error === payload; return true };
            self.addEventListener("note", e => {
              seen = e === event && e.detail === payload && e.composed && e.currentTarget === self;
              e.stopImmediatePropagation();
              throw payload;
            });
            self.addEventListener("note", () => { seen = false });
            dispatchEvent(event) && self instanceof EventTarget && seen && caught
            """
        )
        #expect(result == .value("true"))
    }

    @Test func abortRemovesPendingListenersBeforeTheAbortEvent() async throws {
        let page = Page(
            html: """
                <button></button><script>
                  const button = document.querySelector("button"), controller = new AbortController();
                  const signal = controller.signal, log = [];
                  signal.onabort = () => button.dispatchEvent(new Event("note"));
                  signal.addEventListener("abort", () => log.push("self"), {signal});
                  button.addEventListener("note", () => controller.abort(), {once:true});
                  button.addEventListener("note", () => log.push("late"), {signal});
                  button.addEventListener("note", () => log.push("kept"));
                  button.dispatchEvent(new Event("note"));
                  document.title = log.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "kept,kept")
    }

    @Test func abortOnlyRemovesTheOriginalRegistration() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const first = new AbortController(), second = new AbortController();
            const log = [], listener = event => log.push(event.detail);
            addEventListener("note", listener, {signal:first.signal, once:true});
            addEventListener("note", listener, {signal:second.signal});
            addEventListener("note", listener, {signal:second.signal, capture:true});
            second.abort();
            dispatchEvent(new CustomEvent("note", {detail:"first"}));
            addEventListener("note", listener, {signal:second.signal});
            dispatchEvent(new CustomEvent("note", {detail:"aborted"}));
            addEventListener("note", listener);
            first.abort();
            dispatchEvent(new CustomEvent("note", {detail:"new"}));
            const options = {get signal() { log.push("read"); }};
            removeEventListener("note", listener, options);
            try { addEventListener("note", 42, options); } catch (e) { log.push(e.name); }
            try { addEventListener("note", null, {signal:null}); } catch (e) { log.push(e.name); }
            log.join()
            """
        )
        #expect(result == .value("first,new,TypeError,TypeError"))
    }

    @Test func abortPreservesTheFirstReasonAcrossReentrantDispatch() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const controller = new AbortController(), signal = controller.signal;
            const order = [], reason = Symbol();
            signal.onabort = () => order.push("old");
            signal.addEventListener("abort", () => order.push("listener"));
            signal.onabort = function (event) {
              controller.abort("ignored");
              if (this === signal && event.currentTarget === signal && signal.reason === reason)
                order.push("handler");
            };
            controller.abort(reason);
            try { signal.throwIfAborted() } catch (error) { order.push(error === reason); }
            order.join()
            """
        )
        #expect(result == .value("handler,listener,true"))
    }

    @Test func dependentSignalsValidateTheSequenceBeforeChoosingAReason() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const controller = new AbortController(), reason = {}, log = [];
            function* sources() {
              yield controller.signal;
              controller.abort(reason);
              yield AbortSignal.abort(null);
            }
            const signal = AbortSignal.any(sources());
            log.push(signal !== controller.signal, signal.reason === reason);
            function* invalid() {
              try {
                yield signal;
                yield {};
                log.push("continued");
              } finally { log.push("closed"); }
            }
            try { AbortSignal.any(invalid()); } catch (e) { log.push(e.name); }
            try { AbortSignal.any({length: 0}); } catch (e) { log.push(e.name); }
            log.push(AbortSignal.any(new Set()).aborted);
            log.join()
            """
        )
        #expect(result == .value("true,true,closed,TypeError,TypeError,false"))
    }

    @Test func dependentSignalsKeepLiveObserversAcrossCollection() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        weak var tracked: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { tracked = object }
            return .undefined
        }
        try context.evaluate(
            """
            const left = new AbortController(), right = new AbortController(), idle = new AbortController(), log = [];
            left.signal.onabort = () => { log.push("left"); right.abort("later"); };
            right.signal.onabort = () => log.push("right");
            (() => {
              const first = AbortSignal.any([left.signal, right.signal]);
              first.onabort = e => log.push("first:" + e.target.reason);
              const last = AbortSignal.any([first, left.signal, first, idle.signal]);
              last.addEventListener("abort", e => log.push("last:" + e.target.reason));
              track(last);
            })();
            """
        )
        context.collectCycles()
        #expect(tracked != nil)
        let order = try autoreleasepool { try context.evaluate("left.abort('one'); log.join()").description }
        #expect(order == "left,right,first:one,last:one")
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test func dependentsKeepTimeoutsCreatedDuringArgumentConversion() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  let yielded = false;
                  const signal = AbortSignal.any({
                    [Symbol.iterator]() { return this },
                    next() {
                      if (yielded) return {done: true};
                      yielded = true;
                      return {value: AbortSignal.timeout(0)};
                    }
                  });
                  const request = new Request('/', {get signal() { return AbortSignal.timeout(0) }});
                  signal.onabort = () => document.title += 'iterator/' + signal.reason.name;
                  request.signal.onabort = () => document.title += ' request/' + request.signal.reason.name;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        page.scripts?.context.collectCycles()
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "iterator/TimeoutError request/TimeoutError")
    }

    @Test func timeoutSignalsUseTheDocumentClockAndStopOnClose() async throws {
        let clock = Mutex(ContinuousClock.now)
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>ready</title><script>
                  const log = [];
                  for (const value of [-1, Infinity, NaN, 2 ** 53]) {
                    try { AbortSignal.timeout(value); } catch (e) { log.push(e.name); }
                  }
                  const late = AbortSignal.timeout(2 ** 32);
                  late.onabort = () => document.title = "late";
                  (() => {
                    const obsolete = AbortSignal.timeout(1);
                    obsolete.onabort = () => document.title = "obsolete";
                    obsolete.onabort = null;
                  })();
                  AbortSignal.timeout(-0.5).onabort = () => document.title = log.join();
                  AbortSignal.any([AbortSignal.timeout("2.9")]).onabort = e => {
                    const reason = e.target.reason;
                    document.title = reason.name + ":" + (reason.code === DOMException.TIMEOUT_ERR);
                  };
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.title == "ready")
        let bridge = try #require(page.scripts)
        bridge.context.collectCycles()
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "TypeError,TypeError,TypeError,TypeError")
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.nextTaskDeadline == clock.withLock { $0 + .milliseconds(2) })
        clock.withLock { $0 += .milliseconds(2) }
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "TimeoutError:true")
        #expect(page.nextTaskDeadline == clock.withLock { $0 + .milliseconds(4_294_967_294) })
        page.close()
        #expect(bridge.timers.nextDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func abortUsesIntrinsicPrototypesAndChecksReceivers() async throws {
        let page = Page(
            html: """
                <script>
                  const Exception = DOMException, Signal = AbortSignal;
                  window.DOMException = window.AbortSignal = null;
                  const controller = new AbortController();
                  controller.abort();
                  const signal = controller.signal;
                  if (signal instanceof Signal && signal instanceof EventTarget &&
                      signal.reason instanceof Exception && signal.reason.code === Exception.ABORT_ERR)
                    document.title = [
                      () => new Signal(),
                      () => Signal.prototype.throwIfAborted.call(new EventTarget()),
                      () => controller.abort.call(signal)
                    ].every(check => {
                      try { check() } catch (e) { return e instanceof TypeError; }
                    }) ? "ok" : "invalid";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func abortAlgorithmsDetachAndRunBeforeListeners() throws {
        final class Probe: AbortAlgorithm {
            var log: [String] = []
            func abort(reason: JSValue) { log.append(reason.description) }
            func visitReferences(_ graph: inout JSReferenceGraph) {}
        }
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        let active = Probe()
        let detached = Probe()
        context.setHostFunction("record") { _ in
            active.log.append("event")
            return .undefined
        }
        let value = try context.evaluate(
            """
            const controller = new AbortController();
            controller.signal.onabort = record;
            controller.signal
            """
        )
        let signal = try ScriptAbortSignal.require(value, in: context)
        let foreign = JSContext()
        defer { foreign.invalidate() }
        #expect(throws: JSError.self) { try ScriptAbortSignal.require(value, in: foreign) }
        try signal.add(detached)
        try signal.add(active)
        signal.remove(detached)
        context.collectCycles()
        try context.evaluate("controller.abort(42)")
        #expect(active.log == ["42", "event"])
        #expect(detached.log.isEmpty)
        try signal.add(detached)
        #expect(detached.log == ["42"])
    }

    @Test(arguments: [
        """
        const controller = new AbortController();
        (() => {
          const signal = AbortSignal.any([controller.signal]);
          const listener = () => signal;
          signal.addEventListener("abort", listener);
          signal.removeEventListener("abort", listener);
          signal.onabort = () => signal;
          signal.onabort = null;
          signal.addEventListener("other", listener);
          track(signal);
        })()
        """,
        """
        const target = new EventTarget();
        (() => {
          const controller = new AbortController();
          target.addEventListener("note", () => controller, {signal: controller.signal});
          controller.abort(controller);
          track(controller.signal);
        })()
        """,
        """
        const target = new EventTarget();
        (() => {
          const detail = {};
          const event = new CustomEvent("note", { detail });
          detail.event = event;
          function listener(e) { if (e === event) track(e); }
          target.addEventListener("note", listener);
          target.dispatchEvent(event);
          target.removeEventListener("note", listener);
        })()
        """,
        """
        (() => {
          const controller = new AbortController();
          controller.signal.onabort = () => controller;
          controller.signal.addEventListener("abort", () => controller.signal);
          controller.abort(controller);
          track(controller.signal);
        })()
        """,
        """
        (() => {
          const controller = new AbortController();
          const listener = () => controller.abort();
          controller.signal.addEventListener("abort", listener, {once: true, signal: controller.signal});
          track(controller.signal);
        })()
        """,
    ])
    func discardedEventReferencesReleaseCyclicValues(_ body: String) throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        weak var tracked: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { tracked = object }
            return .undefined
        }
        try autoreleasepool {
            _ = try context.evaluate(body)
            #expect(tracked != nil)
        }
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test func customEventRetainsIdentityThroughPropagationAndRedispatch() async throws {
        let page = Page(
            html: """
                <section></section><script>
                  const node = document.querySelector("section");
                  const detail = { phases: "" };
                  const event = new CustomEvent("pulse", { detail, bubbles: true, cancelable: true });
                  function record(e) {
                    if (e === event && e.detail === detail && e.currentTarget === this && e.target === node)
                      e.detail.phases += e.eventPhase;
                  }
                  addEventListener("pulse", record, true);
                  node.addEventListener("pulse", record);
                  document.addEventListener("pulse", record);
                  node.addEventListener("pulse", e => {
                    try { document.dispatchEvent(e); }
                    catch (error) { if (error instanceof DOMException) detail.phases += error.name; }
                    e.preventDefault();
                  });
                  if (!node.dispatchEvent(event) && event.target === node && event.currentTarget === null &&
                      event.eventPhase === Event.NONE && event.defaultPrevented &&
                      !window.dispatchEvent(event) && event.target === window)
                    document.title = detail.phases;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "12InvalidStateError3")
    }

    @Test func mouseKeyboardAndWheelEventsExposeCoordinatesLegacyCodesAndFallback() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>body{margin:0}#box{position:absolute;left:40px;top:30px;width:100px;height:80px}</style>
                <div id=box tabindex=0></div><script>
                  const box = document.getElementById("box");
                  const log = [];
                  const synthetic = new MouseEvent("mousemove", {
                    clientX: 50, clientY: 60, screenX: 150, screenY: 160, movementX: 7, movementY: -3, button: 0
                  });
                  const wheel = new WheelEvent("wheel", {
                    deltaX: -10, deltaY: 40, deltaZ: 2, deltaMode: WheelEvent.DOM_DELTA_LINE, clientX: 55, clientY: 65
                  });
                  if (synthetic.x === 50 && synthetic.y === 60 &&
                      synthetic.screenX === 150 && synthetic.screenY === 160 &&
                      synthetic.movementX === 7 && synthetic.movementY === -3 &&
                      wheel instanceof MouseEvent &&
                      WheelEvent.DOM_DELTA_PIXEL === 0 && WheelEvent.DOM_DELTA_LINE === 1 && WheelEvent.DOM_DELTA_PAGE === 2 &&
                      wheel.deltaX === -10 && wheel.deltaY === 40 && wheel.deltaZ === 2 && wheel.deltaMode === 1 &&
                      wheel.wheelDeltaX === 400 && wheel.wheelDeltaY === -1600 && wheel.wheelDelta === -1600 &&
                      "onwheel" in box && "onmousewheel" in box) {
                    log.push("init");
                  }
                  box.addEventListener("mousedown", e => {
                    log.push(`md:${e.pageX},${e.pageY},${e.offsetX},${e.offsetY},${e.which}`);
                  });
                  box.addEventListener("mousemove", e => {
                    log.push(`mm:${e.movementX},${e.movementY},${e.screenX},${e.screenY}`);
                  });
                  box.addEventListener("keydown", e => {
                    log.push(`kd:${e.key}:${e.keyCode}:${e.which}`);
                  });
                  const onMouseWheel = e => {
                    log.push(`mw:${e.deltaY}:${e.wheelDeltaY}`);
                    e.preventDefault();
                  };
                  box.addEventListener("mousewheel", onMouseWheel);
                  window.__attachWheel = () => {
                    box.addEventListener("wheel", e => {
                      log.push(`wh:${e.deltaY}:${e.wheelDeltaY}`);
                      e.preventDefault();
                    });
                  };
                  window.__finish = () => { document.title = log.join("|"); };
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = page.layout(viewport: CGSize(width: 400, height: 300))
        let docID = ObjectIdentifier(page.document)
        let box = try #require(page.document.descendants.first { $0["id"] == "box" })
        let boxID = ObjectIdentifier(box)

        var downMouse = MouseEventDetails()
        downMouse.clientX = 65
        downMouse.clientY = 55
        downMouse.button = 0
        downMouse.buttons = 1
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: docID,
                action: .pointer(.down, target: boxID, focus: boxID, mouse: downMouse)
            )
        )
        var moveMouse = MouseEventDetails()
        moveMouse.clientX = 80
        moveMouse.clientY = 45
        moveMouse.buttons = 1
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: docID,
                action: .pointer(.move, target: boxID, focus: boxID, mouse: moveMouse)
            )
        )
        for (key, code) in [
            ("Enter", "Enter"), ("Escape", "Escape"), ("ArrowDown", "ArrowDown"), ("a", "KeyA"),
            ("5", "Digit5"),
        ] {
            _ = try await page.runDueTask(
                session: session,
                input: DocumentInput(
                    documentID: docID,
                    action: .key(KeyboardEventDetails(key: key, code: code), down: true)
                )
            )
        }
        // Only mousewheel is registered -> legacy fallback fires and cancels default scrolling.
        var wheelMouse = MouseEventDetails()
        wheelMouse.clientX = 70
        wheelMouse.clientY = 50
        let firstWheel = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: docID,
                action: .wheel(target: boxID, mouse: wheelMouse, wheel: WheelEventDetails(deltaY: -120))
            )
        )
        #expect(firstWheel?.canceled == true)
        // Once a wheel listener exists on the path, only wheel fires (no duplicate mousewheel).
        _ = try await page.evaluateConsole("window.__attachWheel()", in: page.console, session: session)
        let secondWheel = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: docID,
                action: .wheel(target: boxID, mouse: wheelMouse, wheel: WheelEventDetails(deltaY: 60))
            )
        )
        #expect(secondWheel?.canceled == true)
        _ = try await page.evaluateConsole("window.__finish()", in: page.console, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "init|md:65,55,25,25,1|mm:15,-10,80,45|kd:Enter:13:13|kd:Escape:27:27|kd:ArrowDown:40:40|kd:a:65:65|kd:5:53:53|mw:-120:120|wh:60:-60"
        )
    }

    @Test(arguments: ["http://example.test/", "https://example.test/", "http://127.0.0.1/"])
    func coalescedSamplesFollowTheSecureContext(address: String) async throws {
        let page = Page(
            html: """
                <script>
                  const event = new PointerEvent("pointermove", {pointerId: 7});
                  addEventListener("pointermove", e => {
                    document.title = [e.pointerId, e.getPredictedEvents().length,
                      ("getCoalescedEvents" in PointerEvent.prototype) === isSecureContext,
                      ("getCoalescedEvents" in e) === isSecureContext].join();
                  });
                  dispatchEvent(event);
                </script>
                """,
            url: try #require(URL(string: address))
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "7,0,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    /// Pointer Events §4.2 and §4.3, DOM §2.5.
    @Test func trustedInputReportsItsPointerItsTimeAndTheMovesItStandsFor() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <button>Act</button><script>
                  const button = document.querySelector("button"), log = [];
                  const kind = e => `${e.constructor.name}:${e.pointerId}:${e.pointerType}:${e.isPrimary}`;
                  for (const type of ["click", "auxclick"])
                    button.addEventListener(type, e => log.push(`${type}:${kind(e)}:${e.detail}`));
                  let pressed;
                  const late = e => {
                    const expected = e.button ? e.timeStamp > pressed : performance.now() - e.timeStamp >= 40;
                    log.push(`${e.type}:${expected}`);
                    if (e.type === "mousedown") pressed = e.timeStamp;
                  };
                  for (const type of ["mousedown", "keydown", "wheel"]) addEventListener(type, late);
                  addEventListener("pointermove", e => {
                    const all = e.getCoalescedEvents();
                    log.push(all.map(s => `${s.clientX}+${s.movementX}`).join() + "=" + e.movementX);
                    log.push(all.every(s => s instanceof PointerEvent && s.isTrusted && s.target === e.target &&
                      s.pointerId === e.pointerId && !s.bubbles && !s.cancelable));
                    log.push(all[0] === e.getCoalescedEvents()[0] && all[0].timeStamp <= all.at(-1).timeStamp);
                  });
                  addEventListener("pointerup", e => log.push("up" + e.getCoalescedEvents().length));
                  log.push("made" + new PointerEvent("pointermove").getCoalescedEvents().length);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let button = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "button" }))
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        func mouse(x: Double = 5, button: Int = 0, buttons: Int = 0) -> MouseEventDetails {
            var mouse = MouseEventDetails()
            mouse.clientX = x
            mouse.button = button
            mouse.buttons = buttons
            mouse.detail = 1
            mouse.time = .now
            return mouse
        }
        func evaluate(_ source: String) async throws {
            _ = try await page.evaluateConsole(source, in: page.console, session: session)
        }
        let down = mouse(buttons: 1)
        let wheel = mouse()
        var key = KeyboardEventDetails(key: "Enter", code: "Enter")
        key.time = .now
        // The page gets to all three late.
        try await Task.sleep(for: .milliseconds(50))
        try await send(.pointer(.down, target: button, focus: button, mouse: down))
        try await send(.pointer(.up, target: button, focus: button, mouse: mouse()))
        try await send(.wheel(target: button, mouse: wheel, wheel: WheelEventDetails(deltaY: 1)))
        try await send(.key(key, down: true))
        try await send(.pointer(.down, target: button, focus: button, mouse: mouse(button: 1, buttons: 4)))
        try await send(.pointer(.up, target: button, focus: button, mouse: mouse(button: 1)))
        try await evaluate("button.click()")
        var move = mouse(x: 20)
        move.mergedMoves = [mouse(x: 8), mouse(x: 14)]
        try await send(.pointer(.move, target: button, focus: nil, mouse: move))
        try await evaluate("document.title = log.join(' ')")
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: " ") == [
                "made0",
                "mousedown:true", "up0", "click:PointerEvent:1:mouse:true:1",
                "wheel:true",
                "keydown:true", "click:PointerEvent:-1::false:0",
                "mousedown:true", "up0", "auxclick:PointerEvent:1:mouse:true:1",
                "click:PointerEvent:-1::false:0",
                "8+3,14+6,20+6=15", "true", "true",
            ]
        )
    }

    /// UI Events §3.5. The fourth and fifth buttons step through history unless the page cancels.
    @Test(arguments: [(3, -1), (4, 1)])
    func sideButtonsStepThroughHistoryUnlessCanceled(button: Int, delta: Int) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <a href="/next">Next</a><script>
                  const log = [];
                  let cancel = "";
                  for (const type of ["mousedown", "mouseup", "click", "auxclick"])
                    addEventListener(type, e => {
                      log.push(`${type}:${e.button}`);
                      if (type === cancel) e.preventDefault();
                    });
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let link = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "a" }))
        for (canceled, expected) in [("", delta), ("mousedown", 0), ("mouseup", 0), ("auxclick", delta)] {
            _ = try await page.evaluateConsole(
                "log.length = 0; cancel = '\(canceled)'",
                in: page.console,
                session: session
            )
            var steps: [Int] = []
            for phase in [DocumentInput.PointerPhase.down, .up] {
                var mouse = MouseEventDetails()
                mouse.button = button
                let input = DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: link, focus: nil, mouse: mouse)
                )
                let update = try #require(try await page.runDueTask(session: session, input: input))
                #expect(update.link == nil)
                steps.append(update.historyDelta)
            }
            #expect(steps == [0, expected], "canceled: \(canceled)")
            _ = try await page.evaluateConsole(
                "document.title = log.join(' ')",
                in: page.console,
                session: session
            )
            #expect(page.title == "mousedown:\(button) mouseup:\(button) auxclick:\(button)")
        }
    }

    /// UI Events §3.5 and Pointer Events §4.2. Only the primary button clicks, and a
    /// Control-click asks for a menu instead.
    @Test func doubleAndMenuClicksFireTheirOwnEvents() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <a href="/next" oncontextmenu="log.push('handler')">Next</a><script>
                  const log = [];
                  for (const type of ["mousedown", "mouseup", "click", "auxclick", "dblclick", "contextmenu"])
                    addEventListener(type, e =>
                      log.push([type, e.constructor.name[0], e.button, e.which, e.detail, e.cancelable].join(":")));
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let link = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "a" }))
        func click(button: Int = 0, count: Int = 1, control: Bool = false) async throws -> (String, Bool) {
            _ = try await page.evaluateConsole("log.length = 0", in: page.console, session: session)
            var followed = false
            for phase in [DocumentInput.PointerPhase.down, .up] {
                var mouse = MouseEventDetails()
                mouse.button = button
                mouse.buttons = phase == .down ? (button == 2 ? 2 : 1) : 0
                mouse.detail = count
                mouse.modifiers.ctrlKey = control
                let input = DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: link, focus: nil, mouse: mouse)
                )
                let update = try await page.runDueTask(session: session, input: input)
                followed = followed || update?.link != nil
            }
            _ = try await page.evaluateConsole(
                "document.title = log.join(' ')",
                in: page.console,
                session: session
            )
            return (page.title, followed)
        }
        #expect(
            try await click(count: 2) == (
                "mousedown:M:0:1:2:true mouseup:M:0:1:2:true click:P:0:1:2:true dblclick:M:0:1:2:true", true
            )
        )
        #expect(
            try await click(count: 3) == (
                "mousedown:M:0:1:3:true mouseup:M:0:1:3:true click:P:0:1:3:true", true
            )
        )
        #expect(
            try await click(button: 2) == (
                "mousedown:M:2:3:1:true handler contextmenu:P:2:3:0:true mouseup:M:2:3:1:true auxclick:P:2:3:1:true",
                false
            )
        )
        #expect(
            try await click(control: true) == (
                "mousedown:M:0:1:1:true handler contextmenu:P:0:1:0:true mouseup:M:0:1:1:true", false
            )
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func animationAndTransitionEventsExposeReadOnlyFieldsAndGlobalHandlers() async throws {
        let worker = DedicatedWorkerRuntime()
        let workerHidden = await worker.run(
            """
            typeof AnimationEvent === "undefined" && typeof TransitionEvent === "undefined" &&
              typeof AnimationPlaybackEvent === "undefined"
            """
        )
        #expect(workerHidden == .value("true"))

        let page = Page(
            html: """
                <div id="box" onanimationstart="log.push('attr:' + event.animationName + ':' + event.elapsedTime)"></div>
                <svg id="vec" ontransitionend="log.push('svgattr:' + event.propertyName + ':' + event.elapsedTime)"></svg>
                <script>
                  const log = [];
                  const box = document.getElementById("box");
                  const vec = document.getElementById("vec");
                  const blankAnim = new AnimationEvent("animationstart");
                  const anim = new AnimationEvent("animationend", {
                    animationName: "fade", elapsedTime: 1.5, pseudoElement: "::before", bubbles: true
                  });
                  anim.animationName = "changed";
                  anim.elapsedTime = 99;
                  anim.pseudoElement = "::after";

                  const blankTrans = new TransitionEvent("transitionend");
                  const trans = new TransitionEvent("transitionrun", {
                    propertyName: "opacity", elapsedTime: 0.25, pseudoElement: "::after", bubbles: true
                  });
                  trans.propertyName = "changed";
                  trans.elapsedTime = 99;

                  const blankPlayback = new AnimationPlaybackEvent("finish");
                  const playback = new AnimationPlaybackEvent("finish", { currentTime: 500, timelineTime: 1200 });

                  let rejects = 0;
                  for (const fn of [
                    () => new AnimationEvent(),
                    () => new AnimationEvent("a", { elapsedTime: NaN }),
                    () => new TransitionEvent(),
                    () => new TransitionEvent("t", { elapsedTime: Infinity }),
                    () => Object.getOwnPropertyDescriptor(AnimationEvent.prototype, "animationName").get.call(new Event("a")),
                    () => Object.getOwnPropertyDescriptor(TransitionEvent.prototype, "propertyName").get.call(new Event("t")),
                    () => Object.getOwnPropertyDescriptor(AnimationPlaybackEvent.prototype, "currentTime").get.call(new Event("f")),
                  ]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) rejects++; }
                  }

                  const handlerNames = [
                    "onanimationstart", "onanimationiteration", "onanimationend", "onanimationcancel",
                    "ontransitionrun", "ontransitionstart", "ontransitionend", "ontransitioncancel"
                  ];
                  const allNull = [window, document, box, vec].every(target =>
                    handlerNames.every(name => name in target && (name === "onanimationstart" && target === box || name === "ontransitionend" && target === vec ? typeof target[name] === "function" : target[name] === null))
                  );

                  window.onanimationend = e => log.push("win:" + e.animationName + ":" + e.isTrusted);
                  document.ontransitionstart = e => log.push("doc:" + e.propertyName + ":" + e.pseudoElement);
                  vec.onanimationiteration = e => log.push("svg:" + e.animationName);

                  if (AnimationEvent.length === 1 && TransitionEvent.length === 1 &&
                      Object.getPrototypeOf(AnimationEvent) === Event &&
                      Object.getPrototypeOf(TransitionEvent) === Event &&
                      blankAnim instanceof AnimationEvent && blankAnim instanceof Event &&
                      blankAnim.animationName === "" && blankAnim.elapsedTime === 0 && blankAnim.pseudoElement === "" &&
                      !blankAnim.bubbles && !blankAnim.cancelable && !blankAnim.isTrusted &&
                      anim.animationName === "fade" && anim.elapsedTime === 1.5 && anim.pseudoElement === "::before" && anim.bubbles &&
                      blankTrans instanceof TransitionEvent && blankTrans instanceof Event &&
                      blankTrans.propertyName === "" && blankTrans.elapsedTime === 0 && blankTrans.pseudoElement === "" &&
                      trans.propertyName === "opacity" && trans.elapsedTime === 0.25 && trans.pseudoElement === "::after" &&
                      blankPlayback instanceof AnimationPlaybackEvent && blankPlayback.currentTime === null && blankPlayback.timelineTime === null &&
                      playback.currentTime === 500 && playback.timelineTime === 1200 &&
                      rejects === 7 && allNull) {
                    log.push("shape-ok");
                  }
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let box = try #require(page.document.descendants.first { $0.tag == "div" })
        let vec = try #require(page.document.descendants.first { $0.tag == "svg" })

        let animStart = DOMEvent(type: "animationstart", bubbles: true, cancelable: false)
        animStart.animation = AnimationEventDetails(animationName: "slide", elapsedTime: 0.0)
        try box.dispatchEvent(animStart)

        let animEnd = DOMEvent(type: "animationend", bubbles: true, cancelable: false)
        animEnd.animation = AnimationEventDetails(animationName: "slide", elapsedTime: 2.0)
        try box.dispatchEvent(animEnd)

        let animIter = DOMEvent(type: "animationiteration", bubbles: true, cancelable: false)
        animIter.animation = AnimationEventDetails(animationName: "spin", elapsedTime: 1.0)
        try vec.dispatchEvent(animIter)

        let transStart = DOMEvent(type: "transitionstart", bubbles: true, cancelable: false)
        transStart.transition = TransitionEventDetails(
            propertyName: "transform",
            elapsedTime: 0.0,
            pseudoElement: "::before"
        )
        try box.dispatchEvent(transStart)

        let transEnd = DOMEvent(type: "transitionend", bubbles: true, cancelable: false)
        transEnd.transition = TransitionEventDetails(propertyName: "opacity", elapsedTime: 0.5)
        try vec.dispatchEvent(transEnd)

        _ = try await page.evaluateConsole(
            "document.title = log.join('|')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "shape-ok|attr:slide:0|win:slide:true|svg:spin|doc:transform:::before|svgattr:opacity:0.5"
        )
    }
}
