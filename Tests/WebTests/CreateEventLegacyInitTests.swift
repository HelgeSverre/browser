import Foundation
import Networking
import Testing

@testable import Web

@Suite("Document.createEvent legacy interface table and legacy UI initializers")
struct CreateEventLegacyInitTests {
    private let url = URL(string: "https://example.test/")!

    private func runScript(_ script: String) async throws -> String {
        let page = Page(html: "<div id='a'></div><div id='b'></div><script>\(script)</script>", url: url)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func createEventSupportsFullASCIICaseInsensitiveTableWithSpecDefaults() async throws {
        let result = try await runScript(
            #"""
            const cases = [
              ["Event", Event],
              ["EVENTS", Event],
              ["htmlevents", Event],
              ["SvGeVeNtS", Event],
              ["BeforeUnloadEvent", BeforeUnloadEvent],
              ["CustomEvent", CustomEvent],
              ["UIEvent", UIEvent],
              ["UIEvents", UIEvent],
              ["MouseEvent", MouseEvent],
              ["MOUSEEVENTS", MouseEvent],
              ["KeyboardEvent", KeyboardEvent],
              ["MessageEvent", MessageEvent],
              ["CompositionEvent", CompositionEvent],
              ["TextEvent", CompositionEvent],
              ["FocusEvent", FocusEvent],
              ["HashChangeEvent", HashChangeEvent],
              ["StorageEvent", StorageEvent],
              ["DragEvent", DragEvent],
            ];

            const checks = [];
            for (const [name, Ctor] of cases) {
              const ev = document.createEvent(name);
              let uninitErr = "";
              try { document.dispatchEvent(ev); } catch (e) { uninitErr = e.name; }
              checks.push(
                ev instanceof Ctor &&
                ev.type === "" &&
                ev.bubbles === false &&
                ev.cancelable === false &&
                ev.isTrusted === false &&
                ev.target === null &&
                uninitErr === "InvalidStateError"
              );
            }

            // Verify interface-specific default slots
            const mouse = document.createEvent("MouseEvents");
            const drag = document.createEvent("DragEvent");
            const kb = document.createEvent("KeyboardEvent");
            const comp = document.createEvent("TextEvent");
            const focus = document.createEvent("FocusEvent");
            const hash = document.createEvent("HashChangeEvent");
            const msg = document.createEvent("MessageEvent");
            const storage = document.createEvent("StorageEvent");

            checks.push(
              mouse.view === null && mouse.detail === 0 && mouse.clientX === 0 && mouse.button === 0 && mouse.relatedTarget === null,
              drag.view === null && drag.dataTransfer === null && drag.relatedTarget === null,
              kb.view === null && kb.key === "" && kb.code === "" && kb.location === 0 && kb.ctrlKey === false && kb.keyCode === 0,
              comp.view === null && comp.data === "",
              focus.view === null && focus.relatedTarget === null,
              hash.oldURL === "" && hash.newURL === "",
              msg.data === null && msg.origin === "" && msg.lastEventId === "" && msg.source === null && Array.isArray(msg.ports) && msg.ports.length === 0,
              storage.key === null && storage.oldValue === null && storage.newValue === null && storage.url === "" && storage.storageArea === null
            );

            // ASCII-only case folding: Kelvin sign U+212A and long-s U+017F must throw NotSupportedError
            const rejected = ["UnknownEvent", "PointerEvent", "WheelEvent", "\u212AeyboardEvent", "Event\u017F"];
            for (const bad of rejected) {
              let errName = "";
              try { document.createEvent(bad); } catch (e) { errName = e.name; }
              checks.push(errName === "NotSupportedError");
            }

            // MessageEvent & StorageEvent created via createEvent can be initialized and dispatched
            msg.initMessageEvent("ping", false, false, "hi", "https://example.test", "42", window, []);
            storage.initStorageEvent("storage", false, false, "k", "old", "new", "https://example.test", null);
            let sawMsg = false;
            let sawStorage = false;
            window.addEventListener("ping", e => { sawMsg = e.data === "hi" && e.lastEventId === "42"; });
            window.addEventListener("storage", e => { sawStorage = e.key === "k" && e.oldValue === "old" && e.newValue === "new"; });
            window.dispatchEvent(msg);
            window.dispatchEvent(storage);
            checks.push(sawMsg, sawStorage);

            document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            """#
        )
        #expect(result == "passed")
    }

    @Test func initMouseEventCoercesArgumentsResetsTargetAndIsNoOpWhileDispatching() async throws {
        let result = try await runScript(
            #"""
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const ev = document.createEvent("MouseEvent");

            ev.initMouseEvent(
              "click",
              true,
              true,
              window,
              2.8,
              100.9,
              200.4,
              10.7,
              20.2,
              true,
              false,
              true,
              true,
              1,
              b
            );

            let duringDispatch = false;
            a.addEventListener("click", e => {
              // No-op while dispatching
              e.initMouseEvent("mutated", false, false, null, 99, 1, 2, 3, 4, false, true, false, false, 2, null);
              duringDispatch =
                e.type === "click" &&
                e.bubbles === true &&
                e.cancelable === true &&
                e.view === window &&
                e.detail === 2 &&
                e.screenX === 100 &&
                e.screenY === 200 &&
                e.clientX === 10 &&
                e.clientY === 20 &&
                e.ctrlKey === true &&
                e.altKey === false &&
                e.shiftKey === true &&
                e.metaKey === true &&
                e.getModifierState("Control") === true &&
                e.getModifierState("Shift") === true &&
                e.getModifierState("Meta") === true &&
                e.getModifierState("Alt") === false &&
                e.button === 1 &&
                e.relatedTarget === b &&
                e.target === a;
            });
            a.dispatchEvent(ev);
            const targetAfterDispatch = ev.target === a;

            // Re-initializing after dispatch resets target & clears relatedTarget when null
            ev.initMouseEvent("mousedown");
            const resetOk =
              ev.type === "mousedown" &&
              ev.bubbles === false &&
              ev.cancelable === false &&
              ev.view === null &&
              ev.detail === 0 &&
              ev.screenX === 0 &&
              ev.clientX === 0 &&
              ev.ctrlKey === false &&
              ev.button === 0 &&
              ev.relatedTarget === null &&
              ev.target === null;

            // DragEvent inherits initMouseEvent
            const drag = document.createEvent("DragEvent");
            drag.initMouseEvent("dragstart", true, true, window, 1, 5, 6, 7, 8, false, true, false, false, 0, a);
            const dragOk = drag.type === "dragstart" && drag.clientX === 7 && drag.altKey === true && drag.relatedTarget === a;

            // Validation errors
            function throwsType(fn) {
              try { fn(); return false; } catch (e) { return e instanceof TypeError; }
            }
            const errorsOk =
              MouseEvent.prototype.initMouseEvent.length === 1 &&
              throwsType(() => ev.initMouseEvent()) &&
              throwsType(() => ev.initMouseEvent("x", false, false, {})) &&
              throwsType(() => ev.initMouseEvent("x", false, false, null, 0, 0, 0, 0, 0, false, false, false, false, 0, {})) &&
              throwsType(() => MouseEvent.prototype.initMouseEvent.call(new Event("x"), "x")) &&
              throwsType(() => MouseEvent.prototype.initMouseEvent.call({}, "x"));

            const checks = [duringDispatch, targetAfterDispatch, resetOk, dragOk, errorsOk];
            document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            """#
        )
        #expect(result == "passed")
    }

    @Test func initKeyboardEventAndInitCompositionEventBehavePerSpec() async throws {
        let result = try await runScript(
            #"""
            const a = document.getElementById("a");
            const kb = document.createEvent("KeyboardEvent");
            kb.initKeyboardEvent("keydown", true, true, window, "Enter", 2, true, true, false, true);

            let kbDispatched = false;
            a.addEventListener("keydown", e => {
              // No-op while dispatching
              e.initKeyboardEvent("keyup", false, false, null, "Escape", 0, false, false, true, false);
              kbDispatched =
                e.type === "keydown" &&
                e.bubbles === true &&
                e.cancelable === true &&
                e.view === window &&
                e.key === "Enter" &&
                e.location === 2 &&
                e.ctrlKey === true &&
                e.altKey === true &&
                e.shiftKey === false &&
                e.metaKey === true &&
                e.getModifierState("Control") === true &&
                e.getModifierState("Alt") === true &&
                e.getModifierState("Meta") === true &&
                e.getModifierState("Shift") === false &&
                e.target === a;
            });
            a.dispatchEvent(kb);
            const kbTargetWasA = kb.target === a;
            kb.initKeyboardEvent("keyup");
            const kbReset =
              kb.type === "keyup" &&
              kb.bubbles === false &&
              kb.cancelable === false &&
              kb.view === null &&
              kb.key === "" &&
              kb.location === 0 &&
              kb.ctrlKey === false &&
              kb.target === null;

            const comp = document.createEvent("CompositionEvent");
            comp.initCompositionEvent("compositionupdate", true, false, window, "hello");
            let compDispatched = false;
            a.addEventListener("compositionupdate", e => {
              e.initCompositionEvent("compositionend", false, true, null, "ignored");
              compDispatched =
                e.type === "compositionupdate" &&
                e.bubbles === true &&
                e.cancelable === false &&
                e.view === window &&
                e.data === "hello" &&
                e.target === a;
            });
            a.dispatchEvent(comp);
            const compTargetWasA = comp.target === a;
            comp.initCompositionEvent("compositionend");
            const compReset =
              comp.type === "compositionend" &&
              comp.bubbles === false &&
              comp.view === null &&
              comp.data === "" &&
              comp.target === null;

            function throwsType(fn) {
              try { fn(); return false; } catch (e) { return e instanceof TypeError; }
            }
            const validationOk =
              KeyboardEvent.prototype.initKeyboardEvent.length === 1 &&
              CompositionEvent.prototype.initCompositionEvent.length === 1 &&
              throwsType(() => kb.initKeyboardEvent()) &&
              throwsType(() => kb.initKeyboardEvent("keydown", false, false, {})) &&
              throwsType(() => KeyboardEvent.prototype.initKeyboardEvent.call(new MouseEvent("click"), "keydown")) &&
              throwsType(() => comp.initCompositionEvent()) &&
              throwsType(() => comp.initCompositionEvent("compositionstart", false, false, {})) &&
              throwsType(() => CompositionEvent.prototype.initCompositionEvent.call(new Event("x"), "compositionstart"));

            const checks = [
              kbDispatched,
              kbTargetWasA,
              kbReset,
              compDispatched,
              compTargetWasA,
              compReset,
              validationOk,
            ];
            document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            """#
        )
        #expect(result == "passed")
    }
}
