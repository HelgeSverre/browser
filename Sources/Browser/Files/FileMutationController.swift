import AppKit
import Foundation
import Networking

/// User's choice when a destination name already exists.
enum FileConflictDecision: Equatable, Sendable {
    case replace(applyToAll: Bool)
    case keepBoth(applyToAll: Bool)
    case skip(applyToAll: Bool)
    case cancel

    var resolution: ConflictResolution? {
        switch self {
        case .replace: .replace
        case .keepBoth: .keepBoth
        case .skip: .skip
        case .cancel: nil
        }
    }

    var applyToAll: Bool {
        switch self {
        case .replace(let all), .keepBoth(let all), .skip(let all): all
        case .cancel: false
        }
    }
}

/// Request presented to the UI when a name collision occurs.
struct FileConflictPrompt: Sendable {
    let verb: String
    let itemName: String
    let destinationName: String
    let incoming: FileListing.Entry?
    let existing: FileListing.Entry
    let remainingCount: Int
}

/// Notification shown inline in the folder view after a change or refusal.
struct FileMutationNotice: Equatable, Sendable {
    let message: String
    let isError: Bool
    let offersUndo: Bool
}

/// Folder row metadata shown in the Move To / Copy To chooser.
struct FileDestinationRow: Equatable, Sendable {
    let url: URL
    let name: String
    let depth: Int
    let badge: String?
    let isDisabled: Bool
}

/// Undo stack entry stored by `FileMutationController`.
struct FileUndoEntry: Equatable, Sendable {
    let title: String
    let change: FileChange
    let folderURL: URL
}

/// Protocol-agnostic coordinator that executes `FileChange` values through a `FileMutationBackend`,
/// tracks the unbounded undo stack, asks the user on every conflict (never silently replacing),
/// checks Trash availability before deleting, and refreshes the owning folder view.
@MainActor
final class FileMutationController {
    var backend: any FileMutationBackend
    private(set) var undoStack: [FileUndoEntry] = []
    private(set) var lastUsedDestination: URL?

    /// UI callbacks wired by `FileBrowserView` (or tests).
    var onConflict: ((FileConflictPrompt) async -> FileConflictDecision)?
    var onConfirmPermanentDelete: ((_ items: [FileListing.Entry]) async -> Bool)?
    var onNotice: ((FileMutationNotice?) -> Void)?
    var onRefreshNeeded: ((URL) -> Void)?
    var onDidCreateOrRename: ((_ name: String, _ startRename: Bool) -> Void)?

    init(backend: any FileMutationBackend) {
        self.backend = backend
    }

    var canUndo: Bool { !undoStack.isEmpty }

    var undoMenuTitle: String {
        guard let last = undoStack.last else { return "Undo" }
        return "Undo \(last.title)"
    }

    // MARK: - Single Operations

