import DOM
import JavaScript
import Networking

/// The requested element and each embedding frame occupy their document's
/// top layer. The root page's fullscreen state drives the native window.
final class DocumentFullscreen {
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
        var changed: [Node] = []
        for (owner, target) in chain.reversed() {
            if let previous = owner.document.fullscreenElement {
                if previous === target { continue }
                if let child = owner.inlineFrames[ObjectIdentifier(previous)]?.page {
                    clear(child, changed: &changed)
                }
            }
            set(target, on: owner)
            changed.append(target)
        }
        try dispatchChanges(changed)
        try bridge.context.resolve(promise, with: .undefined)
        return promise.value
    }

    func exit(in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        if let page = bridge.frames?.page { _ = try exitForUserInput(in: page) }
        try bridge.context.resolve(promise, with: .undefined)
        return promise.value
    }

    /// An unrelated subframe cannot dismiss another document's presentation.
    /// Escape must also work when the top document has no scripts of its own.
    func exitForUserInput(in page: Page) throws -> Bool {
        guard page.isFullscreen else { return false }
        var root = page
        while let frame = root.embeddingFrame, let parent = frame.parent,
            parent.document.fullscreenElement === frame.element
        {
            root = parent
        }
        var changed: [Node] = []
        clear(root, changed: &changed)
        try dispatchChanges(changed)
        return true
    }

    private func set(_ element: Node?, on page: Page) {
        page.document.setFullscreenElement(element)
        page.scripts?.needsLayout = true
        page.scripts?.needsPaint = true
    }

    private func clear(_ page: Page, changed: inout [Node]) {
        var current: Page? = page
        while let owner = current, let target = owner.document.fullscreenElement {
            current = owner.inlineFrames[ObjectIdentifier(target)]?.page
            set(nil, on: owner)
            changed.append(target)
        }
    }

    private func dispatchChanges(_ targets: [Node]) throws {
        for target in targets {
            try target.dispatchEvent(DOMEvent(type: "fullscreenchange", bubbles: true))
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
        try target.dispatchEvent(DOMEvent(type: "fullscreenerror", bubbles: true))
    }
}
