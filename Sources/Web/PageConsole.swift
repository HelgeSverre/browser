import Foundation
import JavaScript
import Synchronization

/// A document's local console. No entry or subscription retains its script realm.
package final class PageConsole: Sendable {
    package enum Level: String, CaseIterable, Sendable { case log, info, debug, warn, error }
    package enum Origin: Sendable { case console, exception, diagnostic, input, result }

    package struct Entry: Identifiable, Equatable, Sendable {
        package let id: UInt64
        package let level: Level
        package let origin: Origin
        package let text: String
        package let preview: Preview?
    }

    private struct State {
        var entries: [Entry] = []
        var nextID: UInt64 = 0
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var closed = false
    }

    private let state = Mutex(State())

    /// Most recent 256 entries in chronological order.
    package var snapshot: [Entry] { state.withLock { $0.entries } }

    /// Read snapshot on the first signal and after each coalesced change.
    package func updates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.listeners[id] = nil }
        }
        let subscribed = state.withLock { state in
            guard !state.closed else { return false }
            state.listeners[id] = continuation
            return true
        }
        if subscribed { continuation.yield() } else { continuation.finish() }
        return stream
    }

    package func clear() {
        update { $0.entries.removeAll() }
    }

    func close() {
        let listeners = state.withLock { state in
            state.closed = true
            state.entries.removeAll()
            defer { state.listeners.removeAll() }
            return state.listeners.values
        }
        // Finishing a subscription calls its termination handler synchronously.
        for listener in listeners { listener.finish() }
    }

    private func update(_ change: (inout State) -> Void) {
        let listeners = state.withLock { state in
            if !state.closed { change(&state) }
            return state.listeners.values
        }
        for listener in listeners { listener.yield() }
    }

    func append(_ level: Level, _ origin: Origin, _ text: String, preview: Preview? = nil) {
        update { state in
            if state.entries.count == 256 { state.entries.removeFirst() }
            state.entries.append(
                Entry(id: state.nextID, level: level, origin: origin, text: text, preview: preview)
            )
            state.nextID &+= 1
        }
    }

    func record(_ diagnostic: PageDiagnostic) {
        append(.error, .diagnostic, diagnostic.summary)
    }

    func record(_ failure: PageDiagnostic.RuntimeFailure) {
        append(.error, .exception, failure.rawValue)
    }

    func install(in context: JSContext) throws {
        // Console's namespace inherits from a separate empty ordinary object.
        let namespace = context.makeHostObject(prototype: try context.makeObject())
        for level in Level.allCases {
            namespace.defineHostFunction(level.rawValue) { [self] arguments in
                if !arguments.isEmpty { append(level, .console, Self.message(arguments[...])) }
                return .undefined
            }
        }
        namespace.defineHostFunction("clear") { [self] _ in
            clear()
            return .undefined
        }
        namespace.defineHostFunction("assert") { [self] arguments in
            if arguments.first?.isTruthy != true {
                append(.error, .console, Self.message(arguments.dropFirst(), assertion: true))
            }
            return .undefined
        }
        context.setGlobal("console", value: .object(namespace))
    }

    /// Limit work as well as stored bytes. Never inspect properties or convert an object.
    private static func message(_ values: ArraySlice<JSValue>, assertion: Bool = false) -> String {
        let limit = 2048
        var bytes: [UInt8] = []
        if assertion {
            bytes.append(contentsOf: "Assertion failed".utf8)
            if case .string = values.first { bytes.append(0x3A) }
        }
        for (index, value) in values.enumerated() {
            guard bytes.count < limit else { break }
            if assertion || index > 0 { bytes.append(0x20) }
            let text: String
            switch value {
            case .object: text = "[Object]"
            case .symbol: text = "Symbol"
            default: text = value.description
            }
            bytes.append(contentsOf: text.utf8.prefix(limit - bytes.count))
        }
        // Truncation may have split the last UTF-8 scalar.
        while true {
            if let result = String(validating: bytes, as: UTF8.self) { return result }
            bytes.removeLast()
        }
    }
}
