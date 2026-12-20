import DOM
import JavaScript
import Networking

/// The requested element and each embedding frame occupy their document's
/// top layer. The root page's fullscreen state drives the native window.
final class DocumentFullscreen {
    /// Only a windowed root waits for native presentation. Each participating
    /// document runs its callbacks on its own event loop after layout settles.
    private var presented: Bool?
    private var waitingResolutions: [() -> Void] = []
    private var waitingMediaChanges: [() -> Void] = []
    private var waitingEvents: [() -> Void] = []
    private var pending: [(String, Node)] = []

    /// Viewport changes during a native transition must be delivered after the
    /// request promise has resolved, so a handler installed by that promise can
    /// observe the resize.
    private(set) var waitsForViewport = false

    func didLayoutViewport(isFullscreen: Bool, requested: Bool) {
        presented = isFullscreen
        guard isFullscreen == requested, waitsForViewport else { return }
        waitsForViewport = false
        let resolutions = waitingResolutions
        let mediaChanges = waitingMediaChanges
        let events = waitingEvents
        waitingResolutions.removeAll()
        waitingMediaChanges.removeAll()
        waitingEvents.removeAll()
        for callback in resolutions { callback() }
        for callback in mediaChanges { callback() }
        for callback in events { callback() }
    }

    func close() {
        waitingResolutions.removeAll()
        waitingMediaChanges.removeAll()
        waitingEvents.removeAll()
        pending.removeAll()
        waitsForViewport = false
    }

    func queueMediaChangesAfterResolution(_ callback: @escaping () -> Void) {
        guard waitsForViewport else {
            callback()
            return
        }
        waitingMediaChanges.append(callback)
    }

    /// Parser scripts can query support before a navigation commits. The
    /// document's permissions policy is already known at that point.
    func isAvailable(in bridge: ScriptBridge) -> Bool {
        !bridge.isClosed && bridge.policy.network?.clientHints.policy?.allowsFeature("fullscreen") != false
    }

    /// Actually presenting content also requires the entire frame chain to
    /// be active, connected and committed.
    private func isFullyActive(_ page: Page) -> Bool {
        var current = page
        while current.windowDocument.window.active === current.windowDocument {
            guard let frame = current.embeddingFrame else {
                return current.windowDocument.window.parent == nil
            }
            guard let parent = frame.parent, frame.page === current,
                frame.element.root(composed: true) === parent.document
            else { return false }
            current = parent
        }
        return false
    }

    func request(_ element: Node, in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        guard let page = bridge.frames?.page, page.document === bridge.document,
            isAvailable(in: bridge), isFullyActive(page),
            element.nodeDocument === bridge.document,
            element.root(composed: true) === bridge.document,
            !element.isHTMLDialog
        else {
            try fail(
                promise,
                name: "InvalidStateError",
                message: "Fullscreen requires an active permitted document",
                target: element,
                in: bridge
            )
            return promise.value
        }
        guard bridge.windowDocument.consumeActivation(at: bridge.timers.now()) else {
            try fail(
                promise,
                name: "NotAllowedError",
                message: "Fullscreen requires transient user activation",
                target: element,
                in: bridge
            )
            return promise.value
        }

        var chain = [(page, element)]
        var current = page
        while let frame = current.embeddingFrame, let parent = frame.parent {
            chain.append((parent, frame.element))
            current = parent
        }

        // Finish the entire transition before a change handler can observe it.
        var changed: [(Page, Node)] = []
        for (owner, target) in chain.reversed() {
            if let previous = owner.document.fullscreenElement {
                if previous === target { continue }
                if let child = owner.inlineFrames[ObjectIdentifier(previous)]?.page {
                    clear(child, changed: &changed)
                }
            }
            set(target, on: owner)
            changed.append((owner, target))
        }
        try current.fullscreen.finish(changed, in: current, resolving: promise, for: bridge)
        return promise.value
    }

