import ConformanceSupport
import Foundation
import Testing

@testable import Networking

@Suite(.timeLimit(.minutes(1)))
struct FileServerMutationsTests {
    private static let login = ServerLogin(user: "studio", password: "secret")

    private func url(_ server: URL, _ path: String) throws -> URL {
        try #require(URL(string: server.absoluteString + path))
    }

    private func makeMutations(
        pool: FileServerPool,
        login: ServerLogin = login
    ) -> FileServerMutations {
        FileServerMutations(pool: pool) { _ in login }
    }

    @Test func ftpMutationsRunMkdRenameDeleteRmdAndSiteChmodOnlyWhenOffered() async throws {
        let files = [
            "docs/notes.txt": Data("Hello".utf8),
            "docs/other.txt": Data("World".utf8),
        ]
        let controller = FTPServerController(extraFeatures: ["SITE CHMOD"])
        try await withFTPServer(files: files, login: Self.login, controller: controller) { server in
            let pool = FileServerPool()
            let mutations = makeMutations(pool: pool)
            let docsURL = try url(server, "docs/")
            let notesURL = try url(server, "docs/notes.txt")

            // MKD
            let mkd = await mutations.perform(.makeFolder(parent: docsURL, name: Data("sub".utf8)))
            guard case .done = mkd else {
                Issue.record("Expected MKD .done, got \(mkd)")
                return
            }
            #expect(controller.currentDirectories.contains("docs/sub"))

            // RNFR + RNTO rename
            let renamed = await mutations.perform(.rename(item: notesURL, to: Data("renamed.txt".utf8)))
            guard case .done(let undoRename) = renamed else {
                Issue.record("Expected rename .done, got \(renamed)")
                return
            }
            #expect(controller.currentFiles["docs/notes.txt"] == nil)
            #expect(controller.currentFiles["docs/renamed.txt"] == Data("Hello".utf8))
            #expect(undoRename != nil)

            // SITE CHMOD works when offered
            let renamedURL = try url(server, "docs/renamed.txt")
            let chmod = await mutations.perform(.changePermissions(item: renamedURL, mode: 0o640))
            guard case .done = chmod else {
                Issue.record("Expected chmod .done, got \(chmod)")
                return
            }
            #expect(controller.currentModes["docs/renamed.txt"] == 0o640)

            // DELE
            let del = await mutations.perform(.delete(item: renamedURL))
            guard case .done = del else {
                Issue.record("Expected DELE .done, got \(del)")
                return
            }
            #expect(controller.currentFiles["docs/renamed.txt"] == nil)

            // RMD empty directory
            let subURL = try url(server, "docs/sub/")
            let rmd = await mutations.perform(.deleteEmptyFolder(item: subURL))
            guard case .done = rmd else {
                Issue.record("Expected RMD .done, got \(rmd)")
                return
            }
            #expect(!controller.currentDirectories.contains("docs/sub"))
            #expect(controller.loginCount == 1)
        }

        // Without SITE CHMOD in FEAT, place does not offer changePermissions and direct call refuses.
        let noChmod = FTPServerController()
        try await withFTPServer(files: files, login: Self.login, controller: noChmod) { server in
            let session = BrowserSession()
            let addr = try #require(FileServerAddress(server))
            let req = LoginRequired(url: server, server: addr.server, user: nil, message: nil)
            await session.signIn(Self.login, for: req)
            let (_, listing) = try await session.listFileServerDirectory(at: server)
            #expect(listing.place?.offers.contains(.changePermissions) == false)
            #expect(listing.place?.offers.contains(.duplicate) == false)

            let mutations = await session.makeFileServerMutations()
            let result = await mutations.perform(
                .changePermissions(item: try url(server, "docs/notes.txt"), mode: 0o755)
            )
            guard case .refused = result else {
                Issue.record("Expected refused without SITE CHMOD, got \(result)")
                return
            }
        }
    }

