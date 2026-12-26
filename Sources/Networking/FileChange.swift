import Foundation

/// How a file change handles an existing item at the destination name.
package enum ConflictResolution: String, Codable, Equatable, Sendable {
    /// Stop and return `.exists(existing:)` so the caller can ask the user.
    case ask
    /// Replace the existing item safely.
    case replace
    /// Choose an unused Finder-style sibling name (`name 2.ext`).
    case keepBoth
    /// Leave the existing item untouched and do nothing.
    case skip
}

/// Lightweight snapshot used to verify that an item has not been modified or replaced
/// before an undo or destructive operation touches it.
package struct FileStamp: Codable, Equatable, Hashable, Sendable {
    package let identity: Data?
    package let modified: Date?
    package let size: Int64?
    package let kind: FileListing.Entry.Kind?

    package init(
        identity: Data? = nil,
        modified: Date? = nil,
        size: Int64? = nil,
        kind: FileListing.Entry.Kind? = nil
    ) {
        self.identity = identity
        self.modified = modified
        self.size = size
        self.kind = kind
    }

    /// Returns true when `other` represents the same unchanged file or directory.
    /// Compares identity when both sides carry it, exact kind, size (for files), and
    /// modification timestamp to sub-millisecond precision.
    package func matches(_ other: FileStamp) -> Bool {
        if let identity, let otherIdentity = other.identity, identity != otherIdentity {
            return false
        }
        if let kind, let otherKind = other.kind, kind != otherKind {
            return false
        }
        if let size, let otherSize = other.size, size != otherSize {
            return false
        }
        if let modified, let otherModified = other.modified {
            if abs(modified.timeIntervalSince(otherModified)) > 0.001 {
                return false
            }
        } else if (modified == nil) != (other.modified == nil) {
            return false
        }
        return true
    }
}

/// Every file mutation represented as a value so it can be queued, inspected, and undone
/// without the view knowing whether the backing place is local, FTP, or SFTP.
package indirect enum FileChange: Codable, Equatable, Sendable {
    case makeFolder(parent: URL, name: Data, onConflict: ConflictResolution = .ask)
    case rename(
        item: URL,
        to: Data,
        onConflict: ConflictResolution = .ask,
        expectedSource: FileStamp? = nil
    )
    case move(
        item: URL,
        toFolder: URL,
        name: Data? = nil,
        onConflict: ConflictResolution = .ask,
        expectedSource: FileStamp? = nil
    )
    case copy(
        item: URL,
        toFolder: URL,
        name: Data? = nil,
        onConflict: ConflictResolution = .ask
    )
    case trash(item: URL, expectedSource: FileStamp? = nil)
    case restoreFromTrash(
        trashedItem: URL,
        to: URL,
        expectedTrashed: FileStamp? = nil
    )
    case delete(item: URL, expectedSource: FileStamp? = nil)
    case deleteEmptyFolder(item: URL, expectedSource: FileStamp? = nil)
    case upload(
        localFile: URL,
        toFolder: URL,
        name: Data? = nil,
        onConflict: ConflictResolution = .ask
    )
    case changePermissions(item: URL, mode: UInt16, previousMode: UInt16? = nil)
    /// Runs sub-changes in order (used for compound undo steps such as replacing or multi-item moves).
    case sequence([FileChange])

    /// Returns a copy of this change with its conflict resolution updated.
    package func withConflictResolution(_ resolution: ConflictResolution) -> FileChange {
        switch self {
        case .makeFolder(let parent, let name, _):
            .makeFolder(parent: parent, name: name, onConflict: resolution)
        case .rename(let item, let to, _, let expected):
            .rename(item: item, to: to, onConflict: resolution, expectedSource: expected)
        case .move(let item, let toFolder, let name, _, let expected):
            .move(
                item: item,
                toFolder: toFolder,
                name: name,
                onConflict: resolution,
                expectedSource: expected
            )
        case .copy(let item, let toFolder, let name, _):
            .copy(item: item, toFolder: toFolder, name: name, onConflict: resolution)
        case .upload(let localFile, let toFolder, let name, _):
            .upload(localFile: localFile, toFolder: toFolder, name: name, onConflict: resolution)
        case .trash, .restoreFromTrash, .delete, .deleteEmptyFolder, .changePermissions:
            self
        case .sequence(let steps):
            .sequence(steps.map { $0.withConflictResolution(resolution) })
        }
    }

    /// True unless this change permanently removes data.
    package var isUndoable: Bool {
        switch self {
        case .delete: false
        case .sequence(let steps): steps.allSatisfy(\.isUndoable)
        default: true
        }
    }

    /// The `FileAction` needed to perform this change.
    package var requiredAction: FileAction {
        switch self {
        case .makeFolder: .newFolder
        case .rename: .rename
        case .move: .move
        case .copy: .duplicate
        case .trash: .trash
        case .restoreFromTrash: .move
        case .delete, .deleteEmptyFolder: .delete
        case .upload: .upload
        case .changePermissions: .changePermissions
        case .sequence(let steps): steps.first?.requiredAction ?? .move
        }
    }

    /// Display verb for conflict sheets and undo titles.
    package var actionVerb: String {
        switch self {
        case .makeFolder: "New folder"
        case .rename: "Rename"
        case .move: "Move"
        case .copy: "Copy"
        case .trash: "Move to Trash"
        case .restoreFromTrash: "Put Back"
        case .delete, .deleteEmptyFolder: "Delete"
        case .upload: "Upload"
        case .changePermissions: "Change Permissions"
        case .sequence(let steps): steps.first?.actionVerb ?? "Change"
        }
    }
}

/// Outcome of attempting a `FileChange`.
package enum FileChangeResult: Equatable, Sendable {
    /// The change completed. `undo` holds the inverse change when undoable.
    case done(undo: FileChange?)
    /// An item already occupies the destination name and `onConflict` was `.ask`.
    case exists(existing: FileListing.Entry)
    /// The change could not be completed, with a user-readable reason (or server message).
    case refused(reason: String)
}

/// Protocol-agnostic backend executed by the native folder view so UI code never inspects
/// whether a folder is on this Mac, FTP, FTPS, or SFTP.
package protocol FileMutationBackend: Sendable {
    func perform(_ change: FileChange) async -> FileChangeResult
    func hasTrash(at url: URL) async -> Bool
    func isSameVolume(_ first: URL, _ second: URL) async -> Bool
    func listSubfolders(in url: URL) async -> [URL]
    func entry(at url: URL) async -> FileListing.Entry?
    func stamp(at url: URL) async -> FileStamp?
    /// Permanently deletes `items` with cooperative stop and progress reporting.
    /// Returns `nil` when the backend prefers per-item `.delete` calls.
    func deleteItems(
        _ items: [URL],
        stopToken: RemoteOperationStopToken?,
        onProgress: (@Sendable (RemoteDeleteProgress) -> Void)?
    ) async -> RemoteDeleteReport?
}

extension FileMutationBackend {
    package func hasTrash(at url: URL) async -> Bool { false }
    package func isSameVolume(_ first: URL, _ second: URL) async -> Bool { true }
    package func listSubfolders(in url: URL) async -> [URL] { [] }
    package func entry(at url: URL) async -> FileListing.Entry? { nil }
    package func stamp(at url: URL) async -> FileStamp? { nil }
    package func deleteItems(
        _ items: [URL],
        stopToken: RemoteOperationStopToken?,
        onProgress: (@Sendable (RemoteDeleteProgress) -> Void)?
    ) async -> RemoteDeleteReport? { nil }
}
