import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    /// HTML §7.2.2. Members of Window that describe the browser around the document.
    func installWindowMembers() {
        // Every agent cluster here holds one origin: `document.domain` cannot be changed, and
        // documents of different origins never reach each other's objects.
        window.defineThrowingAccessor("originAgentCluster", getter: { .boolean(true) })
        var status = ""
        window.defineThrowingAccessor(
            "status",
            getter: { .string(status) },
            setter: { [weak context] value in
                guard let context else { return }
                status = try context.string(value)
            }
        )
        installBars()
        installExternal()
        installWindowActions()
        installCloseWatcher()
    }

    private func installWindowActions() {
        window["reportError"] = .object(
            context.makeHostFunction("reportError", length: 1) { [weak self] arguments in
                guard let self else { return .undefined }
                guard let value = arguments.first else {
                    throw JSError.type("reportError requires 1 argument")
                }
                reportThrownValue(value, allowMuting: false)
                return .undefined
            }
        )
        window["stop"] = .object(
            context.makeHostFunction("stop", length: 0) { [weak self] _ in
                self?.onStop?()
                return .undefined
            }
        )
        for name in ["focus", "blur"] {
            window[name] = .object(context.makeHostFunction(name, length: 0) { _ in .undefined })
        }
        window["print"] = .object(
            context.makeHostFunction("print", length: 0) { [weak self] _ in
                guard let self else { return .undefined }
                _ = try events.dispatch(DOMEvent(type: "beforeprint"), on: window)
                _ = try events.dispatch(DOMEvent(type: "afterprint"), on: window)
                return .undefined
            }
        )
        for name in ["moveTo", "moveBy", "resizeTo", "resizeBy"] {
            window[name] = .object(
                context.makeHostFunction(name, length: 2) { [weak context] arguments in
                    guard let context else { return .undefined }
                    guard arguments.count >= 2 else {
                        throw JSError.type("\(name) requires 2 arguments")
                    }
                    _ = try context.int32(arguments[0])
                    _ = try context.int32(arguments[1])
                    return .undefined
                }
            )
        }
    }

    private func installReplaceable(_ name: String, _ object: JSObject) {
        window.defineThrowingAccessor(
            name,
            getter: { .object(object) },
            setter: { [weak context] value in context?.setGlobal(name, value: value) }
        )
    }

    /// HTML §7.2.2.5. `window.open()` always opens a tab, so no window is a popup without bars.
    private func installBars() {
        let state = JSHostSlot("visible")
        let prototype = context.installHostInterface("BarProp") { interface in
            interface.getter("visible") { receiver in
                guard case .object(let object) = receiver, let visible = state[object] else {
                    throw JSError.type("Expected a BarProp")
                }
                return visible
            }
        }
        for name in ["locationbar", "menubar", "personalbar", "scrollbars", "statusbar", "toolbar"] {
            let bar = context.makeHostObject(prototype: prototype)
            state[bar] = .boolean(true)
            installReplaceable(name, bar)
        }
    }

    /// HTML §16.3.4 keeps both methods and defines them to do nothing.
    private func installExternal() {
        let state = JSHostSlot("external")
        let prototype = context.installHostInterface("External") { interface in
            for name in ["AddSearchProvider", "IsSearchProviderInstalled"] {
                interface.method(name, length: 0) { receiver, _ in
                    guard case .object(let object) = receiver, state[object] != nil else {
                        throw JSError.type("Expected an External")
                    }
                    return .undefined
                }
            }
        }
        let external = context.makeHostObject(prototype: prototype)
        state[external] = .boolean(true)
        installReplaceable("external", external)
    }
}
