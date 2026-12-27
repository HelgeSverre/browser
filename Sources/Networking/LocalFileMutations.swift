import Darwin
import Foundation

/// Local Mac implementation of `FileMutationBackend`.
/// Enforces conflict questioning (nothing is replaced silently), cross-volume copy-then-verify
/// before removing the original, folder cycle prevention, Trash availability checks, and
/// stamp-verified undo that never overwrites a newer file.
package struct LocalFileMutations: FileMutationBackend, Sendable {
    /// Testable seams for volume topology, Trash availability, and cross-volume copy steps.
    package struct Hooks: Sendable {
        package var isSameVolume: @Sendable (URL, URL) -> Bool
        package var hasTrash: @Sendable (URL) -> Bool
        package var copyItem: @Sendable (URL, URL) throws -> Void
        package var removeItem: @Sendable (URL) throws -> Void
        package var trashItem: @Sendable (URL) throws -> URL
        package var verifyCopy: @Sendable (URL, URL) -> Bool

        package init(
            isSameVolume: @escaping @Sendable (URL, URL) -> Bool = Self.defaultIsSameVolume,
            hasTrash: @escaping @Sendable (URL) -> Bool = Self.defaultHasTrash,
            copyItem: @escaping @Sendable (URL, URL) throws -> Void = Self.defaultCopyItem,
            removeItem: @escaping @Sendable (URL) throws -> Void = Self.defaultRemoveItem,
            trashItem: @escaping @Sendable (URL) throws -> URL = Self.defaultTrashItem,
            verifyCopy: @escaping @Sendable (URL, URL) -> Bool = Self.defaultVerifyCopy
        ) {
            self.isSameVolume = isSameVolume
            self.hasTrash = hasTrash
            self.copyItem = copyItem
            self.removeItem = removeItem
            self.trashItem = trashItem
            self.verifyCopy = verifyCopy
        }

        package static let system = Hooks()

        package static func defaultIsSameVolume(_ first: URL, _ second: URL) -> Bool {
            let a = LocalFileMutations.statPath(first.path(percentEncoded: false), followLinks: true)
            let b = LocalFileMutations.statPath(second.path(percentEncoded: false), followLinks: true)
            guard let a, let b else { return true }
            return a.st_dev == b.st_dev
        }

        package static func defaultHasTrash(_ url: URL) -> Bool {
            (try? FileManager.default.url(
                for: .trashDirectory,
                in: .userDomainMask,
                appropriateFor: url,
                create: false
            )) != nil
        }

        package static func defaultCopyItem(_ source: URL, _ destination: URL) throws {
            try FileManager.default.copyItem(at: source, to: destination)
        }

        package static func defaultRemoveItem(_ url: URL) throws {
            try FileManager.default.removeItem(at: url)
        }

        package static func defaultTrashItem(_ url: URL) throws -> URL {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            guard let result = trashed as URL? else {
                throw LocalFileError.system(code: EIO, path: url.path(percentEncoded: false))
            }
            return result
        }

        package static func defaultVerifyCopy(_ source: URL, _ copy: URL) -> Bool {
            LocalFileMutations.verifyCopiedItem(source: source, copy: copy)
        }
    }

    private let hooks: Hooks

    package init(hooks: Hooks = .system) {
        self.hooks = hooks
    }

    package func perform(_ change: FileChange) async -> FileChangeResult {
        performSync(change)
    }

    package func performSync(_ change: FileChange) -> FileChangeResult {
        switch change {
        case .makeFolder(let parent, let name, let onConflict):
            performMakeFolder(parent: parent, name: name, onConflict: onConflict)
        case .rename(let item, let to, let onConflict, let expected):
            performRename(item: item, to: to, onConflict: onConflict, expectedSource: expected)
        case .move(let item, let toFolder, let name, let onConflict, let expected):
            performMove(
                item: item,
                toFolder: toFolder,
                name: name,
                onConflict: onConflict,
                expectedSource: expected
            )
        case .copy(let item, let toFolder, let name, let onConflict):
            performCopy(item: item, toFolder: toFolder, name: name, onConflict: onConflict)
        case .trash(let item, let expected):
            performTrash(item: item, expectedSource: expected)
        case .restoreFromTrash(let trashedItem, let destination, let expectedTrashed):
            performRestoreFromTrash(
                trashedItem: trashedItem,
                to: destination,
                expectedTrashed: expectedTrashed
            )
        case .delete(let item, let expected):
            performDelete(item: item, expectedSource: expected, requireEmpty: false)
        case .deleteEmptyFolder(let item, let expected):
            performDelete(item: item, expectedSource: expected, requireEmpty: true)
        case .upload(let localFile, let toFolder, let name, let onConflict):
            performCopy(item: localFile, toFolder: toFolder, name: name, onConflict: onConflict)
        case .changePermissions(let item, let mode, let previousMode):
            performChangePermissions(item: item, mode: mode, previousMode: previousMode)
        case .sequence(let steps):
            performSequence(steps)
        }
    }

    package func hasTrash(at url: URL) async -> Bool {
        hooks.hasTrash(url)
    }

    package func isSameVolume(_ first: URL, _ second: URL) async -> Bool {
        hooks.isSameVolume(first, second)
    }

    package func listSubfolders(in url: URL) async -> [URL] {
        let canonical = LocalFileListing.canonicalDirectoryURL(for: url)
        guard let listing = try? LocalFileListing.readDirectory(at: canonical) else { return [] }
        return listing.entries.compactMap { entry in
            guard entry.kind == .directory else { return nil }
            let name = String(decoding: entry.name, as: UTF8.self)
            guard !name.hasPrefix(".") else { return nil }
            return LocalFileListing.entryURL(for: entry, in: canonical)
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    package func entry(at url: URL) async -> FileListing.Entry? {
        LocalFileListing.entry(at: url)
    }

    package func stamp(at url: URL) async -> FileStamp? {
        Self.makeStamp(at: url)
    }

    // MARK: - Make Folder

    private func performMakeFolder(parent: URL, name: Data, onConflict: ConflictResolution)
        -> FileChangeResult
    {
        let rawName = String(decoding: name, as: UTF8.self)
        guard let validated = Self.validateName(rawName) else {
            return .refused(reason: "That name cannot be used.")
        }
        let parentURL = LocalFileListing.canonicalDirectoryURL(for: parent)
        guard Self.isDirectory(parentURL) else {
            return .refused(reason: "The containing folder does not exist.")
        }
        var targetURL = parentURL.appendingPathComponent(validated, isDirectory: true)
        if let existing = LocalFileListing.entry(at: targetURL) {
            switch onConflict {
            case .ask:
                return .exists(existing: existing)
            case .skip:
                return .done(undo: nil)
            case .keepBoth:
                targetURL = Self.uniqueAvailableURL(for: targetURL, isDirectory: true)
            case .replace:
                if let refusal = replaceExisting(at: targetURL, isDirectory: true).refusal {
                    return .refused(reason: refusal)
                }
            }
        }
        let path = targetURL.path(percentEncoded: false)
        errno = 0
        guard mkdir(path, 0o755) == 0 else {
            return .refused(reason: LocalFileError.fromErrno(errno, path: path).localizedDescription)
        }
        let createdStamp = Self.makeStamp(at: targetURL)
        return .done(undo: .deleteEmptyFolder(item: targetURL, expectedSource: createdStamp))
    }

    // MARK: - Rename

    private func performRename(
        item: URL,
        to rawNameData: Data,
        onConflict: ConflictResolution,
        expectedSource: FileStamp?
    ) -> FileChangeResult {
        let rawName = String(decoding: rawNameData, as: UTF8.self)
        guard let newName = Self.validateName(rawName) else {
            return .refused(reason: "That name cannot be used.")
        }
        guard let sourceCheck = verifySource(at: item, expected: expectedSource) else {
            return .refused(reason: sourceMismatchMessage(for: item, expected: expectedSource))
        }
        let parent = LocalFileListing.canonicalDirectoryURL(for: item.deletingLastPathComponent())
        let originalName = item.lastPathComponent
        let isDir = sourceCheck.kind == .directory
        var destURL = parent.appendingPathComponent(newName, isDirectory: isDir)

        if originalName == newName {
            return .done(undo: nil)
        }

        let sameInode = Self.sameIdentity(item, destURL)
        var replacedUndo: FileChange?
        if !sameInode, let existing = LocalFileListing.entry(at: destURL) {
            switch onConflict {
            case .ask:
                return .exists(existing: existing)
            case .skip:
                return .done(undo: nil)
            case .keepBoth:
                destURL = Self.uniqueAvailableURL(for: destURL, isDirectory: isDir)
            case .replace:
                let replaced = replaceExisting(at: destURL, isDirectory: existing.kind == .directory)
                if let refusal = replaced.refusal {
                    return .refused(reason: refusal)
                }
                replacedUndo = replaced.restoreUndo
            }
        }

        let srcPath = item.path(percentEncoded: false)
        let dstPath = destURL.path(percentEncoded: false)
        errno = 0
        guard Darwin.rename(srcPath, dstPath) == 0 else {
            let reason = LocalFileError.fromErrno(errno, path: srcPath).localizedDescription
            rollbackReplace(replacedUndo)
            return .refused(reason: reason)
        }

        let movedStamp = Self.makeStamp(at: destURL)
        let primaryUndo = FileChange.rename(
            item: destURL,
            to: Data(originalName.utf8),
            onConflict: .ask,
            expectedSource: movedStamp
        )
        if let replacedUndo {
            return .done(undo: .sequence([primaryUndo, replacedUndo]))
        }
        return .done(undo: primaryUndo)
    }

    // MARK: - Move (same volume atomic rename, cross-volume copy -> verify -> remove original)

    private func performMove(
        item: URL,
        toFolder destFolder: URL,
        name overrideName: Data?,
        onConflict: ConflictResolution,
        expectedSource: FileStamp?
    ) -> FileChangeResult {
        guard let sourceStamp = verifySource(at: item, expected: expectedSource) else {
            return .refused(reason: sourceMismatchMessage(for: item, expected: expectedSource))
        }
        let destFolderURL = LocalFileListing.canonicalDirectoryURL(for: destFolder)
        guard Self.isDirectory(destFolderURL) else {
            return .refused(reason: "The destination folder does not exist.")
        }

        let targetName: String
        if let overrideName {
            guard let validated = Self.validateName(String(decoding: overrideName, as: UTF8.self)) else {
                return .refused(reason: "That name cannot be used.")
            }
            targetName = validated
        } else {
            targetName = item.lastPathComponent
        }

        let isDir = sourceStamp.kind == .directory
        if isDir && Self.isSameOrDescendant(folder: item, targetFolder: destFolderURL) {
            return .refused(
                reason: "A folder cannot be moved into itself or one of its subfolders."
            )
        }

        let sourceParent = LocalFileListing.canonicalDirectoryURL(for: item.deletingLastPathComponent())
        let originalName = item.lastPathComponent
        var destURL = destFolderURL.appendingPathComponent(targetName, isDirectory: isDir)

        if Self.samePath(item, destURL) {
            return .done(undo: nil)
        }

        let sameInode = Self.sameIdentity(item, destURL)
        var replacedUndo: FileChange?
        if !sameInode, let existing = LocalFileListing.entry(at: destURL) {
            switch onConflict {
            case .ask:
                return .exists(existing: existing)
            case .skip:
                return .done(undo: nil)
            case .keepBoth:
                destURL = Self.uniqueAvailableURL(for: destURL, isDirectory: isDir)
            case .replace:
                let replaced = replaceExisting(at: destURL, isDirectory: existing.kind == .directory)
                if let refusal = replaced.refusal {
                    return .refused(reason: refusal)
                }
                replacedUndo = replaced.restoreUndo
            }
        }

        if hooks.isSameVolume(item, destFolderURL) {
            let srcPath = item.path(percentEncoded: false)
            let dstPath = destURL.path(percentEncoded: false)
            errno = 0
            if Darwin.rename(srcPath, dstPath) != 0 {
                let reason = LocalFileError.fromErrno(errno, path: srcPath).localizedDescription
                rollbackReplace(replacedUndo)
                return .refused(reason: reason)
            }
        } else {
            // Cross-volume move: copy completely to a staging sibling, verify, place at destination,
            // and ONLY THEN remove the original.
            let stagingURL = destFolderURL.appendingPathComponent(
                ".browser-move-\(UUID().uuidString)",
                isDirectory: isDir
            )
            do {
                try hooks.copyItem(item, stagingURL)
            } catch {
                try? hooks.removeItem(stagingURL)
                rollbackReplace(replacedUndo)
                return .refused(reason: error.localizedDescription)
            }
            guard hooks.verifyCopy(item, stagingURL) else {
                try? hooks.removeItem(stagingURL)
                rollbackReplace(replacedUndo)
                return .refused(reason: "The copy could not be verified. The original was kept.")
            }
            let stagingPath = stagingURL.path(percentEncoded: false)
            let dstPath = destURL.path(percentEncoded: false)
            errno = 0
            guard Darwin.rename(stagingPath, dstPath) == 0 else {
                let reason = LocalFileError.fromErrno(errno, path: stagingPath).localizedDescription
                try? hooks.removeItem(stagingURL)
                rollbackReplace(replacedUndo)
                return .refused(reason: reason)
            }
            do {
                try hooks.removeItem(item)
            } catch {
                // Destination already holds the verified full copy; report clearly without losing data.
                return .refused(
                    reason:
                        "Copied to destination, but could not remove the original: \(error.localizedDescription)"
                )
            }
        }

        let movedStamp = Self.makeStamp(at: destURL)
        let primaryUndo = FileChange.move(
            item: destURL,
            toFolder: sourceParent,
            name: Data(originalName.utf8),
            onConflict: .ask,
            expectedSource: movedStamp
        )
        if let replacedUndo {
            return .done(undo: .sequence([primaryUndo, replacedUndo]))
        }
        return .done(undo: primaryUndo)
    }

    // MARK: - Copy / Duplicate / Upload

    private func performCopy(
        item: URL,
        toFolder destFolder: URL,
        name overrideName: Data?,
        onConflict: ConflictResolution
    ) -> FileChangeResult {
        guard let sourceStamp = Self.makeStamp(at: item) else {
            return .refused(reason: "“\(item.lastPathComponent)” could not be found.")
        }
        let destFolderURL = LocalFileListing.canonicalDirectoryURL(for: destFolder)
        guard Self.isDirectory(destFolderURL) else {
            return .refused(reason: "The destination folder does not exist.")
        }

        let targetName: String
        if let overrideName {
            guard let validated = Self.validateName(String(decoding: overrideName, as: UTF8.self)) else {
                return .refused(reason: "That name cannot be used.")
            }
            targetName = validated
        } else {
            targetName = item.lastPathComponent
        }

        let isDir = sourceStamp.kind == .directory
        if isDir && Self.isSameOrDescendant(folder: item, targetFolder: destFolderURL) {
            return .refused(
                reason: "A folder cannot be copied into itself or one of its subfolders."
            )
        }

        var destURL = destFolderURL.appendingPathComponent(targetName, isDirectory: isDir)
        var replacedUndo: FileChange?
        if let existing = LocalFileListing.entry(at: destURL) {
            switch onConflict {
            case .ask:
                return .exists(existing: existing)
            case .skip:
                return .done(undo: nil)
            case .keepBoth:
                destURL = Self.uniqueAvailableURL(for: destURL, isDirectory: isDir)
            case .replace:
                if Self.samePath(item, destURL) {
                    return .refused(reason: "An item cannot replace itself.")
                }
                let replaced = replaceExisting(at: destURL, isDirectory: existing.kind == .directory)
                if let refusal = replaced.refusal {
                    return .refused(reason: refusal)
                }
                replacedUndo = replaced.restoreUndo
            }
        }

        do {
            try hooks.copyItem(item, destURL)
        } catch {
            rollbackReplace(replacedUndo)
            return .refused(reason: error.localizedDescription)
        }

        let copyStamp = Self.makeStamp(at: destURL)
        let primaryUndo: FileChange? =
            hooks.hasTrash(destURL)
            ? .trash(item: destURL, expectedSource: copyStamp)
            : .delete(item: destURL, expectedSource: copyStamp)
        if let primaryUndo, let replacedUndo {
            return .done(undo: .sequence([primaryUndo, replacedUndo]))
        }
        return .done(undo: primaryUndo ?? replacedUndo)
    }

    // MARK: - Trash & Restore

    private func performTrash(item: URL, expectedSource: FileStamp?) -> FileChangeResult {
        guard verifySource(at: item, expected: expectedSource) != nil else {
            return .refused(reason: sourceMismatchMessage(for: item, expected: expectedSource))
        }
        guard hooks.hasTrash(item) else {
            return .refused(reason: "This disk does not have a Trash. Delete it permanently instead.")
        }
        do {
            let trashedURL = try hooks.trashItem(item)
            let trashedStamp = Self.makeStamp(at: trashedURL)
            return .done(
                undo: .restoreFromTrash(
                    trashedItem: trashedURL,
                    to: item,
                    expectedTrashed: trashedStamp
                )
            )
        } catch {
            return .refused(reason: error.localizedDescription)
        }
    }

    private func performRestoreFromTrash(
        trashedItem: URL,
        to destination: URL,
        expectedTrashed: FileStamp?
    ) -> FileChangeResult {
        guard verifySource(at: trashedItem, expected: expectedTrashed) != nil else {
            return .refused(
                reason: "“\(destination.lastPathComponent)” is no longer unchanged in the Trash."
            )
        }
        let parent = LocalFileListing.canonicalDirectoryURL(for: destination.deletingLastPathComponent())
        guard Self.isDirectory(parent) else {
            return .refused(reason: "The original folder no longer exists.")
        }
        // Undo MUST NEVER overwrite a newer file sitting at the original location.
        if let existing = LocalFileListing.entry(at: destination) {
            return .exists(existing: existing)
        }
        let moved = performMove(
            item: trashedItem,
            toFolder: parent,
            name: Data(destination.lastPathComponent.utf8),
            onConflict: .ask,
            expectedSource: expectedTrashed
        )
        if case .done = moved {
            let restoredStamp = Self.makeStamp(at: destination)
            return .done(undo: .trash(item: destination, expectedSource: restoredStamp))
        }
        return moved
    }

    // MARK: - Permanent Delete (NOT undoable)

    private func performDelete(item: URL, expectedSource: FileStamp?, requireEmpty: Bool)
        -> FileChangeResult
    {
        guard let stamp = verifySource(at: item, expected: expectedSource) else {
            return .refused(reason: sourceMismatchMessage(for: item, expected: expectedSource))
        }
        if requireEmpty, stamp.kind == .directory,
            let contents = try? FileManager.default.contentsOfDirectory(
                atPath: item.path(percentEncoded: false)
            ),
            !contents.isEmpty
        {
            return .refused(reason: "“\(item.lastPathComponent)” is no longer empty.")
        }
        do {
            try hooks.removeItem(item)
            return .done(undo: nil)
        } catch {
            return .refused(reason: error.localizedDescription)
        }
    }

    // MARK: - Permissions

    private func performChangePermissions(item: URL, mode: UInt16, previousMode: UInt16?)
        -> FileChangeResult
    {
        let path = item.path(percentEncoded: false)
        guard let existing = Self.statPath(path, followLinks: false) else {
            return .refused(reason: "“\(item.lastPathComponent)” could not be found.")
        }
        let oldMode = previousMode ?? UInt16(existing.st_mode & 0o7777)
        let targetMode = mode & 0o7777
        errno = 0
        guard chmod(path, mode_t(targetMode)) == 0 else {
            return .refused(reason: LocalFileError.fromErrno(errno, path: path).localizedDescription)
        }
        return .done(undo: .changePermissions(item: item, mode: oldMode, previousMode: targetMode))
    }

    // MARK: - Sequence

    private func performSequence(_ steps: [FileChange]) -> FileChangeResult {
        var undos: [FileChange] = []
        for step in steps {
            switch performSync(step) {
            case .done(let undo):
                if let undo { undos.append(undo) }
            case .exists(let existing):
                return .exists(existing: existing)
            case .refused(let reason):
                return .refused(reason: reason)
            }
        }
        if undos.isEmpty { return .done(undo: nil) }
        return .done(undo: undos.count == 1 ? undos[0] : .sequence(undos.reversed()))
    }

    // MARK: - Replace Helper

    private func replaceExisting(at url: URL, isDirectory: Bool) -> (
        restoreUndo: FileChange?, refusal: String?
    ) {
        if hooks.hasTrash(url) {
            do {
                let trashedURL = try hooks.trashItem(url)
                let trashedStamp = Self.makeStamp(at: trashedURL)
                return (
                    .restoreFromTrash(trashedItem: trashedURL, to: url, expectedTrashed: trashedStamp),
                    nil
                )
            } catch {
                return (nil, error.localizedDescription)
            }
        }
        do {
            try hooks.removeItem(url)
            return (nil, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func rollbackReplace(_ undo: FileChange?) {
        guard let undo else { return }
        _ = performSync(undo)
    }

    // MARK: - Verification & Naming Helpers

    private func verifySource(at url: URL, expected: FileStamp?) -> FileStamp? {
        guard let current = Self.makeStamp(at: url) else { return nil }
        if let expected, !expected.matches(current) { return nil }
        return current
    }

    private func sourceMismatchMessage(for url: URL, expected: FileStamp?) -> String {
        if LocalFileListing.entry(at: url) == nil {
            return "“\(url.lastPathComponent)” could not be found."
        }
        if expected != nil {
            return "“\(url.lastPathComponent)” has changed since this action."
        }
        return "“\(url.lastPathComponent)” could not be modified."
    }

    /// Finder-style unique sibling name: `notes.md` -> `notes 2.md`, `folder` -> `folder 2`,
    /// `.env` -> `.env 2`.
    package static func uniqueAvailableURL(for desired: URL, isDirectory: Bool) -> URL {
        let parent = LocalFileListing.canonicalDirectoryURL(for: desired.deletingLastPathComponent())
        let fullName = desired.lastPathComponent
        let (stem, ext) = splitName(fullName, isDirectory: isDirectory)
        if LocalFileListing.entry(at: desired) == nil {
            return desired
        }
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            let candidateURL = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
            if LocalFileListing.entry(at: candidateURL) == nil {
                return candidateURL
            }
            counter += 1
        }
    }

    /// Splits a filename into `(stem, extension)` matching Finder's rename & Keep Both selection:
    /// dotfiles (`.gitignore`) and folders keep the whole name as `stem`.
    package static func splitName(_ name: String, isDirectory: Bool) -> (stem: String, ext: String) {
        guard !isDirectory else { return (name, "") }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let afterDot = name.index(after: dot)
        guard afterDot < name.endIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[afterDot...]))
    }

    /// Default new folder name inside `parent`: `untitled folder`, `untitled folder 2`, …
    package static func nextNewFolderName(in parent: URL) -> String {
        let canonical = LocalFileListing.canonicalDirectoryURL(for: parent)
        let base = canonical.appendingPathComponent("untitled folder", isDirectory: true)
        return uniqueAvailableURL(for: base, isDirectory: true).lastPathComponent
    }

    /// Returns true if `targetFolder` is `folder` itself or a descendant inside `folder`.
    package static func isSameOrDescendant(folder: URL, targetFolder: URL) -> Bool {
        let sourceResolved = folder.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let targetResolved = targetFolder.resolvingSymlinksInPath().standardizedFileURL.path(
            percentEncoded: false
        )
        let sourceNorm = sourceResolved.hasSuffix("/") ? sourceResolved : sourceResolved + "/"
        let targetNorm = targetResolved.hasSuffix("/") ? targetResolved : targetResolved + "/"
        if targetNorm == sourceNorm || targetNorm.hasPrefix(sourceNorm) {
            return true
        }
        // Also walk ancestor inodes to catch hard-linked/case-variant paths on APFS.
        guard let sourceStat = statPath(sourceResolved, followLinks: true) else { return false }
        var current = URL(fileURLWithPath: targetResolved, isDirectory: true)
        var visited = Set<String>()
        while true {
            let p = current.path(percentEncoded: false)
            if !visited.insert(p).inserted { break }
            if let s = statPath(p, followLinks: true),
                s.st_dev == sourceStat.st_dev && s.st_ino == sourceStat.st_ino
            {
                return true
            }
            if p == "/" { break }
            let parent = current.deletingLastPathComponent()
            if parent.path(percentEncoded: false) == p { break }
            current = parent
        }
        return false
    }

    package static func makeStamp(at url: URL) -> FileStamp? {
        let path = url.path(percentEncoded: false)
        guard let info = statPath(path, followLinks: false) else { return nil }
        let kind: FileListing.Entry.Kind =
            switch info.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .link
            default: .other
            }
        var identity = Data()
        var dev = info.st_dev.bigEndian
        var ino = info.st_ino.bigEndian
        withUnsafeBytes(of: &dev) { identity.append(contentsOf: $0) }
        withUnsafeBytes(of: &ino) { identity.append(contentsOf: $0) }
        let mtime = Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        return FileStamp(
            identity: identity,
            modified: mtime,
            size: kind == .file ? Int64(info.st_size) : nil,
            kind: kind
        )
    }

    static func statPath(_ path: String, followLinks: Bool) -> stat? {
        var info = stat()
        errno = 0
        let ok = followLinks ? stat(path, &info) == 0 : lstat(path, &info) == 0
        return ok ? info : nil
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let info = statPath(url.path(percentEncoded: false), followLinks: true) else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func sameIdentity(_ first: URL, _ second: URL) -> Bool {
        guard let a = statPath(first.path(percentEncoded: false), followLinks: false),
            let b = statPath(second.path(percentEncoded: false), followLinks: false)
        else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private static func samePath(_ first: URL, _ second: URL) -> Bool {
        let a = first.standardizedFileURL.path(percentEncoded: false)
        let b = second.standardizedFileURL.path(percentEncoded: false)
        let aNorm = a.count > 1 && a.hasSuffix("/") ? String(a.dropLast()) : a
        let bNorm = b.count > 1 && b.hasSuffix("/") ? String(b.dropLast()) : b
        return aNorm == bNorm
    }

    private static func validateName(_ name: String) -> String? {
        let trimmed = name
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/"),
            !trimmed.contains("\0")
        else { return nil }
        return trimmed
    }

    /// Recursively verifies that `copy` matches `source` in kind, file sizes, and directory entries.
    package static func verifyCopiedItem(source: URL, copy: URL) -> Bool {
        guard let srcInfo = statPath(source.path(percentEncoded: false), followLinks: false),
            let dstInfo = statPath(copy.path(percentEncoded: false), followLinks: false)
        else { return false }
        let srcType = srcInfo.st_mode & S_IFMT
        let dstType = dstInfo.st_mode & S_IFMT
        guard srcType == dstType else { return false }
        if srcType == S_IFREG {
            return srcInfo.st_size == dstInfo.st_size
        }
        if srcType == S_IFLNK {
            return true
        }
        if srcType == S_IFDIR {
            let fm = FileManager.default
            guard
                let srcNames = try? fm.contentsOfDirectory(atPath: source.path(percentEncoded: false)),
                let dstNames = try? fm.contentsOfDirectory(atPath: copy.path(percentEncoded: false))
            else { return false }
            let srcSet = Set(srcNames)
            guard srcSet == Set(dstNames) else { return false }
            for name in srcNames {
                if !verifyCopiedItem(
                    source: source.appendingPathComponent(name),
                    copy: copy.appendingPathComponent(name)
                ) {
                    return false
                }
            }
            return true
        }
        return true
    }
}
