import AppKit
import Foundation
import Interface
import Networking

/// The folder state currently hosted by a tab in place of a web viewport.
enum FileFolderState: Equatable, Sendable {
    case loaded(url: URL, listing: FileListing)
    case connectionLost(url: URL, previous: FileListing?, host: String, message: String?)
    case macOSPrivate(url: URL, folderName: String)
    case refused(
        url: URL,
        place: FilePlace?,
        folderName: String,
        parentURL: URL?,
        parentName: String?,
        message: String?
    )
    case error(url: URL, place: FilePlace?, folderName: String, message: String)

    var url: URL {
        switch self {
        case .loaded(let url, _),
            .connectionLost(let url, _, _, _),
            .macOSPrivate(let url, _),
            .refused(let url, _, _, _, _, _),
            .error(let url, _, _, _):
            url
        }
    }

    var listing: FileListing? {
        switch self {
        case .loaded(_, let listing): listing
        case .connectionLost(_, let previous, _, _): previous
        case .macOSPrivate, .refused, .error: nil
        }
    }

    var place: FilePlace? {
        switch self {
        case .loaded(_, let listing): listing.place
        case .connectionLost(_, let previous, _, _): previous?.place
        case .macOSPrivate: FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        case .refused(_, let place, _, _, _, _): place
        case .error(_, let place, _, _): place
        }
    }

    var isLocal: Bool {
        if let place { return place.isLocal }
        return url.isFileURL
    }

    /// Leading icon for the tab strip and address bar.
    var chromeIcon: Icon {
        isLocal ? .folder : .server
    }

    /// Tab title and heading name for this folder.
    var folderName: String {
        switch self {
        case .macOSPrivate(_, let name), .refused(_, _, let name, _, _, _), .error(_, _, let name, _):
            return name
        case .loaded(let url, let listing):
            return Self.folderName(for: url, place: listing.place)
        case .connectionLost(let url, let previous, let host, _):
            if let place = previous?.place { return Self.folderName(for: url, place: place) }
            let last = url.lastPathComponent
            return (last.isEmpty || last == "/") ? host : last
        }
    }

    var parentURL: URL? {
        switch self {
        case .refused(_, _, _, let parentURL, _, _):
            return parentURL
        default:
            return place?.parentURL(of: url)
        }
    }

    func breadcrumbs() -> [(label: String, url: URL)] {
        if let place {
            return place.breadcrumbs(for: url)
        }
        if url.isFileURL {
            return FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true).breadcrumbs(for: url)
        }
        let host = url.host(percentEncoded: false) ?? url.absoluteString
        return [(host, url)]
    }

    static func folderName(for url: URL, place: FilePlace?) -> String {
        if let place {
            let crumbs = place.breadcrumbs(for: url)
            if let last = crumbs.last?.label, !last.isEmpty { return last }
            return place.rootLabel
        }
        let last = url.lastPathComponent
        if !last.isEmpty, last != "/" { return last }
        return url.host(percentEncoded: false) ?? url.absoluteString
    }
}

/// First-match-wins verdict for an action on a folder or entry, per `FilesModel.dc.html`.
enum FileActionVerdict: Equatable, Sendable {
    case allowed
    case unknown
    case refused(String?)
    case notPossible

    var isUsable: Bool {
        switch self {
        case .allowed, .unknown: true
        case .refused, .notPossible: false
        }
    }

    var isShownInBottomBar: Bool { isUsable }

    var isShownInMenu: Bool {
        self != .notPossible
    }

    var isShownInDetails: Bool {
        self != .notPossible
    }
}

/// Session-scoped refusals learned when a server refuses an action during the current login.
/// Extension hook for #2079 (remote mutations & refusal verdicts).
struct FileSessionRefusals: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let folderURL: URL
        let entryName: Data?
        let action: FileAction
    }

    private var messages: [Key: String] = [:]

    mutating func recordRefusal(
        action: FileAction,
        in folderURL: URL,
        entryName: Data? = nil,
        message: String
    ) {
        messages[Key(folderURL: folderURL, entryName: entryName, action: action)] = message
    }

    func refusal(for action: FileAction, in folderURL: URL, entryName: Data? = nil) -> String? {
        if let entryName,
            let specific = messages[Key(folderURL: folderURL, entryName: entryName, action: action)]
        {
            return specific
        }
        return messages[Key(folderURL: folderURL, entryName: nil, action: action)]
    }

    mutating func clear(for folderURL: URL? = nil) {
        if let folderURL {
            messages = messages.filter { $0.key.folderURL != folderURL }
        } else {
            messages.removeAll()
        }
    }
}

/// Columns displayed in the virtualized folder table.
enum FileBrowserColumn: String, CaseIterable, Hashable, Sendable {
    case name
    case size
    case kind
    case folder
    case changed
    case permissions
    case access

    var title: String {
        switch self {
        case .name: "Name"
        case .size: "Size"
        case .kind: "Kind"
        case .folder: "Folder"
        case .changed: "Changed"
        case .permissions: "Permissions and owner"
        case .access: "Your access"
        }
    }

    var alignment: NSTextAlignment {
        self == .size ? .right : .left
    }

    var isMonospaced: Bool {
        self == .permissions
    }

    /// Proportional width weight (sums to 1.0 across any 4-column layout).
    func widthFraction(for layout: FileBrowserColumnLayout) -> CGFloat {
        switch (layout, self) {
        case (.local, .name): 0.50
        case (.local, .size): 0.12
        case (.local, .kind): 0.18
        case (.local, .changed): 0.20
        case (.remoteAccess, .name), (.remotePermissions, .name): 0.46
        case (.remoteAccess, .size), (.remotePermissions, .size): 0.12
        case (.remoteAccess, .changed), (.remotePermissions, .changed): 0.20
        case (.remoteAccess, .access), (.remotePermissions, .permissions): 0.22
        case (.search, .name): 0.44
        case (.search, .size): 0.12
        case (.search, .folder): 0.24
        case (.search, .changed): 0.20
        default: 0.20
        }
    }
}

/// Chosen purely from `FilePlace` and `FileListing` data — never from protocol names.
enum FileBrowserColumnLayout: Equatable, Sendable {
    case local
    case remoteAccess
    case remotePermissions
    case search

