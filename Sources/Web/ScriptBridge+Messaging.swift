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
        window.defineAccessor("closed") { .boolean(false) }
        // [Replaceable] changes only the visible property. postMessage and
        // same-origin checks still use the document's origin.
        window.defineThrowingAccessor(
            "origin",
            getter: { [origin = windowDocument.origin] in .string(origin.serialized) },
            setter: { [weak context] value in context?.setGlobal("origin", value: value) }
        )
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
        guard let pending = windowDocument.inbox.take(before: nil)?.message,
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
