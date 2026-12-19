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

/// Thread-safe clipboard backend shared across a page and its frames.
/// Defaults to an isolated in-memory store for headless documents and tests;
/// the browser shell supplies a macOS pasteboard adapter.
package final class ClipboardBackend: Sendable {
    private let reader: @Sendable () -> [ClipboardRecord]
    private let writer: @Sendable ([ClipboardRecord]) -> Void

    package init() {
        let storage = Mutex<[ClipboardRecord]>([])
        reader = { storage.withLock { $0 } }
        writer = { records in storage.withLock { $0 = records } }
    }

    package init(
        read: @escaping @Sendable () -> [ClipboardRecord],
        write: @escaping @Sendable ([ClipboardRecord]) -> Void
    ) {
        reader = read
        writer = write
    }

    package func read() -> [ClipboardRecord] { reader() }

    package func write(_ records: [ClipboardRecord]) { writer(records) }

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
}