    var columns: [FileBrowserColumn] {
        switch self {
        case .local: [.name, .size, .kind, .changed]
        case .remoteAccess: [.name, .size, .changed, .access]
        case .remotePermissions: [.name, .size, .changed, .permissions]
        case .search: [.name, .size, .folder, .changed]
        }
    }
}

/// Status marks shown next to breadcrumbs only when they change what the user can do or should know.
enum FileFolderChip: Equatable, Sendable {
    case readOnly
    case addOnly
    case notEncrypted

    var title: String {
        switch self {
        case .readOnly: "Read only"
        case .addOnly: "Add only"
        case .notEncrypted: "Not encrypted"
        }
    }

    var icon: Icon {
        switch self {
        case .readOnly: .lock
        case .addOnly: .upload
        case .notEncrypted: .warningMark
        }
    }

    var isWarning: Bool {
        self == .notEncrypted
    }

    var identifier: String {
        switch self {
        case .readOnly: "file-chip-read-only"
        case .addOnly: "file-chip-add-only"
        case .notEncrypted: "file-chip-not-encrypted"
        }
    }
}

/// A single row in the Details panel's "What <account> can do here" section.
struct FileCapabilityRow: Equatable, Sendable {
    let label: String
    let verdict: FileActionVerdict
    let detail: String?

    init(label: String, verdict: FileActionVerdict, detail: String? = nil) {
        self.label = label
        self.verdict = verdict
        self.detail = detail
    }

    var accessibilityValue: String {
        switch verdict {
        case .allowed: return "Allowed"
        case .unknown: return "Unknown"
        case .refused:
            if let detail, !detail.isEmpty { return "Not allowed: \(detail)" }
            return "Not allowed"
        case .notPossible: return ""
        }
    }
}

/// Contextual action buttons shown in the bottom bar when items are selected (or Stop while searching).
enum FileBarActionID: String, Equatable, Sendable {
    case download
    case quickLook
    case rename
    case move
    case trash
    case delete
    case details
    case stopSearch
}

struct FileBarAction: Equatable, Sendable {
    let id: FileBarActionID
    let title: String
    let icon: Icon
    let isDestructive: Bool
    let isActive: Bool
}

/// Clean extension points for follow-up issues (#2078 local mutations, #2079 remote mutations,
/// #2080 upload/download transfers, #2081 recursive search).
@MainActor
struct FileBrowserActionHooks {
    /// Open an item URL in the current tab or a new tab.
    var onOpen: ((URL, _ inNewTab: Bool) -> Void)?
    /// Download one or more remote file URLs.
    var onDownload: (([URL]) -> Void)?
    /// Navigate to another folder URL (breadcrumb, Cmd-Up, Back to parent).
    var onNavigate: ((URL) -> Void)?
    /// Reload the current folder (Try again / Reconnect).
    var onReload: (() -> Void)?
    /// Disconnect the pooled server connection.
    var onDisconnect: ((URL) -> Void)?
    /// Clear saved/cached login and prompt to log in as someone else.
    var onSwitchAccount: ((URL) -> Void)?
    /// Resolve a symbolic link target on demand when a single link without target is inspected.
    var onReadLink: ((URL) async -> Data?)?
    /// Refresh a local folder in place (e.g. from `LocalDirectoryWatcher`) without full tab reload.
    var onLiveRefresh: ((URL) async -> FileListing?)?
    /// Loads cached session refusals for a folder after a server refuses an action.
    var onLoadRefusals: ((URL) async -> [FileAction: String])?

    // Extension hooks for #2078 (local mutations) and #2079 (remote mutations)
    var onNewFolder: ((URL) -> Void)?
    var onRename: ((URL, FileListing.Entry) -> Void)?
    var onRenameCommit: ((URL, FileListing.Entry, String) -> Void)?
    var onMove: ((URL, [FileListing.Entry]) -> Void)?
    var onCopyTo: ((URL, [FileListing.Entry]) -> Void)?
    var onDuplicate: ((URL, [FileListing.Entry]) -> Void)?
    var onCopyItems: ((URL, [FileListing.Entry]) -> Void)?
    var onTrash: ((URL, [FileListing.Entry]) -> Void)?
    var onDelete: ((URL, [FileListing.Entry]) -> Void)?
    var onReplace: ((URL, FileListing.Entry) -> Void)?
    var onPaste: ((URL) -> Void)?
    var onChangePermissions: ((URL, FileListing.Entry) -> Void)?
    var onDropInto: ((_ destinationFolder: URL, _ urls: [URL], _ isCopy: Bool) -> Void)?
    var onUndo: (() -> Void)?

    // Extension hooks for #2080 (upload drop zone & file picker)
    var onUploadFiles: ((URL) -> Void)?
    var onDropFiles: ((URL, [URL]) -> Void)?

    // Extension hook for #2081 (recursive search when pressing Return in filter field)
    var onRecursiveSearch: ((URL, String) -> Void)?
    /// Starts a protocol-agnostic recursive search stream rooted at `url` for `query`.
    var onStartRecursiveSearch: ((URL, String) -> AsyncStream<FileSearchEvent>)?

    init() {}
}

/// State of an active or completed recursive subfolder search.
struct FileSearchState: Equatable, Sendable {
    var isActive: Bool = false
    var query: String = ""
    var isRunning: Bool = false
    var wasStopped: Bool = false
    var foldersRead: Int = 0
    var foldersSkipped: Int = 0
    var stoppedError: String?
}

/// Lightweight indexed entry for fast 50,000-row filtering and sorting.
/// Keyed by full `url` so two search results with the same filename in different folders stay distinct.
struct FileEntryRecord: Sendable {
    let url: URL
    let directoryURL: URL
    let entry: FileListing.Entry
    let displayName: String
    let lowercaseName: String
    let relativeFolderLabel: String?
    let lowercaseFolderLabel: String
    let isHidden: Bool
    let isFolder: Bool
    let sortSize: Int64
    let sortTimestamp: Double
    let isBarred: Bool
}

