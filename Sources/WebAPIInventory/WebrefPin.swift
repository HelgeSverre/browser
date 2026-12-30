import CryptoKit
import Foundation

enum WebrefPin {
    static let revision = "8d48b3927592f2bb829c15092eececff61941e56"

    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    private struct Index: Decodable {
        struct Entry: Decodable { let idlparsed: String? }
        let results: [Entry]
    }

    struct Downloader: Sendable {
        let request: @Sendable (URL) async throws -> (Data, URLResponse)
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

        func fetch(_ path: String) async throws -> Data {
            let base = URL(string: "https://raw.githubusercontent.com/w3c/webref/\(revision)/ed/")!
            let url = base.appending(path: path)
            var (data, response) = try await request(url)
            if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                // Retry this GET once. RFC 9110 §9.2.2 advises against retrying a failed retry.
                let delay = Self.retryDelay(http.value(forHTTPHeaderField: "Retry-After"))
                try await sleep(delay)
                try Task.checkCancellation()
                (data, response) = try await request(url)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw Failure(
                    description: "HTTP \(status) downloading Webref input \(path) from revision \(revision)"
                )
            }
            return data
        }

        static func retryDelay(_ field: String?, now: Date = Date()) -> Duration {
            // Give the origin a minute to recover when it supplies no usable Retry-After.
            guard let field else { return .seconds(60) }
            let value = field.trimmingCharacters(in: .whitespaces)
            if let seconds = Int(value), seconds >= 0 { return .seconds(seconds) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            for format in [
                "EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy",
            ] {
                formatter.dateFormat = format
                if let date = formatter.date(from: value) {
                    return .seconds(max(0, date.timeIntervalSince(now)))
                }
            }
            return .seconds(60)
        }
    }

    static func prepare(directory: URL, manifest: URL, download: Bool = false) async throws {
        let session = download ? URLSession(configuration: .ephemeral) : nil
        defer { session?.invalidateAndCancel() }
        let downloader = session.map { session in
            Downloader(request: { try await session.data(from: $0) })
        }
        try await prepare(directory: directory, manifest: manifest, downloader: downloader)
    }

    /// The manifest authorizes paths. The verified index must select exactly that same set.
    static func prepare(directory: URL, manifest: URL, downloader: Downloader?) async throws {
        let lines = try String(contentsOf: manifest, encoding: .utf8).split(whereSeparator: \.isNewline)
        var hashes = [String: String]()
        for line in lines {
            guard
                let match = line.wholeMatch(
                    of: #/([a-f0-9]{64})  (index\.json|idlparsed/[A-Za-z0-9][A-Za-z0-9._-]*\.json)/#
                ),
                hashes.updateValue(String(match.1), forKey: String(match.2)) == nil
            else { throw Failure(description: "Invalid or duplicate Webref checksum entry \(line)") }
        }
        guard let indexHash = hashes.removeValue(forKey: "index.json") else {
            throw Failure(description: "Webref manifest lacks index.json")
        }

        let folder = directory.appending(path: "idlparsed")
        try rejectLink(folder)
        if downloader != nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let index = try await read("index.json", in: directory, hash: indexHash, downloader: downloader)
        let paths = try JSONDecoder().decode(Index.self, from: index).results.compactMap(\.idlparsed)
        let expected = Set(paths)
        guard paths.count == expected.count else {
            throw Failure(description: "Duplicate parsed IDL path in Webref index")
        }
        if let path = expected.symmetricDifference(hashes.keys).sorted().first {
            throw Failure(description: "Webref index and checksum manifest disagree on \(path)")
        }

        // Verify cached files in parallel before making further requests.
        var missing = [(String, String)]()
        try await withThrowingDiscardingTaskGroup { group in
            for (path, hash) in hashes {
                if downloader != nil,
                    !FileManager.default.fileExists(atPath: directory.appending(path: path).path)
                {
                    missing.append((path, hash))
                } else {
                    group.addTask {
                        _ = try await read(path, in: directory, hash: hash, downloader: nil)
                    }
                }
            }
        }
        // One request at a time so a 429 pauses all downloads from this origin.
        for (path, hash) in missing {
            _ = try await read(path, in: directory, hash: hash, downloader: downloader)
        }
    }

    private static func rejectLink(_ file: URL) throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil {
            throw Failure(description: "Refusing symlink in Webref cache at \(file.path)")
        }
    }

    private static func read(_ path: String, in directory: URL, hash: String, downloader: Downloader?)
        async throws -> Data
    {
        try Task.checkCancellation()
        let file = directory.appending(path: path)
        try rejectLink(file)
        let exists = FileManager.default.fileExists(atPath: file.path)
        let bytes: Data
        if exists {
            bytes = try Data(contentsOf: file)
        } else {
            guard let downloader else {
                throw Failure(
                    description:
                        "Missing Webref input \(file.path). Explicitly enable downloading to fetch it."
                )
            }
            bytes = try await downloader.fetch(path)
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == hash else {
            throw Failure(
                description: "Webref SHA-256 mismatch for \(path). Expected \(hash), found \(digest)."
            )
        }
        if !exists { try bytes.write(to: file, options: .atomic) }
        return bytes
    }
}
