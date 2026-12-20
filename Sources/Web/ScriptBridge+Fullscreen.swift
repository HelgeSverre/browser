import DOM
import JavaScript

extension ScriptBridge {
    /// Install the Fullscreen API once on the Element prototype. The bindings
    /// are inherited by HTML, SVG and MathML elements without per-wrapper work.
    func installFullscreen(on prototype: JSHostInterface) {
        prototype.method("requestFullscreen", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return try fullscreen.request(try wrappedElement(from: receiver), in: self)
        }
    }

    /// The prototype serves both the active page and inert parsed documents.
    func installDocumentFullscreen(on prototype: JSHostInterface) {
        prototype.getter("fullscreenElement") { [weak self] receiver in
            guard let self else { return .null }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document else { return .null }
            return wrap(owner.fullscreenElement)
        }
        prototype.getter("fullscreenEnabled") { [weak self] receiver in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(owner === document && fullscreen.isAvailable(in: self))
        }
        prototype.getter("fullscreen") { [weak self] receiver in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(owner === document && owner.fullscreenElement != nil)
        }
        prototype.method("exitFullscreen", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document, owner.fullscreenElement != nil,
                windowDocument.window.active === windowDocument
            else {
                let promise = try context.makePromise()
                try context.reject(promise, because: JSError.type("No active fullscreen element"))
                return promise.value
            }
            return try fullscreen.exit(in: self)
        }
    }

    func installDocumentFullscreenHandlers(on object: JSObject, for node: Node) {
        for type in ["fullscreenchange", "fullscreenerror"] {
            eventListeners.installHandler(type, on: object, target: node)
        }
    }
}
