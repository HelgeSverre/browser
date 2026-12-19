import DOM
import Foundation
import JavaScript
import Networking

struct WindowMessage: Sendable {
    let clone: JSStructuredClone
    let targetOrigin: WindowOrigin?
    let sourceOrigin: WindowOrigin
    let source: WindowIdentity
}

extension JSContext {
    func cloneMessage<Result>(
        _ arguments: [JSValue],
        transfer: JSCloneTransfer? = nil,
        excluding source: JSObject? = nil,
        beforeSerialization: () throws -> Void = {},
        accept: (JSStructuredClone) throws -> Result
    ) throws -> Result {
        guard let value = arguments.first else { throw JSError.type("A value to clone is required") }
        do {
            return try withStructuredClone(
                value,
                transfer: transfer ?? .sequenceOrOptions(arguments.dropFirst().first ?? .undefined),
                excluding: source,
                beforeSerialization: beforeSerialization,
                accept: accept
            )
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "The message could not be cloned")
        }
    }

    func installStructuredClone(ports: MessagePorts? = nil) {
        setHostFunction("structuredClone") { [weak self, weak ports] arguments in
            guard let self else { return .undefined }
            let options = arguments.dropFirst().first ?? .undefined
            return try cloneMessage(
                arguments,
                transfer: .options(options)
            ) { clone in
                if let ports { return try ports.deserialize(clone).data }
                return try reconstructStructuredClone(clone)
            }
        }
    }
}

extension ScriptBridge {
    func installMessaging() {
        let identity = windowDocument.window
        window.defineAccessor("closed") { [windowDocument] in .boolean(windowDocument.isClosed) }
        window.defineThrowingAccessor(
            "opener",
            getter: { [weak self] in
                guard let self, let opener = windowDocument.opener else { return .null }
                return try proxy(for: opener)
            },
            setter: { [weak context, windowDocument] value in
                if case .null = value {
                    windowDocument.disownOpener()
                } else {
                    context?.setGlobal("opener", value: value)
                }
            }
        )
        window["open"] = .object(
            context.makeHostFunction("open", length: 0) { [weak self] arguments in
                guard let self else { return .null }
                return try openWindow(arguments)
            }
        )
        window["close"] = .object(
            context.makeHostFunction("close", length: 0) { [weak self] _ in
                if let self { identity.requestClose(from: windowDocument) }
                return .undefined
            }
        )
        // [Replaceable] changes only the visible property. postMessage and
        // same-origin checks still use the document's origin.
        window.defineThrowingAccessor(
            "origin",
            getter: { [origin = windowDocument.origin] in .string(origin.serialized) },
            setter: { [weak context] value in context?.setGlobal("origin", value: value) }
        )
        window.defineAccessor("frameElement") { [weak self] in
            guard let self else { return .null }
            return wrap(frames?.page?.frameElement)
        }
        window.defineThrowingAccessor("parent") { [weak self] in
            try self?.proxy(for: identity.parent ?? identity) ?? .null
        }
        window.defineThrowingAccessor("top") { [weak self] in
            try self?.proxy(for: identity.top) ?? .null
        }
        window["postMessage"] = .object(
            context.makeHostFunction("postMessage", length: 1) {
                [weak self] arguments in
                guard let self else { return .undefined }
                try postMessage(arguments, to: windowDocument)
                return .undefined
            }
        )
        for type in ["message", "messageerror"] {
            eventListeners.installHandler(type, on: window, target: windowTarget)
        }
        windowDocument.listening.store(true, ordering: .releasing)
    }

    private func openWindow(_ arguments: [JSValue]) throws -> JSValue {
        // HTML Window.open has three optional strings. Only features has
        // [LegacyNullToEmptyString]. Convert before checking host support.
        func string(_ index: Int, default fallback: String) throws -> String {
            guard arguments.indices.contains(index) else { return fallback }
            let value = arguments[index]
            if case .undefined = value { return fallback }
            if index == 2, case .null = value { return "" }
            return try context.string(value)
        }
        let url = try string(0, default: "")
        let target = try string(1, default: "_blank")
        let features = try string(2, default: "")
        guard let request = try WindowOpenRequest(url: url, target: target, features: features, from: self),
            let opened = windowDocument.window.open(request, from: self)
        else { return .null }
        return try proxy(for: opened)
    }

    func postMessage(_ arguments: [JSValue], to destination: WindowDocument?) throws {
        let second = arguments.dropFirst().first ?? .undefined
        let explicitOrigin: String?
        let transfer: JSCloneTransfer
        switch second {
        case .object where arguments.count == 2:
            explicitOrigin = nil
            transfer = .options(second)
        case .undefined where arguments.count <= 2, .null where arguments.count <= 2:
            explicitOrigin = "/"
            transfer = .sequence(.undefined)
        default:
            explicitOrigin = try context.string(second)
            transfer = .sequence(arguments.dropFirst(2).first ?? .undefined)
        }
        // Web IDL converts inherited dictionary members first. Read
        // WindowPostMessageOptions.targetOrigin only after the inherited
        // transfer sequence, then validate the origin before serialization.
        var targetOrigin: WindowOrigin?
        try context.cloneMessage(
            arguments,
            transfer: transfer,
            beforeSerialization: {
                let raw: String
                if let explicitOrigin {
                    raw = explicitOrigin
                } else {
                    let value = try context.property("targetOrigin", of: second)
                    if case .undefined = value { raw = "/" } else { raw = try context.string(value) }
                }
                switch raw {
                case "*": break
                case "/": targetOrigin = windowDocument.origin
                default:
                    guard let record = URLRecord.parse(raw), let url = URL(string: record.origin) else {
                        throw JSHostException("SyntaxError", "Invalid target origin")
                    }
                    targetOrigin = WindowOrigin(url, sandboxed: false)
                }
            }
        ) { clone in
            guard let destination else { return }
            let message = WindowMessage(
                clone: clone,
                targetOrigin: targetOrigin,
                sourceOrigin: windowDocument.origin,
                source: windowDocument.window
            )
            windowDocument.send(message, to: destination, at: timers.now())
        }
    }

    func deliverMessage() throws {
        guard let pending = try windowDocument.takeMessage(in: self),
            pending.targetOrigin == nil || pending.targetOrigin == windowDocument.origin
        else { return }
        try events.deliverMessage(
            pending.clone,
            on: window,
            origin: pending.sourceOrigin.serialized,
            source: proxy(for: pending.source)
        )
    }
}
