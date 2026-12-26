import Foundation
import Testing

@testable import Networking

struct LocalFileMutationsTests {
    private func makeTempDir(_ label: String = "mutations") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "browser-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Uses an isolated fake trash directory so unit tests never pollute the user's real Trash.
    private func makeIsolatedBackend(
        root: URL,
        hasTrash: Bool = true,
        isSameVolume: @escaping @Sendable (URL, URL) -> Bool = { _, _ in true },
        copyItem: (@Sendable (URL, URL) throws -> Void)? = nil,
        removeItem: (@Sendable (URL) throws -> Void)? = nil,
        verifyCopy: (@Sendable (URL, URL) -> Bool)? = nil
    ) -> (backend: LocalFileMutations, trashDir: URL) {
        let trashDir = root.appending(path: ".test-trash", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let hooks = LocalFileMutations.Hooks(
            isSameVolume: isSameVolume,
            hasTrash: { _ in hasTrash },
            copyItem: copyItem ?? LocalFileMutations.Hooks.defaultCopyItem,
            removeItem: removeItem ?? LocalFileMutations.Hooks.defaultRemoveItem,
            trashItem: { url in
                let base = trashDir.appendingPathComponent(url.lastPathComponent)
                let dest = LocalFileMutations.uniqueAvailableURL(
                    for: base,
                    isDirectory: (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                )
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            },
            verifyCopy: verifyCopy ?? LocalFileMutations.Hooks.defaultVerifyCopy
        )
        return (LocalFileMutations(hooks: hooks), trashDir)
    }

    private func isDone(_ result: FileChangeResult) -> Bool {
        if case .done = result { return true }
        return false
    }

    @Test func everyChangeIsUndoableExceptPermanentDelete() async throws {
        let root = try makeTempDir("undo-all")
        defer { try? FileManager.default.removeItem(at: root) }
        let (backend, _) = makeIsolatedBackend(root: root)
        let fm = FileManager.default

        // 1. makeFolder -> undo deletes empty folder
        let makeResult = await backend.perform(.makeFolder(parent: root, name: Data("docs".utf8)))
        guard case .done(let makeUndo?) = makeResult else {
            Issue.record("Expected undoable makeFolder, got \(makeResult)")
            return
        }
        let docsURL = root.appending(path: "docs", directoryHint: .isDirectory)
        #expect(fm.fileExists(atPath: docsURL.path))
        #expect(isDone(await backend.perform(makeUndo)))
        #expect(!fm.fileExists(atPath: docsURL.path))

        // 2. rename -> undo renames back
        let fileA = root.appending(path: "alpha.txt")
        try Data("hello".utf8).write(to: fileA)
        let renameRes = await backend.perform(.rename(item: fileA, to: Data("beta.txt".utf8)))
        guard case .done(let renameUndo?) = renameRes else {
            Issue.record("Expected undoable rename")
            return
        }
        let fileB = root.appending(path: "beta.txt")
        #expect(fm.fileExists(atPath: fileB.path))
        #expect(isDone(await backend.perform(renameUndo)))
        #expect(fm.fileExists(atPath: fileA.path))

        // 3. move -> undo moves back
        try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        let moveRes = await backend.perform(.move(item: fileA, toFolder: docsURL))
        guard case .done(let moveUndo?) = moveRes else {
            Issue.record("Expected undoable move")
            return
        }
        let movedFile = docsURL.appending(path: "alpha.txt")
        #expect(fm.fileExists(atPath: movedFile.path))
        #expect(isDone(await backend.perform(moveUndo)))
        #expect(fm.fileExists(atPath: fileA.path))

        // 4. copy -> undo moves copy to trash
        let copyRes = await backend.perform(.copy(item: fileA, toFolder: docsURL))
        guard case .done(let copyUndo?) = copyRes else {
            Issue.record("Expected undoable copy")
            return
        }
        #expect(fm.fileExists(atPath: movedFile.path))
        #expect(isDone(await backend.perform(copyUndo)))
        #expect(!fm.fileExists(atPath: movedFile.path))
        #expect(fm.fileExists(atPath: fileA.path))

        // 5. changePermissions -> undo restores previous mode
        let permRes = await backend.perform(.changePermissions(item: fileA, mode: 0o600))
        guard case .done(let permUndo?) = permRes else {
            Issue.record("Expected undoable changePermissions")
            return
        }
        let changedMode = (try fm.attributesOfItem(atPath: fileA.path)[.posixPermissions] as? Int) ?? 0
        #expect(changedMode == 0o600)
        #expect(isDone(await backend.perform(permUndo)))

        // 6. trash -> undo restores from Trash
        let trashRes = await backend.perform(.trash(item: fileA))
        guard case .done(let trashUndo?) = trashRes else {
            Issue.record("Expected undoable trash")
            return
        }
        #expect(!fm.fileExists(atPath: fileA.path))
        #expect(isDone(await backend.perform(trashUndo)))
        #expect(try Data(contentsOf: fileA) == Data("hello".utf8))

        // 7. permanent delete -> NOT undoable (undo is nil)
        let delRes = await backend.perform(.delete(item: fileA))
        #expect(delRes == .done(undo: nil))
        #expect(!fm.fileExists(atPath: fileA.path))
        #expect(!FileChange.delete(item: fileA).isUndoable)
    }

    @Test func undoNeverOverwritesNewerFileOrNonEmptyFolder() async throws {
        let root = try makeTempDir("undo-safe")
        defer { try? FileManager.default.removeItem(at: root) }
        let (backend, _) = makeIsolatedBackend(root: root)

        // Rename A -> B, then create a newer A, then attempt undo: must NOT overwrite newer A!
        let fileA = root.appending(path: "report.txt")
        let fileB = root.appending(path: "report-old.txt")
        try Data("original".utf8).write(to: fileA)
        guard
            case .done(let renameUndo?) = await backend.perform(
                .rename(item: fileA, to: Data("report-old.txt".utf8))
            )
        else {
            Issue.record("Rename failed")
            return
        }
        try Data("newer replacement".utf8).write(to: fileA)
        let undoRename = await backend.perform(renameUndo)
        if case .exists = undoRename {
            // Expected!
        } else {
            Issue.record("Expected undo to report .exists instead of overwriting, got \(undoRename)")
        }
        #expect(try Data(contentsOf: fileA) == Data("newer replacement".utf8))
        #expect(try Data(contentsOf: fileB) == Data("original".utf8))

        // Trash fileC, then create a newer fileC at original path, then undo trash: must NOT overwrite!
        let fileC = root.appending(path: "notes.md")
        try Data("old notes".utf8).write(to: fileC)
        guard case .done(let trashUndo?) = await backend.perform(.trash(item: fileC)) else {
            Issue.record("Trash failed")
            return
        }
        try Data("brand new notes".utf8).write(to: fileC)
        let undoTrash = await backend.perform(trashUndo)
        if case .exists = undoTrash {
            // Expected!
        } else {
            Issue.record("Expected trash undo to report .exists, got \(undoTrash)")
        }
        #expect(try Data(contentsOf: fileC) == Data("brand new notes".utf8))

        // Modify moved file after move -> undo refuses because stamp no longer matches!
        let dir = root.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileD = root.appending(path: "draft.txt")
        try Data("v1".utf8).write(to: fileD)
        guard case .done(let moveUndo?) = await backend.perform(.move(item: fileD, toFolder: dir)) else {
            Issue.record("Move failed")
            return
        }
        let movedD = dir.appending(path: "draft.txt")
        try Data("v2 edited much later".utf8).write(to: movedD)
        let undoMove = await backend.perform(moveUndo)
        if case .refused = undoMove {
            // Expected!
        } else {
            Issue.record("Expected modified file move undo to be refused, got \(undoMove)")
        }

        // makeFolder undo refuses when folder is no longer empty!
        guard
            case .done(let folderUndo?) = await backend.perform(
                .makeFolder(parent: root, name: Data("newdir".utf8))
            )
        else {
            Issue.record("makeFolder failed")
            return
        }
        let newDir = root.appending(path: "newdir", directoryHint: .isDirectory)
        try Data("keep me".utf8).write(to: newDir.appending(path: "inside.txt"))
        let undoFolder = await backend.perform(folderUndo)
        if case .refused = undoFolder {
            // Expected!
        } else {
            Issue.record("Expected non-empty folder undo to be refused, got \(undoFolder)")
        }
        #expect(FileManager.default.fileExists(atPath: newDir.appending(path: "inside.txt").path))
    }

    @Test func nothingIsReplacedSilentlyAndAllConflictModesWork() async throws {
        let root = try makeTempDir("conflicts")
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appending(path: "dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let (backend, _) = makeIsolatedBackend(root: root)

        let src = root.appending(path: "notes.md")
        let target = dest.appending(path: "notes.md")
        try Data("incoming".utf8).write(to: src)
        try Data("existing".utf8).write(to: target)

        // .ask returns .exists without altering either file.
        let askRes = await backend.perform(.move(item: src, toFolder: dest, onConflict: .ask))
        if case .exists(let existing) = askRes {
            #expect(String(decoding: existing.name, as: UTF8.self) == "notes.md")
        } else {
            Issue.record("Expected .exists on conflict, got \(askRes)")
        }
        #expect(try Data(contentsOf: src) == Data("incoming".utf8))
        #expect(try Data(contentsOf: target) == Data("existing".utf8))

        // .skip leaves both untouched.
        let skipRes = await backend.perform(.copy(item: src, toFolder: dest, onConflict: .skip))
        #expect(skipRes == .done(undo: nil))
        #expect(try Data(contentsOf: target) == Data("existing".utf8))

        // .keepBoth creates Finder-style "notes 2.md".
        let keepRes = await backend.perform(.copy(item: src, toFolder: dest, onConflict: .keepBoth))
        #expect(keepRes != .refused(reason: ""))
        let keptURL = dest.appending(path: "notes 2.md")
        #expect(try Data(contentsOf: keptURL) == Data("incoming".utf8))
        #expect(try Data(contentsOf: target) == Data("existing".utf8))

        // .replace replaces existing AND undo restores the replaced item!
        guard
            case .done(let replaceUndo?) = await backend.perform(
                .move(item: src, toFolder: dest, onConflict: .replace)
            )
        else {
            Issue.record("Expected undoable replace")
            return
        }
        #expect(try Data(contentsOf: target) == Data("incoming".utf8))
        #expect(!FileManager.default.fileExists(atPath: src.path))
        #expect(isDone(await backend.perform(replaceUndo)))
        #expect(try Data(contentsOf: src) == Data("incoming".utf8))
        #expect(try Data(contentsOf: target) == Data("existing".utf8))

        // Dotfile Keep Both naming: ".env" -> ".env 2".
        let dotfile = root.appending(path: ".env")
        try Data("A=1".utf8).write(to: dotfile)
        #expect(
            LocalFileMutations.uniqueAvailableURL(for: dotfile, isDirectory: false).lastPathComponent
                == ".env 2"
        )
    }

    @Test func crossVolumeMoveCopiesAndVerifiesBeforeRemovingOriginal() async throws {
        let root = try makeTempDir("cross-volume")
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appending(path: "other-disk", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        final class EventLog: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func append(_ e: String) {
                lock.lock()
                events.append(e)
                lock.unlock()
            }
        }
        let log = EventLog()
        let src = root.appending(path: "archive.bin")
        try Data(repeating: 0xAB, count: 4096).write(to: src)

        // 1. Copy succeeds & verifies -> events MUST be copy -> verify -> remove!
        let (okBackend, _) = makeIsolatedBackend(
            root: root,
            isSameVolume: { _, _ in false },
            copyItem: { s, d in
                log.append("copy")
                try FileManager.default.copyItem(at: s, to: d)
            },
            removeItem: { u in
                log.append("remove:\(u.lastPathComponent)")
                try FileManager.default.removeItem(at: u)
            },
            verifyCopy: { s, c in
                log.append("verify")
                return LocalFileMutations.verifyCopiedItem(source: s, copy: c)
            }
        )
        let okRes = await okBackend.perform(.move(item: src, toFolder: dest))
        guard case .done = okRes else {
            Issue.record("Cross-volume move failed: \(okRes)")
            return
        }
        #expect(log.events == ["copy", "verify", "remove:archive.bin"])
        #expect(!FileManager.default.fileExists(atPath: src.path))
        #expect(try Data(contentsOf: dest.appending(path: "archive.bin")).count == 4096)

        // 2. Verify fails -> original MUST survive and staging file MUST be cleaned up!
        let src2 = root.appending(path: "important.bin")
        try Data("precious".utf8).write(to: src2)
        let (badVerifyBackend, _) = makeIsolatedBackend(
            root: root,
            isSameVolume: { _, _ in false },
            verifyCopy: { _, _ in false }
        )
        let badRes = await badVerifyBackend.perform(.move(item: src2, toFolder: dest))
        if case .refused = badRes {
            // Expected!
        } else {
            Issue.record("Expected refusal on failed verify, got \(badRes)")
        }
        #expect(try Data(contentsOf: src2) == Data("precious".utf8))
        let destContents = try FileManager.default.contentsOfDirectory(atPath: dest.path)
        #expect(!destContents.contains { $0.hasPrefix(".browser-move-") })
        #expect(!destContents.contains("important.bin"))

        // 3. Copy throws mid-way -> original MUST survive!
        let (throwBackend, _) = makeIsolatedBackend(
            root: root,
            isSameVolume: { _, _ in false },
            copyItem: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        )
        let throwRes = await throwBackend.perform(.move(item: src2, toFolder: dest))
        if case .refused = throwRes {
            // Expected!
        } else {
            Issue.record("Expected refusal on failed copy, got \(throwRes)")
        }
        #expect(try Data(contentsOf: src2) == Data("precious".utf8))
    }

    @Test func folderCannotMoveOrCopyIntoItselfOrDescendant() async throws {
        let root = try makeTempDir("cycle-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appending(path: "project", directoryHint: .isDirectory)
        let nested = parent.appending(path: "a/b/c", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let (backend, _) = makeIsolatedBackend(root: root)

        let selfMove = await backend.perform(.move(item: parent, toFolder: parent))
        let descMove = await backend.perform(.move(item: parent, toFolder: nested))
        let descCopy = await backend.perform(.copy(item: parent, toFolder: nested))

        for res in [selfMove, descMove, descCopy] {
            if case .refused = res {
                // Expected!
            } else {
                Issue.record("Expected cycle refusal, got \(res)")
            }
        }
        #expect(FileManager.default.fileExists(atPath: nested.path))
    }

    @Test func diskWithoutTrashRefusesTrashAndAllowsPermanentDelete() async throws {
        let root = try makeTempDir("no-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "usb.txt")
        try Data("data".utf8).write(to: file)
        let (backend, _) = makeIsolatedBackend(root: root, hasTrash: false)

        #expect(await backend.hasTrash(at: root) == false)
        let trashRes = await backend.perform(.trash(item: file))
        if case .refused = trashRes {
            // Expected!
        } else {
            Issue.record("Expected refusal on volume without Trash, got \(trashRes)")
        }
        #expect(FileManager.default.fileExists(atPath: file.path))

        let delRes = await backend.perform(.delete(item: file))
        #expect(delRes == .done(undo: nil))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func fileChangeRoundTripsThroughCodable() throws {
        let url = URL(fileURLWithPath: "/tmp/example/notes.md")
        let folder = URL(fileURLWithPath: "/tmp/archive/", isDirectory: true)
        let original = FileChange.move(
            item: url,
            toFolder: folder,
            name: Data("notes.md".utf8),
            onConflict: .keepBoth,
            expectedSource: FileStamp(
                identity: Data([1, 2, 3]),
                modified: Date(timeIntervalSince1970: 1000),
                size: 42,
                kind: .file
            )
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(FileChange.self, from: encoded)
        #expect(decoded == original)
    }
}
