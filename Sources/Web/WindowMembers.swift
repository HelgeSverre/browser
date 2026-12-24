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
