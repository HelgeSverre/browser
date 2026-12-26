import AppKit
import Interface
import Networking

/// Virtualized `NSTableView` with custom rounded row selection, hover feedback, crisp minimal
/// column headers, keyboard navigation, and type-to-select. Designed to stay responsive at 50,000+ rows.
@MainActor
final class FileBrowserTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = NSScrollView()
    let tableView = KeyHandlingTableView()
    private let headerView = FileTableHeaderView()
    private let noMatchLabel = NSTextField(
        wrappingLabelWithString: "Nothing in this folder matches. Press Return to search the folders below."
    )

    private var hoveredRow: Int = -1
    private var trackingArea: NSTrackingArea?
    private var style = FileBrowserStyle(Theme.resolve(scheme: .dark, accent: .blue))
    private var model = FileBrowserModel(
        state: .loaded(url: URL(fileURLWithPath: "/", isDirectory: true), listing: FileListing([]))
    )
    private var suppressSelectionCallback = false
    private var dateReference = Date()

    var onSelectionChange: (([FileEntryRecord]) -> Void)?
    var onOpenSelected: ((_ inNewTab: Bool) -> Void)?
    var onNavigateParent: (() -> Void)?
    var onQuickLookOrDetails: (() -> Void)?
    var onToggleDetails: (() -> Void)?
    var onFocusSearch: (() -> Void)?
    var onToggleHiddenFiles: (() -> Void)?
    var onCopyLocation: (() -> Void)?
    var onSortColumn: ((FileBrowserColumn) -> Void)?
    var onContextMenu: ((_ row: Int, _ event: NSEvent?) -> Void)?
    var onNewFolderShortcut: (() -> Void)?
    var onRenameShortcut: (() -> Void)?
    var onTrashShortcut: (() -> Void)?
    var onUndoShortcut: (() -> Void)?
    var onCopyShortcut: (() -> Void)?
    var onPasteShortcut: (() -> Void)?
    var onRenameCommit: ((FileEntryRecord, String) -> Void)?
    var onDropFiles: ((_ targetFolder: URL?, _ urls: [URL], _ isCopy: Bool) -> Void)?
    var onDragHoverChange: ((_ isActive: Bool, _ itemCount: Int, _ targetFolder: URL?) -> Void)?
    private(set) var editingRow: Int?
    private var highlightedDropRow: Int = -1

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        addSubview(scrollView)

        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.rowHeight = FileBrowserStyle.rowHeight
        tableView.usesAutomaticRowHeights = false
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = []
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsTypeSelect = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnSelection = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.focusRingType = .none
        tableView.headerView = headerView
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: false)
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setAccessibilityIdentifier("file-table")

        tableView.onKeyCommand = { [weak self] command in
            self?.handleKeyCommand(command) ?? false
        }
        tableView.onContextMenu = { [weak self] row, event in
            self?.handleContextMenu(row: row, event: event)
        }

        scrollView.documentView = tableView

        noMatchLabel.alignment = .center
        noMatchLabel.font = TextStyle.body.font
        noMatchLabel.isHidden = true
        noMatchLabel.setAccessibilityIdentifier("file-no-match")
        addSubview(noMatchLabel)
    }

    required init?(coder: NSCoder) { nil }

    var selectedRecords: [FileEntryRecord] {
        tableView.selectedRowIndexes.compactMap { row in
            guard row >= 0, row < model.visibleCount else { return nil }
            return model.record(at: row)
        }
    }

    func applyStyle(_ newStyle: FileBrowserStyle) {
        style = newStyle
        headerView.style = newStyle
        noMatchLabel.textColor = newStyle.text2.nsColor
        headerView.needsDisplay = true
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView as? FileTableRowView)?.applyStyle(newStyle)
            for col in 0..<tableView.numberOfColumns {
                if let cell = rowView.view(atColumn: col) as? FileTableCellView {
                    cell.applyStyle(newStyle, isSelected: rowView.isSelected)
                }
            }
        }
    }

    func update(model newModel: FileBrowserModel, preservingSelection: Bool) {
        // Key selection by full URL so identical filenames in different subfolders stay distinct.
        let selectedURLs: Set<URL> =
            preservingSelection ? Set(selectedRecords.map(\.url)) : []
        let savedScrollOrigin = scrollView.contentView.bounds.origin

        let columnsChanged = model.columns != newModel.columns
        model = newModel
        dateReference = Date()
        tableView.setAccessibilityLabel(newModel.state.folderName)

        if columnsChanged || tableView.tableColumns.isEmpty {
            rebuildColumns(newModel.columns)
        }
        headerView.sortColumn = newModel.sortColumn
        headerView.sortAscending = newModel.sortAscending
        headerView.needsDisplay = true

        suppressSelectionCallback = true
        tableView.reloadData()

        if !selectedURLs.isEmpty {
            var newSelection = IndexSet()
            for row in 0..<model.visibleCount {
                if selectedURLs.contains(model.record(at: row).url) {
                    newSelection.insert(row)
                }
            }
            tableView.selectRowIndexes(newSelection, byExtendingSelection: false)
        }
        suppressSelectionCallback = false

        if preservingSelection {
            scrollView.contentView.scroll(to: savedScrollOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else if model.visibleCount > 0 {
            tableView.scrollRowToVisible(0)
        }

        if model.isRecursiveSearchActive && model.visibleCount == 0 {
            noMatchLabel.stringValue =
                model.searchState.isRunning
                ? "Searching folders below…"
                : "Nothing in this folder or the folders below matches."
            noMatchLabel.isHidden = false
        } else {
            let showNoMatch =
                model.visibleCount == 0 && !model.filterQuery.trimmingCharacters(in: .whitespaces).isEmpty
            noMatchLabel.stringValue =
                "Nothing in this folder matches. Press Return to search the folders below."
            noMatchLabel.isHidden = !showNoMatch
        }
        alphaValue = model.isTableDimmed ? 0.55 : 1.0
        layoutColumns()
        onSelectionChange?(selectedRecords)
    }

    func selectRow(_ row: Int) {
        guard row >= 0, row < model.visibleCount else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    func selectAllRows() {
        tableView.selectAll(nil)
    }

    func clearSelection() {
        tableView.deselectAll(nil)
    }

    private func rebuildColumns(_ columns: [FileBrowserColumn]) {
        for col in tableView.tableColumns {
            tableView.removeTableColumn(col)
        }
        for column in columns {
            let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tc.title = column.title
            tc.resizingMask = .userResizingMask
            tc.minWidth = column == .name ? 140 : 70
            tc.headerCell = FileTableHeaderCell(column: column)
            tableView.addTableColumn(tc)
        }
        layoutColumns()
    }

    private func layoutColumns() {
        let totalWidth = max(320, scrollView.bounds.width)
        let cols = model.columns
        guard cols.count == tableView.tableColumns.count else { return }
        var remaining = totalWidth
        for (index, column) in cols.enumerated() {
            let tc = tableView.tableColumns[index]
            if index == cols.count - 1 {
                tc.width = max(tc.minWidth, remaining)
            } else {
                let w = (totalWidth * column.widthFraction(for: model.columnLayout)).rounded()
                tc.width = max(tc.minWidth, w)
                remaining -= tc.width
            }
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = CGRect(
            x: 8,
            y: 0,
            width: max(0, bounds.width - 16),
            height: max(0, bounds.height - 8)
        )
        layoutColumns()
        noMatchLabel.frame = CGRect(
            x: 24,
            y: FileBrowserStyle.columnHeaderHeight + 40,
            width: max(0, bounds.width - 48),
            height: 44
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = tableView.convert(event.locationInWindow, from: nil)
        updateHoveredRow(tableView.row(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        updateHoveredRow(-1)
    }

    private func updateHoveredRow(_ next: Int) {
        guard next != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = next
        if previous >= 0, previous < tableView.numberOfRows,
            let rowView = tableView.rowView(atRow: previous, makeIfNecessary: false) as? FileTableRowView
        {
            rowView.isHovered = false
        }
        if next >= 0, next < tableView.numberOfRows,
            let rowView = tableView.rowView(atRow: next, makeIfNecessary: false) as? FileTableRowView
        {
            rowView.isHovered = true
        }
    }

    @objc private func handleDoubleClick() {
        let clicked = tableView.clickedRow
        guard clicked >= 0, clicked < model.visibleCount else { return }
        if !tableView.isRowSelected(clicked) {
            tableView.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        }
        onOpenSelected?(false)
    }

    private func handleContextMenu(row: Int, event: NSEvent?) {
        if row >= 0, row < model.visibleCount, !tableView.isRowSelected(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        onContextMenu?(row, event)
    }

    private func handleKeyCommand(_ command: KeyHandlingTableView.Command) -> Bool {
        switch command {
        case .open(let inNewTab):
            guard !selectedRecords.isEmpty else { return false }
            onOpenSelected?(inNewTab)
            return true
        case .parentFolder:
            onNavigateParent?()
            return true
        case .space:
            guard !selectedRecords.isEmpty else { return false }
            onQuickLookOrDetails?()
            return true
        case .details:
            onToggleDetails?()
            return true
        case .find:
            onFocusSearch?()
            return true
        case .toggleHidden:
            onToggleHiddenFiles?()
            return true
        case .copyLocation:
            onCopyLocation?()
            return true
        case .newFolder:
            onNewFolderShortcut?()
            return true
        case .rename:
            guard selectedRecords.count == 1 else { return false }
            onRenameShortcut?()
            return true
        case .trash:
            guard !selectedRecords.isEmpty else { return false }
            onTrashShortcut?()
            return true
        case .undo:
            onUndoShortcut?()
            return true
        case .copy:
            guard !selectedRecords.isEmpty else { return false }
            onCopyShortcut?()
            return true
        case .paste:
            onPasteShortcut?()
            return true
        }
    }

    /// Starts Finder-style inline editing on the row matching `url`.
    @discardableResult
    func beginInlineRename(forURL url: URL) -> Bool {
        let targetPath = FileMutationController.normalizedURLPath(url)
        guard
            let row = (0..<model.visibleCount).first(where: {
                FileMutationController.normalizedURLPath(model.record(at: $0).url) == targetPath
            })
        else { return false }
        return beginInlineRename(atRow: row)
    }

    /// Starts Finder-style inline editing on the row matching `name` (optionally scoped to `directoryURL`,
    /// or the currently selected single row when `name` is nil).
    @discardableResult
    func beginInlineRename(forName name: Data? = nil, in directoryURL: URL? = nil) -> Bool {
        let targetRow: Int?
        if let name {
            if let directoryURL {
                let targetDirPath = FileMutationController.normalizedURLPath(directoryURL)
                targetRow = (0..<model.visibleCount).first {
                    let record = model.record(at: $0)
                    return record.entry.name == name
                        && FileMutationController.normalizedURLPath(record.directoryURL) == targetDirPath
                }
            } else {
                let selected = tableView.selectedRowIndexes
                if selected.count == 1, let row = selected.first,
                    row >= 0, row < model.visibleCount,
                    model.record(at: row).entry.name == name
                {
                    targetRow = row
                } else {
                    targetRow = (0..<model.visibleCount).first { model.record(at: $0).entry.name == name }
                }
            }
        } else {
            let selected = tableView.selectedRowIndexes
            targetRow = selected.count == 1 ? selected.first : nil
        }
        guard let row = targetRow else { return false }
        return beginInlineRename(atRow: row)
    }

    @discardableResult
    private func beginInlineRename(atRow row: Int) -> Bool {
        guard row >= 0, row < model.visibleCount else { return false }
        endInlineRename()
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        guard let nameColIndex = model.columns.firstIndex(of: .name),
            let cell = tableView.view(atColumn: nameColIndex, row: row, makeIfNecessary: true)
                as? FileNameCellView
        else { return false }
        let record = model.record(at: row)
        editingRow = row
        cell.beginEditing(
            initialName: record.displayName,
            isFolder: record.isFolder,
            style: style,
            onCommit: { [weak self] newName in
                guard let self else { return }
                self.editingRow = nil
                self.window?.makeFirstResponder(self.tableView)
                if newName != record.displayName {
                    self.onRenameCommit?(record, newName)
                }
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.editingRow = nil
                self.window?.makeFirstResponder(self.tableView)
            }
        )
        return true
    }

    func endInlineRename() {
        guard let row = editingRow else { return }
        editingRow = nil
        if let nameColIndex = model.columns.firstIndex(of: .name),
            let cell = tableView.view(atColumn: nameColIndex, row: row, makeIfNecessary: false)
                as? FileNameCellView
        {
            cell.cancelEditing()
        }
    }

    var activeRenameField: NSTextField? {
        guard let row = editingRow,
            let nameColIndex = model.columns.firstIndex(of: .name),
            let cell = tableView.view(atColumn: nameColIndex, row: row, makeIfNecessary: false)
                as? FileNameCellView
        else { return nil }
        return cell.renameField
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        model.visibleCount
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("file-row")
        let rowView =
            (tableView.makeView(withIdentifier: identifier, owner: self) as? FileTableRowView)
            ?? FileTableRowView()
        rowView.identifier = identifier
        rowView.applyStyle(style)
        rowView.isHovered = (row == hoveredRow)
        rowView.isDropTarget = (row == highlightedDropRow)
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, row >= 0, row < model.visibleCount,
            let column = FileBrowserColumn(rawValue: tableColumn.identifier.rawValue)
        else { return nil }

        let record = model.record(at: row)
        let isSelected = tableView.isRowSelected(row)

        if column == .name {
            let id = NSUserInterfaceItemIdentifier("file-cell-name")
            let cell =
                (tableView.makeView(withIdentifier: id, owner: self) as? FileNameCellView)
                ?? FileNameCellView()
            cell.identifier = id
            let icon = FileBrowserModel.icon(for: record.entry, displayName: record.displayName)
            let linkTarget = record.entry.target.map(FileBrowserModel.decodeName)
            cell.configure(
                icon: icon,
                isFolder: record.isFolder,
                name: record.displayName,
                linkTarget: linkTarget,
                isSubdued: record.isBarred || record.isHidden,
                style: style,
                isSelected: isSelected
            )
            return cell
        }

        let id = NSUserInterfaceItemIdentifier("file-cell-text-\(column.rawValue)")
        let cell =
            (tableView.makeView(withIdentifier: id, owner: self) as? FileTextCellView)
            ?? FileTextCellView(column: column)
        cell.identifier = id

        let text: String =
            switch column {
            case .name: record.displayName
            case .size: record.entry.size.map(FileBrowserModel.formatSize) ?? ""
            case .kind: FileBrowserModel.kindLabel(for: record.entry, displayName: record.displayName)
            case .folder: record.relativeFolderLabel ?? ""
            case .changed: FileTimeFormatter.string(for: record.entry.modified, now: dateReference)
            case .permissions: FileBrowserModel.permissionsAndOwnerText(for: record.entry)
            case .access: FileBrowserModel.accessSummaryText(for: record.entry)
            }
        cell.configure(text: text, style: style, isSelected: isSelected)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshVisibleCellColors()
        guard !suppressSelectionCallback else { return }
        onSelectionChange?(selectedRecords)
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let column = FileBrowserColumn(rawValue: tableColumn.identifier.rawValue) else { return }
        onSortColumn?(column)
    }

    func tableView(
        _ tableView: NSTableView,
        typeSelectStringFor tableColumn: NSTableColumn?,
        row: Int
    ) -> String? {
        guard row >= 0, row < model.visibleCount else { return nil }
        return model.record(at: row).displayName
    }

    // MARK: - Drag & Drop (Folders, Tabs, and Finder)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row >= 0, row < model.visibleCount, let place = model.place, place.isLocal else { return nil }
        return model.record(at: row).url as NSURL
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let place = model.place else {
            onDragHoverChange?(false, 0, nil)
            return []
        }
        let urls = FileMutationController.readFileURLs(from: info.draggingPasteboard)
        guard !urls.isEmpty else {
            onDragHoverChange?(false, 0, nil)
            return []
        }
        if !place.isLocal && !model.verdict(for: .upload, on: nil).isUsable {
            onDragHoverChange?(false, 0, nil)
            return []
        }

        let targetFolder: URL?
        if dropOperation == .on, row >= 0, row < model.visibleCount, model.record(at: row).isFolder {
            setDropHighlight(row)
            targetFolder = model.record(at: row).url
        } else {
            tableView.setDropRow(-1, dropOperation: .on)
            setDropHighlight(-1)
            targetFolder = nil
        }
        onDragHoverChange?(true, urls.count, targetFolder)

        if !place.isLocal { return .copy }
        let isOption = NSEvent.modifierFlags.contains(.option)
        if isOption { return .copy }
        let isCommand = NSEvent.modifierFlags.contains(.command)
        if isCommand { return .move }
        let mask = info.draggingSourceOperationMask
        return mask.contains(.move) ? .move : .copy
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        defer {
            setDropHighlight(-1)
            onDragHoverChange?(false, 0, nil)
        }
        guard let place = model.place else { return false }
        let urls = FileMutationController.readFileURLs(from: info.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        if !place.isLocal && !model.verdict(for: .upload, on: nil).isUsable {
            return false
        }

        let targetFolder: URL?
        if dropOperation == .on, row >= 0, row < model.visibleCount, model.record(at: row).isFolder {
            targetFolder = model.record(at: row).url
        } else {
            targetFolder = nil
        }

        let isOption = NSEvent.modifierFlags.contains(.option)
        let isCommand = NSEvent.modifierFlags.contains(.command)
        let isCopy: Bool =
            if !place.isLocal {
                true
            } else if isOption {
                true
            } else if isCommand {
                false
            } else {
                !info.draggingSourceOperationMask.contains(.move)
            }
        onDropFiles?(targetFolder, urls, isCopy)
        return true
    }

    func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        setDropHighlight(-1)
        onDragHoverChange?(false, 0, nil)
    }

    private func setDropHighlight(_ next: Int) {
        guard next != highlightedDropRow else { return }
        let previous = highlightedDropRow
        highlightedDropRow = next
        if previous >= 0, previous < tableView.numberOfRows,
            let rowView = tableView.rowView(atRow: previous, makeIfNecessary: false) as? FileTableRowView
        {
            rowView.isDropTarget = false
        }
        if next >= 0, next < tableView.numberOfRows,
            let rowView = tableView.rowView(atRow: next, makeIfNecessary: false) as? FileTableRowView
        {
            rowView.isDropTarget = true
        }
    }

    private func refreshVisibleCellColors() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            let selected = rowView.isSelected
            for col in 0..<tableView.numberOfColumns {
                if let cell = rowView.view(atColumn: col) as? FileTableCellView {
                    cell.applyStyle(style, isSelected: selected)
                }
            }
        }
    }
}

// MARK: - Custom Table, Row, Header, and Cells

@MainActor
final class KeyHandlingTableView: NSTableView {
    enum Command {
        case open(inNewTab: Bool)
        case parentFolder
        case space
        case details
        case find
        case toggleHidden
        case copyLocation
        case newFolder
        case rename
        case trash
        case undo
        case copy
        case paste
    }

    var onKeyCommand: ((Command) -> Bool)?
    var onContextMenu: ((_ row: Int, _ event: NSEvent?) -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 36 || event.keyCode == 76 {  // Return / Enter
            if mods == [.command] {
                if onKeyCommand?(.open(inNewTab: true)) == true { return }
            } else if mods.isEmpty {
                if onKeyCommand?(.open(inNewTab: false)) == true { return }
            }
        }
        if event.keyCode == 126 && mods == [.command] {  // Cmd+Up
            if onKeyCommand?(.parentFolder) == true { return }
        }
        if event.keyCode == 49 && mods.isEmpty {  // Space
            if onKeyCommand?(.space) == true { return }
        }
        if chars == "i" && mods == [.command] {
            if onKeyCommand?(.details) == true { return }
        }
        if chars == "f" && mods == [.command] {
            if onKeyCommand?(.find) == true { return }
        }
        if chars == "." && mods == [.command, .shift] {
            if onKeyCommand?(.toggleHidden) == true { return }
        }
        if chars == "c" && mods == [.command, .option] {
            if onKeyCommand?(.copyLocation) == true { return }
        }
        if chars == "n" && mods == [.command, .shift] {
            if onKeyCommand?(.newFolder) == true { return }
        }
        if event.keyCode == 120 && mods.isEmpty {  // F2
            if onKeyCommand?(.rename) == true { return }
        }
        if (event.keyCode == 51 || event.keyCode == 117) && mods == [.command] {  // Cmd+Delete
            if onKeyCommand?(.trash) == true { return }
        }
        if chars == "z" && mods == [.command] {
            if onKeyCommand?(.undo) == true { return }
        }
        if chars == "c" && mods == [.command] {
            if onKeyCommand?(.copy) == true { return }
        }
        if chars == "v" && mods == [.command] {
            if onKeyCommand?(.paste) == true { return }
        }
        super.keyDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        onContextMenu?(row, event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        onContextMenu?(row, event)
        return nil
    }
}

@MainActor
private final class FileTableRowView: NSTableRowView {
    private var style = FileBrowserStyle(Theme.resolve(scheme: .dark, accent: .blue))
    var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }
    var isDropTarget = false {
        didSet { if isDropTarget != oldValue { needsDisplay = true } }
    }

    func applyStyle(_ newStyle: FileBrowserStyle) {
        style = newStyle
        needsDisplay = true
    }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if isDropTarget {
            style.selection.nsColor.setFill()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
            path.fill()
            style.accent.nsColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()
            return
        }
        guard !isSelected, isHovered else { return }
        style.tile.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        style.selection.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}

@MainActor
private final class FileTableHeaderView: NSTableHeaderView {
    var style = FileBrowserStyle(Theme.resolve(scheme: .dark, accent: .blue))
    var sortColumn: FileBrowserColumn = .name
    var sortAscending = true

    override init(frame frameRect: NSRect) {
        super.init(
            frame: NSRect(x: 0, y: 0, width: frameRect.width, height: FileBrowserStyle.columnHeaderHeight)
        )
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        style.page.nsColor.setFill()
        dirtyRect.fill()

        guard let tableView else { return }
        for (index, column) in tableView.tableColumns.enumerated() {
            let rect = headerRect(ofColumn: index)
            if !rect.intersects(dirtyRect) { continue }
            guard let cell = column.headerCell as? FileTableHeaderCell else { continue }
            let isSorted = cell.column == sortColumn
            cell.drawHeader(in: rect, style: style, isSorted: isSorted, ascending: sortAscending)
        }

        style.border.nsColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

private final class FileTableHeaderCell: NSTableHeaderCell {
    let column: FileBrowserColumn

    init(column: FileBrowserColumn) {
        self.column = column
        super.init(textCell: column.title)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func drawHeader(in rect: NSRect, style: FileBrowserStyle, isSorted: Bool, ascending: Bool) {
        let color = isSorted ? style.text.nsColor : style.text3.nsColor
        let font = TextStyle.captionStrong.font
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let titleStr = column.title as NSString
        let size = titleStr.size(withAttributes: attrs)
        let arrowSize: CGFloat = isSorted ? 11 : 0
        let arrowGap: CGFloat = isSorted ? 4 : 0
        let totalWidth = size.width + arrowGap + arrowSize
        let y = rect.minY + ((rect.height - size.height) / 2).rounded()

        let x: CGFloat =
            column.alignment == .right
            ? max(rect.minX + 10, rect.maxX - 10 - totalWidth)
            : rect.minX + 10

        titleStr.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)

        if isSorted, let ctx = NSGraphicsContext.current?.cgContext {
            let icon: Icon = ascending ? .chevronUp : .chevronDown
            let arrowX = x + size.width + arrowGap
            let arrowY = rect.minY + ((rect.height - arrowSize) / 2).rounded()
            ctx.saveGState()
            ctx.translateBy(x: arrowX, y: arrowY)
            // Flip inside flipped header view so y points down matching Icon.path coordinates.
            let scale = arrowSize / Icon.box
            ctx.scaleBy(x: scale, y: scale)
            ctx.addPath(icon.path)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2.25)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }
}

@MainActor
private protocol FileTableCellView: AnyObject {
    func applyStyle(_ style: FileBrowserStyle, isSelected: Bool)
}

@MainActor
private final class FileNameCellView: NSTableCellView, FileTableCellView, NSTextFieldDelegate {
    private let iconView = IconView(.file, side: 16)
    private let nameLabel = NSTextField(labelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "")
    private(set) var renameBox: InlineRenameBox?
    var renameField: NSTextField? { renameBox?.field }
    private var renameOriginal = ""
    private var renameCommit: ((String) -> Void)?
    private var renameCancel: (() -> Void)?
    private var renameFinished = false
    private var isFolder = false
    private var isSubdued = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(iconView)

        nameLabel.font = TextStyle.compact.font
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.cell?.usesSingleLineMode = true
        addSubview(nameLabel)

        targetLabel.font = TextStyle.compact.font
        targetLabel.lineBreakMode = .byTruncatingTail
        targetLabel.cell?.usesSingleLineMode = true
        targetLabel.isHidden = true
        addSubview(targetLabel)
    }

    required init?(coder: NSCoder) { nil }

    func beginEditing(
        initialName: String,
        isFolder: Bool,
        style: FileBrowserStyle,
        onCommit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        cancelEditing()
        renameOriginal = initialName
        renameCommit = onCommit
        renameCancel = onCancel
        renameFinished = false

        let box = InlineRenameBox(initialName: initialName, style: style)
        box.field.delegate = self
        box.field.setAccessibilityIdentifier("file-rename-field")
        box.field.setAccessibilityLabel("Rename \(initialName)")
        addSubview(box)
        renameBox = box
        nameLabel.isHidden = true
        targetLabel.isHidden = true
        layout()
        box.layout()

        let field = box.field
        window?.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = style.text.nsColor
            let (stem, _) = FileBrowserModel.splitName(initialName, isDirectory: isFolder)
            let stemLength = (stem as NSString).length
            editor.setSelectedRange(NSRange(location: 0, length: stemLength))
        }
    }

    func cancelEditing() {
        guard let box = renameBox else { return }
        renameFinished = true
        renameBox = nil
        renameCommit = nil
        renameCancel = nil
        box.field.delegate = nil
        box.removeFromSuperview()
        nameLabel.isHidden = false
        if !targetLabel.stringValue.isEmpty { targetLabel.isHidden = false }
    }

    private func finishEditing(commit: Bool) {
        guard !renameFinished, let box = renameBox else { return }
        renameFinished = true
        let newValue = box.field.stringValue
        let commitHandler = renameCommit
        let cancelHandler = renameCancel
        renameBox = nil
        renameCommit = nil
        renameCancel = nil
        box.field.delegate = nil
        box.removeFromSuperview()
        nameLabel.isHidden = false
        if !targetLabel.stringValue.isEmpty { targetLabel.isHidden = false }

        if commit, !newValue.isEmpty, newValue != renameOriginal {
            commitHandler?(newValue)
        } else {
            cancelHandler?()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finishEditing(commit: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishEditing(commit: false)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finishEditing(commit: true)
    }

    func configure(
        icon: Icon,
        isFolder: Bool,
        name: String,
        linkTarget: String?,
        isSubdued: Bool,
        style: FileBrowserStyle,
        isSelected: Bool
    ) {
        if renameField != nil { cancelEditing() }
        self.isFolder = isFolder
        self.isSubdued = isSubdued
        iconView.icon = icon
        nameLabel.stringValue = name
        if let linkTarget, !linkTarget.isEmpty {
            targetLabel.stringValue = "→ \(linkTarget)"
            targetLabel.isHidden = false
            setAccessibilityLabel("\(name), link to \(linkTarget)")
        } else {
            targetLabel.stringValue = ""
            targetLabel.isHidden = true
            setAccessibilityLabel(isFolder ? "\(name), folder" : name)
        }
        applyStyle(style, isSelected: isSelected)
        needsLayout = true
    }

    func applyStyle(_ style: FileBrowserStyle, isSelected: Bool) {
        iconView.ink = isFolder ? style.folder : style.text2
        nameLabel.textColor = (isSubdued && !isSelected) ? style.text2.nsColor : style.text.nsColor
        targetLabel.textColor = style.text3.nsColor
        if let renameBox {
            renameBox.applyStyle(style)
        }
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 10, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
        let textX: CGFloat = 10 + 16 + 9
        let available = max(0, bounds.width - textX - 10)
        let lineHeight = ceil(nameLabel.intrinsicContentSize.height)
        let y = ((bounds.height - lineHeight) / 2).rounded()

        if let renameBox {
            let nameW = ceil(
                nameLabel.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24)).width
            )
            let boxW = min(max(180, nameW + 48), available + InlineRenameBox.insetX)
            let boxH: CGFloat = 24
            renameBox.frame = CGRect(
                x: textX - InlineRenameBox.insetX,
                y: ((bounds.height - boxH) / 2).rounded(),
                width: boxW,
                height: boxH
            )
            return
        }

        if targetLabel.isHidden {
            nameLabel.frame = CGRect(x: textX, y: y, width: available, height: lineHeight)
        } else {
            let nameNatural =
                ceil(nameLabel.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24)).width)
                + 4
            let nameWidth = min(nameNatural, available)
            nameLabel.frame = CGRect(x: textX, y: y, width: nameWidth, height: lineHeight)
            let targetX = textX + nameWidth + 5
            let targetWidth = max(0, bounds.width - targetX - 10)
            targetLabel.frame = CGRect(x: targetX, y: y, width: targetWidth, height: lineHeight)
        }
    }
}

@MainActor
private final class FileTextCellView: NSTableCellView, FileTableCellView {
    private let column: FileBrowserColumn
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    init(column: FileBrowserColumn) {
        self.column = column
        super.init(frame: .zero)
        if column == .size {
            label.font = NSFont.monospacedDigitSystemFont(ofSize: TextStyle.compact.size, weight: .regular)
        } else if column.isMonospaced {
            label.font = NSFont.monospacedSystemFont(ofSize: TextStyle.caption.size, weight: .regular)
        } else {
            label.font = TextStyle.compact.font
        }
        label.alignment = column.alignment
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    func configure(text: String, style: FileBrowserStyle, isSelected: Bool) {
        label.stringValue = text
        setAccessibilityLabel(text)
        applyStyle(style, isSelected: isSelected)
    }

    func applyStyle(_ style: FileBrowserStyle, isSelected: Bool) {
        label.textColor = isSelected ? style.text.nsColor : style.text2.nsColor
    }

    override func layout() {
        super.layout()
        let lineHeight = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 10,
            y: ((bounds.height - lineHeight) / 2).rounded(),
            width: max(0, bounds.width - 20),
            height: lineHeight
        )
    }
}

@MainActor
private final class InlineRenameBox: NSView {
    static let insetX: CGFloat = 6

    let field = NSTextField()

    override var isFlipped: Bool { true }

    init(initialName: String, style: FileBrowserStyle) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1.5

        field.isEditable = true
        field.isSelectable = true
        field.stringValue = initialName
        field.font = TextStyle.compact.font
        field.drawsBackground = false
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        addSubview(field)

        applyStyle(style)
    }

    required init?(coder: NSCoder) { nil }

    func applyStyle(_ style: FileBrowserStyle) {
        layer?.borderColor = style.accent.cgColor
        layer?.backgroundColor = style.field.cgColor
        field.textColor = style.text.nsColor
    }

    override func layout() {
        super.layout()
        let lineHeight = ceil(field.intrinsicContentSize.height)
        let y = ((bounds.height - lineHeight) / 2).rounded()
        field.frame = CGRect(
            x: Self.insetX,
            y: y,
            width: max(0, bounds.width - Self.insetX * 2),
            height: lineHeight
        )
    }
}
