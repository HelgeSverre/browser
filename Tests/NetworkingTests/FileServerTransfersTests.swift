import ConformanceSupport
import Foundation
import Testing

@testable import Networking

struct FileServerTransfersTests {
    private static let login = ServerLogin(user: "user", password: "secret")

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "xfer-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeNestedBundle(in root: URL) throws -> (
        folder: URL, topBytes: Data, nestedBytes: Data, modified: Date
    ) {
        let folder = root.appending(path: "bundle", directoryHint: .isDirectory)
        let nested = folder.appending(path: "sub/deep", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let modified = Date(timeIntervalSince1970: 1_700_000_234)
        let topBytes = Data((0..<75_000).map { UInt8(truncatingIfNeeded: $0 * 5 + 3) })
        let nestedBytes = Data("nested-payload-0123456789".utf8)
        let topFile = folder.appending(path: "archive.bin")
        let nestedFile = nested.appending(path: "readme.txt")
        try topBytes.write(to: topFile)
        try nestedBytes.write(to: nestedFile)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: topFile.path)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: nestedFile.path)
        return (folder, topBytes, nestedBytes, modified)
    }

    @Test(arguments: ["ftp", "ftps", "ftpes"])
    func nestedFolderUploadsAndDownloadsByteForByteWithMtime(scheme: String) async throws {
        let root = try makeTempDir("roundtrip-\(scheme)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try makeNestedBundle(in: root)

        let controller = FTPServerController(extraFeatures: ["REST STREAM", "MFMT"])
        let certificate = try ClientIdentity(named: "loopback.test")
        try await withFTPServer(
            scheme,
            files: [:],
            login: Self.login,
            controller: controller,
            certificate: certificate
        ) { url in
            let pool = loopbackPool(trusting: [certificate])
            let address = try #require(FileServerAddress(url))
            pool.setTrustedServers([address.server: certificate.fingerprint])

            // Upload folder with nested subfolders.
            let uploadResult = await FileServerTransfers.upload(
                localURLs: [bundle.folder],
                to: address,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = uploadResult else {
                Issue.record("Expected \(scheme) upload .completed, got \(uploadResult)")
                return
            }
            #expect(controller.currentFiles["bundle/archive.bin"] == bundle.topBytes)
            #expect(controller.currentFiles["bundle/sub/deep/readme.txt"] == bundle.nestedBytes)
            #expect(controller.currentModifiedTimes["bundle/archive.bin"] == bundle.modified)
            #expect(controller.currentModifiedTimes["bundle/sub/deep/readme.txt"] == bundle.modified)
            #expect(controller.currentFiles.keys.allSatisfy { !$0.hasSuffix(".part") })

            // Download folder recursively byte-for-byte with modification date preserved.
            let downloadDir = root.appending(path: "out", directoryHint: .isDirectory)
            let remoteBundleURL = url.appending(path: "bundle/", directoryHint: .isDirectory)
            let downloadResult = await FileServerTransfers.download(
                remoteURLs: [remoteBundleURL],
                to: downloadDir,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = downloadResult else {
                Issue.record("Expected \(scheme) download .completed, got \(downloadResult)")
                return
            }
            #expect(
                try Data(contentsOf: downloadDir.appending(path: "bundle/archive.bin")) == bundle.topBytes
            )
            #expect(
                try Data(contentsOf: downloadDir.appending(path: "bundle/sub/deep/readme.txt"))
                    == bundle.nestedBytes
            )
            let attrs = try FileManager.default.attributesOfItem(
                atPath: downloadDir.appending(path: "bundle/archive.bin").path
            )
            #expect(attrs[.modificationDate] as? Date == bundle.modified)
            await pool.closeAll()
        }
    }

    @Test func stoppedAndFailedUploadsNeverLeavePartialFileUnderFinalName() async throws {
        let root = try makeTempDir("atomic-ftp")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "release.bin")
        let payload = Data((0..<120_000).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: file)

        let controller = FTPServerController(extraFeatures: ["REST STREAM", "MFMT"])
        try await withFTPServer("ftp", files: [:], login: Self.login, controller: controller) { url in
            let pool = FileServerPool()
            let address = try #require(FileServerAddress(url))

            // 1. Mid-upload network drop leaves NO file under final name and deletes temp on cleanup.
            controller.setDropUploadAfterBytes(20_000)
            let failed = await FileServerTransfers.upload(
                localURLs: [file],
                to: address,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .failed = failed else {
                Issue.record("Expected .failed on mid-upload drop, got \(failed)")
                return
            }
            #expect(controller.currentFiles["release.bin"] == nil)
            #expect(controller.currentFiles.keys.allSatisfy { !$0.contains("release.bin") })

            // 2. Stopped upload deletes temp file and never touches final name.
            let stopToken = FileTransferStopToken()
            controller.setHoldNextUpload(true)
            let task = Task {
                await FileServerTransfers.upload(
                    localURLs: [file],
                    to: address,
                    login: Self.login,
                    using: pool,
                    onState: { _ in },
                    stopToken: stopToken
                )
            }
            await controller.waitForHeldUpload()
            stopToken.stop()
            controller.releaseHeldUpload()
            let stopped = await task.value
            // Either cancelled or completed depending on whether EOF already arrived; in no case is a partial file left.
            #expect(stopped != .completed(destination: address.url, bytes: 0, summary: ""))
            if case .cancelled = stopped {
                #expect(controller.currentFiles["release.bin"] == nil)
                #expect(
                    controller.currentFiles.keys.allSatisfy { !$0.contains("release.bin") },
                    "leftover keys: \(controller.currentFiles.keys.sorted()), commands: \(controller.commands)"
                )
            } else if let final = controller.currentFiles["release.bin"] {
                #expect(final == payload)
            } else {
                #expect(controller.currentFiles.keys.allSatisfy { !$0.contains("release.bin") })
            }
            await pool.closeAll()
        }
    }

    @Test func addOnlyFolderAcceptsUploadsWithoutRenameReplaceOrDelete() async throws {
        let root = try makeTempDir("add-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "drop.txt")
        let payload = Data("add-only-content".utf8)
        try payload.write(to: file)

        let controller = FTPServerController(
            extraFeatures: ["MFMT"],
            perms: ["inbox": "elc"],
            refusedCommands: [
                "RNFR": "550 Rename not allowed",
                "RNTO": "550 Rename not allowed",
                "DELE": "550 Delete not allowed",
                "RMD": "550 Delete not allowed",
            ]
        )
        controller.addDirectory("inbox")

        try await withFTPServer("ftp", files: [:], login: Self.login, controller: controller) { url in
            let pool = FileServerPool()
            let inboxURL = url.appending(path: "inbox/", directoryHint: .isDirectory)
            let inboxAddress = try #require(FileServerAddress(inboxURL))

            let (_, listing) = try await pool.list(inboxAddress, login: Self.login)
            // Verify reported perm fact marks addFiles allowed and rename/delete refused.
            let dirAccess = FileAccess(permissions: "elc", of: .directory)
            #expect(dirAccess.verdict(on: .addFiles) == .allowed)
            #expect(dirAccess.verdict(on: .rename) == .refused)
            #expect(dirAccess.verdict(on: .delete) == .refused)
            _ = listing

            let result = await FileServerTransfers.upload(
                localURLs: [file],
                to: inboxAddress,
                login: Self.login,
                using: pool,
                options: FileServerTransfers.UploadOptions(mayRename: false, canReplace: false),
                onState: { _ in }
            )
            guard case .completed = result else {
                Issue.record("Expected add-only upload .completed, got \(result)")
                return
            }
            #expect(controller.currentFiles["inbox/drop.txt"] == payload)
            #expect(!controller.commands.contains { $0.hasPrefix("RNFR ") || $0.hasPrefix("RNTO ") })
            #expect(!controller.commands.contains { $0.hasPrefix("DELE ") })
            await pool.closeAll()
        }
    }

    @Test func browsingWorksConcurrentlyDuringActiveTransfer() async throws {
        let root = try makeTempDir("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let fileData = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })

        let controller = FTPServerController(extraFeatures: ["REST STREAM"])
        try await withFTPServer(
            "ftp",
            files: ["large.bin": fileData, "docs/note.txt": Data("hello".utf8)],
            login: Self.login,
            controller: controller
        ) { url in
            let pool = FileServerPool()
            let rootAddress = try #require(FileServerAddress(url))
            let docsAddress = try #require(
                FileServerAddress(url.appending(path: "docs/", directoryHint: .isDirectory))
            )
            // Warm primary connection.
            _ = try await pool.list(rootAddress, login: Self.login)

            // Hold download on the dedicated transfer connection.
            controller.setHoldNextTransfer(true)
            let remoteFileURL = url.appending(path: "large.bin", directoryHint: .notDirectory)
            let dlTask = Task {
                await FileServerTransfers.download(
                    remoteURLs: [remoteFileURL],
                    to: root,
                    login: Self.login,
                    using: pool,
                    onState: { _ in }
                )
            }
            await controller.waitForHeldTransfer()

            // Browsing completes immediately while the transfer is still held!
            let (_, docsListing) = try await pool.list(docsAddress, login: Self.login)
            #expect(docsListing.entries.map(\.name) == [Data("note.txt".utf8)])

            controller.releaseHeldTransfer()
            let dlState = await dlTask.value
            guard case .completed = dlState else {
                Issue.record("Expected download .completed, got \(dlState)")
                return
            }
            #expect(try Data(contentsOf: root.appending(path: "large.bin")) == fileData)
            await pool.closeAll()
        }
    }

    @Test func ftpResumeUsesRestStreamWhenSizeAndDateMatchAndRestartsOtherwise() async throws {
        let root = try makeTempDir("resume-ftp")
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let modified = Date(timeIntervalSince1970: 1_700_000_500)

        let controller = FTPServerController(extraFeatures: ["REST STREAM", "MFMT"])
        controller.setModifiedTime(modified, for: "data.bin")
        try await withFTPServer(
            "ftp",
            files: ["data.bin": payload],
            login: Self.login,
            controller: controller
        ) {
            url in
            let pool = FileServerPool()
            let remoteURL = url.appending(path: "data.bin", directoryHint: .notDirectory)
            let dlDir = root.appending(path: "dl", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)

            let partial = dlDir.appending(path: ".data.bin.part")
            let meta = dlDir.appending(path: ".data.bin.part.meta")

            // Matching size & modified time -> sends REST 12345.
            try Data(payload.prefix(12_345)).write(to: partial)
            try JSONEncoder().encode(
                PartialDownloadMetadata(
                    remoteURL: remoteURL.absoluteString,
                    totalSize: Int64(payload.count),
                    modifiedEpoch: Int64(modified.timeIntervalSince1970)
                )
            )
            .write(to: meta)

            let resumed = await FileServerTransfers.download(
                remoteURLs: [remoteURL],
                to: dlDir,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = resumed else {
                Issue.record("Expected resumed .completed, got \(resumed)")
                return
            }
            #expect(controller.commands.contains("REST 12345"))
            #expect(try Data(contentsOf: dlDir.appending(path: "data.bin")) == payload)

            // Mismatched modified date -> restarts from 0 (no new REST command).
            let restCountAfterResume = controller.commands.filter { $0.hasPrefix("REST ") }.count
            try? FileManager.default.removeItem(at: dlDir.appending(path: "data.bin"))
            try Data(payload.prefix(12_345)).write(to: partial)
            try JSONEncoder().encode(
                PartialDownloadMetadata(
                    remoteURL: remoteURL.absoluteString,
                    totalSize: Int64(payload.count),
                    modifiedEpoch: Int64(modified.timeIntervalSince1970) + 120
                )
            )
            .write(to: meta)

            let restarted = await FileServerTransfers.download(
                remoteURLs: [remoteURL],
                to: dlDir,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = restarted else {
                Issue.record("Expected restarted .completed, got \(restarted)")
                return
            }
            #expect(controller.commands.filter { $0.hasPrefix("REST ") }.count == restCountAfterResume)
            #expect(try Data(contentsOf: dlDir.appending(path: "data.bin")) == payload)

            // Upload resume with pre-existing deterministic .part temp file.
            let localFile = root.appending(path: "up.bin")
            try payload.write(to: localFile)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: localFile.path)
            let tempName = FileServerTransfers.tempUploadName(
                for: "up.bin",
                size: Int64(payload.count),
                modified: modified
            )
            controller.setFile(Data(payload.prefix(15_000)), for: tempName, modified: modified)
            let rootAddress = try #require(FileServerAddress(url))
            let upResumed = await FileServerTransfers.upload(
                localURLs: [localFile],
                to: rootAddress,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = upResumed else {
                Issue.record("Expected resumed upload .completed, got \(upResumed)")
                return
            }
            #expect(controller.commands.contains("REST 15000"))
            #expect(controller.currentFiles["up.bin"] == payload)
            #expect(controller.currentFiles[tempName] == nil)

            await pool.closeAll()
        }
    }

    @Test func ftpRejectsControlCharsAndHandlesConflictsAndDuplicateFallback() async throws {
        let root = try makeTempDir("misc-ftp")
        defer { try? FileManager.default.removeItem(at: root) }

        let controller = FTPServerController(extraFeatures: ["MFMT"])
        try await withFTPServer(
            "ftp",
            files: ["existing.txt": Data("OLD".utf8)],
            login: Self.login,
            controller: controller
        ) { url in
            let pool = FileServerPool()
            let address = try #require(FileServerAddress(url))

            // 1. Filename with CRLF is rejected before sending any FTP command.
            let badFile = root.appending(path: "bad\r\nname.txt")
            try Data("x".utf8).write(to: badFile)
            let badResult = await FileServerTransfers.upload(
                localURLs: [badFile],
                to: address,
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .failed = badResult else {
                Issue.record("Expected CRLF filename .failed, got \(badResult)")
                return
            }
            #expect(controller.commands.isEmpty)

            // 2. Conflict keepBoth preserves existing file and creates "existing 2.txt".
            let newFile = root.appending(path: "existing.txt")
            try Data("NEW".utf8).write(to: newFile)
            let keepBoth = await FileServerTransfers.upload(
                localURLs: [newFile],
                to: address,
                login: Self.login,
                using: pool,
                onConflict: { conflict in
                    #expect(conflict.itemName == "existing.txt")
                    #expect(conflict.allowsReplace)
                    return FileTransferConflictDecision(resolution: .keepBoth)
                },
                onState: { _ in }
            )
            guard case .completed = keepBoth else {
                Issue.record("Expected keepBoth .completed, got \(keepBoth)")
                return
            }
            #expect(controller.currentFiles["existing.txt"] == Data("OLD".utf8))
            #expect(controller.currentFiles["existing 2.txt"] == Data("NEW".utf8))

            // 3. Duplicate down-and-up fallback copies byte-for-byte on FTP (no copy-data).
            let srcAddr = try #require(FileServerAddress(url.appending(path: "existing 2.txt")))
            let dupResult = await FileServerTransfers.duplicateViaTransfer(
                source: srcAddr,
                toFolder: address,
                name: Data("existing-dup.txt".utf8),
                login: Self.login,
                using: pool,
                onState: { _ in }
            )
            guard case .completed = dupResult else {
                Issue.record("Expected duplicate .completed, got \(dupResult)")
                return
            }
            #expect(controller.currentFiles["existing-dup.txt"] == Data("NEW".utf8))
            await pool.closeAll()
        }
    }
}
