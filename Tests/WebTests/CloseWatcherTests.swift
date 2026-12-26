import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite("CloseWatcher API")
struct CloseWatcherTests {
    private func makePage(_ script: String) -> Page {
        Page(
            html: """
                <!DOCTYPE html>
                <button id="btn">Activate</button>
                <script>
                const log = [];
                \(script)
                </script>
                """,
            url: URL(string: "https://closewatcher.example.test/")!
        )
    }

    private func clickButton(_ page: Page, session: BrowserSession) async throws {
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    phase,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
    }

    private func pressEscape(_ page: Page, session: BrowserSession) async throws {
        let details = KeyboardEventDetails(key: "Escape", code: "Escape")
        let down = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(details, down: true)
        )
        _ = try await page.runDueTask(session: session, input: down)
        let up = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(details, down: false)
        )
        _ = try await page.runDueTask(session: session, input: up)
    }

    @Test func interfaceShapeBrandChecksAndProgrammaticLifecycle() async throws {
        let page = makePage(
            """
            function errName(fn) {
              try { fn(); return 'none'; } catch (e) { return e.name; }
            }

            const w = new CloseWatcher();
            const oncancelDesc = Object.getOwnPropertyDescriptor(CloseWatcher.prototype, 'oncancel');
            const oncloseDesc = Object.getOwnPropertyDescriptor(CloseWatcher.prototype, 'onclose');

            const errors = [
              errName(() => CloseWatcher()),
              errName(() => new CloseWatcher('bad')),
              errName(() => new CloseWatcher({ signal: {} })),
              errName(() => CloseWatcher.prototype.requestClose.call({})),
              errName(() => CloseWatcher.prototype.close.call({})),
              errName(() => CloseWatcher.prototype.destroy.call({})),
              errName(() => oncancelDesc.get.call({})),
              errName(() => oncloseDesc.set.call({}, null)),
            ];

            // requestClose() fires cancelable cancel, preventDefault() keeps watcher active.
            let allowClose = false;
            w.oncancel = e => {
              log.push('cancel:' + e.cancelable + ':' + e.bubbles);
              // Re-entrant requestClose inside oncancel is a no-op.
              w.requestClose();
              if (!allowClose) e.preventDefault();
            };
            w.onclose = e => {
              log.push('close:' + e.cancelable + ':' + e.bubbles);
              // Re-entrant close inside onclose is a no-op.
              w.close();
            };

            w.requestClose();
            allowClose = true;
            w.requestClose();
            // Already closed: further calls are no-ops.
            w.requestClose();
            w.close();
            w.destroy();

            // Direct close() skips cancel and fires close once.
            const w2 = new CloseWatcher();
            w2.oncancel = () => log.push('w2-cancel');
            w2.onclose = () => log.push('w2-close');
            w2.close();
            w2.close();

            // destroy() fires neither cancel nor close.
            const w3 = new CloseWatcher();
            w3.oncancel = () => log.push('w3-cancel');
            w3.onclose = () => log.push('w3-close');
            w3.destroy();
            w3.requestClose();
            w3.close();

            const shape = [
              typeof CloseWatcher === 'function',
              CloseWatcher.length === 0,
              w instanceof CloseWatcher && w instanceof EventTarget,
              CloseWatcher.prototype.requestClose.length === 0,
              CloseWatcher.prototype.close.length === 0,
              CloseWatcher.prototype.destroy.length === 0,
            ];

            document.title = [shape.every(Boolean), log.join(','), ...errors].join('|');
            """
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "true",
                    "cancel:true:false,cancel:true:false,close:false:false,w2-close",
                    "TypeError", "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    @Test func abortSignalDeactivatesNewAndExistingWatchers() async throws {
        let page = makePage(
            """
            const preAborted = new AbortController();
            preAborted.abort();
            const wPre = new CloseWatcher({ signal: preAborted.signal });
            wPre.oncancel = () => log.push('pre-cancel');
            wPre.onclose = () => log.push('pre-close');
            wPre.requestClose();
            wPre.close();

            const liveController = new AbortController();
            const wLive = new CloseWatcher({ signal: liveController.signal });
            wLive.oncancel = () => log.push('live-cancel');
            wLive.onclose = () => log.push('live-close');
            liveController.abort();
            wLive.requestClose();
            wLive.close();

            const surviving = new CloseWatcher();
            surviving.onclose = () => log.push('surviving-close');
            surviving.close();

            document.title = log.join(',');
            """
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "surviving-close")
    }

    @Test func escapeGroupsWatchersLIFOAndGatesCancelabilityOnTransientActivation() async throws {
        let page = makePage(
            """
            // Two watchers without user activation share one group and close together in LIFO order.
            const w1 = new CloseWatcher();
            const w2 = new CloseWatcher();
            w1.oncancel = e => { log.push('w1-cancel:' + e.cancelable); e.preventDefault(); };
            w1.onclose = () => log.push('w1-close');
            w2.oncancel = e => { log.push('w2-cancel:' + e.cancelable); e.preventDefault(); };
            w2.onclose = () => log.push('w2-close');
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)

        // Single Escape closes both w2 then w1 with cancelable: false.
        try await pressEscape(page, session: session)
        let scripts = try #require(page.scripts)
        #expect(
            try scripts.context.evaluate("log.join(',')").description
                == "w2-cancel:false,w2-close,w1-cancel:false,w1-close"
        )

        // Now create a watcher, activate via click, create a second watcher in a new group,
        // and activate again so Escape cancelability is enabled for the top group.
        _ = try scripts.context.evaluate(
            """
            log.length = 0;
            window.g1 = new CloseWatcher();
            g1.oncancel = e => log.push('g1-cancel:' + e.cancelable);
            g1.onclose = () => log.push('g1-close');
            """
        )
        try await clickButton(page, session: session)
        _ = try scripts.context.evaluate(
            """
            window.g2 = new CloseWatcher();
            g2.oncancel = e => {
              log.push('g2-cancel:' + e.cancelable);
              if (e.cancelable) e.preventDefault();
            };
            g2.onclose = () => log.push('g2-close');
            """
        )
        // Fresh activation grants allowance so g2 can cancel once.
        try await clickButton(page, session: session)

        // Escape #1: g2 cancels with cancelable: true, consuming transient activation.
        try await pressEscape(page, session: session)
        #expect(try scripts.context.evaluate("log.join(',')").description == "g2-cancel:true")

        // Escape #2 (no new click): g2 cannot cancel again (cancelable: false) and closes; g1 remains open.
        try await pressEscape(page, session: session)
        #expect(
            try scripts.context.evaluate("log.join(',')").description
                == "g2-cancel:true,g2-cancel:false,g2-close"
        )

        // Escape #3: closes g1.
        try await pressEscape(page, session: session)
        #expect(
            try scripts.context.evaluate("log.join(',')").description
                == "g2-cancel:true,g2-cancel:false,g2-close,g1-cancel:false,g1-close"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func keydownPreventDefaultSuppressesCloseRequestAndGCCollectsClosedWatcher() async throws {
        let page = makePage(
            """
            let blockEscape = true;
            window.addEventListener('keydown', e => {
              if (e.key === 'Escape' && blockEscape) e.preventDefault();
            });
            function makeDroppedWatcher() {
              const watcher = new CloseWatcher();
              watcher.onclose = () => log.push('dropped-closed');
              return watcher;
            }
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)

        weak var weakWatcher: ScriptCloseWatcher?
        do {
            let value = try scripts.context.evaluate("makeDroppedWatcher()")
            if case .object(let obj) = value {
                weakWatcher = obj.hostState as? ScriptCloseWatcher
            }
        }
        #expect(weakWatcher != nil)

        // Active watcher stays alive across GC even without a JS variable binding.
        scripts.context.collectCycles()
        #expect(weakWatcher != nil)

        // Prevented Escape keydown does not trigger the watcher.
        try await pressEscape(page, session: session)
        #expect(try scripts.context.evaluate("log.join(',')").description == "")

        // Unblocked Escape closes the dropped watcher and releases it for GC.
        _ = try scripts.context.evaluate("blockEscape = false;")
        try await pressEscape(page, session: session)
        #expect(try scripts.context.evaluate("log.join(',')").description == "dropped-closed")

        scripts.context.collectCycles()
        #expect(weakWatcher == nil)
        #expect(page.diagnostics.isEmpty)
    }
}
