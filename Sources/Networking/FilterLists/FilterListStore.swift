import ContentBlocking
import CryptoKit
import Foundation
import Platform

/// A list to use. The id names its folder, so it holds only letters, digits and hyphens.
package struct FilterSubscription: Codable, Hashable, Sendable {
    package let id: String
    package let url: URL
    package let trust: FilterList.Trust

    package init(id: String, url: URL, trust: FilterList.Trust = .none) {
        self.id = id
        self.url = url
        self.trust = trust
    }

    /// A list that the user added by address.
    package init(custom url: URL) {
        self.init(id: "custom-" + digest(Data(url.absoluteString.utf8)).prefix(16), url: url)
    }
}

/// What is known about one list between launches.
package struct FilterListRecord: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        var etag: String?
        var lastModified: String?
        var sha256: String
    }

    var url: URL
    /// The folder of the files in use. Nil until the first download succeeds.
    var current: String?
    package internal(set) var title: String?
    package internal(set) var homepage: URL?
    /// The date that the list gives itself.
    package internal(set) var modified: Date?
    package internal(set) var checkedAt: Date?
    package internal(set) var nextCheckAt: Date?
    var failures = 0
    package internal(set) var lastError: String?
    /// Every file by its path from the folder of the main file, whose own path is empty.
    var files: [String: File] = [:]

    package var isDownloaded: Bool { current != nil }
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The downloaded lists of a profile, under `adblocker/`. A complete download gets a folder of its own,
/// and the write of `state.json` is the only step that switches to it. A crash between any two writes
/// leaves the old files in use.
struct FilterListStore {
    private struct Envelope: Codable {
        var version: Int
        var value: [String: FilterListRecord]
    }

    /// Nil for a profile in memory.
    let directory: URL?
    let isReadOnly: Bool
    private(set) var records: [String: FilterListRecord] = [:]
    /// The files of a profile in memory, by list and path.
    private var memory: [String: [String: Data]] = [:]
    /// Tests stop here to stand in for a crash.
    var beforeSwitch: () throws -> Void = {}

    init(directory: URL?, isReadOnly: Bool) {
        self.directory = directory
        self.isReadOnly = isReadOnly
        readState()
        removeLeftovers()
    }

    private var stateFile: URL? { directory?.appending(path: "state.json") }
    private var userRulesFile: URL? { directory?.appending(path: "my-filters.txt") }
    private func folder(_ id: String) -> URL? { directory?.appending(path: "lists/\(id)") }

    private static func fileName(_ path: String) -> String {
        path.isEmpty ? "main.txt" : digest(Data(path.utf8)) + ".txt"
    }

    private mutating func readState() {
        guard let stateFile, let data = try? PrivateFile.read(at: stateFile),
            let envelope = try? Self.decoder.decode(Envelope.self, from: data), envelope.version == 1
        else { return }
        records = envelope.value
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private func writeState() throws {
        guard let stateFile, let directory, !isReadOnly else { return }
        try PrivateFile.ensurePrivateDirectory(at: directory)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try PrivateFile.write(encoder.encode(Envelope(version: 1, value: records)), to: stateFile)
    }

    // MARK: Lists

    /// The stored files of a list by path, or nil when one is missing or damaged.
    func files(of id: String) -> [String: Data]? {
        guard let record = records[id], let version = record.current else { return nil }
        if directory == nil { return memory[id] }
        guard let folder = folder(id)?.appending(path: version) else { return nil }
        var files: [String: Data] = [:]
        for (path, file) in record.files {
            guard let data = try? PrivateFile.read(at: folder.appending(path: Self.fileName(path))),
                digest(data) == file.sha256
            else { return nil }
            files[path] = data
        }
        return files[""] == nil ? nil : files
    }

    func list(_ id: String) -> FilterList? {
        files(of: id).map { FilterList(id: id, files: $0) }
    }

    /// Changes what is known about a list without touching its files.
    mutating func update(_ id: String, _ record: FilterListRecord) throws {
        records[id] = record
        try writeState()
    }

    /// Replaces every file of a list at once.
    mutating func install(_ files: [String: Data], as id: String, _ record: FilterListRecord) throws {
        let version = UUID().uuidString
        var record = record
        record.current = version
        if let directory, let folder = folder(id) {
            guard !isReadOnly else { return }
            let target = folder.appending(path: version)
            for parent in [directory, directory.appending(path: "lists"), folder, target] {
                try PrivateFile.ensurePrivateDirectory(at: parent)
            }
            for (path, data) in files {
                try PrivateFile.write(data, to: target.appending(path: Self.fileName(path)))
            }
            try beforeSwitch()
        } else {
            memory[id] = files
        }
        let previous = records[id]
        records[id] = record
        do {
            try writeState()
        } catch {
            records[id] = previous
            throw error
        }
        removeLeftovers()
    }

    mutating func remove(_ id: String) throws {
        guard records.removeValue(forKey: id) != nil else { return }
        memory[id] = nil
        try writeState()
        removeLeftovers()
    }

    /// Deletes folders that no record names, such as the last version of a list or a cut-off download.
    private func removeLeftovers() {
        guard let directory, !isReadOnly else { return }
        let files = FileManager.default
        let lists = directory.appending(path: "lists")
        for list in (try? files.contentsOfDirectory(atPath: lists.path(percentEncoded: false))) ?? [] {
            let folder = lists.appending(path: list)
            guard let current = records[list]?.current else {
                try? files.removeItem(at: folder)
                continue
            }
            let versions = (try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            for version in versions where version != current {
                try? files.removeItem(at: folder.appending(path: version))
            }
        }
        for name in (try? files.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            try? files.removeItem(at: directory.appending(path: name))
        }
    }

    // MARK: The user's own rules

    private var memoryRules = ""

    var userRules: String {
        guard let userRulesFile else { return memoryRules }
        return (try? PrivateFile.read(at: userRulesFile)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    mutating func setUserRules(_ text: String) throws {
        guard let directory, let userRulesFile else {
            memoryRules = text
            return
        }
        guard !isReadOnly else { return }
        try PrivateFile.ensurePrivateDirectory(at: directory)
        try PrivateFile.write(Data(text.utf8), to: userRulesFile)
    }
}

extension FilterList {
    /// - Parameter files: By path, with the main file under the empty path.
    init(id: String, files: [String: Data]) {
        var includes = files
        let main = includes.removeValue(forKey: "") ?? Data()
        self.init(id: id, main: Array(main), includes: includes.mapValues { Array($0) })
    }
}
