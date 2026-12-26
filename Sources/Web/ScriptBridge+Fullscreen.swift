import DOM
import JavaScript

extension ScriptBridge {
    /// Install the Fullscreen API once on the Element prototype. The bindings
    /// are inherited by HTML, SVG and MathML elements without per-wrapper work.
    func installFullscreen(on prototype: JSHostInterface) {
        let request: (JSValue, [JSValue]) throws -> JSValue = { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return try fullscreen.request(try wrappedElement(from: receiver), in: self)
        }
        prototype.method("requestFullscreen", length: 0, request)
        prototype.method("webkitRequestFullscreen", length: 0, request)
    }

    /// The prototype serves both the active page and inert parsed documents.
    func installDocumentFullscreen(on prototype: JSHostInterface) {
        let fullscreenElement: (JSValue) throws -> JSValue = { [weak self] receiver in
            guard let self else { return .null }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document else { return .null }
            return wrap(owner.fullscreenElement)
        }
        let fullscreenEnabled: (JSValue) throws -> JSValue = { [weak self] receiver in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(owner === document && fullscreen.isAvailable(in: self))
        }
        let isFullscreen: (JSValue) throws -> JSValue = { [weak self] receiver in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(owner === document && owner.fullscreenElement != nil)
        }
        let exit: (JSValue, [JSValue]) throws -> JSValue = { [weak self] receiver, _ in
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
        prototype.getter("fullscreenElement", fullscreenElement)
        prototype.getter("webkitCurrentFullScreenElement", fullscreenElement)
        prototype.getter("fullscreenEnabled", fullscreenEnabled)
        prototype.getter("webkitFullscreenEnabled", fullscreenEnabled)
        prototype.getter("fullscreen", isFullscreen)
        prototype.getter("webkitIsFullScreen", isFullscreen)
        prototype.method("exitFullscreen", length: 0, exit)
        prototype.method("webkitExitFullscreen", length: 0, exit)
    }
}