    @Test func ftpPreRenameCheckPreventsSilentRFC959Overwrite() async throws {
        let files = [
            "docs/source.txt": Data("NEW".utf8),
            "docs/target.txt": Data("OLD".utf8),
        ]
        let controller = FTPServerController()
        try await withFTPServer(files: files, login: Self.login, controller: controller) { server in
            let pool = FileServerPool()
            let mutations = makeMutations(pool: pool)
            let sourceURL = try url(server, "docs/source.txt")

            // Default (.ask) stops BEFORE RNFR/RNTO so RFC 959 cannot silently overwrite target.txt.
            let result = await mutations.perform(
                .rename(item: sourceURL, to: Data("target.txt".utf8), onConflict: .ask)
            )
            guard case .exists(let existing) = result else {
                Issue.record("Expected .exists before RNFR/RNTO, got \(result)")
                return
            }
            #expect(existing.name == Data("target.txt".utf8))
            #expect(existing.size == 3)
            #expect(controller.currentFiles["docs/source.txt"] == Data("NEW".utf8))
            #expect(controller.currentFiles["docs/target.txt"] == Data("OLD".utf8))
            #expect(!controller.commands.contains { $0.hasPrefix("RNFR ") })

            // Keep Both picks an unused sibling name.
            let kept = await mutations.perform(
                .rename(item: sourceURL, to: Data("target.txt".utf8), onConflict: .keepBoth)
            )
            guard case .done = kept else {
                Issue.record("Expected .done for keepBoth, got \(kept)")
                return
            }
            #expect(controller.currentFiles["docs/target.txt"] == Data("OLD".utf8))
            #expect(controller.currentFiles["docs/target 2.txt"] == Data("NEW".utf8))
        }
    }

