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

    private struct MessageEvent {
        let data: JSValue
        let origin: String
        let source: JSObject
    }

    private var pending: [Pending] = []
    private var events: [ObjectIdentifier: MessageEvent] = [:]

    let prototype: JSObject

    init(context: JSContext) {
        prototype = context.installHostInterface("MessageEvent")
    }

    var hasPending: Bool { !pending.isEmpty }

    func enqueue(
        _ clone: JSStructuredClone,
        targetOrigin: MessageTargetOrigin,
        from url: URL
    ) throws {
        guard pending.count < 256 else { throw JSError.budgetExceeded("Message queue capacity exceeded") }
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
        in context: JSContext,
        target: DOMEventTarget,
        source: JSObject,
        at url: URL
    ) throws {
        let pending = pending.removeFirst()
        guard pending.targetOrigin.matches(url, sourceOrigin: pending.sourceOrigin) else { return }
        let data: JSValue
        do {
            data = try context.reconstructStructuredClone(pending.clone)
        } catch {
            return
        }
        let event = DOMEvent(type: "message")
        events[ObjectIdentifier(event)] = MessageEvent(data: data, origin: pending.origin, source: source)
        defer { events.removeValue(forKey: ObjectIdentifier(event)) }
        try target.dispatchEvent(event)
    }

    func installProperties(on object: JSObject, for event: DOMEvent) {
        guard let message = events[ObjectIdentifier(event)] else { return }
        object.defineAccessor("data", getter: { message.data })
        object.defineAccessor("origin", getter: { .string(message.origin) })
        object.defineAccessor("source", getter: { .object(message.source) })
    }

    func cancelAll() {
        pending.removeAll()
        events.removeAll()
    }
}

extension JSContext {
    func cloneMessage<Result>(
        _ arguments: [JSValue],
        transfer: JSCloneTransfer? = nil,
        accept: (JSStructuredClone) throws -> Result
    ) throws -> Result {
        guard let value = arguments.first else { throw JSError.type("A value to clone is required") }
        do {
            return try withStructuredClone(
                value,
                transfer: transfer ?? .sequenceOrOptions(arguments.dropFirst().first ?? .undefined),
                accept: accept
            )
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "The message could not be cloned")
        }
    }

    func installStructuredClone() {
        setHostFunction("structuredClone") { [weak self] arguments in
            guard let self else { return .undefined }
            let options = arguments.dropFirst().first ?? .undefined
            return try cloneMessage(
                arguments,
                transfer: .options(options),
                accept: reconstructStructuredClone
            )
        }
    }
}

extension ScriptBridge {
    func installMessaging() {
        context.installStructuredClone()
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
                try messages.enqueue(clone, targetOrigin: targetOrigin, from: location.url)
            }
            return .undefined
        }
        eventListeners.installHandler("message", on: window, target: windowTarget)
    }

    func installMessageEventProperties(on object: JSObject, for event: DOMEvent) {
        messages.installProperties(on: object, for: event)
    }
}
