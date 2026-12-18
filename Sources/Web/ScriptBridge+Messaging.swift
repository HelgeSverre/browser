import DOM
import Foundation
import JavaScript
import Networking

enum MessageTargetOrigin {
    case any
    case sameOrigin
    case origin(HTTPOrigin)

    init(_ value: String) throws {
        switch value {
        case "*":
            self = .any
        case "/":
            self = .sameOrigin
        default:
            guard let url = URL(string: value), let origin = HTTPOrigin(url), origin.serialized == value
            else {
                throw JSHostException("SyntaxError", "Invalid target origin")
            }
            self = .origin(origin)
        }
    }

    func matches(_ url: URL, sourceOrigin: HTTPOrigin?) -> Bool {
        switch self {
        case .any:
            true
        case .sameOrigin:
            HTTPOrigin(url) == sourceOrigin
        case .origin(let expected):
            HTTPOrigin(url) == expected
        }
    }
}

final class ScriptMessageQueue {
    private struct Pending {
        let clone: JSStructuredClone
        let targetOrigin: MessageTargetOrigin
        let origin: String
        let sourceOrigin: HTTPOrigin?
    }

    private var pending: [Pending] = []

    var hasPending: Bool { !pending.isEmpty }

    func enqueue(
        _ clone: JSStructuredClone,
        targetOrigin: MessageTargetOrigin,
        from url: URL
    ) {
        pending.append(
            Pending(
                clone: clone,
                targetOrigin: targetOrigin,
                origin: HTTPOrigin(url)?.serialized ?? "null",
                sourceOrigin: HTTPOrigin(url)
            )
        )
    }

    func deliver(
        events: EventInterfaces,
        source: JSObject,
        at url: URL
    ) throws {
        let pending = pending.removeFirst()
        guard pending.targetOrigin.matches(url, sourceOrigin: pending.sourceOrigin) else { return }
        try events.deliverMessage(
            pending.clone,
            on: source,
            origin: pending.origin,
            source: .object(source)
        )
    }

    func cancelAll() {
        pending.removeAll()
    }
}

extension JSContext {
    func cloneMessage<Result>(
        _ arguments: [JSValue],
        transfer: JSCloneTransfer? = nil,
        excluding source: JSObject? = nil,
        accept: (JSStructuredClone) throws -> Result
    ) throws -> Result {
        guard let value = arguments.first else { throw JSError.type("A value to clone is required") }
        do {
            return try withStructuredClone(
                value,
                transfer: transfer ?? .sequenceOrOptions(arguments.dropFirst().first ?? .undefined),
                excluding: source,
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
        window.defineHostFunction("postMessage") { [weak self] arguments in
            guard let self else { return .undefined }
            let second = arguments.dropFirst().first ?? .undefined
            let targetOrigin: MessageTargetOrigin
            let transfer: JSCloneTransfer
            switch second {
            case .object where arguments.count == 2:
                let origin = try context.property("targetOrigin", of: second)
                if case .undefined = origin {
                    targetOrigin = .sameOrigin
                } else {
                    targetOrigin = try MessageTargetOrigin(context.string(origin))
                }
                transfer = .options(second)
            case .undefined, .null:
                targetOrigin = .sameOrigin
                transfer = .sequence(arguments.dropFirst(2).first ?? .undefined)
            default:
                targetOrigin = try MessageTargetOrigin(context.string(second))
                transfer = .sequence(arguments.dropFirst(2).first ?? .undefined)
            }
            try context.cloneMessage(arguments, transfer: transfer) { clone in
                messages.enqueue(clone, targetOrigin: targetOrigin, from: location.url)
            }
            return .undefined
        }
        for type in ["message", "messageerror"] {
            eventListeners.installHandler(type, on: window, target: windowTarget)
        }
    }

}
