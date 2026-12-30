import DOM
import Foundation
import Graphics
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct DialogTests {
    private let origin = URL(string: "https://example.test/")!

    private func sendKey(
        _ key: String,
        code: String,
        down: Bool = true,
        isRepeat: Bool = false,
        on page: Page,
        session: BrowserSession
    ) async throws -> Page.TaskUpdate? {
        var details = KeyboardEventDetails(key: key, code: code)
        details.isRepeat = isRepeat
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(details, down: down)
        )
        return try await page.runDueTask(session: session, input: input)
    }

    private func drainDueTasks(on page: Page, session: BrowserSession, limit: Int = 10) async throws {
        for _ in 0..<limit {
            if try await page.runDueTask(session: session) == nil { break }
        }
    }

    @Test func onlyBoxesOutsideTheTopLayerUseATransformedAncestorAsTheFixedContainingBlock() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; height: 900px }
                  section { transform: translate(10px, 300px); width: 80px; height: 60px; border: 2px solid }
                  i { position: fixed; left: 5px; top: 6px; width: 8px; height: 8px }
                  dialog { width: 20px; height: 10px; padding: 0; border: 0 }
                </style>
                <section><i id=outside></i><dialog><i id=inside></i></dialog></section>
                <script>
                  const dialog = document.querySelector("dialog");
                  dialog.showModal();
                  const at = element => {
                    const { x, y } = element.getBoundingClientRect();
                    return [x, y, element.offsetLeft, element.offsetTop, element.offsetParent?.localName];
                  };
                  const values = [...at(outside), ...at(inside), dialog.getBoundingClientRect().x];
                  outside.scrollIntoView();
                  values.push(scrollY);
                  document.title = values.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 100, height: 100))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "17,308,5,6,section,5,6,5,6,,40,308")
    }

    @Test func prototypeChainWindowOnlyExposureAndReceiverValidation() async throws {
        let worker = DedicatedWorkerRuntime()
        let inWorker = await worker.run(#"typeof HTMLDialogElement === "undefined""#)
        #expect(inWorker == .value("true"))

        let page = Page(
            html: """
                <dialog id=d></dialog><div id=other></div>
                <script>
                  const d = document.getElementById("d");
                  const created = document.createElement("dialog");
                  const other = document.getElementById("other");
                  const checks = [
                    typeof HTMLDialogElement === "function",
                    d instanceof HTMLDialogElement,
                    d instanceof HTMLElement,
                    created instanceof HTMLDialogElement,
                    Object.getPrototypeOf(HTMLDialogElement.prototype) === HTMLElement.prototype,
                    d.open === false,
                    d.returnValue === "",
                    d.closedBy === "none",
                    d.show.length === 0,
                    d.showModal.length === 0,
                    d.close.length === 0,
                    d.requestClose.length === 0,
                  ];
                  for (const fn of ["show", "showModal", "close", "requestClose"]) {
                    try {
                      HTMLDialogElement.prototype[fn].call(other);
                      checks.push(false);
                    } catch (error) {
                      checks.push(error instanceof TypeError);
                    }
                  }
                  for (const prop of ["open", "returnValue", "closedBy"]) {
                    const desc = Object.getOwnPropertyDescriptor(HTMLDialogElement.prototype, prop);
                    try {
                      desc.get.call(other);
                      checks.push(false);
                    } catch (error) {
                      checks.push(error instanceof TypeError);
                    }
                  }
                  document.title = checks.every(Boolean) ? "ok" : checks.join(",");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func showShowModalOpenReflectionReturnValueAndClosedBy() async throws {
        let page = Page(
            html: """
                <dialog id=d></dialog>
                <script>
                  const d = document.getElementById("d");
                  const detached = document.createElement("dialog");
                  const log = [];

                  // Disconnected showModal() throws InvalidStateError.
                  try {
                    detached.showModal();
                    log.push("no-error-detached");
                  } catch (e) {
                    log.push("detached:" + (e instanceof DOMException && e.name === "InvalidStateError"));
                  }

                  // Non-modal show() sets open="" and does not match :modal.
                  d.show();
                  log.push("show:" + d.open + ":" + (d.getAttribute("open") === "") + ":" + d.matches(":modal"));

                  // showModal() on already-open non-modal dialog throws InvalidStateError.
                  try {
                    d.showModal();
                    log.push("no-error-nonmodal");
                  } catch (e) {
                    log.push("nonmodal:" + (e instanceof DOMException && e.name === "InvalidStateError"));
                  }

                  // close() with value updates returnValue; close() when already closed is a no-op.
                  d.close("first");
                  log.push("closed1:" + d.open + ":" + d.returnValue);
                  d.close("ignored");
                  log.push("closed2:" + d.returnValue);

                  // showModal() opens as modal; show() and showModal() while modal are no-ops.
                  d.showModal();
                  d.show();
                  d.showModal();
                  log.push("modal:" + d.open + ":" + d.matches(":modal") + ":" + d.closedBy);

                  // close(undefined) preserves existing returnValue.
                  d.close(undefined);
                  log.push("preserved:" + d.open + ":" + d.matches(":modal") + ":" + d.returnValue);

                  // open boolean reflection and removeAttribute("open") clear modal state without firing close.
                  let closeEvents = 0;
                  d.addEventListener("close", () => { closeEvents++; });
                  d.showModal();
                  d.open = false;
                  log.push("propFalse:" + d.open + ":" + d.matches(":modal"));
                  d.showModal();
                  d.removeAttribute("open");
                  log.push("remAttr:" + d.open + ":" + d.matches(":modal"));
                  d.open = true;
                  log.push("propTrue:" + d.open + ":" + d.matches(":modal"));
                  d.open = false;

                  // closedBy reflects closedby attribute with computed defaults.
                  d.closedBy = "ANY";
                  log.push("cbAny:" + d.closedBy + ":" + d.getAttribute("closedby"));
                  d.closedBy = "invalid";
                  log.push("cbInvalid:" + d.closedBy);
                  d.closedBy = "none";
                  log.push("cbNone:" + d.closedBy);

                  document.title = log.join("|");
                  setTimeout(() => {
                    if (closeEvents !== 2) document.title = "unexpected-closes:" + closeEvents;
                  }, 0);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainDueTasks(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "detached:true",
                    "show:true:true:false",
                    "nonmodal:true",
                    "closed1:false:first",
                    "closed2:first",
                    "modal:true:true:closerequest",
                    "preserved:false:false:first",
                    "propFalse:false:false",
                    "remAttr:false:false",
                    "propTrue:true:false",
                    "cbAny:any:ANY",
                    "cbInvalid:none",
                    "cbNone:none",
                ].joined(separator: "|")
        )
    }

    @Test func closeAndRequestCloseEventsOrderingCancelabilityAndBubbling() async throws {
        let page = Page(
            html: """
                <div id=parent>
                  <dialog id=d oncancel="events.push('attr-cancel')" onclose="events.push('attr-close')"></dialog>
                </div>
                <script>
                  const parent = document.getElementById("parent");
                  const d = document.getElementById("d");
                  const events = [];
                  parent.addEventListener("cancel", () => events.push("parent-cancel"));
                  parent.addEventListener("close", () => events.push("parent-close"));

                  // requestClose on closed dialog is a no-op.
                  d.requestClose("never");

                  d.show();
                  let blockCancel = true;
                  d.addEventListener("cancel", e => {
                    events.push("cancel:" + e.bubbles + ":" + e.cancelable + ":" + e.isTrusted);
                    if (blockCancel) e.preventDefault();
                  });
                  d.addEventListener("close", e => {
                    events.push("close:" + e.bubbles + ":" + e.cancelable + ":" + e.isTrusted + ":" + d.returnValue);
                  });

                  // Canceled requestClose leaves dialog open and returnValue untouched.
                  d.requestClose("blocked");
                  events.push("after-blocked:" + d.open + ":" + d.returnValue);

                  // Uncanceled requestClose closes synchronously and queues close after microtasks.
                  blockCancel = false;
                  d.requestClose("accepted");
                  events.push("after-accepted:" + d.open + ":" + d.returnValue);
                  Promise.resolve().then(() => events.push("microtask"));
                  setTimeout(() => {
                    document.title = events.join("|");
                  }, 0);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainDueTasks(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "attr-cancel",
                    "cancel:false:true:true",
                    "after-blocked:true:",
                    "attr-cancel",
                    "cancel:false:true:true",
                    "after-accepted:false:accepted",
                    "microtask",
                    "attr-close",
                    "close:false:false:true:accepted",
                ].joined(separator: "|")
        )
    }

    @Test func dialogFocusStepsInertBlockingAndRestoration() async throws {
        let page = Page(
            html: """
                <button id=opener>Open</button>
                <dialog id=d>
                  <button id=first>First</button>
                  <button id=auto autofocus>Auto</button>
                </dialog>
                <dialog id=plain>
                  <button id=inPlain>InPlain</button>
                </dialog>
                <script>
                  const opener = document.getElementById("opener");
                  const d = document.getElementById("d");
                  const auto = document.getElementById("auto");
                  const plain = document.getElementById("plain");
                  const inPlain = document.getElementById("inPlain");
                  const steps = [];

                  opener.focus();
                  steps.push(document.activeElement.id);

                  // showModal focuses autofocus descendant and blocks outside focus.
                  d.showModal();
                  steps.push(document.activeElement.id);
                  opener.focus();
                  steps.push(document.activeElement.id);

                  // close restores previously focused element.
                  d.close("done");
                  steps.push(document.activeElement.id + ":" + d.returnValue);

                  // Non-modal show focuses first focusable descendant when no autofocus is present.
                  plain.show();
                  steps.push(document.activeElement.id);
                  opener.focus();
                  steps.push(document.activeElement.id);
                  plain.close();
                  // Outside focus is not stolen when closing non-modal dialog.
                  steps.push(document.activeElement.id);

                  document.title = steps.join("|");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "opener|auto|auto|opener:done|inPlain|opener|opener")
    }

    @Test func userAgentStylesHideClosedDialogsAndCenterModalDialogs() async throws {
        let page = Page(
            html: """
                <dialog id=closed>Closed</dialog>
                <dialog id=nonmodal open>NonModal</dialog>
                <dialog id=modal style="width:120px;height:60px;padding:0;border:0">Modal</dialog>
                <script>
                  const closed = document.getElementById("closed");
                  const nonmodal = document.getElementById("nonmodal");
                  const modal = document.getElementById("modal");
                  modal.showModal();
                  const csClosed = getComputedStyle(closed);
                  const csNonModal = getComputedStyle(nonmodal);
                  const csModal = getComputedStyle(modal);
                  document.title = [
                    csClosed.display,
                    csNonModal.display,
                    csNonModal.position,
                    nonmodal.matches(":modal"),
                    csModal.display,
                    csModal.position,
                    modal.matches(":modal"),
                  ].join("|");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 400, height: 300)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "none|block|absolute|false|block|fixed|true")

        let layout = page.layout(viewport: viewport)
        let closedNode = try #require(page.document.descendants.first { $0["id"] == "closed" })
        let modalNode = try #require(page.document.descendants.first { $0["id"] == "modal" })
        #expect(layout.frames[ObjectIdentifier(closedNode)] == nil)
        let modalFrame = try #require(layout.frames[ObjectIdentifier(modalNode)])
        #expect(modalFrame.width == 120)
        #expect(modalFrame.height == 60)
        #expect(modalFrame.minX == 140)
        #expect(modalFrame.minY == 120)
    }

    @Test func overlayIsControlledByTheTopLayerDespiteAuthorDeclarations() async throws {
        let page = Page(
            html: """
                <style>
                  @supports (overlay: auto) { dialog { --support: valid } }
                  @supports (overlay: visible) { dialog { --support: invalid } }
                  dialog { overlay: none !important }
                </style>
                <dialog></dialog><div popover="manual"></div>
                <script>
                  const dialog = document.querySelector('dialog');
                  const panel = document.querySelector('div');
                  const style = getComputedStyle(dialog);
                  const log = ['auto', 'none', 'visible', 'auto none'].map(v => CSS.supports('overlay', v));
                  log.push(style.getPropertyValue('--support'), style.overlay);
                  dialog.showModal();
                  log.push(style.overlay, getComputedStyle(dialog, '::backdrop').overlay);
                  dialog.close();
                  log.push(style.overlay);
                  panel.style.setProperty('overlay', 'AUTO', 'important');
                  panel.style.overlay = 'invalid';
                  const value = () => getComputedStyle(panel).getPropertyValue('overlay');
                  log.push(panel.style.overlay, value());
                  panel.showPopover();
                  log.push(value());
                  panel.hidePopover();
                  const effect = panel.animate([{ overlay: 'auto' }, { overlay: 'auto' }], 1000);
                  effect.pause();
                  effect.currentTime = 500;
                  log.push(value());
                  document.title = log.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,false,false,valid,none,auto,none,none,auto,none,auto,none")
    }

    @Test func nestedModalStackAndEscapeDismissalRespectCancelAndKeydownPrevention() async throws {
        let page = Page(
            html: """
                <dialog id=nonmodal open><button id=nmBtn>NM</button></dialog>
                <dialog id=d1><button id=b1>One</button></dialog>
                <dialog id=d2><button id=b2>Two</button></dialog>
                <dialog id=locked closedby=none><button id=b3>Locked</button></dialog>
                <script>
                  const nonmodal = document.getElementById("nonmodal");
                  const d1 = document.getElementById("d1");
                  const d2 = document.getElementById("d2");
                  const locked = document.getElementById("locked");
                  const log = [];
                  window.log = log;
                  window.blockKeydown = false;
                  window.blockD2Cancel = true;

                  document.addEventListener("keydown", e => {
                    if (e.key === "Escape" && window.blockKeydown) {
                      e.preventDefault();
                      log.push("keydown-prevented");
                    }
                  });
                  for (const dialog of [nonmodal, d1, d2, locked]) {
                    dialog.addEventListener("cancel", e => {
                      log.push(dialog.id + ":cancel");
                      if (dialog === d2 && window.blockD2Cancel) e.preventDefault();
                    });
                    dialog.addEventListener("close", () => {
                      log.push(dialog.id + ":close");
                      document.title = log.join("|");
                    });
                  }
                  d1.showModal();
                  d2.showModal();
                  document.title = "ready";
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)

        let nonmodal = try #require(page.document.descendants.first { $0["id"] == "nonmodal" })
        let d1 = try #require(page.document.descendants.first { $0["id"] == "d1" })
        let d2 = try #require(page.document.descendants.first { $0["id"] == "d2" })
        let locked = try #require(page.document.descendants.first { $0["id"] == "locked" })
        #expect(
            page.document.openModalDialogs.map(ObjectIdentifier.init) == [
                ObjectIdentifier(d1), ObjectIdentifier(d2),
            ]
        )

        // 1. Escape with keydown preventDefault() does not dismiss d2.
        _ = try await page.evaluateConsole("window.blockKeydown = true", in: page.console, session: session)
        let preventedKey = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(preventedKey?.canceled == true)
        #expect(d2["open"] != nil && d2.isModalDialog)

        // 2. Escape with cancel preventDefault() fires cancel on d2 but keeps d2 open.
        _ = try await page.evaluateConsole("window.blockKeydown = false", in: page.console, session: session)
        let canceledDismiss = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(canceledDismiss?.handledKeyboardActivation == true)
        #expect(d2["open"] != nil && d2.isModalDialog)
        try await drainDueTasks(on: page, session: session)
        #expect(page.title == "ready")

        // 3. Uncanceled Escape dismisses topmost modal (d2) and leaves d1 open.
        _ = try await page.evaluateConsole("window.blockD2Cancel = false", in: page.console, session: session)
        let dismissD2 = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(dismissD2?.handledKeyboardActivation == true)
        #expect(dismissD2?.needsLayout == true)
        #expect(d2["open"] == nil && !d2.isModalDialog)
        #expect(d1["open"] != nil && d1.isModalDialog)
        #expect(page.document.topModalDialog === d1)
        try await drainDueTasks(on: page, session: session)
        #expect(page.title == "keydown-prevented|d2:cancel|d2:cancel|d2:close")

        // 4. Modal with closedby="none" is not dismissed by Escape.
        _ = try await page.evaluateConsole(
            "document.getElementById('locked').showModal()",
            in: page.console,
            session: session
        )
        #expect(page.document.topModalDialog === locked)
        _ = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(locked["open"] != nil && locked.isModalDialog)
        _ = try await page.evaluateConsole(
            "document.getElementById('locked').close()",
            in: page.console,
            session: session
        )
        try await drainDueTasks(on: page, session: session)
        #expect(page.document.topModalDialog === d1)

        // 5. Next Escape dismisses d1; non-modal dialog remains open.
        _ = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(d1["open"] == nil && !d1.isModalDialog)
        #expect(page.document.topModalDialog == nil)
        #expect(nonmodal["open"] != nil)
        try await drainDueTasks(on: page, session: session)
        #expect(
            page.title == "keydown-prevented|d2:cancel|d2:cancel|d2:close|locked:close|d1:cancel|d1:close"
        )

        // 6. Another Escape does not dismiss the non-modal dialog.
        _ = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(nonmodal["open"] != nil)
    }

    @Test func removingModalDialogOrAncestorClearsModalStateWithoutRetainingDetachedNode() async throws {
        let page = Page(
            html: """
                <div id=wrap><dialog id=d1></dialog></div>
                <div id=wrap2><dialog id=d2></dialog></div>
                <script>
                  const wrap = document.getElementById("wrap");
                  const d1 = document.getElementById("d1");
                  const d2 = document.getElementById("d2");
                  d1.showModal();
                  d2.showModal();
                  // Removing an ancestor disconnects d1 and clears its modal state while keeping [open].
                  wrap.remove();
                  const afterAncestor = [d1.open, d1.matches(":modal"), d2.matches(":modal")].join(":");
                  // Direct removal clears d2's modal state too.
                  d2.remove();
                  const afterDirect = [d2.open, d2.matches(":modal")].join(":");
                  // Re-inserting keeps open attribute as non-modal.
                  document.body.append(d1);
                  const afterReinsert = [d1.open, d1.matches(":modal")].join(":");
                  document.title = afterAncestor + "|" + afterDirect + "|" + afterReinsert;
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true:false:true|true:false|true:false")
        #expect(page.document.topModalDialog == nil)

        // Verify the document's modal stack holds only weak references to removed dialogs.
        weak var releasedDialog: Node?
        do {
            let ephemeral = Node(tag: "dialog", attributes: ["open": ""])
            releasedDialog = ephemeral
            let body = try #require(page.document.descendants.first { $0.tag == "body" })
            body.append(ephemeral)
            ephemeral.setModalDialog(true)
            #expect(page.document.topModalDialog === ephemeral)
            body.remove(ephemeral)
            #expect(page.document.topModalDialog == nil)
        }
        #expect(releasedDialog == nil)
    }

    @Test func formMethodDialogClosesAncestorDialogWithSubmitterValue() async throws {
        let page = Page(
            html: """
                <dialog id=d>
                  <form method=dialog>
                    <button id=confirm value=approved>Approve</button>
                    <button id=plain>Plain</button>
                  </form>
                </dialog>
                <script>
                  const d = document.getElementById("d");
                  const events = [];
                  d.addEventListener("close", () => {
                    events.push("close:" + d.returnValue);
                    document.title = events.join("|");
                  });
                  d.showModal();
                  document.getElementById("confirm").click();
                  events.push("after1:" + d.open + ":" + d.matches(":modal") + ":" + d.returnValue);
                  d.showModal();
                  document.getElementById("plain").click();
                  events.push("after2:" + d.open + ":" + d.returnValue);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainDueTasks(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.location.pending == nil)
        #expect(page.title == "after1:false:false:approved|after2:false:|close:|close:")
    }

    @Test func modalDialogBlocksPointerHitTestingHoverAndActivationOnBackground() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  #bgBtn { position: fixed; left: 10px; top: 10px; width: 80px; height: 30px; }
                  #bgLink { position: fixed; left: 10px; top: 50px; width: 80px; height: 20px; display: block; }
                  #modal { position: fixed; left: 150px; top: 10px; width: 120px; height: 80px; margin: 0; padding: 0; border: 0; }
                  #modal::backdrop { pointer-events: none; }
                  #insideBtn { width: 100px; height: 30px; }
                </style>
                <button id=bgBtn>Outside</button>
                <a id=bgLink href="/outside">Link</a>
                <dialog id=modal><button id=insideBtn>Inside</button></dialog>
                <script>
                  const log = [];
                  for (const id of ["bgBtn", "bgLink", "insideBtn"]) {
                    const el = document.getElementById(id);
                    for (const type of ["pointerover", "mouseover", "pointermove", "pointerdown", "mousedown", "pointerup", "mouseup", "click"]) {
                      el.addEventListener(type, () => {
                        log.push(id + ":" + type);
                        document.title = log.join(",");
                      });
                    }
                  }
                  document.getElementById("modal").showModal();
                  document.title = "ready";
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 140)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)

        let bgBtn = try #require(page.document.descendants.first { $0["id"] == "bgBtn" })
        let bgLink = try #require(page.document.descendants.first { $0["id"] == "bgLink" })
        let insideBtn = try #require(page.document.descendants.first { $0["id"] == "insideBtn" })

        let layout = page.layout(viewport: viewport)
        #expect(!layout.hitRegions.contains { $0.nodeID == ObjectIdentifier(bgBtn) })
        #expect(!layout.hitRegions.contains { $0.nodeID == ObjectIdentifier(bgLink) })
        #expect(layout.links.isEmpty)
        let insideHit = try #require(layout.hitRegions.last { $0.nodeID == ObjectIdentifier(insideBtn) })

        let bgBtnFrame = try #require(layout.frames[ObjectIdentifier(bgBtn)])
        let bgPoint = CGPoint(x: bgBtnFrame.midX, y: bgBtnFrame.midY)
        #expect(layout.hitRegions.last { $0.contains(bgPoint) } == nil)
        // The blocked root element is no fallback target either.
        #expect(page.inputRegions(in: layout).last { $0.contains(bgPoint) }?.nodeID == nil)

        func sendPointer(
            _ phase: DocumentInput.PointerPhase,
            at point: CGPoint,
            buttons: Int
        ) async throws {
            let hit = layout.hitRegions.last { $0.contains(point) }
            var mouse = MouseEventDetails()
            mouse.clientX = point.x
            mouse.clientY = point.y
            mouse.buttons = buttons
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: hit?.nodeID, focus: hit?.focusID, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: input)
        }

        // Hover and press over the background button should not hit or activate it.
        try await sendPointer(.move, at: bgPoint, buttons: 0)
        try await sendPointer(.down, at: bgPoint, buttons: 1)
        #expect(!bgBtn.userActionState.contains(.hover))
        #expect(!bgBtn.userActionState.contains(.active))
        try await sendPointer(.up, at: bgPoint, buttons: 0)
        #expect(page.title == "ready")

        // Clicking inside the modal dialog still delivers hover, active, pointer, mouse, and click events.
        let insidePoint = CGPoint(x: insideHit.rect.midX, y: insideHit.rect.midY)
        try await sendPointer(.move, at: insidePoint, buttons: 0)
        #expect(insideBtn.userActionState.contains(.hover))
        try await sendPointer(.down, at: insidePoint, buttons: 1)
        #expect(insideBtn.userActionState.contains(.active))
        try await sendPointer(.up, at: insidePoint, buttons: 0)
        #expect(!insideBtn.userActionState.contains(.active))
        #expect(page.title.contains("insideBtn:pointerdown"))
        #expect(page.title.contains("insideBtn:click"))
        #expect(!page.title.contains("bgBtn:"))
        #expect(!page.title.contains("bgLink:"))
    }

    @Test func backdropInputTargetsTheTopmostDialog() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; height: 600px }
                  #behind { position: fixed; inset: 0 }
                  dialog { inset: 20px auto auto 20px; margin: 0; border: 0; padding: 0; width: 60px; height: 40px }
                  dialog::backdrop { cursor: crosshair }
                  p { margin: 0; height: 200px }
                </style>
                <div id=behind></div>
                <dialog id=first></dialog>
                <dialog id=second><p id=content></p></dialog>
                <script>
                  const log = [];
                  addEventListener("click", event => {
                    const { target, clientX, clientY } = event;
                    log.push(target.id + "/" + document.elementFromPoint(clientX, clientY).id);
                    document.title = log.join();
                    if (target.localName === "dialog") target.close();
                  }, true);
                  first.showModal();
                  second.showModal();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 200, height: 150)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)
        let behind = try #require(page.document.descendants.first { $0["id"] == "behind" })
        let first = try #require(page.document.descendants.first { $0["id"] == "first" })
        let second = try #require(page.document.descendants.first { $0["id"] == "second" })
        let inside = CGPoint(x: 30, y: 30)
        let outside = CGPoint(x: 150, y: 100)

        func send(_ phase: AutomationPointerPhase, at point: CGPoint) async throws {
            _ = try await page.automationDispatchPointer(
                phase: phase,
                x: point.x,
                y: point.y,
                button: phase == .move ? "none" : "left",
                buttons: phase == .down ? 1 : 0,
                viewport: viewport,
                session: session
            )
        }
        func click(at point: CGPoint) async throws {
            try await send(.down, at: point)
            try await send(.up, at: point)
        }
        func wheel(at point: CGPoint) async throws -> Double {
            try await page.automationDispatchWheel(
                x: point.x,
                y: point.y,
                deltaX: 0,
                deltaY: 30,
                viewport: viewport,
                session: session
            ).newScrollY
        }

        try await send(.move, at: outside)
        #expect(second.userActionState.contains(.hover))
        #expect(!first.userActionState.contains(.hover) && !behind.userActionState.contains(.hover))
        // The cursor comes from the pseudo-element, not from the dialog.
        let regions = page.inputRegions(in: page.layout(viewport: viewport))
        #expect(regions.last { $0.contains(outside) }?.cursor == "crosshair")
        #expect(regions.last { $0.contains(inside) }?.cursor == "auto")
        // The backdrop is outside the dialog's scroll container, so the wheel moves the page.
        #expect(try await wheel(at: outside) == 30)
        #expect(try await wheel(at: inside) == 0)

        try await click(at: inside)
        #expect(second.isModalDialog)
        try await click(at: outside)
        #expect(!second.isModalDialog && first.isModalDialog)
        try await click(at: outside)
        #expect(!first.isModalDialog)
        try await click(at: outside)
        #expect(page.title == "content/content,second/second,first/first,behind/behind")
    }

    /// HTML §4.11.4 "light dismiss open dialogs".
    @Test(arguments: [true, false])
    func closedByDecidesWhetherOutsideClicksAndEscapeClose(modal: Bool) async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  dialog { inset: 20px auto auto 20px; position: fixed; margin: 0; border: 0; padding: 0 }
                  dialog { width: 60px; height: 40px }
                </style>
                <dialog id=d></dialog>
                <script>
                  let cancel = false;
                  d.oncancel = event => { document.title += "c"; if (cancel) event.preventDefault() };
                  const show = value => { d.close(); d.closedBy = value; \(modal ? "d.showModal()" : "d.show()") };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 200, height: 150)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)
        let dialog = try #require(page.document.descendants.first { $0["id"] == "d" })
        let inside = CGPoint(x: 30, y: 30)
        let outside = CGPoint(x: 150, y: 100)

        func run(_ source: String) async throws {
            _ = try await page.evaluateConsole(source, in: page.console, session: session)
        }
        /// Whether the dialog is open after a press and a release.
        func staysOpen(from start: CGPoint, to end: CGPoint) async throws -> Bool {
            for (phase, point) in [(AutomationPointerPhase.down, start), (.up, end)] {
                _ = try await page.automationDispatchPointer(
                    phase: phase,
                    x: point.x,
                    y: point.y,
                    button: "left",
                    buttons: phase == .down ? 1 : 0,
                    viewport: viewport,
                    session: session
                )
            }
            return dialog["open"] != nil
        }

        for value in ["none", "closerequest"] {
            try await run("show('\(value)')")
            #expect(try await staysOpen(from: outside, to: outside))
            _ = try await sendKey("Escape", code: "Escape", on: page, session: session)
            #expect((dialog["open"] != nil) == (value == "none"))
        }

        try await run("show('any'); cancel = true; document.title = ''")
        #expect(try await staysOpen(from: inside, to: inside))
        #expect(try await staysOpen(from: inside, to: outside))
        #expect(try await staysOpen(from: outside, to: inside))
        #expect(page.title.isEmpty)
        #expect(try await staysOpen(from: outside, to: outside))
        #expect(page.title == "c")
        try await run("cancel = false")
        #expect(try await !staysOpen(from: outside, to: outside))
        try await run("show('any')")
        _ = try await sendKey("Escape", code: "Escape", on: page, session: session)
        #expect(dialog["open"] == nil)
    }

    @Test func outsideClicksCloseTheDialogThatOpenedLast() async throws {
        let page = Page(
            html: """
                <dialog id=a closedby=any open></dialog><dialog id=b closedby=any></dialog>
                <dialog id=c closedby=any></dialog><dialog id=d></dialog><div id=e></div>
                <script>c.show(); b.show(); e.innerHTML = '<dialog id=f closedby=any open></dialog>'; e.append(a)</script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 200, height: 150))
        )
        func open() -> String {
            page.document.descendants.filter { $0.isHTMLDialog && $0["open"] != nil }.compactMap { $0["id"] }
                .joined()
        }
        var states = [open()]
        for _ in 0..<4 {
            for phase in [DocumentInput.PointerPhase.down, .up] {
                let input = DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: nil, focus: nil, mouse: MouseEventDetails())
                )
                _ = try await page.runDueTask(session: session, input: input)
            }
            states.append(open())
        }
        // The one that a script inserts last closes first.
        #expect(states == ["bcfa", "bcf", "bc", "c", ""])
    }

    @Test func modalDialogExcludesBackgroundTextFromFindAndSelection() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; font: 16px monospace; }
                  #bg { position: fixed; left: 10px; top: 10px; }
                  #modal { position: fixed; left: 10px; top: 80px; width: 220px; height: 80px; margin: 0; padding: 0; border: 0; }
                  #inModal { margin: 0; }
                </style>
                <div id=bg>Outside alpha target</div>
                <div id=wrap>
                  Wrapper alpha text
                  <dialog id=modal>
                    <p id=inModal>Dialog alpha target</p>
                    <p inert>Inert alpha inside</p>
                  </dialog>
                </div>
                <script>
                  document.getElementById("modal").showModal();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 220)
        try await page.prepare(session: BrowserSession(), viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)

        let layout = page.makeLayout(viewport: viewport)
        let painted = layout.paint(scroll: 0)

        let alphaMatches = PageSearch(query: "alpha").results(in: layout)
        #expect(alphaMatches.matches.count == 1)
        #expect(PageSearch(query: "Outside").results(in: layout).matches.isEmpty)
        #expect(PageSearch(query: "Wrapper").results(in: layout).matches.isEmpty)
        #expect(PageSearch(query: "Inert").results(in: layout).matches.isEmpty)
        #expect(PageSearch(query: "Dialog").results(in: layout).matches.count == 1)

        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == "Dialog alpha target")

        let bgNode = try #require(page.document.descendants.first { $0["id"] == "bg" })
        let bgFrame = try #require(painted.frames[ObjectIdentifier(bgNode)])
        #expect(layout.textPosition(at: CGPoint(x: bgFrame.minX + 10, y: bgFrame.midY), scroll: 0) == nil)

        let inModalNode = try #require(page.document.descendants.first { $0["id"] == "inModal" })
        let inModalFrame = try #require(painted.frames[ObjectIdentifier(inModalNode)])
        #expect(
            layout.textPosition(at: CGPoint(x: inModalFrame.minX + 10, y: inModalFrame.midY), scroll: 0)
                != nil
        )
    }

    @Test func showModalThrowsInvalidStateErrorInInactiveDocuments() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const createdDoc = document.implementation.createHTMLDocument("inactive");
                  const createdDialog = createdDoc.createElement("dialog");
                  createdDoc.body.appendChild(createdDialog);
                  try {
                    createdDialog.showModal();
                    log.push("created:no-error");
                  } catch (e) {
                    log.push("created:" + (e instanceof DOMException && e.name === "InvalidStateError") + ":" + createdDialog.open);
                  }

                  const parsedDoc = new DOMParser().parseFromString("<dialog id=p></dialog>", "text/html");
                  const parsedDialog = parsedDoc.getElementById("p");
                  try {
                    parsedDialog.showModal();
                    log.push("parsed:no-error");
                  } catch (e) {
                    log.push("parsed:" + (e instanceof DOMException && e.name === "InvalidStateError") + ":" + parsedDialog.open);
                  }

                  document.title = log.join("|");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "created:true:false|parsed:true:false")
    }

    @Test func showModalFocusTransitionPreservesRelatedTargetAndBlurRedirection() async throws {
        let page = Page(
            html: """
                <input id=outside>
                <dialog id=d1>
                  <button id=first1>First1</button>
                </dialog>
                <dialog id=d2>
                  <button id=first2>First2</button>
                  <button id=second2>Second2</button>
                </dialog>
                <script>
                  const outside = document.getElementById("outside");
                  const d1 = document.getElementById("d1");
                  const first1 = document.getElementById("first1");
                  const d2 = document.getElementById("d2");
                  const first2 = document.getElementById("first2");
                  const second2 = document.getElementById("second2");
                  const log = [];

                  let redirect = false;
                  outside.addEventListener("blur", e => {
                    log.push("blur:" + (e.relatedTarget ? e.relatedTarget.id : "null"));
                    if (redirect) second2.focus();
                  });
                  outside.addEventListener("focusout", e => {
                    log.push("focusout:" + (e.relatedTarget ? e.relatedTarget.id : "null"));
                  });
                  first1.addEventListener("focus", e => {
                    log.push("focus1:" + (e.relatedTarget ? e.relatedTarget.id : "null"));
                  });
                  first2.addEventListener("focus", () => {
                    log.push("focus2-clobbered");
                  });
                  second2.addEventListener("focus", e => {
                    log.push("focusSecond2:" + (e.relatedTarget ? e.relatedTarget.id : "null"));
                  });

                  outside.focus();
                  d1.showModal();
                  log.push("active1:" + document.activeElement.id);
                  d1.close();

                  redirect = true;
                  outside.focus();
                  d2.showModal();
                  log.push("active2:" + document.activeElement.id);

                  document.title = log.join("|");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "blur:first1",
                    "focusout:first1",
                    "focus1:outside",
                    "active1:first1",
                    "blur:first2",
                    "focusSecond2:null",
                    "active2:second2",
                ].joined(separator: "|")
        )
    }

    @Test func modalExitKeepsPaintingWithoutBlockingTheDocument() async throws {
        let page = Page(
            html: """
                <style>
                  #cover { position: fixed; inset: 0; background: red; z-index: 100 }
                  dialog { margin: 0; inset: 0; width: 80px; height: 50px; padding: 0; border: 0;
                    background: lime; transition: overlay 5s allow-discrete, display 5s allow-discrete }
                </style>
                <div id="cover"></div><dialog><span>Content</span></dialog>
                <script>
                  const panel = document.querySelector("dialog");
                  const state = () => {
                    const style = getComputedStyle(panel);
                    return [panel.open, panel.matches(':modal'), style.overlay, style.display, style.position,
                      panel.getAnimations().map(a => a.transitionProperty).sort().join('+')].join();
                  };
                  panel.showModal();
                  document.title = state();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 240, height: 160)
        let clock = Mutex(ContinuousClock.now)
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: viewport),
            now: { clock.withLock { $0 } }
        )
        func run(_ source: String) async throws {
            _ = try await page.evaluateConsole(source, in: page.console, session: session)
        }
        func paintsOverCover() -> Bool {
            let layout = page.layout(viewport: viewport)
            var covered = false
            for command in layout.displayList.commands {
                if case .fill(let rect, let color, _) = command {
                    if color.x == 1 && color.y == 0 && color.z == 0 { covered = true }
                    if color.x == 0 && color.y == 1 && color.z == 0 {
                        return covered && rect.size == CGSize(width: 80, height: 50)
                    }
                }
            }
            return false
        }
        #expect(page.title == "true,true,auto,block,fixed,")
        #expect(paintsOverCover())
        try await run(
            """
            panel.close();
            document.title = state();
            for (const a of panel.getAnimations()) { a.pause(); a.currentTime = 3750; }
            """
        )
        let exiting = "false,false,auto,block,fixed,display+overlay"
        #expect(page.title == exiting)
        #expect(paintsOverCover())
        try await run(
            """
            document.title = state() + '|' + document.elementFromPoint(10, 10).id;
            """
        )
        #expect(page.title == exiting + "|cover")
        try await run("for (const a of panel.getAnimations()) a.finish(); document.title = state()")
        #expect(page.title == "false,false,none,none,absolute,")
        #expect(!paintsOverCover())

        // Focusing the dialog establishes its open style without any script read.
        try await run("panel.showModal(); panel.close()")
        #expect(paintsOverCover())
        try await run("panel.showModal(); document.title = state()")
        #expect(page.title == "true,true,auto,block,fixed,")
        #expect(paintsOverCover())
        try await run("panel.close()")
        #expect(paintsOverCover())
        clock.withLock { $0 += .seconds(4) }
        #expect(paintsOverCover())
        clock.withLock { $0 += .seconds(1) }
        #expect(!paintsOverCover())
        try await run("document.title = state()")
        #expect(page.title == "false,false,none,none,absolute,")

        try await run(
            "panel.showModal(); state(); panel.style.transition = 'none'; panel.close(); document.title = state()"
        )
        #expect(page.title == "false,false,none,none,absolute,")
        #expect(!paintsOverCover())
        #expect(page.diagnostics.isEmpty)
    }

    @Test func modalDialogAndBackdropPaintInTopLayerAboveDocumentStackingContexts() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; background: rgb(255, 255, 255); }
                  #blocker {
                    position: fixed; inset: 0; z-index: 9999;
                    background: rgb(220, 20, 20);
                  }
                  #trap {
                    position: relative; z-index: 0;
                    width: 40px; height: 40px; overflow: hidden;
                    transform: translateX(80px); opacity: 0.25;
                  }
                  #d1 {
                    width: 120px; height: 80px; margin: auto; padding: 0; border: 0;
                    background: rgb(20, 180, 40);
                  }
                  #d1::backdrop { background: rgb(20, 40, 180); }
                  #d2 {
                    width: 60px; height: 40px; margin: auto; padding: 0; border: 0;
                    background: rgb(230, 200, 20);
                  }
                  #d2::backdrop { background: transparent; }
                </style>
                <div id="trap">
                  <dialog id="d2"></dialog>
                  <dialog id="d1"></dialog>
                </div>
                <div id="blocker"></div>
                <script>
                  document.getElementById("d1").showModal();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 240, height: 160)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)

        func fillEntry(
            in commands: [DrawCommand],
            matching predicate: (Color) -> Bool
        ) -> (index: Int, rect: CGRect, color: Color)? {
            for (index, command) in commands.enumerated() {
                if case .fill(let rect, let color, _) = command, predicate(color) {
                    return (index, rect, color)
                }
            }
            return nil
        }

        let firstLayout = page.layout(viewport: viewport)
        let firstCommands = firstLayout.displayList.commands
        let blocker = try #require(
            fillEntry(in: firstCommands) { $0.x > 0.8 && $0.y < 0.2 && $0.z < 0.2 }
        )
        let backdrop = try #require(
            fillEntry(in: firstCommands) { $0.x < 0.2 && $0.y < 0.3 && $0.z > 0.6 }
        )
        let d1Fill = try #require(
            fillEntry(in: firstCommands) { $0.x < 0.2 && $0.y > 0.6 && $0.z < 0.3 }
        )
        // Top-layer ::backdrop and modal dialog paint at top level after the z-index:9999 blocker,
        // unclipped and unshifted by #trap's overflow/transform/opacity.
        #expect(blocker.index < backdrop.index)
        #expect(backdrop.index < d1Fill.index)
        #expect(backdrop.rect == CGRect(origin: .zero, size: viewport))
        #expect(d1Fill.rect == CGRect(x: 60, y: 40, width: 120, height: 80))

        // Opening d2 (which precedes d1 in DOM order) promotes d2 above d1 in activation order.
        _ = try await page.evaluateConsole(
            #"document.getElementById("d2").showModal()"#,
            in: page.console,
            session: session
        )
        let secondLayout = page.layout(viewport: viewport)
        let secondCommands = secondLayout.displayList.commands
        let d1Second = try #require(
            fillEntry(in: secondCommands) { $0.x < 0.2 && $0.y > 0.6 && $0.z < 0.3 }
        )
        let d2Second = try #require(
            fillEntry(in: secondCommands) { $0.x > 0.8 && $0.y > 0.7 && $0.z < 0.2 }
        )
        #expect(d1Second.index < d2Second.index)
        #expect(d2Second.rect == CGRect(x: 90, y: 60, width: 60, height: 40))
    }
}
