import DOM
import JavaScript

/// Per-document state for the Fullscreen API.
///
/// The document executor owns this object. Its public operations settle their
/// promises only after the DOM state and fullscreenchange event have been
/// updated, so listeners observe the same state as promise continuations.
final class DocumentFullscreen {
    func request(_ element: Node, in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        guard isSupported(element, in: bridge) else {
            try fail(
                promise,
                name: "InvalidStateError",
                message: "Fullscreen requires an active top-level document",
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
        try replace(with: element, in: bridge)
        try bridge.context.resolve(promise, with: .undefined)
        return promise.value
    }

    func exit(in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        guard bridge.document.fullscreenElement != nil else {
            try bridge.context.resolve(promise, with: .undefined)
            return promise.value
        }
        try replace(with: nil, in: bridge)
        try bridge.context.resolve(promise, with: .undefined)
        return promise.value
    }

    /// Escape is consumed by the shell before it reaches page event dispatch.
    /// It does not require a user activation and has no script-visible promise.
    @discardableResult
    func exitForUserInput(in bridge: ScriptBridge) throws -> Bool {
        guard bridge.document.fullscreenElement != nil else { return false }
        try replace(with: nil, in: bridge)
        return true
    }

    private func isSupported(_ element: Node, in bridge: ScriptBridge) -> Bool {
        guard element.nodeDocument === bridge.document,
            element.root(composed: true) === bridge.document,
            bridge.windowDocument.window.active === bridge.windowDocument
        else { return false }
        // Fullscreening a nested document requires the container permission
        // policy and viewport promotion. Keep that path rejected until both
        // pieces are present instead of exposing an inert control.
        return bridge.windowDocument.window.parent == nil
    }

    private func replace(with element: Node?, in bridge: ScriptBridge) throws {
        let previous = bridge.document.fullscreenElement
        bridge.document.setFullscreenElement(element)
        bridge.needsLayout = true
        bridge.needsPaint = true
        let target = element ?? previous ?? bridge.document
        try target.dispatchEvent(DOMEvent(type: "fullscreenchange", bubbles: target !== bridge.document))
    }

    private func fail(
        _ promise: JSHostPromise,
        name: String,
        message: String,
        target: Node,
        in bridge: ScriptBridge
    ) throws {
        let error = JSHostException(name, message)
        try bridge.context.reject(promise, because: error)
        try target.dispatchEvent(DOMEvent(type: "fullscreenerror", bubbles: true))
    }
}