    func exit(in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        if let page = bridge.frames?.page, page.isFullscreen {
            try exit(page, resolving: promise, for: bridge)
        } else {
            try bridge.context.resolve(promise, with: .undefined)
        }
        return promise.value
    }

    /// An unrelated subframe cannot dismiss another document's presentation.
    /// Escape must also work when the top document has no scripts of its own.
    func exitForUserInput(in page: Page) throws -> Bool {
        guard page.isFullscreen else { return false }
        try exit(page, resolving: nil, for: nil)
        return true
    }

    private func exit(_ page: Page, resolving promise: JSHostPromise?, for bridge: ScriptBridge?) throws {
        var root = page
        while let frame = root.embeddingFrame, let parent = frame.parent,
            parent.document.fullscreenElement === frame.element
        {
            root = parent
        }
        var changed: [(Page, Node)] = []
        clear(root, changed: &changed)
        try root.fullscreen.finish(changed, in: root, resolving: promise, for: bridge)
    }

    private func set(_ element: Node?, on page: Page) {
        page.document.setFullscreenElement(element)
        page.scripts?.needsLayout = true
        page.scripts?.needsPaint = true
    }

    private func clear(_ page: Page, changed: inout [(Page, Node)]) {
        var current: Page? = page
        while let owner = current, let target = owner.document.fullscreenElement {
            current = owner.inlineFrames[ObjectIdentifier(target)]?.page
            set(nil, on: owner)
            changed.append((owner, target))
        }
    }

    private func finish(
        _ changed: [(Page, Node)],
        in root: Page,
        resolving promise: JSHostPromise?,
        for bridge: ScriptBridge?
    ) throws {
        // A reversal can match the previously presented state while an earlier
        // request still awaits layout. Keep both resolutions in request order.
        let wait = waitsForViewport || presented.map { $0 != root.isFullscreen } == true
        if wait { waitsForViewport = true }
        if let promise, let bridge {
            if wait {
                waitingResolutions.append { [weak bridge] in
                    guard let bridge, !bridge.isClosed else { return }
                    bridge.timers.queueTask(for: bridge.document) { context in
                        try context.resolve(promise, with: .undefined)
                    }
                }
            } else {
                try bridge.context.resolve(promise, with: .undefined)
            }
        }
        for (owner, target) in changed {
            guard let scripts = owner.scripts else { continue }
            let notify = { [weak scripts] in
                guard let scripts, !scripts.isClosed else { return }
                scripts.fullscreen.enqueue("fullscreenchange", target: target, in: scripts)
            }
            if wait { waitingEvents.append(notify) } else { notify() }
        }
    }

    /// Deliver the ordered set after the request's microtask checkpoint.
    /// A detached or adopted element no longer has a path to this document.
    private func enqueue(_ type: String, target: Node, in bridge: ScriptBridge) {
        guard !pending.contains(where: { $0.0 == type && $0.1 === target }) else { return }
        pending.append((type, target))
        guard pending.count == 1 else { return }
        bridge.timers.queueTask(for: bridge.document) { [weak self, weak document = bridge.document] _ in
            guard let self, let document else { return }
            let events = pending
            pending.removeAll()
            for (type, element) in events {
                let target = element.root(composed: true) === document ? element : document
                let event = DOMEvent(type: type, bubbles: true)
                event.composed = true
                try target.dispatchEvent(event)
            }
        }
    }

    private func fail(
        _ promise: JSHostPromise,
        name: String,
        message: String,
        target: Node,
        in bridge: ScriptBridge
    ) throws {
        try bridge.context.reject(promise, because: JSHostException(name, message))
        enqueue("fullscreenerror", target: target, in: bridge)
    }
}

extension Page {
    /// The shell calls this after laying out a settled native content view.
    package func fullscreenViewportDidSettle(_ presented: Bool) {
        fullscreen.didLayoutViewport(isFullscreen: presented, requested: isFullscreen)
    }
}