    @Test func ftpNamesWithLineBreaksAreNeverSentOverTheWire() async throws {
        let files = ["docs/clean.txt": Data("ok".utf8)]
        let controller = FTPServerController()
        try await withFTPServer(files: files, login: Self.login, controller: controller) { server in
            let pool = FileServerPool()
            let mutations = makeMutations(pool: pool)
            let docsURL = try url(server, "docs/")
            let cleanURL = try url(server, "docs/clean.txt")

            let badNames = [
                "evil\r\nDELE docs/clean.txt",
                "evil\nname",
                "evil\rname",
                "evil\0name",
            ]
            for bad in badNames {
                let mkd = await mutations.perform(.makeFolder(parent: docsURL, name: Data(bad.utf8)))
                guard case .refused = mkd else {
                    Issue.record("Expected refusal for bad MKD name, got \(mkd)")
                    continue
                }
                let ren = await mutations.perform(.rename(item: cleanURL, to: Data(bad.utf8)))
                guard case .refused = ren else {
                    Issue.record("Expected refusal for bad rename name, got \(ren)")
                    continue
                }
            }

            // Direct FTPClient path validation also refuses CR/LF/NUL.
            #expect(throws: URLError.self) {
                try FTPClient.validateCommandPath(Data("a\r\nb".utf8))
            }
            #expect(throws: URLError.self) {
                try FTPClient.validateCommandPath(Data("a\nb".utf8))
            }
            #expect(throws: URLError.self) {
                try FTPClient.validateCommandPath(Data("a\0b".utf8))
            }

            // None of the injected commands ever reached the server (not even a connection was opened).
            #expect(controller.connectionCount == 0)
            #expect(controller.commands.allSatisfy { !$0.contains("evil") && !$0.hasPrefix("DELE ") })
            // Verify clean.txt is still intact once we actually connect and list docs/.
            let docsAddr = try #require(FileServerAddress(docsURL))
            let (_, listing) = try await pool.list(docsAddr, login: Self.login)
            #expect(listing.entries.contains { $0.name == Data("clean.txt".utf8) })
            #expect(controller.currentFiles["docs/clean.txt"] == Data("ok".utf8))
        }
    }

    @Test func ftpRefusalIsCachedPerLoginAndFolderUntilNextLogin() async throws {
        let files = [
            "docs/a.txt": Data("1".utf8),
            "other/b.txt": Data("2".utf8),
        ]
        // perm falsely claims rename ("f") is allowed, proving live refusal overrides perm (RFC 3659).
        let controller = FTPServerController(
            defaultFilePerm: "rwfd",
            defaultDirPerm: "elcmpfd",
            refusedPaths: ["RNFR:docs/a.txt": "550 Rename blocked by server policy"]
        )
        try await withFTPServer(files: files, login: Self.login, controller: controller) { server in
            let session = BrowserSession()
            let addr = try #require(FileServerAddress(server))
            let req = LoginRequired(url: server, server: addr.server, user: nil, message: nil)
            await session.signIn(Self.login, for: req)

            let docsURL = try url(server, "docs/")
            let otherURL = try url(server, "other/")
            let aURL = try url(server, "docs/a.txt")
            let mutations = await session.makeFileServerMutations()

            // Before refusal, perm says rename is allowed.
            let (_, beforeListing) = try await session.listFileServerDirectory(at: docsURL)
            let beforeA = try #require(beforeListing.entries.first { $0.name == Data("a.txt".utf8) })
            #expect(beforeA.access.verdict(on: .rename) == .allowed)

            // Live rename fails with the server's exact words.
            let result = await mutations.perform(.rename(item: aURL, to: Data("renamed.txt".utf8)))
            #expect(result == .refused(reason: "Rename blocked by server policy"))

            // Cached refusal overrides perm in docs/ even across idle disconnect!
            controller.dropAllConnections()
            let (_, afterListing) = try await session.listFileServerDirectory(at: docsURL)
            let afterA = try #require(afterListing.entries.first { $0.name == Data("a.txt".utf8) })
            #expect(afterA.access.verdict(on: .rename) == .refused)
            #expect(afterA.access.refusal(for: .rename) == .server("Rename blocked by server policy"))

            // Other folder is unaffected.
            let (_, otherListing) = try await session.listFileServerDirectory(at: otherURL)
            let otherB = try #require(otherListing.entries.first { $0.name == Data("b.txt".utf8) })
            #expect(otherB.access.verdict(on: .rename) == .allowed)

            // Forgetting the login clears the refusal cache for the next login.
            let nextReq = try #require(await session.forgetFileServerLogin(for: docsURL))
            #expect(await session.fileServerRefusals(for: docsURL).isEmpty)
            await session.signIn(Self.login, for: nextReq)
            let (_, freshListing) = try await session.listFileServerDirectory(at: docsURL)
            let freshA = try #require(freshListing.entries.first { $0.name == Data("a.txt".utf8) })
            #expect(freshA.access.verdict(on: .rename) == .allowed)
        }
    }

    @Test func ftpRecursiveDeleteWalksInsideOutNeverFollowsSymlinksAndSupportsStop() async throws {
        let files = [
            "tree/top.txt": Data("top".utf8),
            "tree/sub/deep.txt": Data("deep".utf8),
            "tree/sub/inner/leaf.txt": Data("leaf".utf8),
            "keep/safe.txt": Data("safe".utf8),
        ]
        let controller = FTPServerController(
            symlinks: ["tree/link-to-keep": "../keep"]
        )
        try await withFTPServer(files: files, login: Self.login, controller: controller) { server in
            let pool = FileServerPool()
            let mutations = makeMutations(pool: pool)
            let treeURL = try url(server, "tree/")

            let report = await mutations.deleteRecursively(items: [treeURL])
            #expect(report.succeeded)
            // Link itself was removed via DELE; its target directory keep/ is completely untouched!
            #expect(controller.currentSymlinks["tree/link-to-keep"] == nil)
            #expect(controller.currentFiles["keep/safe.txt"] == Data("safe".utf8))
            #expect(controller.currentFiles.keys.allSatisfy { !$0.hasPrefix("tree/") })
            #expect(!controller.currentDirectories.contains("tree"))

            // Verify inside-out ordering: inner/leaf.txt deleted before inner, sub, tree.
            let deleteCmds = controller.commands.filter { $0.hasPrefix("DELE ") || $0.hasPrefix("RMD ") }
            let leafIdx = try #require(deleteCmds.firstIndex { $0 == "DELE tree/sub/inner/leaf.txt" })
            let innerIdx = try #require(deleteCmds.firstIndex { $0 == "RMD tree/sub/inner" })
            let subIdx = try #require(deleteCmds.firstIndex { $0 == "RMD tree/sub" })
            let treeIdx = try #require(deleteCmds.firstIndex { $0 == "RMD tree" })
            #expect(leafIdx < innerIdx && innerIdx < subIdx && subIdx < treeIdx)
        }

        // Stop mid-delete reports what remains.
        let stopFiles = [
            "batch/a.txt": Data("1".utf8),
            "batch/b.txt": Data("2".utf8),
            "batch/c.txt": Data("3".utf8),
            "batch/d.txt": Data("4".utf8),
        ]
        let stopController = FTPServerController()
        let stopToken = RemoteOperationStopToken()
        stopController.setOnDeleteCommand { _ in
            stopToken.stop()
        }
        try await withFTPServer(files: stopFiles, login: Self.login, controller: stopController) { server in
            let pool = FileServerPool()
            let mutations = makeMutations(pool: pool)
            let report = await mutations.deleteRecursively(
                items: [try url(server, "batch/")],
                stopToken: stopToken
            )
            #expect(report.wasStopped)
            #expect(report.deletedCount == 1)
            #expect(!report.remaining.isEmpty)
            #expect(report.summaryMessage.contains("Stopped."))
            #expect(stopController.currentDirectories.contains("batch"))
        }
    }
}
