import Foundation

/// Ordered command history with consecutive deduplication, optional retention limits, and file persistence.
public struct LineHistory: Sendable, Equatable {
    public private(set) var entries: [String]
    public var maxEntries: Int

    public init(entries: [String] = [], maxEntries: Int = .max) {
        self.maxEntries = max(0, maxEntries)
        self.entries = []
        for entry in entries {
            append(entry)
        }
    }

    /// Appends a non-empty entry, skipping consecutive duplicates and trimming to `maxEntries`.
    @discardableResult
    public mutating func append(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxEntries > 0 else { return false }
        if entries.last == line { return false }
        entries.append(line)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        return true
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    /// Loads newline-delimited entries from disk. Missing files are treated as empty history.
    public mutating func load(from url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        let contents = try String(contentsOf: url, encoding: .utf8)
        for line in contents.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            append(String(line))
        }
    }

    /// Writes all entries to disk, creating parent directories if needed.
    public func save(to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = entries.isEmpty ? "" : entries.joined(separator: "\n") + "\n"
        try payload.write(to: url, atomically: true, encoding: .utf8)
    }
}
