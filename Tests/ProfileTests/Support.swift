import Foundation

@testable import Profile

/// A whole-second date. Profile files store ISO 8601 dates without fractions.
let day = Date(timeIntervalSince1970: 1_800_000_000)

func page(_ path: String) -> URL {
    URL(string: "https://example.org/\(path)")!
}

func link(_ title: String, _ path: String? = nil) -> Bookmark {
    Bookmark(title: title, url: page(path ?? title.lowercased()), added: day)
}

func folder(_ title: String) -> Bookmark {
    Bookmark(folder: title, added: day)
}

func titles(_ tree: BookmarkTree, in id: BookmarkID) -> [String] {
    tree.children(of: id).map(\.title)
}

/// Decodes `json` with the coder the profile files use.
func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
    try ProfileFiles.decoder().decode(type, from: Data(json.utf8))
}

/// Collects observer calls on the main actor.
@MainActor final class Log<Entry> {
    var entries: [Entry] = []
}

/// Collects calls from any thread.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var entries: [String] { lock.withLock { recorded } }

    func record(_ entry: String) {
        lock.withLock { recorded.append(entry) }
    }
}

/// A unique directory for one test. Suites remove it in `deinit`.
func makeTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(
        path: "ProfileTests-\(UUID().uuidString)",
        directoryHint: .isDirectory
    )
}
