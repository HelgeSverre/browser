import DOM
import Foundation
import JavaScript
import Networking

extension ScriptBridge {
    /// HTML §7.4.6.1. The end of the load reveals the page. No document comes from a page cache.
    func showPage() throws {
        isPageShowing = true
        try events.dispatchPageTransition(
            "pageshow",
            persisted: false,
            on: windowTarget,
            overriding: document
        )
    }

    /// HTML §7.4.2.4, unload a document. It cannot come back, so it is not salvageable.
    fileprivate func unload() throws {
        if isPageShowing {
            isPageShowing = false
            try events.dispatchPageTransition(
                "pagehide",
                persisted: false,
                on: windowTarget,
                overriding: document
            )
            if !documentHidden {
                documentHidden = true
                performance.recordVisibility(hidden: true)
                try document.dispatchEvent(DOMEvent(type: "visibilitychange", bubbles: true))
            }
        }
        try windowTarget.dispatchEvent(DOMEvent(type: "unload"), targetOverride: document)
    }
}

extension Page {
    /// Fires the last events of this document and of those nested in it. The caller closes the
    /// page right after. Everything runs in this turn, so no other work can come in between.
    package func unload(session: BrowserSession) {
        for child in framesInTreeOrder { child.unload(session: session) }
        guard let bridge = scripts else { return }
        runFinalTask(using: bridge, session: session) { try bridge.unload() }
    }

    /// HTML §7.4.2.4, checking if unloading is canceled. Returns false when the user keeps the page.
    ///
    /// Only a listener that asks for it, in a document the user has interacted with, shows the
    /// prompt, at most once. Without a dialog handler nobody can answer, so the page can go.
    package func confirmUnload(session: BrowserSession, prompting: Bool = true) -> Bool {
        var prompt = prompting ? automationOptions.dialogHandler : nil
        for page in pagesInTreeOrder {
            guard let bridge = page.scripts, bridge.eventListeners.observes("beforeunload") else { continue }
            var requested = false
            page.runFinalTask(using: bridge, session: session) {
                requested = try bridge.events.dispatchBeforeUnload(on: bridge.windowTarget)
            }
            guard requested, page.windowDocument.activation.hasBeenActive, let handler = prompt else {
                continue
            }
            prompt = nil
            let request = PageDialogRequest(
                kind: .beforeunload,
                message: "",
                url: page.url.absoluteString
            )
            guard handler(request).accept else { return false }
        }
        return true
    }

    private var framesInTreeOrder: [Page] {
        document.descendants.compactMap { inlineFrames[ObjectIdentifier($0)]?.page }
    }

    private var pagesInTreeOrder: [Page] {
        [self] + framesInTreeOrder.flatMap(\.pagesInTreeOrder)
    }

    /// Dialogs do nothing while a document unloads. Requests that outlive it still start.
    private func runFinalTask(
        using bridge: ScriptBridge,
        session: BrowserSession,
        _ operation: () throws -> Void
    ) {
        let dialogs = bridge.dialogHandler
        bridge.dialogHandler = nil
        defer { bridge.dialogHandler = dialogs }
        // The cookies are those of the document's latest task, since reading them again suspends.
        let writes = performTask(using: bridge, cookies: bridge.latestCookies, operation)
        if !writes.isEmpty {
            Task { [url] in await session.applyScriptCookieWrites(writes, for: url) }
        }
        bridge.fetches.startPending(session: session, now: bridge.timers.now)
    }
}
