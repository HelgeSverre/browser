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

    /// The manifest authorizes paths. The verified index must select exactly that same set.
    static func prepare(directory: URL, manifest: URL, download: Bool = false) async throws {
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
        if download { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let session = download ? URLSession(configuration: .ephemeral) : nil
        defer { session?.invalidateAndCancel() }
        let index = try await read("index.json", in: directory, hash: indexHash, session: session)
        let paths = try JSONDecoder().decode(Index.self, from: index).results.compactMap(\.idlparsed)
        let expected = Set(paths)
        guard paths.count == expected.count else {
            throw Failure(description: "Duplicate parsed IDL path in Webref index")
        }
        if let path = expected.symmetricDifference(hashes.keys).sorted().first {
            throw Failure(description: "Webref index and checksum manifest disagree on \(path)")
        }

        try await withThrowingDiscardingTaskGroup { group in
            for (path, hash) in hashes {
                group.addTask {
                    _ = try await read(path, in: directory, hash: hash, session: session)
                }
            }
        }
    }

    private static func rejectLink(_ file: URL) throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil {
            throw Failure(description: "Refusing symlink in Webref cache at \(file.path)")
        }
    }

    private static func read(_ path: String, in directory: URL, hash: String, session: URLSession?)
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
            guard let session else {
                throw Failure(
                    description:
                        "Missing Webref input \(file.path). Explicitly enable downloading to fetch it."
                )
            }
            let base = URL(string: "https://raw.githubusercontent.com/w3c/webref/\(revision)/ed/")!
            let (data, response) = try await session.data(from: base.appending(path: path))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw Failure(
                    description: "HTTP \(status) downloading Webref input \(path) from revision \(revision)"
                )
            }
            bytes = data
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
