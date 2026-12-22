import Foundation
import JavaScript
import Synchronization

/// A document's local console. No entry or subscription retains its script realm.
package final class PageConsole: Sendable {
    package enum Level: String, CaseIterable, Sendable { case log, info, debug, warn, error }
    package enum Origin: Sendable { case console, exception, diagnostic, input, result }
    package enum Category: Sendable { case js, css, html, layout, network }

    package struct Position: Sendable, Equatable {
        package let address: String
        package let line: Int
        package let column: Int

        package var resource: String {
            guard let url = URL(string: address) else { return address }
            let name = url.lastPathComponent
            return name.isEmpty || name == "/" ? url.host ?? address : name
        }

        package init(address: String, line: Int, column: Int) {
            self.address = PageConsole.displayAddress(address)
            self.line = line
            self.column = column
        }

        fileprivate init(_ site: JSSourcePosition) {
            self.init(address: site.address, line: site.line, column: site.column)
        }
    }

    package struct Frame: Sendable, Equatable {
        package let functionName: String?
        package let position: Position?

        fileprivate init(_ frame: JSSourceFrame) {
            functionName = frame.functionName
            position = frame.position.map(Position.init)
        }
    }

    package struct NetworkFailure: Sendable, Equatable {
        package let method: String
        package let address: String
        package let status: Int?
    }

    /// Messages, source names and addresses are untrusted local display data.
    /// Never include them in page diagnostics or logs.
    package struct Entry: Identifiable, Equatable, Sendable {
        package let id: UInt64
        package let level: Level
        package let origin: Origin
        package let text: String
        package let preview: Preview?
        package let category: Category
        package let position: Position?
        package let frames: [Frame]
        package let errorClass: String?
        package let message: String?
        package let offset: Duration
        package let network: NetworkFailure?
    }

    private struct State {
        var entries: [Entry] = []
        var nextID: UInt64 = 0
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var timers: [String: ContinuousClock.Instant] = [:]
        var counts: [String: Int] = [:]
        var closed = false
    }

    private let state = Mutex(State())
    // A frame retains only the tab's display destination, never the parent
    // document or its realm. Nested frames publish directly to the same tab.
    private let tab: PageConsole?
    let start: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = .now, parent: PageConsole? = nil) {
        tab = parent?.tab ?? parent
        self.start = parent?.start ?? start
    }

    /// Entries in chronological order.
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

    @discardableResult
    private func update(_ change: (inout State) -> Void) -> Bool {
        let (accepted, listeners) = state.withLock { state in
            if !state.closed { change(&state) }
            return (!state.closed, state.listeners.values)
        }
        for listener in listeners { listener.yield() }
        return accepted
    }

    func append(
        _ level: Level,
        _ origin: Origin,
        _ text: String,
        preview: Preview? = nil,
        category: Category = .js,
        position: Position? = nil,
        frames: [Frame] = [],
        errorClass: String? = nil,
        message: String? = nil,
        network: NetworkFailure? = nil
    ) {
        let offset = start.duration(to: .now)
        func record(in state: inout State) {
            state.entries.append(
                Entry(
                    id: state.nextID,
                    level: level,
                    origin: origin,
                    text: text,
                    preview: preview,
                    category: category,
                    position: position ?? frames.first?.position,
                    frames: frames,
                    errorClass: errorClass,
                    message: message,
                    offset: offset,
                    network: network
                )
            )
            state.nextID &+= 1
        }
        if update(record) { tab?.update(record) }
    }

    private static func displayAddress(_ address: String) -> String {
        guard address.contains("@") else { return address }
        guard var components = URLComponents(string: address) else { return "" }
        components.user = nil
        components.password = nil
        return components.string ?? ""
    }

    func recordNetworkFailure(method: String, address: String, status: Int?, position: Position? = nil) {
        let failure = NetworkFailure(
            method: method,
            address: Self.displayAddress(address),
            status: status
        )
        let text = "\(failure.method) \(failure.address) \(status.map(String.init) ?? "failed")"
        append(.error, .diagnostic, text, category: .network, position: position, network: failure)
    }

    /// Snapshot at rejection, before the reason can change. Never allocate
    /// inspection handles for promises that may still acquire a handler.
    struct Rejection: Error {
        let failure: PageDiagnostic.RuntimeFailure
        let frames: [Frame]
        let preview: Preview
        let errorClass: String?
        let message: String?

        init(_ reason: JSValue, frames: [JSSourceFrame]) {
            failure = PageDiagnostic.RuntimeFailure(reason.redactedError)
            self.frames = frames.map(Frame.init)
            let (kind, text) = ConsolePrompt.label(reason)
            preview = Preview(kind: kind, text: text, handle: nil, properties: [])
            if case .error(let name, let message) = reason.inspection {
                errorClass = name
                self.message = message
            } else {
                errorClass = nil
                message = text
            }
        }
    }

    func record(_ rejection: Rejection) {
        append(
            .error,
            .exception,
            "Unhandled promise rejection: \(rejection.errorClass ?? rejection.preview.text)",
            preview: rejection.preview,
            frames: rejection.frames,
            errorClass: rejection.errorClass,
            message: rejection.message
        )
    }

    func record(
        _ diagnostic: PageDiagnostic,
        syntax: JSSyntaxDiagnostic? = nil,
        details: JSExceptionDetails? = nil
    ) {
        let network = diagnostic == .resourceLoadFailure || diagnostic == .navigationPolicyRejected
        append(
            .error,
            .diagnostic,
            diagnostic.summary,
            category: network ? .network : .js,
            position: syntax.map { Position(address: $0.sourceName, line: $0.line, column: $0.column) },
            frames: details?.frames.map(Frame.init) ?? [],
            errorClass: diagnostic == .scriptSyntaxFailure ? "SyntaxError" : nil,
            message: syntax?.message
        )
    }

    func record(_ failure: PageDiagnostic.RuntimeFailure, details: JSExceptionDetails?) {
        let name = details?.errorClass ?? (failure == .other ? nil : failure.rawValue)
        append(
            .error,
            .exception,
            name ?? details?.message ?? "Exception",
            frames: details?.frames.map(Frame.init) ?? [],
            errorClass: name,
            message: details?.message
        )
    }

    static func position(in context: JSContext) -> Position? {
        context.sourceFrames.first?.position.map(Position.init)
    }

    private func log(_ level: Level, _ text: String, in context: JSContext?, trace: Bool = false) {
        let frames = context?.sourceFrames ?? []
        append(
            level,
            .console,
            text,
            position: frames.first?.position.map(Position.init),
            frames: trace || level == .error ? frames.map(Frame.init) : []
        )
    }

    func install(in context: JSContext) throws {
        context.enableSourceTracking()
        // Console's namespace inherits from a separate empty ordinary object.
        let namespace = context.makeHostObject(prototype: try context.makeObject())
        for level in Level.allCases {
            namespace.defineHostFunction(level.rawValue) { [self, weak context] arguments in
                if !arguments.isEmpty { log(level, Self.message(arguments[...]), in: context) }
                return .undefined
            }
        }
        namespace.defineHostFunction("trace") { [self, weak context] arguments in
            log(.log, arguments.isEmpty ? "Trace" : Self.message(arguments[...]), in: context, trace: true)
            return .undefined
        }
        namespace.defineHostFunction("clear") { [self] _ in
            clear()
            return .undefined
        }
        namespace.defineHostFunction("assert") { [self, weak context] arguments in
            if arguments.first?.isTruthy != true {
                log(.error, Self.message(arguments.dropFirst(), assertion: true), in: context)
            }
            return .undefined
        }
        namespace.defineHostFunction("time") { [self, weak context] arguments in
            let label = Self.label(from: arguments.first)
            let alreadyRunning = state.withLock { state -> Bool in
                if state.timers[label] != nil { return true }
                state.timers[label] = .now
                return false
            }
            if alreadyRunning {
                log(.warn, "Timer '\(label)' already exists", in: context)
            }
            return .undefined
        }
        namespace.defineHostFunction("timeLog") { [self, weak context] arguments in
            let label = Self.label(from: arguments.first)
            let started = state.withLock { $0.timers[label] }
            guard let started else {
                log(.warn, "Timer '\(label)' does not exist", in: context)
                return .undefined
            }
            let elapsed = Self.milliseconds(since: started)
            let extra = arguments.count > 1 ? " " + Self.message(arguments.dropFirst()) : ""
            log(.log, "\(label): \(elapsed)ms\(extra)", in: context)
            return .undefined
        }
        namespace.defineHostFunction("timeEnd") { [self, weak context] arguments in
            let label = Self.label(from: arguments.first)
            let started = state.withLock { $0.timers.removeValue(forKey: label) }
            guard let started else {
                log(.warn, "Timer '\(label)' does not exist", in: context)
                return .undefined
            }
            log(.log, "\(label): \(Self.milliseconds(since: started))ms", in: context)
            return .undefined
        }
        namespace.defineHostFunction("count") { [self, weak context] arguments in
            let label = Self.label(from: arguments.first)
            let value = state.withLock { state -> Int in
                let next = (state.counts[label] ?? 0) + 1
                state.counts[label] = next
                return next
            }
            log(.log, "\(label): \(value)", in: context)
            return .undefined
        }
        namespace.defineHostFunction("countReset") { [self, weak context] arguments in
            let label = Self.label(from: arguments.first)
            let existed = state.withLock { $0.counts.removeValue(forKey: label) != nil }
            if !existed {
                log(.warn, "Count for '\(label)' does not exist", in: context)
            }
            return .undefined
        }
        for name in ["group", "groupCollapsed"] {
            namespace.defineHostFunction(name) { [self, weak context] arguments in
                if !arguments.isEmpty { log(.log, Self.message(arguments[...]), in: context) }
                return .undefined
            }
        }
        for name in ["dir", "dirxml", "table"] {
            namespace.defineHostFunction(name) { [self, weak context] arguments in
                if !arguments.isEmpty { log(.log, Self.message(arguments[...]), in: context) }
                return .undefined
            }
        }
        for name in ["groupEnd", "timeStamp", "profile", "profileEnd"] {
            namespace.defineHostFunction(name) { _ in .undefined }
        }
        context.setGlobal("console", value: .object(namespace))
    }

    private static func label(from value: JSValue?) -> String {
        guard let value else { return "default" }
        switch value {
        case .undefined: return "default"
        case .object: return "[Object]"
        case .symbol: return "Symbol"
        default: return value.description
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> String {
        let duration = start.duration(to: .now)
        let ms =
            Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.2f", ms)
    }

    /// Do not inspect properties or run user conversions while logging.
    private static func message(_ values: ArraySlice<JSValue>, assertion: Bool = false) -> String {
        var output = assertion ? "Assertion failed" : ""
        if assertion, case .string = values.first { output += ":" }
        for (index, value) in values.enumerated() {
            if assertion || index > 0 { output += " " }
            switch value {
            case .object: output += "[Object]"
            case .symbol: output += "Symbol"
            default: output += value.description
            }
        }
        return output
    }
}
