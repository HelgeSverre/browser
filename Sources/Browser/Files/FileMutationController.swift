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
    let allowsReplace: Bool

    init(
        verb: String,
        itemName: String,
        destinationName: String,
        incoming: FileListing.Entry?,
        existing: FileListing.Entry,
        remainingCount: Int,
        allowsReplace: Bool = true
    ) {
        self.verb = verb
        self.itemName = itemName
        self.destinationName = destinationName
        self.incoming = incoming
        self.existing = existing
        self.remainingCount = remainingCount
        self.allowsReplace = allowsReplace
    }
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
    let affectedFolders: [URL]

    init(title: String, change: FileChange, folderURL: URL, affectedFolders: [URL]? = nil) {
        self.title = title
        self.change = change
        self.folderURL = folderURL
        self.affectedFolders = affectedFolders ?? [folderURL]
    }
}

/// Protocol-agnostic coordinator that executes `FileChange` values through a `FileMutationBackend`,
/// tracks the unbounded undo stack, asks the user on every conflict (never silently replacing),
/// checks Trash availability before deleting, and refreshes the owning folder view.
@MainActor
final class FileMutationController {
    var backend: any FileMutationBackend
    var place: FilePlace?
    private(set) var undoStack: [FileUndoEntry] = []
    private(set) var lastUsedDestination: URL?
    private var activeDeleteStop: RemoteOperationStopToken?

    /// UI callbacks wired by `FileBrowserView` (or tests).
    var onConflict: ((FileConflictPrompt) async -> FileConflictDecision)?
    var onConfirmPermanentDelete: ((_ items: [FileListing.Entry]) async -> Bool)?
    var onNotice: ((FileMutationNotice?) -> Void)?
    var onDeleteProgress: ((_ deletedCount: Int, _ currentName: String) -> Void)?
    var onDeleteFinished: (() -> Void)?
    var onRefreshNeeded: ((URL) -> Void)?
    var onRefusalSyncNeeded: ((URL) -> Void)?
    var onDidCreateOrRename: ((_ name: String, _ startRename: Bool) -> Void)?

    init(backend: any FileMutationBackend, place: FilePlace? = nil) {
        self.backend = backend
        self.place = place
    }

    var isDeleting: Bool { activeDeleteStop != nil }

    func stopDelete() {
        activeDeleteStop?.stop()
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
            return Self.childURL(named: folderName, isDirectory: true, in: parent, place: place)
        }
        if let error = outcome.error {
            onRefusalSyncNeeded?(parent)
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return nil
    }