    @discardableResult
    func makeFolder(in parent: URL, name: String? = nil, startRename: Bool = true) async -> URL? {
        let folderName: String
        if let name {
            folderName = name
        } else {
            folderName = await nextNewFolderName(in: parent)
        }
        let change = FileChange.makeFolder(
            parent: parent,
            name: Data(folderName.utf8),
            onConflict: .ask
        )
        let outcome = await executeWithConflictLoop(
            change: change,
            itemName: folderName,
            destinationFolder: parent,
            incomingEntry: nil,
            remainingCount: 0,
            stickyResolution: nil
        )
        if let undo = outcome.undo {
            undoStack.append(FileUndoEntry(title: "New folder", change: undo, folderURL: parent))
        }
        if outcome.succeeded {
            onRefreshNeeded?(parent)
            if startRename {
                onDidCreateOrRename?(folderName, true)
            }
            return parent.appendingPathComponent(folderName, isDirectory: true)
        }
        if let error = outcome.error {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return nil
    }

    func nextNewFolderName(in parent: URL) async -> String {
        let existingNames = Set((await backend.listSubfolders(in: parent)).map(\.lastPathComponent))
        let base = "untitled folder"
        if !existingNames.contains(base) {
            let entry = await backend.entry(at: parent.appendingPathComponent(base))
            if entry == nil { return base }
        }
        var counter = 2
        while true {
            let candidate = "\(base) \(counter)"
            if !existingNames.contains(candidate) {
                let entry = await backend.entry(at: parent.appendingPathComponent(candidate))
                if entry == nil { return candidate }
            }
            counter += 1
        }
    }

    @discardableResult
    func rename(item: FileListing.Entry, in folderURL: URL, to newName: String) async -> Bool {
        let currentName = FileBrowserModel.decodeName(item.name)
        let trimmed = newName.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, trimmed != currentName else { return false }
        let itemURL = Self.itemURL(for: item, in: folderURL)
        let expected = await backend.stamp(at: itemURL)
        let change = FileChange.rename(
            item: itemURL,
            to: Data(trimmed.utf8),
            onConflict: .ask,
            expectedSource: expected
        )
        let outcome = await executeWithConflictLoop(
            change: change,
            itemName: trimmed,
            destinationFolder: folderURL,
            incomingEntry: item,
            remainingCount: 0,
            stickyResolution: nil
        )
        if let undo = outcome.undo {
            undoStack.append(FileUndoEntry(title: "Rename", change: undo, folderURL: folderURL))
        }
        if outcome.succeeded {
            onRefreshNeeded?(folderURL)
            if outcome.didMutate {
                onNotice?(
                    FileMutationNotice(
                        message: "Renamed “\(currentName)” to “\(trimmed)”",
                        isError: false,
                        offersUndo: outcome.undo != nil
                    )
                )
            }
            return true
        }
        if let error = outcome.error {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return false
    }

    @discardableResult
    func move(
        entries: [FileListing.Entry],
        from sourceFolder: URL,
        to destinationFolder: URL
    ) async -> Bool {
        let items = entries.map { (url: Self.itemURL(for: $0, in: sourceFolder), entry: $0) }
        return await transferItems(items, to: destinationFolder, copy: false, sourceFolder: sourceFolder)
    }

    @discardableResult
    func copy(
        entries: [FileListing.Entry],
        from sourceFolder: URL,
        to destinationFolder: URL
    ) async -> Bool {
        let items = entries.map { (url: Self.itemURL(for: $0, in: sourceFolder), entry: $0) }
        return await transferItems(items, to: destinationFolder, copy: true, sourceFolder: sourceFolder)
    }

    @discardableResult
    func duplicate(entries: [FileListing.Entry], in folderURL: URL) async -> Bool {
        guard !entries.isEmpty else { return false }
        var undos: [FileChange] = []
        var errors: [String] = []
        var succeededCount = 0

        for entry in entries {
            let itemURL = Self.itemURL(for: entry, in: folderURL)
            let change = FileChange.copy(
                item: itemURL,
                toFolder: folderURL,
                name: entry.name,
                onConflict: .keepBoth
            )
            switch await backend.perform(change) {
            case .done(let undo):
                succeededCount += 1
                if let undo { undos.append(undo) }
            case .exists:
                errors.append("Could not find a free name for “\(FileBrowserModel.decodeName(entry.name))”.")
            case .refused(let reason):
                errors.append(reason)
            }
        }

        if !undos.isEmpty {
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(FileUndoEntry(title: "Duplicate", change: combined, folderURL: folderURL))
        }
        if succeededCount > 0 {
            onRefreshNeeded?(folderURL)
            let msg =
                succeededCount == 1
                ? "Duplicated “\(FileBrowserModel.decodeName(entries[0].name))”"
                : "Duplicated \(succeededCount) items"
            onNotice?(
                FileMutationNotice(
                    message: errors.first ?? msg,
                    isError: !errors.isEmpty,
                    offersUndo: !undos.isEmpty && errors.isEmpty
                )
            )
            return errors.isEmpty
        }
        if let error = errors.first {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return false
    }

    /// Moves items to Trash when the volume supports it; otherwise prompts before permanent delete.
    @discardableResult
    func trashOrDelete(entries: [FileListing.Entry], in folderURL: URL) async -> Bool {
        guard !entries.isEmpty else { return false }
        let hasTrash = await backend.hasTrash(at: folderURL)
        if !hasTrash {
            let confirmed = await onConfirmPermanentDelete?(entries) ?? false
            guard confirmed else { return false }
            return await deletePermanently(entries: entries, in: folderURL)
        }

        var undos: [FileChange] = []
        var errors: [String] = []
        var trashedCount = 0

        for entry in entries {
            let itemURL = Self.itemURL(for: entry, in: folderURL)
            let expected = await backend.stamp(at: itemURL)
            switch await backend.perform(.trash(item: itemURL, expectedSource: expected)) {
            case .done(let undo):
                trashedCount += 1
                if let undo { undos.append(undo) }
            case .exists:
                errors.append("Could not move “\(FileBrowserModel.decodeName(entry.name))” to Trash.")
            case .refused(let reason):
                errors.append(reason)
            }
        }

        if !undos.isEmpty {
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(
                FileUndoEntry(title: "Move to Trash", change: combined, folderURL: folderURL)
            )
        }
        if trashedCount > 0 {
            onRefreshNeeded?(folderURL)
            let msg =
                trashedCount == 1
                ? "Moved “\(FileBrowserModel.decodeName(entries[0].name))” to Trash"
                : "Moved \(trashedCount) items to Trash"
            onNotice?(
                FileMutationNotice(
                    message: errors.first ?? msg,
                    isError: !errors.isEmpty,
                    offersUndo: !undos.isEmpty && errors.isEmpty
                )
            )
            return errors.isEmpty
        }
        if let error = errors.first {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return false
    }

    @discardableResult
    func deletePermanently(entries: [FileListing.Entry], in folderURL: URL) async -> Bool {
        guard !entries.isEmpty else { return false }
        var errors: [String] = []
        var deletedCount = 0

        for entry in entries {
            let itemURL = Self.itemURL(for: entry, in: folderURL)
            let expected = await backend.stamp(at: itemURL)
            switch await backend.perform(.delete(item: itemURL, expectedSource: expected)) {
            case .done:
                deletedCount += 1
            case .exists:
                errors.append("Could not delete “\(FileBrowserModel.decodeName(entry.name))”.")
            case .refused(let reason):
                errors.append(reason)
            }
        }

        if deletedCount > 0 {
            onRefreshNeeded?(folderURL)
            let msg =
                deletedCount == 1
                ? "Deleted “\(FileBrowserModel.decodeName(entries[0].name))”"
                : "Deleted \(deletedCount) items"
            onNotice?(
                FileMutationNotice(
                    message: errors.first ?? msg,
                    isError: !errors.isEmpty,
                    offersUndo: false
                )
            )
            return errors.isEmpty
        }
        if let error = errors.first {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return false
    }

    @discardableResult
    func changePermissions(
        of entry: FileListing.Entry,
        in folderURL: URL,
        to mode: UInt16
    ) async -> Bool {
        let itemURL = Self.itemURL(for: entry, in: folderURL)
        let change = FileChange.changePermissions(item: itemURL, mode: mode, previousMode: entry.mode)
        switch await backend.perform(change) {
        case .done(let undo):
            if let undo {
                undoStack.append(
                    FileUndoEntry(title: "Change Permissions", change: undo, folderURL: folderURL)
                )
            }
            onRefreshNeeded?(folderURL)
            onNotice?(
                FileMutationNotice(
                    message: String(format: "Changed permissions to %04o", mode & 0o7777),
                    isError: false,
                    offersUndo: undo != nil
                )
            )
            return true
        case .exists:
            return false
        case .refused(let reason):
            onNotice?(FileMutationNotice(message: reason, isError: true, offersUndo: false))
            return false
        }
    }

    /// Moves or copies arbitrary local file URLs (from drag & drop or pasteboard) into `destinationFolder`.
    @discardableResult
    func transferURLs(
        _ urls: [URL],
        to destinationFolder: URL,
        copy: Bool,
        currentFolderURL: URL
    ) async -> Bool {
        var items: [(url: URL, entry: FileListing.Entry?)] = []
        items.reserveCapacity(urls.count)
        for url in urls {
            let entry = await backend.entry(at: url)
            items.append((url, entry))
        }
        return await transferItems(
            items,
            to: destinationFolder,
            copy: copy,
            sourceFolder: currentFolderURL
        )
    }

    private func transferItems(
        _ items: [(url: URL, entry: FileListing.Entry?)],
        to destinationFolder: URL,
        copy: Bool,
        sourceFolder: URL
    ) async -> Bool {
        guard !items.isEmpty else { return false }
        var stickyResolution: ConflictResolution?
        var undos: [FileChange] = []
        var errors: [String] = []
        var mutatedCount = 0

        for (index, item) in items.enumerated() {
            let remaining = items.count - index - 1
            let name = item.url.lastPathComponent
            let change: FileChange
            if copy {
                change = .copy(
                    item: item.url,
                    toFolder: destinationFolder,
                    name: Data(name.utf8),
                    onConflict: stickyResolution ?? .ask
                )
            } else {
                let expected = await backend.stamp(at: item.url)
                change = .move(
                    item: item.url,
                    toFolder: destinationFolder,
                    name: Data(name.utf8),
                    onConflict: stickyResolution ?? .ask,
                    expectedSource: expected
                )
            }

            let outcome = await executeWithConflictLoop(
                change: change,
                itemName: name,
                destinationFolder: destinationFolder,
                incomingEntry: item.entry,
                remainingCount: remaining,
                stickyResolution: stickyResolution
            )
            if outcome.applyToAll, let chosen = outcome.chosenResolution {
                stickyResolution = chosen
            }
            if let undo = outcome.undo { undos.append(undo) }
            if outcome.didMutate { mutatedCount += 1 }
            if let error = outcome.error { errors.append(error) }
            if outcome.cancelled { break }
        }

        if !undos.isEmpty {
            lastUsedDestination = destinationFolder
            let verb = copy ? "Copy" : "Move"
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(FileUndoEntry(title: verb, change: combined, folderURL: sourceFolder))
        }
        if mutatedCount > 0 {
            onRefreshNeeded?(sourceFolder)
            if destinationFolder != sourceFolder {
                onRefreshNeeded?(destinationFolder)
            }
            let verb = copy ? "Copied" : "Moved"
            let destName = destinationFolder.lastPathComponent
            let summary =
                mutatedCount == 1
                ? "\(verb) 1 item to \(destName)"
                : "\(verb) \(mutatedCount) items to \(destName)"
            onNotice?(
                FileMutationNotice(
                    message: errors.first ?? summary,
                    isError: !errors.isEmpty,
                    offersUndo: !undos.isEmpty && errors.isEmpty
                )
            )
        } else if let error = errors.first {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return errors.isEmpty
    }

    // MARK: - Undo

    @discardableResult
    func undo() async -> Bool {
        guard let entry = undoStack.popLast() else { return false }
        switch await backend.perform(entry.change) {
        case .done:
            onRefreshNeeded?(entry.folderURL)
            onNotice?(
                FileMutationNotice(
                    message: "Undid \(entry.title)",
                    isError: false,
                    offersUndo: false
                )
            )
            return true
        case .exists(let existing):
            let name = FileBrowserModel.decodeName(existing.name)
            onNotice?(
                FileMutationNotice(
                    message: "Could not undo \(entry.title): a newer “\(name)” is already there.",
                    isError: true,
                    offersUndo: false
                )
            )
            return false
        case .refused(let reason):
            onNotice?(
                FileMutationNotice(
                    message: "Could not undo \(entry.title): \(reason)",
                    isError: true,
                    offersUndo: false
                )
            )
            return false
        }
    }

    // MARK: - Move/Copy Destination Tree

    func destinationRows(
        around currentFolder: URL,
        searchQuery: String,
        disablingSources: [URL]
    ) async -> [FileDestinationRow] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parent = currentFolder.deletingLastPathComponent()
        let hasParent = parent.path(percentEncoded: false) != currentFolder.path(percentEncoded: false)
        let currentPath = Self.normalizedPath(currentFolder)
        let lastUsedPath = lastUsedDestination.map(Self.normalizedPath)

        var rows: [FileDestinationRow] = []

        func isInvalidTarget(_ url: URL) -> Bool {
            let candidatePath = Self.normalizedPath(url)
            for source in disablingSources {
                let srcPath = Self.normalizedPath(source)
                let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
                let candPrefix = candidatePath.hasSuffix("/") ? candidatePath : candidatePath + "/"
                if candPrefix == srcPrefix || candPrefix.hasPrefix(srcPrefix) {
                    return true
                }
            }
            return false
        }

        if hasParent {
            let parentName = parent.lastPathComponent.isEmpty ? "/" : parent.lastPathComponent
            rows.append(
                FileDestinationRow(
                    url: parent,
                    name: parentName,
                    depth: 0,
                    badge: Self.normalizedPath(parent) == lastUsedPath ? "Used last" : nil,
                    isDisabled: isInvalidTarget(parent)
                )
            )
        }

        let currentDepth = hasParent ? 1 : 0
        rows.append(
            FileDestinationRow(
                url: currentFolder,
                name: currentFolder.lastPathComponent.isEmpty ? "/" : currentFolder.lastPathComponent,
                depth: currentDepth,
                badge: "Here now",
                isDisabled: true
            )
        )

        let children = await backend.listSubfolders(in: currentFolder)
        for child in children {
            let childPath = Self.normalizedPath(child)
            let badge: String? = childPath == lastUsedPath ? "Used last" : nil
            rows.append(
                FileDestinationRow(
                    url: child,
                    name: child.lastPathComponent,
                    depth: currentDepth + 1,
                    badge: badge,
                    isDisabled: isInvalidTarget(child)
                )
            )
        }

        if hasParent {
            let siblings = await backend.listSubfolders(in: parent)
            for sibling in siblings where Self.normalizedPath(sibling) != currentPath {
                let sibPath = Self.normalizedPath(sibling)
                let badge: String? = sibPath == lastUsedPath ? "Used last" : nil
                rows.append(
                    FileDestinationRow(
                        url: sibling,
                        name: sibling.lastPathComponent,
                        depth: currentDepth,
                        badge: badge,
                        isDisabled: isInvalidTarget(sibling)
                    )
                )
            }
        }

        // If user typed a literal path starting with / or ~, offer it directly when valid.
        let rawQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawQuery.hasPrefix("/") || rawQuery.hasPrefix("~") {
            let expanded = (rawQuery as NSString).expandingTildeInPath
            let typedURL = URL(fileURLWithPath: expanded, isDirectory: true)
            if let entry = await backend.entry(at: typedURL), entry.kind == .directory {
                return [
                    FileDestinationRow(
                        url: typedURL,
                        name: typedURL.lastPathComponent.isEmpty ? "/" : typedURL.lastPathComponent,
                        depth: 0,
                        badge: Self.normalizedPath(typedURL) == currentPath ? "Here now" : nil,
                        isDisabled: Self.normalizedPath(typedURL) == currentPath || isInvalidTarget(typedURL)
                    )
                ]
            }
        }

        guard !query.isEmpty else { return rows }
        return rows.filter { $0.name.lowercased().contains(query) }
    }

    // MARK: - Conflict Loop

    private struct ExecutionOutcome {
        var succeeded = false
        var didMutate = false
        var cancelled = false
        var undo: FileChange?
        var error: String?
        var chosenResolution: ConflictResolution?
        var applyToAll = false
    }

    private func executeWithConflictLoop(
        change: FileChange,
        itemName: String,
        destinationFolder: URL,
        incomingEntry: FileListing.Entry?,
        remainingCount: Int,
        stickyResolution: ConflictResolution?
    ) async -> ExecutionOutcome {
        var currentChange =
            stickyResolution.map { change.withConflictResolution($0) } ?? change
        var outcome = ExecutionOutcome(chosenResolution: stickyResolution)

        switch await backend.perform(currentChange) {
        case .done(let undo):
            outcome.succeeded = true
            outcome.didMutate = (stickyResolution != .skip)
            outcome.undo = undo
            return outcome

        case .refused(let reason):
            outcome.error = reason
            return outcome

        case .exists(let existing):
            guard let onConflict else {
                outcome.error = "“\(itemName)” already exists."
                return outcome
            }
            let prompt = FileConflictPrompt(
                verb: change.actionVerb,
                itemName: itemName,
                destinationName: destinationFolder.lastPathComponent,
                incoming: incomingEntry,
                existing: existing,
                remainingCount: remainingCount
            )
            let decision = await onConflict(prompt)
            guard let resolution = decision.resolution else {
                outcome.cancelled = true
                return outcome
            }
            outcome.chosenResolution = resolution
            outcome.applyToAll = decision.applyToAll
            if resolution == .skip {
                outcome.succeeded = true
                outcome.didMutate = false
                return outcome
            }
            currentChange = change.withConflictResolution(resolution)
            switch await backend.perform(currentChange) {
            case .done(let undo):
                outcome.succeeded = true
                outcome.didMutate = true
                outcome.undo = undo
                return outcome
            case .exists:
                outcome.error = "“\(itemName)” already exists."
                return outcome
            case .refused(let reason):
                outcome.error = reason
                return outcome
            }
        }
    }

    // MARK: - Pasteboard Helpers

    static func writeFileURLs(_ urls: [URL], to pasteboard: NSPasteboard) {
        guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    static func readFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
    }

    private static func itemURL(for entry: FileListing.Entry, in folderURL: URL) -> URL {
        let dirPath = folderURL.path(percentEncoded: false)
        let base = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        let name = FileBrowserModel.decodeName(entry.name)
        return URL(fileURLWithPath: base + name, isDirectory: entry.kind == .directory)
    }

    private static func normalizedPath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path(percentEncoded: false)
        return p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
    }
}
