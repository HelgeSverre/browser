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
        _ value: JSValue,
        targetOrigin: MessageTargetOrigin,
        from url: URL,
        in context: JSContext
    ) throws {
        let clone: JSStructuredClone
        do {
            clone = try context.serializeStructuredClone(value)
        } catch {
            throw JSHostException("DataCloneError", "The message could not be cloned")
        }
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
    func cloneMessage(_ value: JSValue) throws -> JSStructuredClone {
        do {
            return try serializeStructuredClone(value)
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "The message could not be cloned")
        }
    }
}

extension ScriptBridge {
    func installMessaging() {
        window.defineHostFunction("postMessage") { [weak self] arguments in
            guard let self else { return .undefined }
            let targetOrigin = try MessageTargetOrigin(
                arguments.indices.contains(1) ? context.string(arguments[1]) : "/"
            )
            try messages.enqueue(
                arguments.first ?? .undefined,
                targetOrigin: targetOrigin,
                from: location.url,
                in: context
            )
            return .undefined
        }
        eventListeners.installHandler("message", on: window, target: windowTarget)
    }

    func installMessageEventProperties(on object: JSObject, for event: DOMEvent) {
        messages.installProperties(on: object, for: event)
    }
}