    func nextNewFolderName(in parent: URL) async -> String {
        let existingNames = Set((await backend.listSubfolders(in: parent)).map(\.lastPathComponent))
        let base = "untitled folder"
        if !existingNames.contains(base) {
            let entry = await backend.entry(
                at: Self.childURL(named: base, isDirectory: true, in: parent, place: place)
            )
            if entry == nil { return base }
        }
        var counter = 2
        while true {
            let candidate = "\(base) \(counter)"
            if !existingNames.contains(candidate) {
                let entry = await backend.entry(
                    at: Self.childURL(named: candidate, isDirectory: true, in: parent, place: place)
                )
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
        let itemURL = Self.itemURL(for: item, in: folderURL, place: place)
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
            onRefusalSyncNeeded?(folderURL)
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
        await move(items: entries.map { (entry: $0, directoryURL: sourceFolder) }, to: destinationFolder)
    }

    @discardableResult
    func move(
        items: [(entry: FileListing.Entry, directoryURL: URL)],
        to destinationFolder: URL
    ) async -> Bool {
        let resolved = items.map {
            (url: Self.itemURL(for: $0.entry, in: $0.directoryURL, place: place), entry: $0.entry)
        }
        return await transferItems(
            resolved,
            to: destinationFolder,
            copy: false,
            sourceFolders: Self.uniqueFolders(items.map(\.directoryURL))
        )
    }

    @discardableResult
    func copy(
        entries: [FileListing.Entry],
        from sourceFolder: URL,
        to destinationFolder: URL
    ) async -> Bool {
        await copy(items: entries.map { (entry: $0, directoryURL: sourceFolder) }, to: destinationFolder)
    }

    @discardableResult
    func copy(
        items: [(entry: FileListing.Entry, directoryURL: URL)],
        to destinationFolder: URL
    ) async -> Bool {
        let resolved = items.map {
            (url: Self.itemURL(for: $0.entry, in: $0.directoryURL, place: place), entry: $0.entry)
        }
        return await transferItems(
            resolved,
            to: destinationFolder,
            copy: true,
            sourceFolders: Self.uniqueFolders(items.map(\.directoryURL))
        )
    }

    @discardableResult
    func duplicate(entries: [FileListing.Entry], in folderURL: URL) async -> Bool {
        await duplicate(items: entries.map { (entry: $0, directoryURL: folderURL) })
    }

    @discardableResult
    func duplicate(items: [(entry: FileListing.Entry, directoryURL: URL)]) async -> Bool {
        guard !items.isEmpty else { return false }
        var undos: [FileChange] = []
        var errors: [String] = []
        var succeededFolders: [URL] = []
        var succeededCount = 0

        for item in items {
            let itemURL = Self.itemURL(for: item.entry, in: item.directoryURL, place: place)
            let change = FileChange.copy(
                item: itemURL,
                toFolder: item.directoryURL,
                name: item.entry.name,
                onConflict: .keepBoth
            )
            switch await backend.perform(change) {
            case .done(let undo):
                succeededCount += 1
                succeededFolders.append(item.directoryURL)
                if let undo { undos.append(undo) }
            case .exists:
                errors.append(
                    "Could not find a free name for “\(FileBrowserModel.decodeName(item.entry.name))”."
                )
            case .refused(let reason):
                errors.append(reason)
            }
        }

        let uniqueFolders = Self.uniqueFolders(succeededFolders)
        if !undos.isEmpty {
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(
                FileUndoEntry(
                    title: "Duplicate",
                    change: combined,
                    folderURL: uniqueFolders.first ?? items[0].directoryURL,
                    affectedFolders: uniqueFolders
                )
            )
        }
        if succeededCount > 0 {
            for folder in uniqueFolders { onRefreshNeeded?(folder) }
            let msg =
                succeededCount == 1
                ? "Duplicated “\(FileBrowserModel.decodeName(items[0].entry.name))”"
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
        await trashOrDelete(items: entries.map { (entry: $0, directoryURL: folderURL) })
    }

    /// Moves items across one or more folders to Trash when supported; prompts once before permanent delete.
    @discardableResult
    func trashOrDelete(items: [(entry: FileListing.Entry, directoryURL: URL)]) async -> Bool {
        guard !items.isEmpty else { return false }
        let uniqueSourceFolders = Self.uniqueFolders(items.map(\.directoryURL))
        var folderHasTrash: [String: Bool] = [:]
        for folder in uniqueSourceFolders {
            folderHasTrash[Self.normalizedURLPath(folder)] = await backend.hasTrash(at: folder)
        }
        let trashableItems = items.filter {
            folderHasTrash[Self.normalizedURLPath($0.directoryURL)] == true
        }
        let permanentItems = items.filter {
            folderHasTrash[Self.normalizedURLPath($0.directoryURL)] != true
        }

        if !permanentItems.isEmpty {
            let confirmed = await onConfirmPermanentDelete?(permanentItems.map(\.entry)) ?? false
            guard confirmed else { return false }
            if trashableItems.isEmpty {
                return await deletePermanently(items: permanentItems)
            }
        }

        var undos: [FileChange] = []
        var errors: [String] = []
        var touchedFolders: [URL] = []
        var trashedCount = 0

        for item in trashableItems {
            let itemURL = Self.itemURL(for: item.entry, in: item.directoryURL, place: place)
            let expected = await backend.stamp(at: itemURL)
            switch await backend.perform(.trash(item: itemURL, expectedSource: expected)) {
            case .done(let undo):
                trashedCount += 1
                touchedFolders.append(item.directoryURL)
                if let undo { undos.append(undo) }
            case .exists:
                errors.append("Could not move “\(FileBrowserModel.decodeName(item.entry.name))” to Trash.")
            case .refused(let reason):
                errors.append(reason)
            }
        }

        var permanentSucceeded = true
        if !permanentItems.isEmpty {
            permanentSucceeded = await deletePermanently(items: permanentItems)
        }

        let uniqueTouched = Self.uniqueFolders(touchedFolders)
        if !undos.isEmpty {
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(
                FileUndoEntry(
                    title: "Move to Trash",
                    change: combined,
                    folderURL: uniqueTouched.first ?? items[0].directoryURL,
                    affectedFolders: uniqueTouched
                )
            )
        }
        if trashedCount > 0 {
            for folder in uniqueTouched { onRefreshNeeded?(folder) }
            let msg =
                trashedCount == 1
                ? "Moved “\(FileBrowserModel.decodeName(trashableItems[0].entry.name))” to Trash"
                : "Moved \(trashedCount) items to Trash"
            onNotice?(
                FileMutationNotice(
                    message: errors.first ?? msg,
                    isError: !errors.isEmpty,
                    offersUndo: !undos.isEmpty && errors.isEmpty && permanentItems.isEmpty
                )
            )
            return errors.isEmpty && permanentSucceeded
        }
        if let error = errors.first {
            onNotice?(FileMutationNotice(message: error, isError: true, offersUndo: false))
        }
        return false
    }

    @discardableResult
    func deletePermanently(entries: [FileListing.Entry], in folderURL: URL) async -> Bool {
        await deletePermanently(items: entries.map { (entry: $0, directoryURL: folderURL) })
    }

    @discardableResult
    func deletePermanently(items: [(entry: FileListing.Entry, directoryURL: URL)]) async -> Bool {
        guard !items.isEmpty else { return false }
        let itemURLs = items.map { Self.itemURL(for: $0.entry, in: $0.directoryURL, place: place) }
        let sourceFolders = Self.uniqueFolders(items.map(\.directoryURL))
        let token = RemoteOperationStopToken()
        activeDeleteStop = token
        defer {
            activeDeleteStop = nil
            onDeleteFinished?()
        }

        if let report = await backend.deleteItems(
            itemURLs,
            stopToken: token,
            onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.onDeleteProgress?(progress.deletedCount, progress.currentName)
                }
            }
        ) {
            if report.deletedCount > 0 {
                for folder in sourceFolders { onRefreshNeeded?(folder) }
            }
            if !report.failures.isEmpty {
                for folder in sourceFolders { onRefusalSyncNeeded?(folder) }
            }
            if report.succeeded {
                let msg =
                    items.count == 1
                    ? "Deleted “\(FileBrowserModel.decodeName(items[0].entry.name))”"
                    : "Deleted \(items.count) items"
                onNotice?(FileMutationNotice(message: msg, isError: false, offersUndo: false))
                return true
            }
            onNotice?(
                FileMutationNotice(message: report.summaryMessage, isError: true, offersUndo: false)
            )
            return false
        }

        var errors: [String] = []
        var deletedFolders: [URL] = []
        var deletedCount = 0

        for (item, itemURL) in zip(items, itemURLs) {
            let expected = await backend.stamp(at: itemURL)
            switch await backend.perform(.delete(item: itemURL, expectedSource: expected)) {
            case .done:
                deletedCount += 1
                deletedFolders.append(item.directoryURL)
            case .exists:
                errors.append("Could not delete “\(itemURL.lastPathComponent)”.")
            case .refused(let reason):
                errors.append(reason)
            }
        }

        if deletedCount > 0 {
            for folder in Self.uniqueFolders(deletedFolders) { onRefreshNeeded?(folder) }
            let msg =
                deletedCount == 1
                ? "Deleted “\(FileBrowserModel.decodeName(items[0].entry.name))”"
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
        let itemURL = Self.itemURL(for: entry, in: folderURL, place: place)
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
            onRefusalSyncNeeded?(folderURL)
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
            sourceFolders: [currentFolderURL]
        )
    }

    private func transferItems(
        _ items: [(url: URL, entry: FileListing.Entry?)],
        to destinationFolder: URL,
        copy: Bool,
        sourceFolders: [URL]
    ) async -> Bool {
        guard !items.isEmpty else { return false }
        let uniqueSources = Self.uniqueFolders(sourceFolders)
        let primarySource = uniqueSources.first ?? destinationFolder
        var stickyResolution: ConflictResolution?
        var undos: [FileChange] = []
        var errors: [String] = []
        var mutatedCount = 0

        for (index, item) in items.enumerated() {
            let remaining = items.count - index - 1
            let name = item.entry.map { FileBrowserModel.decodeName($0.name) } ?? item.url.lastPathComponent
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

        let affectedFolders = Self.uniqueFolders(uniqueSources + [destinationFolder])
        if !undos.isEmpty {
            lastUsedDestination = destinationFolder
            let verb = copy ? "Copy" : "Move"
            let combined: FileChange = undos.count == 1 ? undos[0] : .sequence(undos.reversed())
            undoStack.append(
                FileUndoEntry(
                    title: verb,
                    change: combined,
                    folderURL: primarySource,
                    affectedFolders: affectedFolders
                )
            )
        }
        if mutatedCount > 0 {
            for folder in affectedFolders { onRefreshNeeded?(folder) }
            let verb = copy ? "Copied" : "Moved"
            let destName = Self.folderLabel(for: destinationFolder, place: place)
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
            for folder in uniqueSources { onRefusalSyncNeeded?(folder) }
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
            for folder in Self.uniqueFolders(entry.affectedFolders) {
                onRefreshNeeded?(folder)
            }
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
        let parent: URL?
        if let place {
            parent = place.parentURL(of: currentFolder)
        } else if currentFolder.isFileURL {
            let candidate = currentFolder.deletingLastPathComponent()
            parent =
                candidate.path(percentEncoded: false) != currentFolder.path(percentEncoded: false)
                ? candidate : nil
        } else {
            parent = nil
        }
        let currentPath = Self.normalizedURLPath(currentFolder)
        let lastUsedPath = lastUsedDestination.map(Self.normalizedURLPath)

        var rows: [FileDestinationRow] = []

        func isInvalidTarget(_ url: URL) -> Bool {
            let candidatePath = Self.normalizedURLPath(url)
            for source in disablingSources {
                let srcPath = Self.normalizedURLPath(source)
                let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
                let candPrefix = candidatePath.hasSuffix("/") ? candidatePath : candidatePath + "/"
                if candPrefix == srcPrefix || candPrefix.hasPrefix(srcPrefix) {
                    return true
                }
            }
            return false
        }

        if let parent {
            let parentName = Self.folderLabel(for: parent, place: place)
            rows.append(
                FileDestinationRow(
                    url: parent,
                    name: parentName,
                    depth: 0,
                    badge: Self.normalizedURLPath(parent) == lastUsedPath ? "Used last" : nil,
                    isDisabled: isInvalidTarget(parent)
                )
            )
        }

        let currentDepth = parent == nil ? 0 : 1
        rows.append(
            FileDestinationRow(
                url: currentFolder,
                name: Self.folderLabel(for: currentFolder, place: place),
                depth: currentDepth,
                badge: "Here now",
                isDisabled: true
            )
        )

        let children = await backend.listSubfolders(in: currentFolder)
        for child in children {
            let childPath = Self.normalizedURLPath(child)
            let badge: String? = childPath == lastUsedPath ? "Used last" : nil
            rows.append(
                FileDestinationRow(
                    url: child,
                    name: Self.folderLabel(for: child, place: place),
                    depth: currentDepth + 1,
                    badge: badge,
                    isDisabled: isInvalidTarget(child)
                )
            )
        }

        if let parent {
            let siblings = await backend.listSubfolders(in: parent)
            for sibling in siblings where Self.normalizedURLPath(sibling) != currentPath {
                let sibPath = Self.normalizedURLPath(sibling)
                let badge: String? = sibPath == lastUsedPath ? "Used last" : nil
                rows.append(
                    FileDestinationRow(
                        url: sibling,
                        name: Self.folderLabel(for: sibling, place: place),
                        depth: currentDepth,
                        badge: badge,
                        isDisabled: isInvalidTarget(sibling)
                    )
                )
            }
        }

        // If user typed a literal path starting with / or ~, offer it directly when valid.
        let rawQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocal = place?.isLocal ?? currentFolder.isFileURL
        if rawQuery.hasPrefix("/") || (isLocal && rawQuery.hasPrefix("~")) {
            let typedURL: URL? =
                if let place {
                    place.directoryURL(atPath: rawQuery)
                } else if isLocal {
                    URL(fileURLWithPath: (rawQuery as NSString).expandingTildeInPath, isDirectory: true)
                } else {
                    nil
                }
            if let typedURL, let entry = await backend.entry(at: typedURL), entry.kind == .directory {
                let typedPath = Self.normalizedURLPath(typedURL)
                return [
                    FileDestinationRow(
                        url: typedURL,
                        name: Self.folderLabel(for: typedURL, place: place),
                        depth: 0,
                        badge: typedPath == currentPath ? "Here now" : nil,
                        isDisabled: typedPath == currentPath || isInvalidTarget(typedURL)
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
                destinationName: Self.folderLabel(for: destinationFolder, place: place),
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

    static func itemURL(for entry: FileListing.Entry, in folderURL: URL, place: FilePlace?) -> URL {
        if let resolved = place?.entryURL(for: entry, in: folderURL) {
            return resolved
        }
        let name = FileBrowserModel.decodeName(entry.name)
        return childURL(named: name, isDirectory: entry.kind == .directory, in: folderURL, place: place)
    }

    static func childURL(
        named name: String,
        isDirectory: Bool,
        in folderURL: URL,
        place: FilePlace?
    ) -> URL {
        let synthetic = FileListing.Entry(
            name: Data(name.utf8),
            kind: isDirectory ? .directory : .file
        )
        if let resolved = place?.entryURL(for: synthetic, in: folderURL) {
            return resolved
        }
        return folderURL.appendingPathComponent(name, isDirectory: isDirectory)
    }

    static func folderLabel(for url: URL, place: FilePlace?) -> String {
        if let place, let label = place.breadcrumbs(for: url).last?.label, !label.isEmpty {
            return label
        }
        let last = url.lastPathComponent
        return last.isEmpty ? "/" : last
    }

    static func normalizedURLPath(_ url: URL) -> String {
        let raw =
            url.isFileURL
            ? url.standardizedFileURL.path(percentEncoded: false)
            : url.absoluteString
        return raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    static func uniqueFolders(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        result.reserveCapacity(urls.count)
        for url in urls {
            let key = normalizedURLPath(url)
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }
}
