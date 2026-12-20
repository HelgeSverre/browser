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

    func installDocumentFullscreen(on object: JSObject, for node: Node) {
        object.defineThrowingAccessor(
            "fullscreenElement",
            getter: { [weak self] in
                guard let self, node === self.document else { return .null }
                return self.wrap(node.fullscreenElement)
            }
        )
        object.defineAccessor("fullscreenEnabled") { [weak self] in
            guard let self, node === self.document else { return .boolean(false) }
            return .boolean(self.windowDocument.window.parent == nil)
        }
        object.defineHostFunction("exitFullscreen") { [weak self] _ in
            guard let self, node === self.document else { return .undefined }
            return try fullscreen.exit(in: self)
        }
        for type in ["fullscreenchange", "fullscreenerror"] {
            eventListeners.installHandler(type, on: object, target: node)
        }
    }
}
