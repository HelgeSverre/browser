import DOM
import Foundation
import JavaScript
import Networking

extension ScriptBridge {
    /// HTML §7.4.6.1. The end of the load fires pageshow. No document comes from a page cache.
    func showPage() throws {
        isPageShowing = true
        try events.dispatchPageTransition(
            "pageshow",
            persisted: false,
            on: windowTarget,
            overriding: document
        )
    }

    /// A hidden document waits for its first visible rendering opportunity.
    func schedulePageReveal() {
        guard !hasRevealedPage, !documentHidden else { return }
        if eventListeners.observes("pagereveal") {
            animationFrames.requestPageReveal()
        } else if animationFrames.nextDeadline == nil {
            // No script work to run at the initial paint.
            hasRevealedPage = true
        }
    }

    func revealPageIfNeeded() throws {
        guard !hasRevealedPage, !documentHidden else { return }
        hasRevealedPage = true
        if eventListeners.observes("pagereveal") {
            try events.dispatchPageReveal(on: windowTarget)
        }
    }

    /// HTML §7.4.2.4, unload a document. It cannot come back, so it is not salvageable.
    fileprivate func unload(replacingWith destination: Page?) throws {
        if let destination, eventListeners.observes("pageswap") {
            let activation = try navigation.swapActivation(for: destination)
            try events.dispatchPageSwap(on: windowTarget, activation: activation)
        }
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
    /// The time for one round of `beforeunload` or unload events. It leaves room for saving state,
    /// while an endless script keeps neither the next page waiting nor a closed one alive.
    package static let unloadTimeLimit = Duration.seconds(1)

    /// Fires the last events of this document and of those nested in it. The caller closes the
    /// page right after. Everything runs in this turn, so no other work can come in between.
    /// Scripts still running after `limit` are interrupted. All documents share that time.
    package func unload(
        session: BrowserSession,
        replacingWith destination: Page? = nil,
        within limit: Duration = Page.unloadTimeLimit
    ) {
        UnloadBudget.run(limit) { _ in unloadTree(session: session, replacingWith: destination) }
    }

    private func unloadTree(session: BrowserSession, replacingWith destination: Page? = nil) {
        for child in framesInTreeOrder { child.unloadTree(session: session) }
        guard let bridge = scripts else { return }
        runFinalTask(using: bridge, session: session) { try bridge.unload(replacingWith: destination) }
    }

    /// HTML §7.4.2.4, checking if unloading is canceled. Returns false when the user keeps the page.
    ///
    /// Only a listener that asks for it, in a document the user has interacted with, shows the
    /// prompt, at most once. Without a dialog handler nobody can answer, so the page can go.
    /// Listeners share the time in `limit`, which leaves out the wait for an answer.
    package func confirmUnload(
        session: BrowserSession,
        prompting: Bool = true,
        within limit: Duration = Page.unloadTimeLimit
    ) -> Bool {
        UnloadBudget.run(limit) { confirmUnload(session: session, prompting: prompting, budget: $0) }
    }

    private func confirmUnload(session: BrowserSession, prompting: Bool, budget: UnloadBudget) -> Bool {
        var prompt = prompting ? automationOptions.dialogHandler : nil
        for page in pagesInTreeOrder {
            guard let bridge = page.scripts, bridge.eventListeners.observes("beforeunload") else { continue }
            var requested = false
            page.runFinalTask(using: bridge, session: session) {
                requested = try bridge.events.dispatchBeforeUnload(on: bridge.windowTarget)
            }
            // A listener can remove the frame of its own document, which then has nothing to keep.
            guard requested, page.scripts === bridge, page.windowDocument.activation.hasBeenActive,
                let handler = prompt
            else { continue }
            prompt = nil
            let request = PageDialogRequest(
                kind: .beforeunload,
                message: "",
                url: page.url.absoluteString
            )
            guard budget.pause(during: { handler(request).accept }) else { return false }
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
        guard scripts === bridge else { return }
        bridge.fetches.startPending(session: session, now: bridge.timers.now)
    }
}
