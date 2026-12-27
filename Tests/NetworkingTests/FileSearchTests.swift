import ConformanceSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import Networking

@Suite(.timeLimit(.minutes(1)))
struct FileSearchTests {
    @Test func localSearchFindsBrandNewAndHiddenFilesDirectlyWithoutIndex() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "file-search-local-\(UUID().uuidString)", directoryHint: .isDirectory)
        let nested = root.appending(path: "nested/deep", directoryHint: .isDirectory)
        let hiddenDir = root.appending(path: ".config", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("brand new".utf8).write(to: root.appending(path: "fresh-token.txt"))
        try Data("dotfile".utf8).write(to: root.appending(path: ".token-env"))
        try Data("deep dotfile".utf8).write(to: nested.appending(path: ".token-nested"))
        try Data("inside hidden dir".utf8).write(to: hiddenDir.appending(path: "token.json"))
        try Data("unrelated".utf8).write(to: nested.appending(path: "other.txt"))

        var found: [FileSearchResult] = []
        var finished: (read: Int, skipped: Int, cancelled: Bool)?
        for await event in LocalFileSearch.search(in: root, query: "TOKEN") {
            switch event {
            case .batch(let matches, _, _):
                found.append(contentsOf: matches)
            case .progress:
                break
            case .finished(let read, let skipped, let cancelled, _):
                finished = (read, skipped, cancelled)
            }
        }

        #expect(finished?.cancelled == false)
        #expect(finished?.skipped == 0)
        #expect(finished?.read == 4)

        let summary = Set(
            found.map {
                "\($0.relativeFolder.joined(separator: "/"))|\(String(decoding: $0.entry.name, as: UTF8.self))"
            }
        )
        #expect(
            summary == [
                "|fresh-token.txt",
                "|.token-env",
                "nested/deep|.token-nested",
                ".config|token.json",
            ]
        )
    }

    @Test func localSearchNeverFollowsSymlinksOrCyclicDirectories() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "file-search-cycle-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sub = root.appending(path: "sub", directoryHint: .isDirectory)
        let outside = FileManager.default.temporaryDirectory
            .appending(path: "file-search-outside-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        try Data("inside".utf8).write(to: sub.appending(path: "needle.txt"))
        try Data("outside".utf8).write(to: outside.appending(path: "needle-outside.txt"))
        // Cyclic symlink back to root, plus a directory symlink pointing outside the search root.
        try FileManager.default.createSymbolicLink(at: sub.appending(path: "loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "ext-link"),
            withDestinationURL: outside
        )

        var found: [FileSearchResult] = []
        var finished: (read: Int, skipped: Int, cancelled: Bool)?
        for await event in LocalFileSearch.search(in: root, query: "needle") {
            switch event {
            case .batch(let matches, _, _):
                found.append(contentsOf: matches)
            case .progress:
                break
            case .finished(let read, let skipped, let cancelled, _):
                finished = (read, skipped, cancelled)
            }
        }

        #expect(finished?.cancelled == false)
        #expect(finished?.skipped == 0)
        // Only root and sub are read; neither `loop` nor `ext-link` is traversed.
        #expect(finished?.read == 2)
        #expect(found.map { String(decoding: $0.entry.name, as: UTF8.self) } == ["needle.txt"])
    }

    @Test func localSearchSkipsUnreadableFoldersAndCountsThemAccurately() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "file-search-skip-\(UUID().uuidString)", directoryHint: .isDirectory)
        let readable = root.appending(path: "readable", directoryHint: .isDirectory)
        let blocked = root.appending(path: "blocked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: readable, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: readable.appending(path: "match.txt"))
        try Data("secret".utf8).write(to: blocked.appending(path: "match-blocked.txt"))
        defer {
            _ = blocked.path.withCString { chmod($0, 0o700) }
            try? FileManager.default.removeItem(at: root)
        }

        // First test real EACCES via chmod 000 (skip assertion only when running as root).
        if geteuid() != 0 {
            #expect(blocked.path.withCString { chmod($0, 0o000) } == 0)
            var found: [FileSearchResult] = []
            var finished: (read: Int, skipped: Int)?
            for await event in LocalFileSearch.search(in: root, query: "match") {
                switch event {
                case .batch(let matches, _, _): found.append(contentsOf: matches)
                case .progress: break
                case .finished(let read, let skipped, _, _): finished = (read, skipped)
                }
            }
            #expect(found.map { String(decoding: $0.entry.name, as: UTF8.self) } == ["match.txt"])
            #expect(finished?.read == 2)
            #expect(finished?.skipped == 1)
            _ = blocked.path.withCString { chmod($0, 0o700) }
        }

        // Also test EPERM (macOS privacy refusal) via injection seam.
        let blockedPath = LocalFileListing.canonicalDirectoryURL(for: blocked).path(percentEncoded: false)
        var foundEPERM: [FileSearchResult] = []
        var finishedEPERM: (read: Int, skipped: Int)?
        let stream = LocalFileSearch.search(in: root, query: "match") { path throws(LocalFileError) in
            if path == blockedPath {
                throw .macOSProtected(path: path)
            }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            return names.map { Data($0.utf8) }
        }
        for await event in stream {
            switch event {
            case .batch(let matches, _, _): foundEPERM.append(contentsOf: matches)
            case .progress: break
            case .finished(let read, let skipped, _, _): finishedEPERM = (read, skipped)
            }
        }
        #expect(foundEPERM.map { String(decoding: $0.entry.name, as: UTF8.self) } == ["match.txt"])
        #expect(finishedEPERM?.read == 2)
        #expect(finishedEPERM?.skipped == 1)
    }

    @Test(arguments: [true, false])
    func ftpRecursiveSearchStreamsSkipsUnreadableAvoidsCyclesAndReusesConnection(
        isModern: Bool
    ) async throws {
        let files: [String: Data] = [
            "docs/report.txt": Data("root".utf8),
            "docs/v1/report.txt": Data("v1".utf8),
            "docs/v2/report.txt": Data("v2".utf8),
            "docs/other.bin": Data([1, 2, 3]),
            "outside/report.txt": Data("outside".utf8),
        ]
        let controller = FTPServerController(
            unreadableDirectories: ["docs/private"],
            symlinks: [
                "docs/loop": "/",
                "docs/ext-link": "/outside",
            ]
        )
        try await withFTPServer(files: files, isModern: isModern, controller: controller) { server in
            let docsURL = try #require(URL(string: server.absoluteString + "docs/"))
            let session = BrowserSession()

            // Initial listing logs in once.
            _ = try await session.listFileServerDirectory(at: docsURL)
            #expect(controller.loginCount == 1)

            var batches: [[FileSearchResult]] = []
            var finished: (read: Int, skipped: Int, cancelled: Bool)?
            let stream = FileServerSearch.search(in: docsURL, query: "report") { dirURL in
                try await session.listFileServerEntries(at: dirURL).listing
            }
            for await event in stream {
                switch event {
                case .batch(let matches, _, _):
                    batches.append(matches)
                case .progress:
                    break
                case .finished(let read, let skipped, let cancelled, _):
                    finished = (read, skipped, cancelled)
                }
            }

            // Still only one login for the entire recursive search across all subfolders!
            #expect(controller.loginCount == 1)
            #expect(finished?.cancelled == false)
            #expect(finished?.read == 3)  // docs, docs/v1, docs/v2
            #expect(finished?.skipped == 1)  // docs/private
            #expect(batches.count == 3)  // streamed one batch per folder

            let allResults = batches.flatMap { $0 }
            #expect(allResults.count == 3)
            // Distinct URLs even though every file has the exact same basename.
            #expect(Set(allResults.map(\.url)).count == 3)
            #expect(
                Set(allResults.map { $0.relativeFolder.joined(separator: "/") }) == ["", "v1", "v2"]
            )

            // Kept connection remains completely reusable for the next read.
            let after = try await session.listFileServerEntries(at: docsURL)
            #expect(!after.listing.entries.isEmpty)
            #expect(controller.loginCount == 1)
        }
    }

    @Test func cancellingInFlightServerSearchKeepsFoundResultsAndLeavesConnectionReusable() async throws {
        let files: [String: Data] = [
            "docs/target.txt": Data("root".utf8),
            "docs/slow/target.txt": Data("slow".utf8),
            "docs/slow/after/target.txt": Data("after".utf8),
        ]
        let controller = FTPServerController(holdListingDirectories: ["docs/slow"])
        try await withFTPServer(files: files, isModern: true, controller: controller) { server in
            let docsURL = try #require(URL(string: server.absoluteString + "docs/"))
            let session = BrowserSession()
            let collected = Mutex<[FileSearchResult]>([])
            let (firstBatchArrived, signalFirstBatch) = AsyncStream<Void>.makeStream()

            let searchTask = Task {
                let stream = FileServerSearch.search(in: docsURL, query: "target") { dirURL in
                    try await session.listFileServerEntries(at: dirURL).listing
                }
                for await event in stream {
                    if case .batch(let matches, _, _) = event {
                        collected.withLock { $0.append(contentsOf: matches) }
                        signalFirstBatch.yield(())
                    }
                }
            }

            // Wait until the first folder's match has streamed live AND the second folder is in flight.
            for await _ in firstBatchArrived { break }
            await controller.waitForHeldListing()
            #expect(collected.withLock { $0.map(\.url) }.count == 1)

            // Cancel the search while `docs/slow` is still waiting on the server.
            searchTask.cancel()
            await searchTask.value
            controller.releaseHeldListing()

            // Results already found are kept and nothing from `docs/slow` or `docs/after` arrived.
            let kept = collected.withLock { $0 }
            #expect(kept.count == 1)
            #expect(kept[0].relativeFolder.isEmpty)

            // The pool transparently recovers and serves the next read cleanly.
            let next = try await session.listFileServerDirectory(at: docsURL)
            #expect(
                next.listing.entries.contains { String(decoding: $0.name, as: UTF8.self) == "target.txt" }
            )
        }
    }

    @Test func serverSearchSkipsLinksAndUnreadableFoldersWithDuplicateBasenames() async throws {
        let rootURL = try #require(URL(string: "sftp://files.example.test/srv/releases/"))
        let listings: [String: Result<FileListing, URLError>] = [
            "/srv/releases/": .success(
                FileListing([
                    FileListing.Entry(name: Data("SHA256SUMS".utf8), kind: .file, size: 128),
                    FileListing.Entry(name: Data("2.3".utf8), kind: .directory),
                    FileListing.Entry(name: Data("2.4".utf8), kind: .directory),
                    FileListing.Entry(name: Data("private".utf8), kind: .directory),
                    FileListing.Entry(name: Data("loop".utf8), kind: .link),
                ])
            ),
            "/srv/releases/2.3/": .success(
                FileListing([
                    FileListing.Entry(name: Data("SHA256SUMS".utf8), kind: .file, size: 256)
                ])
            ),
            "/srv/releases/2.4/": .success(
                FileListing([
                    FileListing.Entry(name: Data("SHA256SUMS".utf8), kind: .file, size: 512)
                ])
            ),
            "/srv/releases/private/": .failure(URLError(.noPermissionsToReadFile)),
        ]
        let visitedPaths = Mutex<[String]>([])

        var results: [FileSearchResult] = []
        var finished: (read: Int, skipped: Int)?
        let stream = FileServerSearch.search(in: rootURL, query: "sha256") { url in
            let path = url.path(percentEncoded: false)
            visitedPaths.withLock { $0.append(path) }
            guard let outcome = listings[path] else {
                throw URLError(.fileDoesNotExist)
            }
            return try outcome.get()
        }
        for await event in stream {
            switch event {
            case .batch(let matches, _, _): results.append(contentsOf: matches)
            case .progress: break
            case .finished(let read, let skipped, _, _): finished = (read, skipped)
            }
        }

        #expect(finished?.read == 3)
        #expect(finished?.skipped == 1)
        #expect(!visitedPaths.withLock { $0 }.contains { $0.contains("loop") })
        #expect(results.count == 3)
        #expect(Set(results.map(\.url)).count == 3)
        #expect(
            results.map { $0.relativeFolder.joined(separator: " / ") } == ["", "2.3", "2.4"]
        )
    }
}