/// Pure, protocol-agnostic model driving `FileBrowserView` and unit/performance tests.
struct FileBrowserModel: Sendable {
    var state: FileFolderState
    var sortColumn: FileBrowserColumn = .name
    var sortAscending: Bool = true
    var filterQuery: String = ""
    var showsHiddenFiles: Bool = false
    var refusals = FileSessionRefusals()
    private(set) var searchState = FileSearchState()

    private(set) var allRecords: [FileEntryRecord] = []
    private(set) var searchResults: [FileSearchResult] = []
    private(set) var visibleIndices: [Int] = []
    private(set) var columnLayout: FileBrowserColumnLayout = .local

    init(state: FileFolderState) {
        self.state = state
        rebuildIndex()
    }

    var place: FilePlace? { state.place }
    var listing: FileListing? { state.listing }
    var isRecursiveSearchActive: Bool { searchState.isActive }

    var isShowingTable: Bool {
        if searchState.isActive {
            return !allRecords.isEmpty
        }
        switch state {
        case .loaded(_, let listing):
            return !listing.entries.isEmpty
        case .connectionLost(_, let previous, _, _):
            return previous != nil && !(previous?.entries.isEmpty ?? true)
        case .macOSPrivate, .refused, .error:
            return false
        }
    }

    var isTableDimmed: Bool {
        if searchState.isActive { return false }
        if case .connectionLost = state { return true }
        return false
    }

    var columns: [FileBrowserColumn] { columnLayout.columns }

    var totalItemCount: Int {
        if searchState.isActive { return allRecords.count }
        if showsHiddenFiles { return allRecords.count }
        return allRecords.count { !$0.isHidden }
    }

    var visibleCount: Int { visibleIndices.count }

    func record(at visibleRow: Int) -> FileEntryRecord {
        allRecords[visibleIndices[visibleRow]]
    }

    /// Rebuilds the entry index and column layout from `state`.
    mutating func update(state newState: FileFolderState) {
        let folderChanged = state.url != newState.url
        let placeChanged = state.place?.isLocal != newState.place?.isLocal
        state = newState
        if folderChanged {
            searchState = FileSearchState()
            searchResults = []
        }
        rebuildIndex()
        if placeChanged, !columns.contains(sortColumn) {
            sortColumn = .name
            sortAscending = true
            applyFilterAndSort()
        }
    }

    /// Enters recursive search mode for `query`, clearing any prior results.
    mutating func beginRecursiveSearch(query: String) {
        searchState = FileSearchState(
            isActive: true,
            query: query.trimmingCharacters(in: .whitespacesAndNewlines),
            isRunning: true,
            wasStopped: false,
            foldersRead: 0,
            foldersSkipped: 0,
            stoppedError: nil
        )
        searchResults = []
        rebuildIndex()
    }

    /// Applies an incremental event from a running recursive search.
    mutating func applySearchEvent(_ event: FileSearchEvent) {
        guard searchState.isActive else { return }
        switch event {
        case .batch(let matches, let foldersRead, let foldersSkipped):
            searchState.foldersRead = foldersRead
            searchState.foldersSkipped = foldersSkipped
            searchResults.append(contentsOf: matches)
            appendSearchRecords(matches)
            applyFilterAndSort()
        case .progress(let foldersRead, let foldersSkipped):
            searchState.foldersRead = foldersRead
            searchState.foldersSkipped = foldersSkipped
        case .finished(let foldersRead, let foldersSkipped, let wasCancelled, let stoppedError):
            searchState.foldersRead = foldersRead
            searchState.foldersSkipped = foldersSkipped
            searchState.isRunning = false
            searchState.wasStopped = searchState.wasStopped || wasCancelled
            searchState.stoppedError = stoppedError
        }
    }

    /// Marks the active recursive search as stopped while preserving every match already found.
    mutating func stopRecursiveSearch() {
        guard searchState.isActive else { return }
        searchState.isRunning = false
        searchState.wasStopped = true
    }

    /// Leaves recursive search mode and restores the open folder listing.
    mutating func clearRecursiveSearch() {
        guard searchState.isActive || !searchResults.isEmpty else { return }
        searchState = FileSearchState()
        searchResults = []
        rebuildIndex()
    }

    mutating func setFilter(_ query: String) {
        guard query != filterQuery else { return }
        filterQuery = query
        applyFilterAndSort()
    }

    mutating func setShowsHiddenFiles(_ show: Bool) {
        guard show != showsHiddenFiles else { return }
        showsHiddenFiles = show
        applyFilterAndSort()
    }

