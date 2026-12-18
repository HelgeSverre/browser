import Foundation
import JavaScript
import Networking

/// Each global owns one navigator and its own frozen language list.
enum Navigator: String {
    case window = "Navigator"
    case worker = "WorkerNavigator"

    func install(
        in context: JSContext,
        timers: ScriptTimers,
        activation: WindowActivation?,
        isSecureContext: Bool,
        allowsHighEntropyValues: Bool
    ) {
        let preferred = Locale.preferredLanguages
        let languages = preferred.isEmpty ? [Locale.current.identifier(.bcp47)] : preferred
        // Use the realm's intrinsic before any script can replace Object.freeze.
        let frozen = Result {
            let freeze = try context.objectFreeze().get()
            let array = try context.makeArray(languages.map(JSValue.string))
            return try context.invoke(freeze, arguments: [array])
        }

        _ = context.installHostInterface(rawValue) { interface in
            let navigator = context.makeHostObject(prototype: interface.prototype)
            context.globalObject.defineThrowingAccessor("navigator") { .object(navigator) }

            func attribute(_ name: String, _ value: @escaping () throws -> JSValue) {
                interface.getter(name) { [weak navigator] receiver in
                    guard case .object(let object) = receiver, object === navigator else {
                        throw JSError.type("\(rawValue).\(name) requires a \(rawValue) receiver")
                    }
                    return try value()
                }
            }

            attribute("userAgent") { .string(BrowserSession.userAgent) }
            attribute("platform") { .string(BrowserSession.platform) }
            attribute("language") { .string(languages[0]) }
            attribute("languages") { try frozen.get() }
            // HTML reports online unless the environment is known to be offline.
            attribute("onLine") { .boolean(true) }
            let data = NavigatorUAData.install(
                in: context,
                timers: timers,
                allowsHighEntropyValues: allowsHighEntropyValues
            )
            if isSecureContext {
                attribute("userAgentData") { try data.get() }
                attribute("deviceMemory") { .number(ClientHintPreferences.deviceMemory) }
            }
            guard self == .window else { return }
            attribute("vendor") { .string("") }
            context.setGlobal("clientInformation", value: .object(navigator))
            guard let activation else { return }
            _ = context.installHostInterface("UserActivation") { interface in
                let state = context.makeHostObject(prototype: interface.prototype)
                attribute("userActivation") { .object(state) }
                func flag(_ name: String, _ value: @escaping () -> Bool) {
                    interface.getter(name) { [weak state] receiver in
                        guard case .object(let target) = receiver, target === state else {
                            throw JSError.type(
                                "UserActivation.\(name) requires a UserActivation receiver"
                            )
                        }
                        return .boolean(value())
                    }
                }
                flag("hasBeenActive") { activation.hasBeenActive }
                flag("isActive") { [now = timers.now] in activation.isActive(at: now()) }
            }
        }
    }
}
