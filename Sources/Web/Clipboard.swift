import Foundation
import Synchronization

/// A single typed representation inside a clipboard item.
package struct ClipboardRepresentation: Sendable, Equatable {
    package let type: String
    package let data: Data

    package init(type: String, data: Data) {
        self.type = type
        self.data = data
    }
}

/// One item stored on the clipboard with one or more MIME representations.
package struct ClipboardRecord: Sendable, Equatable {
    package var representations: [ClipboardRepresentation]
    package var presentationStyle: String

    package init(
        representations: [ClipboardRepresentation],
        presentationStyle: String = "unspecified"
    ) {
        self.representations = representations
        self.presentationStyle = presentationStyle
    }

    package var plainText: String? {
        guard let rep = representations.first(where: { $0.type == "text/plain" }) else { return nil }
        return String(decoding: rep.data, as: UTF8.self)
    }
}

/// Metadata delivered to `clipboardchange` observers when clipboard contents change.
package struct ClipboardChangeNotice: Sendable, Equatable {
    package let types: [String]
    package let changeId: String

    package init(types: [String], changeId: String) {
        self.types = types
        self.changeId = changeId
    }
}

/// Thread-safe clipboard backend shared across a page and its frames.
/// Defaults to an isolated in-memory store for headless documents and tests;
/// the browser shell supplies a macOS pasteboard adapter.
package final class ClipboardBackend: Sendable {
    private struct ObserverState {
        var generation: UInt64 = 0
        var lastExternalChangeCount: Int?
        var observers: [UUID: @Sendable (ClipboardChangeNotice) -> Void] = [:]
    }

    private let reader: @Sendable () -> [ClipboardRecord]
    private let writer: @Sendable ([ClipboardRecord]) -> Void
    private let changeCounter: (@Sendable () -> Int)?
    private let state: Mutex<ObserverState>

    package init() {
        let storage = Mutex<[ClipboardRecord]>([])
        reader = { storage.withLock { $0 } }
        writer = { records in storage.withLock { $0 = records } }
        changeCounter = nil
        state = Mutex(ObserverState())
    }

    package init(
        read: @escaping @Sendable () -> [ClipboardRecord],
        write: @escaping @Sendable ([ClipboardRecord]) -> Void,
        changeCount: (@Sendable () -> Int)? = nil
    ) {
        reader = read
        writer = write
        changeCounter = changeCount
        state = Mutex(ObserverState(lastExternalChangeCount: changeCount?()))
    }

    package func read() -> [ClipboardRecord] { reader() }

    package func write(_ records: [ClipboardRecord]) {
        writer(records)
        let external = changeCounter?()
        let types = Self.distinctTypes(in: records)
        notifyObservers(types: types, externalCount: external)
    }

    package func writeText(_ text: String) {
        write([
            ClipboardRecord(representations: [
                ClipboardRepresentation(type: "text/plain", data: Data(text.utf8))
            ])
        ])
    }

    package func readText() -> String {
        for record in read() {
            if let text = record.plainText { return text }
        }
        return ""
    }

    @discardableResult
    package func addChangeObserver(
        _ observer: @escaping @Sendable (ClipboardChangeNotice) -> Void
    ) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    package func removeChangeObserver(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }

    /// Checks whether an external process updated the system pasteboard and
    /// notifies observers if the change count advanced.
    package func pollExternalChanges() {
        guard let changeCounter else { return }
        let current = changeCounter()
        let changed = state.withLock { s -> Bool in
            guard s.lastExternalChangeCount != current else { return false }
            s.lastExternalChangeCount = current
            return true
        }
        guard changed else { return }
        let types = Self.distinctTypes(in: read())
        notifyObservers(types: types, externalCount: current)
    }

    private func notifyObservers(types: [String], externalCount: Int?) {
        let (notice, callbacks) = state.withLock {
            s -> (ClipboardChangeNotice, [@Sendable (ClipboardChangeNotice) -> Void]) in
            s.generation &+= 1
            if let externalCount { s.lastExternalChangeCount = externalCount }
            let notice = ClipboardChangeNotice(
                types: types,
                changeId: "cb-\(s.generation)-\(UUID().uuidString.prefix(8))"
            )
            return (notice, Array(s.observers.values))
        }
        for callback in callbacks { callback(notice) }
    }

    private static func distinctTypes(in records: [ClipboardRecord]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for record in records {
            for rep in record.representations where seen.insert(rep.type).inserted {
                result.append(rep.type)
            }
        }
        return result
    }
}