    mutating func toggleSort(column: FileBrowserColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = true
        }
        applyFilterAndSort()
    }

    mutating func setSort(column: FileBrowserColumn, ascending: Bool) {
        sortColumn = column
        sortAscending = ascending
        applyFilterAndSort()
    }

    private mutating func rebuildIndex() {
        if searchState.isActive {
            columnLayout = .search
            if !columnLayout.columns.contains(sortColumn) {
                sortColumn = .name
                sortAscending = true
            }
            allRecords = []
            allRecords.reserveCapacity(searchResults.count)
            appendSearchRecords(searchResults)
            applyFilterAndSort()
            return
        }

        guard let listing = state.listing else {
            allRecords = []
            visibleIndices = []
            columnLayout = state.isLocal ? .local : .remotePermissions
            return
        }
        columnLayout = Self.resolveColumnLayout(for: listing)
        if !columnLayout.columns.contains(sortColumn) {
            sortColumn = .name
            sortAscending = true
        }

        let directoryURL = state.url
        let place = state.place
        var records: [FileEntryRecord] = []
        records.reserveCapacity(listing.entries.count)
        for entry in listing.entries {
            let name = Self.decodeName(entry.name)
            let isHidden = name.hasPrefix(".")
            let isFolder = entry.kind == .directory
            let timestamp: Double
            if case .instant(let date) = entry.modified {
                timestamp = date.timeIntervalSince1970
            } else {
                timestamp = -.infinity
            }
            let barred = entry.access.verdict(on: .open) == .refused
            let entryURL =
                place?.entryURL(for: entry, in: directoryURL)
                ?? directoryURL.appendingPathComponent(name, isDirectory: isFolder)
            records.append(
                FileEntryRecord(
                    url: entryURL,
                    directoryURL: directoryURL,
                    entry: entry,
                    displayName: name,
                    lowercaseName: name.lowercased(),
                    relativeFolderLabel: nil,
                    lowercaseFolderLabel: "",
                    isHidden: isHidden,
                    isFolder: isFolder,
                    sortSize: entry.size ?? -1,
                    sortTimestamp: timestamp,
                    isBarred: barred
                )
            )
        }
        allRecords = records
        applyFilterAndSort()
    }

    private mutating func appendSearchRecords(_ results: [FileSearchResult]) {
        let rootName = state.folderName
        allRecords.reserveCapacity(allRecords.count + results.count)
        for result in results {
            let entry = result.entry
            let name = Self.decodeName(entry.name)
            let isHidden = name.hasPrefix(".")
            let isFolder = entry.kind == .directory
            let timestamp: Double
            if case .instant(let date) = entry.modified {
                timestamp = date.timeIntervalSince1970
            } else {
                timestamp = -.infinity
            }
            let barred = entry.access.verdict(on: .open) == .refused
            let folderLabel =
                result.relativeFolder.isEmpty
                ? rootName
                : ([rootName] + result.relativeFolder).joined(separator: " / ")
            allRecords.append(
                FileEntryRecord(
                    url: result.url,
                    directoryURL: result.directoryURL,
                    entry: entry,
                    displayName: name,
                    lowercaseName: name.lowercased(),
                    relativeFolderLabel: folderLabel,
                    lowercaseFolderLabel: folderLabel.lowercased(),
                    isHidden: isHidden,
                    isFolder: isFolder,
                    sortSize: entry.size ?? -1,
                    sortTimestamp: timestamp,
                    isBarred: barred
                )
            )
        }
    }

    /// Chooses columns purely from `FilePlace` and `FileListing` facts — never protocol names.
    static func resolveColumnLayout(for listing: FileListing) -> FileBrowserColumnLayout {
        guard let place = listing.place else { return .remotePermissions }
        if place.isLocal { return .local }
        if place.offers.contains(.reportAccess) {
            let hasAccessData =
                listing.access != .unknown
                || listing.entries.contains { $0.access != .unknown }
            if hasAccessData { return .remoteAccess }
        }
        return .remotePermissions
    }

    mutating func applyFilterAndSort() {
        let isSearching = searchState.isActive
        let query = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let showHidden = showsHiddenFiles || isSearching
        var filtered: [Int] = []
        filtered.reserveCapacity(allRecords.count)

        if isSearching || query.isEmpty {
            if showHidden {
                filtered = Array(allRecords.indices)
            } else {
                for index in allRecords.indices where !allRecords[index].isHidden {
                    filtered.append(index)
                }
            }
        } else {
            for index in allRecords.indices {
                let record = allRecords[index]
                if !showHidden && record.isHidden { continue }
                if record.lowercaseName.contains(query) {
                    filtered.append(index)
                }
            }
        }

        let col = sortColumn
        let asc = sortAscending
        let records = allRecords
        filtered.sort { lhsIndex, rhsIndex in
            let a = records[lhsIndex]
            let b = records[rhsIndex]
            // Normal folder view always groups folders first; recursive search sorts all matches flat.
            if !isSearching && a.isFolder != b.isFolder {
                return a.isFolder
            }
            let order: ComparisonResult
            switch col {
            case .name:
                order = Self.naturalCompare(a.displayName, b.displayName)
                if order == .orderedSame, isSearching {
                    let folderOrder = Self.naturalCompare(
                        a.relativeFolderLabel ?? "",
                        b.relativeFolderLabel ?? ""
                    )
                    if folderOrder != .orderedSame {
                        return asc
                            ? (folderOrder == .orderedAscending)
                            : (folderOrder == .orderedDescending)
                    }
                }
            case .size:
                if a.sortSize != b.sortSize {
                    order = a.sortSize < b.sortSize ? .orderedAscending : .orderedDescending
                } else {
                    order = Self.naturalCompare(a.displayName, b.displayName)
                }
            case .folder:
                let fa = a.relativeFolderLabel ?? ""
                let fb = b.relativeFolderLabel ?? ""
                order =
                    fa == fb
                    ? Self.naturalCompare(a.displayName, b.displayName)
                    : Self.naturalCompare(fa, fb)
            case .changed:
                if a.sortTimestamp != b.sortTimestamp {
                    order = a.sortTimestamp < b.sortTimestamp ? .orderedAscending : .orderedDescending
                } else {
                    let ta = a.entry.modified?.text ?? ""
                    let tb = b.entry.modified?.text ?? ""
                    order =
                        ta == tb
                        ? Self.naturalCompare(a.displayName, b.displayName)
                        : Self.naturalCompare(ta, tb)
                }
            case .kind:
                let ka = Self.kindLabel(for: a.entry, displayName: a.displayName)
                let kb = Self.kindLabel(for: b.entry, displayName: b.displayName)
                order =
                    ka == kb
                    ? Self.naturalCompare(a.displayName, b.displayName)
                    : Self.naturalCompare(ka, kb)
            case .permissions:
                let pa = Self.permissionsAndOwnerText(for: a.entry)
                let pb = Self.permissionsAndOwnerText(for: b.entry)
                order =
                    pa == pb
                    ? Self.naturalCompare(a.displayName, b.displayName)
                    : Self.naturalCompare(pa, pb)
            case .access:
                let aa = Self.accessSummaryText(for: a.entry)
                let ab = Self.accessSummaryText(for: b.entry)
                order =
                    aa == ab
                    ? Self.naturalCompare(a.displayName, b.displayName)
                    : Self.naturalCompare(aa, ab)
            }
            if order == .orderedSame { return lhsIndex < rhsIndex }
            return asc ? (order == .orderedAscending) : (order == .orderedDescending)
        }
        visibleIndices = filtered
    }

    // MARK: - Verdicts (4-rule first-match-wins from FilesModel.dc.html)

    /// Evaluates the verdict for `action` on `entry` (or on the folder itself when `entry` is nil).
    func verdict(for action: FileAction, on entry: FileListing.Entry? = nil) -> FileActionVerdict {
        guard let place = state.place else { return .notPossible }
        // Rule 1: The place has no such command -> not possible here.
        guard place.offers.contains(action) else { return .notPossible }
        // Rule 2: Refused in this folder during this login -> refused with server words.
        if let message = refusals.refusal(for: action, in: state.url, entryName: entry?.name) {
            return .refused(message)
        }
        // Rule 3: Place reports access (macOS always, FTP through perm) -> allowed or refused.
        if let mapped = Self.fileActions(for: action, isFolderScope: entry == nil) {
            let access = entry?.access ?? listing?.access ?? .unknown
            switch access.verdict(on: mapped) {
            case .allowed: return .allowed
            case .refused:
                let reason = access.refusal(for: mapped).flatMap(Self.refusalText)
                return .refused(reason)
            case .unknown: break
            }
        }
        // Rule 4: Nothing is known -> unknown.
        return .unknown
    }

    /// Returns the server's exact refusal words when `action` was refused by a server, or `nil`
    /// for permission/disk/macOS verdicts that should display a generic label.
    func serverRefusalText(for action: FileAction, on entry: FileListing.Entry? = nil) -> String? {
        if let message = refusals.refusal(for: action, in: state.url, entryName: entry?.name),
            !message.isEmpty
        {
            return message
        }
        guard let mapped = Self.fileActions(for: action, isFolderScope: entry == nil) else {
            return nil
        }
        let access = entry?.access ?? listing?.access ?? .unknown
        if case .server(let text) = access.refusal(for: mapped), !text.isEmpty {
            return text
        }
        return nil
    }

    /// Trailing menu label for a refused action: shows the server's exact words when a server
    /// refused it, and `"Not allowed"` otherwise.
    func refusedTrailingText(for action: FileAction, on entry: FileListing.Entry? = nil) -> String {
        serverRefusalText(for: action, on: entry) ?? "Not allowed"
    }

    private static func fileActions(for action: FileAction, isFolderScope: Bool) -> FileActions? {
        switch action {
        case .open, .download: .open
        case .list: .list
        case .upload: isFolderScope ? .addFiles : .replace
        case .newFolder: .addFolders
        case .rename, .move: .rename
        case .trash, .delete: isFolderScope ? .removeItems : .delete
        case .duplicate: isFolderScope ? .addFiles : [.open]
        default: nil
        }
    }

    private static func refusalText(_ refusal: FileAccess.Refusal) -> String? {
        switch refusal {
        case .account: "Not allowed"
        case .disk: "Read only"
        case .macOS: "Blocked by macOS"
        case .server(let text): text.isEmpty ? "Not allowed" : text
        }
    }

    // MARK: - Status chips

    /// Returns folder header chips ("Read only", "Add only", "Not encrypted"), shown only when applicable.
    func statusChips() -> [FileFolderChip] {
        guard let place = state.place else { return [] }
        var chips: [FileFolderChip] = []
        if case .local(_, let isReadOnly, _) = place.location, isReadOnly {
            chips.append(.readOnly)
        } else if let listing = state.listing {
            let canList = listing.access.verdict(on: .list)
            let canAddFiles = listing.access.verdict(on: .addFiles)
            let canAddFolders = listing.access.verdict(on: .addFolders)
            let canRemove = listing.access.verdict(on: .removeItems)
            if canList == .refused && canAddFiles == .allowed {
                chips.append(.addOnly)
            } else if canAddFiles == .refused && canAddFolders == .refused
                && (canRemove == .refused || canRemove == .unknown)
            {
                chips.append(.readOnly)
            }
        }
        if place.isUnencryptedRemote {
            chips.append(.notEncrypted)
        }
        return chips
    }

    // MARK: - Bottom bar & Details

    func footerStatusText(selectedRows: [FileEntryRecord]) -> String {
        if !selectedRows.isEmpty {
            let hasFolder = selectedRows.contains(where: \.isFolder)
            let totalBytes = selectedRows.reduce(Int64(0)) { $0 + max(0, $1.entry.size ?? 0) }
            if !hasFolder && totalBytes > 0 {
                return "\(selectedRows.count) selected, \(Self.formatSize(totalBytes))"
            }
            return "\(selectedRows.count) selected"
        }
        if searchState.isActive {
            let count = allRecords.count
            let read = searchState.foldersRead
            let skipped = searchState.foldersSkipped
            if searchState.isRunning {
                var parts = ["\(count) found", "\(read) \(read == 1 ? "folder" : "folders") read"]
                if skipped > 0 { parts.append("\(skipped) skipped") }
                return parts.joined(separator: ", ")
            }
            if searchState.wasStopped {
                var parts = [
                    "\(count) found",
                    "stopped after \(read) \(read == 1 ? "folder" : "folders")",
                ]
                if skipped > 0 { parts.append("\(skipped) skipped") }
                return parts.joined(separator: ", ")
            }
            if let error = searchState.stoppedError, !error.isEmpty {
                var parts = ["\(count) found", "stopped: \(error)"]
                if skipped > 0 { parts.append("\(skipped) skipped") }
                return parts.joined(separator: ", ")
            }
            var parts = ["\(count) \(count == 1 ? "result" : "results")"]
            if skipped > 0 {
                parts.append("\(skipped) \(skipped == 1 ? "folder" : "folders") skipped")
            }
            return parts.joined(separator: ", ")
        }
        switch state {
        case .loaded(_, let listing) where listing.entries.isEmpty:
            return "No items"
        case .macOSPrivate, .refused, .error:
            return ""
        default:
            break
        }
        let total = totalItemCount
        if !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(visibleCount) of \(total) \(total == 1 ? "item" : "items")"
        }
        return "\(total) \(total == 1 ? "item" : "items")"
    }

    func footerPlaceSummary() -> String {
        switch state {
        case .connectionLost:
            return "Not connected"
        case .macOSPrivate:
            return ""
        default:
            break
        }
        guard let place = state.place else { return "" }
        let freeText = state.listing?.freeSpace.map { "\(Self.formatFreeSpace($0)) free" }
        if place.isLocal {
            return freeText ?? ""
        }
        var parts: [String] = []
        if let account = place.serverAccountDisplay, let host = place.serverHost {
            parts.append("\(account) on \(host)")
        } else if let host = place.serverHost {
            parts.append(host)
        }
        if let transport = place.transportDescription {
            parts.append(transport)
        }
        if let freeText {
            parts.append(freeText)
        }
        return parts.joined(separator: ", ")
    }

    /// Contextual actions for the bottom bar given `selectedRows`, filtered by the verdict table.
    @MainActor
    func bottomBarActions(
        for selectedRows: [FileEntryRecord],
        detailsOpen: Bool,
        hooks: FileBrowserActionHooks
    ) -> [FileBarAction] {
        if selectedRows.isEmpty {
            if searchState.isActive && searchState.isRunning {
                return [
                    FileBarAction(
                        id: .stopSearch,
                        title: "Stop",
                        icon: .stop,
                        isDestructive: false,
                        isActive: false
                    )
                ]
            }
            return []
        }
        guard isShowingTable, let place = state.place else { return [] }
        let single = selectedRows.count == 1 ? selectedRows[0] : nil
        var actions: [FileBarAction] = []

        if place.offers.contains(.download),
            selectedRows.allSatisfy({ verdict(for: .download, on: $0.entry).isShownInBottomBar })
        {
            actions.append(
                FileBarAction(
                    id: .download,
                    title: "Download",
                    icon: .download,
                    isDestructive: false,
                    isActive: false
                )
            )
        }

        if let single, hooks.onRename != nil,
            verdict(for: .rename, on: single.entry).isShownInBottomBar
        {
            actions.append(
                FileBarAction(
                    id: .rename,
                    title: "Rename",
                    icon: .rename,
                    isDestructive: false,
                    isActive: false
                )
            )
        }

        if hooks.onMove != nil,
            selectedRows.allSatisfy({ verdict(for: .move, on: $0.entry).isShownInBottomBar })
        {
            actions.append(
                FileBarAction(
                    id: .move,
                    title: "Move to…",
                    icon: .moveFolder,
                    isDestructive: false,
                    isActive: false
                )
            )
        }

        if hooks.onTrash != nil,
            selectedRows.allSatisfy({ verdict(for: .trash, on: $0.entry).isShownInBottomBar })
        {
            actions.append(
                FileBarAction(
                    id: .trash,
                    title: "Move to Trash",
                    icon: .trash,
                    isDestructive: false,
                    isActive: false
                )
            )
        } else if hooks.onDelete != nil,
            selectedRows.allSatisfy({ verdict(for: .delete, on: $0.entry).isShownInBottomBar })
        {
            actions.append(
                FileBarAction(
                    id: .delete,
                    title: "Delete…",
                    icon: .trash,
                    isDestructive: true,
                    isActive: false
                )
            )
        }

        if single != nil {
            actions.append(
                FileBarAction(
                    id: .details,
                    title: "Details",
                    icon: .infoMark,
                    isDestructive: false,
                    isActive: detailsOpen
                )
            )
        }
        return actions
    }

    /// Capability rows for the Details panel's "What <account> can do here" section.
    func capabilityRows(for entry: FileListing.Entry) -> [FileCapabilityRow] {
        guard let place = state.place, !place.isLocal else { return [] }
        var rows: [FileCapabilityRow] = []

        let openLabel = entry.kind == .directory ? "Open" : "Open and download"
        let openVerdict = verdict(for: .open, on: entry)
        if openVerdict.isShownInDetails {
            rows.append(
                FileCapabilityRow(
                    label: openLabel,
                    verdict: openVerdict,
                    detail: serverRefusalText(for: .open, on: entry)
                )
            )
        }

        if entry.kind != .directory {
            let replaceVerdict = itemReplaceVerdict(for: entry)
            if replaceVerdict.isShownInDetails {
                let detail: String? =
                    if let msg = refusals.refusal(for: .upload, in: state.url, entryName: entry.name),
                        !msg.isEmpty
                    {
                        msg
                    } else if case .server(let msg) = entry.access.refusal(for: .replace), !msg.isEmpty {
                        msg
                    } else {
                        nil
                    }
                rows.append(FileCapabilityRow(label: "Replace", verdict: replaceVerdict, detail: detail))
            }
        }

        let renameVerdict = verdict(for: .rename, on: entry)
        if renameVerdict.isShownInDetails {
            let label = place.offers.contains(.reportAccess) ? "Rename" : "Rename and move"
            rows.append(
                FileCapabilityRow(
                    label: label,
                    verdict: renameVerdict,
                    detail: serverRefusalText(for: .rename, on: entry)
                )
            )
        }

        let deleteVerdict = verdict(for: .delete, on: entry)
        if deleteVerdict.isShownInDetails {
            rows.append(
                FileCapabilityRow(
                    label: "Delete",
                    verdict: deleteVerdict,
                    detail: serverRefusalText(for: .delete, on: entry)
                )
            )
        }

        if place.offers.contains(.reportAccess) {
            let uploadVerdict = verdict(for: .upload, on: nil)
            if uploadVerdict.isShownInDetails {
                rows.append(
                    FileCapabilityRow(
                        label: "Upload to this folder",
                        verdict: uploadVerdict,
                        detail: serverRefusalText(for: .upload, on: nil)
                    )
                )
            }
            let newFolderVerdict = verdict(for: .newFolder, on: nil)
            if newFolderVerdict.isShownInDetails {
                rows.append(
                    FileCapabilityRow(
                        label: "Create folders here",
                        verdict: newFolderVerdict,
                        detail: serverRefusalText(for: .newFolder, on: nil)
                    )
                )
            }
        }

        return rows
    }

    private func itemReplaceVerdict(for entry: FileListing.Entry) -> FileActionVerdict {
        guard let place = state.place, place.offers.contains(.upload) else { return .notPossible }
        if let msg = refusals.refusal(for: .upload, in: state.url, entryName: entry.name) {
            return .refused(msg)
        }
        switch entry.access.verdict(on: .replace) {
        case .allowed: return .allowed
        case .refused: return .refused(entry.access.refusal(for: .replace).flatMap(Self.refusalText))
        case .unknown: return .unknown
        }
    }

    // MARK: - Formatting & Classification (fast, allocation-minimal)

    static func decodeName(_ data: Data) -> String {
        if let utf8 = String(validating: data, as: UTF8.self) { return utf8 }
        return String(decoding: data, as: UTF8.self)
    }

    /// Splits a filename into `(stem, extension)` matching Finder's rename & Keep Both selection:
    /// dotfiles (`.gitignore`) and folders keep the whole name as `stem`.
    static func splitName(_ name: String, isDirectory: Bool) -> (stem: String, ext: String) {
        guard !isDirectory else { return (name, "") }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let afterDot = name.index(after: dot)
        guard afterDot < name.endIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[afterDot...]))
    }

    static func icon(for entry: FileListing.Entry, displayName: String) -> Icon {
        switch entry.kind {
        case .directory: return .folder
        case .link: return .link
        case .other: return .file
        case .file:
            let ext = fileExtension(of: displayName)
            return Self.extensionInfo[ext]?.icon ?? .file
        }
    }

    static func kindLabel(for entry: FileListing.Entry, displayName: String) -> String {
        switch entry.kind {
        case .directory: return "Folder"
        case .link:
            if let target = entry.target {
                let targetText = decodeName(target)
                if !targetText.contains(".") || targetText.hasSuffix("/") {
                    return "Link to folder"
                }
            }
            return "Link"
        case .other: return "Special file"
        case .file:
            let ext = fileExtension(of: displayName)
            if let known = Self.extensionInfo[ext]?.kind { return known }
            return ext.isEmpty ? "File" : "\(ext.uppercased()) file"
        }
    }

    private static func fileExtension(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let after = name.index(after: dot)
        guard after < name.endIndex else { return "" }
        return name[after...].lowercased()
    }

    private static let extensionInfo: [String: (icon: Icon, kind: String)] = [
        "html": (.globe, "HTML page"),
        "htm": (.globe, "HTML page"),
        "xhtml": (.globe, "XHTML page"),
        "png": (.fileImage, "PNG image"),
        "jpg": (.fileImage, "JPEG image"),
        "jpeg": (.fileImage, "JPEG image"),
        "gif": (.fileImage, "GIF image"),
        "webp": (.fileImage, "WebP image"),
        "svg": (.fileImage, "SVG image"),
        "avif": (.fileImage, "AVIF image"),
        "heic": (.fileImage, "HEIC image"),
        "ico": (.fileImage, "Icon"),
        "zip": (.fileArchive, "ZIP archive"),
        "gz": (.fileArchive, "GZIP archive"),
        "tgz": (.fileArchive, "TAR archive"),
        "tar": (.fileArchive, "TAR archive"),
        "bz2": (.fileArchive, "Archive"),
        "xz": (.fileArchive, "Archive"),
        "7z": (.fileArchive, "7Z archive"),
        "dmg": (.fileArchive, "Disk image"),
        "json": (.fileCode, "JSON"),
        "js": (.fileCode, "JavaScript"),
        "mjs": (.fileCode, "JavaScript"),
        "ts": (.fileCode, "TypeScript"),
        "swift": (.fileCode, "Swift"),
        "css": (.fileCode, "CSS"),
        "xml": (.fileCode, "XML"),
        "yaml": (.fileCode, "YAML"),
        "yml": (.fileCode, "YAML"),
        "toml": (.fileCode, "TOML"),
        "sh": (.fileCode, "Shell script"),
        "py": (.fileCode, "Python"),
        "rs": (.fileCode, "Rust"),
        "c": (.fileCode, "C source"),
        "h": (.fileCode, "C header"),
        "har": (.fileCode, "HAR archive"),
        "csv": (.fileTable, "CSV table"),
        "tsv": (.fileTable, "TSV table"),
        "txt": (.fileText, "Plain text"),
        "md": (.fileText, "Markdown"),
        "log": (.fileText, "Log file"),
        "pdf": (.fileText, "PDF document"),
        "msg": (.fileText, "Message"),
        "rtf": (.fileText, "Rich text"),
        "trace": (.file, "Trace"),
    ]

    static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        let kb = Double(bytes) / 1_000.0
        if kb < 1_000 {
            return "\(Int(kb.rounded())) KB"
        }
        let mb = kb / 1_000.0
        if mb < 1_000 {
            return mb < 10 ? String(format: "%.1f MB", mb) : "\(Int(mb.rounded())) MB"
        }
        let gb = mb / 1_000.0
        return gb < 10 ? String(format: "%.1f GB", gb) : "\(Int(gb.rounded())) GB"
    }

    static func formatFreeSpace(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000.0
        if gb >= 1 {
            return gb < 10 ? String(format: "%.1f GB", gb) : "\(Int(gb.rounded())) GB"
        }
        return formatSize(bytes)
    }

    static func formatMode(_ mode: UInt16) -> String {
        let chars: [Character] = ["r", "w", "x"]
        var result = ""
        result.reserveCapacity(9)
        for shift in 0..<9 {
            let bit: UInt16 = 0o400 >> shift
            let isSet = (mode & bit) != 0
            let group = shift / 3
            let pos = shift % 3
            if pos == 2 {
                let special: UInt16 = 0o4000 >> group
                if (mode & special) != 0 {
                    let letter: Character = group == 2 ? "t" : "s"
                    result.append(isSet ? letter : Character(letter.uppercased()))
                    continue
                }
            }
            result.append(isSet ? chars[pos] : "-")
        }
        return result
    }

    static func permissionsAndOwnerText(for entry: FileListing.Entry) -> String {
        let modeText = entry.mode.map(formatMode)
        switch (modeText, entry.owner) {
        case (let m?, let o?): return "\(m)  \(o)"
        case (let m?, nil): return m
        case (nil, let o?): return o
        case (nil, nil): return ""
        }
    }

    static func accessSummaryText(for entry: FileListing.Entry) -> String {
        let access = entry.access
        if entry.kind == .directory {
            let canOpen = access.verdict(on: .open) == .allowed
            let canList = access.verdict(on: .list) == .allowed
            let canAdd =
                access.verdict(on: .addFiles) == .allowed || access.verdict(on: .addFolders) == .allowed
            let canRemove = access.verdict(on: .removeItems) == .allowed
            if !canOpen && !canList && !canAdd {
                return access.verdict(on: .open) == .refused ? "No access" : ""
            }
            if !canList && canAdd { return "Add only" }
            if canOpen && canAdd && canRemove { return "Full access" }
            if canOpen && canAdd { return "Open and add" }
            if canOpen || canList { return "Open only" }
            return ""
        }
        let canRead = access.verdict(on: .open) == .allowed
        let canReplace = access.verdict(on: .replace) == .allowed
        let canRename = access.verdict(on: .rename) == .allowed
        let canDelete = access.verdict(on: .delete) == .allowed
        if !canRead && !canReplace && !canRename && !canDelete {
            return access.verdict(on: .open) == .refused ? "No access" : ""
        }
        var parts: [String] = []
        if canRead { parts.append("Read") }
        if canReplace { parts.append(parts.isEmpty ? "Replace" : "replace") }
        if canRename { parts.append(parts.isEmpty ? "Rename" : "rename") }
        if canDelete { parts.append(parts.isEmpty ? "Delete" : "delete") }
        if parts == ["Read"] { return "Read only" }
        return parts.joined(separator: ", ")
    }

    static func localPermissionsSummary(for entry: FileListing.Entry) -> String {
        let canRead = entry.access.verdict(on: .open) == .allowed
        let canWrite: Bool =
            if entry.kind == .directory {
                entry.access.verdict(on: .addFiles) == .allowed
            } else {
                entry.access.verdict(on: .replace) == .allowed
            }
        switch (canRead, canWrite) {
        case (true, true): return "You can read and write"
        case (true, false): return "You can read only"
        case (false, true): return "You can write only"
        case (false, false): return "You have no access"
        }
    }

    /// Finder-style natural comparison: fast zero-allocation path for ASCII strings with numeric
    /// segments, falling back to `localizedStandardCompare` for non-ASCII strings.
    static func naturalCompare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs.isEmpty && rhs.isEmpty { return .orderedSame }
        let lhsBytes = lhs.utf8
        let rhsBytes = rhs.utf8
        let bothASCII = lhsBytes.allSatisfy { $0 < 128 } && rhsBytes.allSatisfy { $0 < 128 }
        guard bothASCII else {
            return lhs.localizedStandardCompare(rhs)
        }
        var i = lhsBytes.startIndex
        var j = rhsBytes.startIndex
        var tieBreaker: ComparisonResult = .orderedSame

        while i < lhsBytes.endIndex && j < rhsBytes.endIndex {
            let a = lhsBytes[i]
            let b = rhsBytes[j]
            let aIsDigit = a >= 0x30 && a <= 0x39
            let bIsDigit = b >= 0x30 && b <= 0x39

            if aIsDigit && bIsDigit {
                // Skip leading zeros while tracking run lengths for tie-breaking.
                let aStart = i
                let bStart = j
                while i < lhsBytes.endIndex && lhsBytes[i] == 0x30 { lhsBytes.formIndex(after: &i) }
                while j < rhsBytes.endIndex && rhsBytes[j] == 0x30 { rhsBytes.formIndex(after: &j) }
                let aNumStart = i
                let bNumStart = j
                while i < lhsBytes.endIndex && lhsBytes[i] >= 0x30 && lhsBytes[i] <= 0x39 {
                    lhsBytes.formIndex(after: &i)
                }
                while j < rhsBytes.endIndex && rhsBytes[j] >= 0x30 && rhsBytes[j] <= 0x39 {
                    rhsBytes.formIndex(after: &j)
                }
                let aSigLen = lhsBytes.distance(from: aNumStart, to: i)
                let bSigLen = rhsBytes.distance(from: bNumStart, to: j)
                if aSigLen != bSigLen {
                    return aSigLen < bSigLen ? .orderedAscending : .orderedDescending
                }
                var ai = aNumStart
                var bi = bNumStart
                while ai < i {
                    if lhsBytes[ai] != rhsBytes[bi] {
                        return lhsBytes[ai] < rhsBytes[bi] ? .orderedAscending : .orderedDescending
                    }
                    lhsBytes.formIndex(after: &ai)
                    rhsBytes.formIndex(after: &bi)
                }
                if tieBreaker == .orderedSame {
                    let aTotal = lhsBytes.distance(from: aStart, to: i)
                    let bTotal = rhsBytes.distance(from: bStart, to: j)
                    if aTotal != bTotal {
                        tieBreaker = aTotal < bTotal ? .orderedAscending : .orderedDescending
                    }
                }
                continue
            }

            let la = (a >= 0x41 && a <= 0x5A) ? (a + 32) : a
            let lb = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
            if la != lb {
                return la < lb ? .orderedAscending : .orderedDescending
            }
            if tieBreaker == .orderedSame && a != b {
                tieBreaker = a < b ? .orderedAscending : .orderedDescending
            }
            lhsBytes.formIndex(after: &i)
            rhsBytes.formIndex(after: &j)
        }
        if i < lhsBytes.endIndex { return .orderedDescending }
        if j < rhsBytes.endIndex { return .orderedAscending }
        return tieBreaker
    }
}

/// Shared date formatter for human-readable file timestamps ("Today, 13:52", "Yesterday, 16:40", "18 Dec 2026, 09:14").
@MainActor
enum FileTimeFormatter {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM yyyy, HH:mm"
        return f
    }()

    static func string(for time: FileTime?, now: Date = Date()) -> String {
        guard let time else { return "" }
        switch time {
        case .text(let raw):
            return raw
        case .instant(let date):
            let calendar = Calendar.current
            if calendar.isDate(date, inSameDayAs: now) {
                return "Today, \(timeFormatter.string(from: date))"
            }
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                calendar.isDate(date, inSameDayAs: yesterday)
            {
                return "Yesterday, \(timeFormatter.string(from: date))"
            }
            return fullFormatter.string(from: date)
        }
    }

    static func shortTime(for date: Date) -> String {
        timeFormatter.string(from: date)
    }
}
