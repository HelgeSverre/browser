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
            if self == .window {
                attribute("vendor") { .string("") }
                context.setGlobal("clientInformation", value: .object(navigator))
            }
        }
    }
}
