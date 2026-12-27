import AppKit
import Interface
import Networking

/// Native folder view hosted inside `BrowserWindow`'s `PageContainer` for local, FTP, FTPS, and SFTP
/// folders. Reads ONLY `FileListing`, `FilePlace`, `FileAccess`, and verdicts — zero protocol checks.
@MainActor
final class FileBrowserView: KitView {
    private(set) var model: FileBrowserModel
    var hooks = FileBrowserActionHooks()

    // Header
    private let headerBorder = CALayer()
    private let breadcrumbBar = NSView()
    private var crumbButtons: [BreadcrumbButton] = []
    private var crumbSeparators: [IconView] = []
    private let overflowCrumbButton = BreadcrumbButton(
        title: "…",
        icon: nil,
        isCurrent: false,
        accessibilityLabel: "More parent folders"
    )
    private(set) var collapsedBreadcrumbs: [(label: String, url: URL)] = []
    private(set) var currentBreadcrumbLayout = BreadcrumbLayout.empty
    private var chipViews: [FolderChipView] = []
    let searchScopeControl = FileSearchScopeControl()
    let searchField = CompactField(.search, placeholder: "Search this folder", label: "Search this folder")
    let folderMenuButton = IconButton(.more, label: "Folder menu", size: .strip)

    // Connection lost banner
    private let bannerView = ConnectionLostBannerView()

    // Main body
    let table = FileBrowserTable()
    private let stateView = FolderStateView()
    let detailsPanel = FileDetailsPanel()

    // Footer
    private let footerDivider = CALayer()
    private let statusLabel = NSTextField(labelWithString: "")
    private var actionButtons: [FooterActionButton] = []
    private let placeSummaryLabel = NSTextField(labelWithString: "")

    // State & helpers
    private(set) var isDetailsOpen = false
    private var activeMenu: PopupMenu?
    private(set) var activeOverlay: NSView?
    private(set) var mutationController: FileMutationController?
    private let noticeBar = FileMutationNoticeBar()
    private let dropOverlay = FileDropOverlayView()
    private var noticeDismissTask: Task<Void, Never>?
    private var pendingRenameName: Data?
    private let watcher = LocalDirectoryWatcher()
    private let quickLook = LocalFileQuickLook()
    private var liveRefreshTask: Task<Void, Never>?
    let searchController: FileSearchController
    var lastFolderGeneration: UInt64 = 0

    override var isFlipped: Bool { true }

    init(state: FileFolderState, searchController: FileSearchController = FileSearchController()) {
        self.model = FileBrowserModel(state: state)
        self.searchController = searchController
        super.init(frame: .zero)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-browser")
        setAccessibilityLabel(state.folderName)

        layer?.addSublayer(headerBorder)

        breadcrumbBar.wantsLayer = true
        breadcrumbBar.layer?.masksToBounds = true
        breadcrumbBar.setAccessibilityElement(true)
        breadcrumbBar.setAccessibilityRole(.group)
        breadcrumbBar.setAccessibilityLabel("Folder path")
        breadcrumbBar.setAccessibilityIdentifier("file-breadcrumbs")
        overflowCrumbButton.setAccessibilityIdentifier("file-crumb-overflow")
        overflowCrumbButton.isHidden = true
        overflowCrumbButton.onPress = { [weak self] in
            self?.toggleBreadcrumbOverflowMenu()
        }
        breadcrumbBar.addSubview(overflowCrumbButton)
        addSubview(breadcrumbBar)

        searchScopeControl.isHidden = true
        searchScopeControl.onSelectScope = { [weak self] scope in
            self?.handleScopeSelection(scope)
        }
        addSubview(searchScopeControl)

        searchField.setAccessibilityIdentifier("file-search")
        searchField.onChange = { [weak self] query in
            self?.applyFilter(query)
        }
        searchField.editor.target = self
        searchField.editor.action = #selector(searchCommitted)
        addSubview(searchField)

        folderMenuButton.opensMenu = true
        folderMenuButton.setAccessibilityIdentifier("file-folder-menu")
        folderMenuButton.onPress = { [weak self] in
            self?.toggleFolderMenu()
        }
        addSubview(folderMenuButton)

        bannerView.isHidden = true
        bannerView.onReconnect = { [weak self] in
            self?.hooks.onReload?()
        }
        addSubview(bannerView)

        table.onSelectionChange = { [weak self] selected in
            self?.selectionChanged(selected)
        }
        table.onOpenSelected = { [weak self] inNewTab in
            self?.openSelected(inNewTab: inNewTab)
        }
        table.onNavigateParent = { [weak self] in
            self?.navigateToParent()
        }
        table.onQuickLookOrDetails = { [weak self] in
            self?.triggerQuickLookOrDetails()
        }
        table.onToggleDetails = { [weak self] in
            self?.toggleDetails()
        }
        table.onFocusSearch = { [weak self] in
            self?.focusSearch()
        }
        table.onToggleHiddenFiles = { [weak self] in
            self?.toggleHiddenFiles()
        }
        table.onCopyLocation = { [weak self] in
            self?.copySelectedOrFolderLocation()
        }
        table.onSortColumn = { [weak self] column in
            self?.sortBy(column)
        }
        table.onContextMenu = { [weak self] row, event in
            self?.showItemContextMenu(row: row, event: event)
        }
        table.onNewFolderShortcut = { [weak self] in
            guard let self, self.model.verdict(for: .newFolder, on: nil).isUsable else { return }
            self.hooks.onNewFolder?(self.model.state.url)
        }
        table.onRenameShortcut = { [weak self] in
            guard let self, let first = self.table.selectedRecords.first,
                self.model.verdict(for: .rename, on: first.entry).isUsable
            else { return }
            self.hooks.onRename?(first.directoryURL, first.entry)
        }
        table.onTrashShortcut = { [weak self] in
            guard let self else { return }
            let selected = self.table.selectedRecords
            guard !selected.isEmpty else { return }
            if self.model.place?.offers.contains(.trash) == true {
                guard selected.allSatisfy({ self.model.verdict(for: .trash, on: $0.entry).isUsable })
                else { return }
                self.dispatchTrash(selected)
            } else if self.model.place?.offers.contains(.delete) == true {
                guard selected.allSatisfy({ self.model.verdict(for: .delete, on: $0.entry).isUsable })
                else { return }
                self.dispatchDelete(selected)
            }
        }
        table.onUndoShortcut = { [weak self] in
            self?.hooks.onUndo?()
        }
        table.onCopyShortcut = { [weak self] in
            guard let self else { return }
            let selected = self.table.selectedRecords
            guard !selected.isEmpty else { return }
            self.dispatchCopyItems(selected)
        }
        table.onPasteShortcut = { [weak self] in
            guard let self else { return }
            self.hooks.onPaste?(self.model.state.url)
        }
        table.onRenameCommit = { [weak self] record, newName in
            guard let self else { return }
            self.hooks.onRenameCommit?(record.directoryURL, record.entry, newName)
        }
        table.onDropFiles = { [weak self] targetFolder, urls, isCopy in
            guard let self else { return }
            self.setDropOverlayVisible(false)
            let destination = targetFolder ?? self.model.state.url
            if self.model.place?.isLocal == false, let onDropFiles = self.hooks.onDropFiles {
                onDropFiles(destination, urls)
            } else {
                self.hooks.onDropInto?(destination, urls, isCopy)
            }
        }
        table.onDragHoverChange = { [weak self] active, count, targetFolder in
            self?.setDropOverlayVisible(active, itemCount: count, targetFolder: targetFolder)
        }
        addSubview(table)

        registerForDraggedTypes([.fileURL])

        stateView.isHidden = true
        addSubview(stateView)

        detailsPanel.isHidden = true
        addSubview(detailsPanel)

        dropOverlay.isHidden = true
        addSubview(dropOverlay)

        noticeBar.isHidden = true
        noticeBar.onUndo = { [weak self] in
            self?.hooks.onUndo?()
        }
        noticeBar.onStop = { [weak self] in
            self?.mutationController?.stopDelete()
        }
        noticeBar.onDismiss = { [weak self] in
            self?.showNotice(nil)
        }
        addSubview(noticeBar)

        layer?.addSublayer(footerDivider)

        statusLabel.font = TextStyle.label.font
        statusLabel.setAccessibilityIdentifier("file-status")
        addSubview(statusLabel)

        placeSummaryLabel.font = TextStyle.label.font
        placeSummaryLabel.alignment = .right
        placeSummaryLabel.lineBreakMode = .byTruncatingTail
        placeSummaryLabel.setAccessibilityIdentifier("file-place-summary")
        addSubview(placeSummaryLabel)

        watcher.onChange = { [weak self] in
            self?.handleLiveDirectoryChange()
        }

        applyState(state, preservingSelection: false)
    }

    deinit {
        liveRefreshTask?.cancel()
        noticeDismissTask?.cancel()
    }

    // MARK: - Public API

    func update(state: FileFolderState) {
        let sameFolder = model.state.url == state.url
        applyState(state, preservingSelection: sameFolder)
    }

    func focusSearch() {
        searchField.focus()
    }

    func focusPrimaryControl() {
        if model.isShowingTable {
            window?.makeFirstResponder(table.tableView)
        } else if let button = stateView.primaryButton {
            window?.makeFirstResponder(button)
        } else {
            searchField.focus()
        }
    }

    func toggleDetails() {
        guard !table.selectedRecords.isEmpty || isDetailsOpen else { return }
        isDetailsOpen.toggle()
        syncDetailsPanel()
        rebuildFooterActions()
        needsLayout = true
    }

    func toggleHiddenFiles() {
        model.setShowsHiddenFiles(!model.showsHiddenFiles)
        table.update(model: model, preservingSelection: true)
        updateFooterTexts()
    }

    func sortBy(_ column: FileBrowserColumn) {
        model.toggleSort(column: column)
        table.update(model: model, preservingSelection: true)
    }

    func applyFilter(_ query: String) {
        if searchField.text != query {
            searchField.text = query
        }
        if model.isRecursiveSearchActive {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != model.searchState.query {
                searchController.cancelAndClear()
                model.clearRecursiveSearch()
                searchScopeControl.selectedScope = .thisFolder
                searchField.showsFocus = nil
                model.setFilter(query)
                updateSearchChromeVisibility()
                syncBody()
                table.update(model: model, preservingSelection: false)
                rebuildFooterActions()
                updateFooterTexts()
                needsLayout = true
                return
            }
        }
        model.setFilter(query)
        updateSearchChromeVisibility()
        table.update(model: model, preservingSelection: true)
        updateFooterTexts()
        needsLayout = true
    }

    /// Starts a recursive search across subfolders inside the current folder.
    func startRecursiveSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchField.text = trimmed
        model.filterQuery = trimmed
        model.beginRecursiveSearch(query: trimmed)
        searchScopeControl.selectedScope = .subfoldersToo
        searchScopeControl.isHidden = false
        searchField.showsFocus = true
        isDetailsOpen = false

        syncBody()
        table.update(model: model, preservingSelection: false)
        syncDetailsPanel()
        rebuildFooterActions()
        updateFooterTexts()
        needsLayout = true

        if let start = hooks.onStartRecursiveSearch {
            let stream = start(model.state.url, trimmed)
            searchController.start(stream: stream) { [weak self] event in
                self?.handleSearchEvent(event)
            }
        }
        hooks.onRecursiveSearch?(model.state.url, trimmed)
    }

    /// Stops any active recursive search while keeping all results already found.
    func stopRecursiveSearch() {
        searchController.stop()
        model.stopRecursiveSearch()
        syncBody()
        table.update(model: model, preservingSelection: true)
        rebuildFooterActions()
        updateFooterTexts()
        needsLayout = true
    }

    /// Cancels any active recursive search and returns to the open folder view.
    func cancelSearch() {
        searchController.cancelAndClear()
        guard model.isRecursiveSearchActive else { return }
        model.clearRecursiveSearch()
        searchScopeControl.selectedScope = .thisFolder
        searchField.showsFocus = nil
        updateSearchChromeVisibility()
        syncBody()
        table.update(model: model, preservingSelection: false)
        syncDetailsPanel()
        rebuildFooterActions()
        updateFooterTexts()
        needsLayout = true
    }

    private func handleScopeSelection(_ scope: FileSearchScopeControl.Scope) {
        switch scope {
        case .thisFolder:
            cancelSearch()
        case .subfoldersToo:
            let query = searchField.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty {
                searchScopeControl.selectedScope = .thisFolder
                focusSearch()
            } else {
                startRecursiveSearch(query: query)
            }
        }
    }

    private func handleSearchEvent(_ event: FileSearchEvent) {
        model.applySearchEvent(event)
        switch event {
        case .progress:
            updateFooterTexts()
        case .batch, .finished:
            syncBody()
            table.update(model: model, preservingSelection: true)
            rebuildFooterActions()
            updateFooterTexts()
            needsLayout = true
        }
    }

    private func updateSearchChromeVisibility() {
        let hasText = !model.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        searchScopeControl.isHidden = !hasText && !model.isRecursiveSearchActive
    }

    func navigateToParent() {
        guard let parent = model.state.parentURL else { return }
        hooks.onNavigate?(parent)
    }

    @discardableResult
    func beginInlineRename(forURL url: URL) -> Bool {
        table.beginInlineRename(forURL: url)
    }

    @discardableResult
    func beginInlineRename(forName name: Data? = nil, in directoryURL: URL? = nil) -> Bool {
        table.beginInlineRename(forName: name, in: directoryURL)
    }

    func undoLastChange() {
        hooks.onUndo?()
    }

    var canUndoFileChange: Bool {
        mutationController?.canUndo ?? false
    }

    /// Attaches a protocol-agnostic `FileMutationController` and wires mutation hooks cleanly.
    func attachMutationController(_ controller: FileMutationController) {
        mutationController = controller
        controller.place = model.place
        controller.onConflict = { [weak self] prompt in
            guard let self else { return .cancel }
            return await self.presentConflictSheet(prompt)
        }
        controller.onConfirmPermanentDelete = { [weak self] items in
            guard let self else { return false }
            return await self.presentDeleteConfirmSheet(items)
        }
        controller.onNotice = { [weak self] notice in
            self?.showNotice(notice)
        }
        controller.onDeleteProgress = { [weak self] deletedCount, currentName in
            self?.showDeleteProgress(deletedCount: deletedCount, currentName: currentName)
        }
        controller.onDeleteFinished = { [weak self] in
            self?.noticeBar.setStopEnabled(false)
        }
        controller.onDidCreateOrRename = { [weak self] name, startRename in
            guard let self, startRename else { return }
            let nameData = Data(name.utf8)
            if self.table.beginInlineRename(forName: nameData, in: self.model.state.url) {
                self.pendingRenameName = nil
            } else {
                self.pendingRenameName = nameData
            }
        }
        controller.onRefreshNeeded = { [weak self] url in
            self?.handleMutationRefresh(for: url)
        }
        controller.onRefusalSyncNeeded = { [weak self] url in
            guard let self,
                FileMutationController.normalizedURLPath(self.model.state.url)
                    == FileMutationController.normalizedURLPath(url)
            else { return }
            self.syncRefusals(for: url)
        }

        hooks.onNewFolder = { [weak self, weak controller] url in
            guard let self, let controller else { return }
            Task { @MainActor in
                _ = await controller.makeFolder(in: url, startRename: true)
            }
            _ = self
        }
        hooks.onRename = { [weak self] folderURL, entry in
            self?.table.beginInlineRename(forName: entry.name, in: folderURL)
        }
        hooks.onRenameCommit = { [weak controller] folderURL, entry, newName in
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.rename(item: entry, in: folderURL, to: newName)
            }
        }
        hooks.onMove = { [weak self, weak controller] folderURL, entries in
            guard let self, let controller else { return }
            self.presentDestinationSheet(
                verb: "Move",
                entries: entries,
                in: folderURL,
                controller: controller,
                isCopy: false
            )
        }
        hooks.onCopyTo = { [weak self, weak controller] folderURL, entries in
            guard let self, let controller else { return }
            self.presentDestinationSheet(
                verb: "Copy",
                entries: entries,
                in: folderURL,
                controller: controller,
                isCopy: true
            )
        }
        hooks.onDuplicate = { [weak controller] folderURL, entries in
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.duplicate(entries: entries, in: folderURL)
            }
        }
        hooks.onCopyItems = { [weak self] folderURL, entries in
            guard let self, let place = self.model.place else { return }
            let urls = entries.compactMap { place.entryURL(for: $0, in: folderURL) }
            FileMutationController.writeFileURLs(urls, to: .general)
        }
        hooks.onPaste = { [weak self, weak controller] folderURL in
            guard let self, let controller else { return }
            let urls = FileMutationController.readFileURLs(from: .general)
            guard !urls.isEmpty else { return }
            Task { @MainActor in
                _ = await controller.transferURLs(
                    urls,
                    to: folderURL,
                    copy: true,
                    currentFolderURL: self.model.state.url
                )
            }
        }
        hooks.onTrash = { [weak controller] folderURL, entries in
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.trashOrDelete(entries: entries, in: folderURL)
            }
        }
        hooks.onDelete = { [weak controller] folderURL, entries in
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.trashOrDelete(entries: entries, in: folderURL)
            }
        }
        hooks.onChangePermissions = { [weak self, weak controller] folderURL, entry in
            guard let self, let controller else { return }
            self.presentPermissionsSheet(for: entry, in: folderURL, controller: controller)
        }
        hooks.onDropInto = { [weak self, weak controller] destinationFolder, urls, isCopy in
            guard let self, let controller else { return }
            Task { @MainActor in
                _ = await controller.transferURLs(
                    urls,
                    to: destinationFolder,
                    copy: isCopy,
                    currentFolderURL: self.model.state.url
                )
            }
        }
        hooks.onUndo = { [weak controller] in
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.undo()
            }
        }
        rebuildFooterActions()
        syncBody()
    }

    func detachMutationController() {
        mutationController = nil
        dismissActiveOverlay()
        showNotice(nil)
        hooks.onNewFolder = nil
        hooks.onRename = nil
        hooks.onRenameCommit = nil
        hooks.onMove = nil
        hooks.onCopyTo = nil
        hooks.onDuplicate = nil
        hooks.onCopyItems = nil
        hooks.onPaste = nil
        hooks.onTrash = nil
        hooks.onDelete = nil
        hooks.onChangePermissions = nil
        hooks.onDropInto = nil
        hooks.onUndo = nil
        rebuildFooterActions()
        syncBody()
    }

    func showNotice(_ notice: FileMutationNotice?) {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        guard let notice else {
            noticeBar.isHidden = true
            needsLayout = true
            return
        }
        noticeBar.configure(notice: notice, style: FileBrowserStyle(interfaceTheme))
        noticeBar.isHidden = false
        needsLayout = true
        if !notice.isError {
            noticeDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.noticeBar.isHidden = true
            }
        }
    }

    func showDeleteProgress(deletedCount: Int, currentName: String) {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        let label =
            deletedCount == 0
            ? "Deleting \(currentName)…"
            : "Deleting \(currentName)… (\(deletedCount) removed)"
        noticeBar.configureProgress(message: label, style: FileBrowserStyle(interfaceTheme))
        noticeBar.isHidden = false
        needsLayout = true
    }

    /// Updates session-scoped server refusals for the current folder and refreshes menus, bar, and Details.
    func applySessionRefusals(_ map: [FileAction: String]) {
        let folderURL = model.state.url
        model.refusals.clear(for: folderURL)
        for (action, message) in map {
            model.refusals.recordRefusal(action: action, in: folderURL, message: message)
        }
        syncDetailsPanel()
        rebuildFooterActions()
        needsLayout = true
    }

    private func syncRefusals(for url: URL) {
        guard let onLoadRefusals = hooks.onLoadRefusals else { return }
        Task { @MainActor [weak self] in
            let map = await onLoadRefusals(url)
            guard let self, self.model.state.url == url else { return }
            self.applySessionRefusals(map)
        }
    }

    func dismissActiveOverlay() {
        activeOverlay?.removeFromSuperview()
        activeOverlay = nil
    }

    func mountOverlay(_ overlay: NSView) {
        dismissActiveOverlay()
        overlay.frame = bounds
        addSubview(overlay)
        activeOverlay = overlay
        window?.makeFirstResponder(overlay)
    }

    func presentConflictSheet(_ prompt: FileConflictPrompt) async -> FileConflictDecision {
        await withCheckedContinuation { continuation in
            let sheet = FileConflictOverlayView(prompt: prompt)
            var resumed = false
            sheet.onDecision = { [weak self] decision in
                guard !resumed else { return }
                resumed = true
                self?.dismissActiveOverlay()
                continuation.resume(returning: decision)
            }
            mountOverlay(sheet)
        }
    }

    func presentDeleteConfirmSheet(_ items: [FileListing.Entry]) async -> Bool {
        await withCheckedContinuation { continuation in
            let sheet = FileDeleteConfirmOverlayView(items: items, host: model.place?.serverHost)
            var resumed = false
            sheet.onDecision = { [weak self] confirmed in
                guard !resumed else { return }
                resumed = true
                self?.dismissActiveOverlay()
                continuation.resume(returning: confirmed)
            }
            mountOverlay(sheet)
        }
    }

    func presentDestinationSheet(
        verb: String,
        entries: [FileListing.Entry],
        in folderURL: URL,
        controller: FileMutationController,
        isCopy: Bool
    ) {
        presentDestinationSheet(
            verb: verb,
            items: entries.map { (entry: $0, directoryURL: folderURL) },
            currentFolder: folderURL,
            controller: controller,
            isCopy: isCopy
        )
    }

    func presentDestinationSheet(
        verb: String,
        items: [(entry: FileListing.Entry, directoryURL: URL)],
        currentFolder: URL,
        controller: FileMutationController,
        isCopy: Bool
    ) {
        let firstName = items.count == 1 ? FileBrowserModel.decodeName(items[0].entry.name) : nil
        let disablingSources = items.compactMap { item -> URL? in
            guard item.entry.kind == .directory else { return nil }
            return model.place?.entryURL(for: item.entry, in: item.directoryURL)
        }
        let sheet = FileMovePopoverView(
            verb: verb,
            itemCount: items.count,
            itemName: firstName,
            currentFolder: currentFolder,
            disablingSources: disablingSources,
            loadRows: { query in
                await controller.destinationRows(
                    around: currentFolder,
                    searchQuery: query,
                    disablingSources: disablingSources
                )
            }
        )
        sheet.onCancel = { [weak self] in
            self?.dismissActiveOverlay()
        }
        sheet.onConfirm = { [weak self, weak controller] destination in
            self?.dismissActiveOverlay()
            guard let controller else { return }
            Task { @MainActor in
                if isCopy {
                    _ = await controller.copy(items: items, to: destination)
                } else {
                    _ = await controller.move(items: items, to: destination)
                }
            }
        }
        sheet.onNewFolder = { [weak controller] parent in
            guard let controller else { return nil }
            return await controller.makeFolder(in: parent, name: nil, startRename: false)
        }
        mountOverlay(sheet)
    }

    func presentPermissionsSheet(
        for entry: FileListing.Entry,
        in folderURL: URL,
        controller: FileMutationController
    ) {
        let name = FileBrowserModel.decodeName(entry.name)
        let sheet = FilePermissionsOverlayView(itemName: name, initialMode: entry.mode ?? 0o644)
        sheet.onCancel = { [weak self] in
            self?.dismissActiveOverlay()
        }
        sheet.onApply = { [weak self, weak controller] mode in
            self?.dismissActiveOverlay()
            guard let controller else { return }
            Task { @MainActor in
                _ = await controller.changePermissions(of: entry, in: folderURL, to: mode)
            }
        }
        mountOverlay(sheet)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let activeOverlay {
            return activeOverlay.performKeyEquivalent(with: event)
        }
        // Never intercept Undo/Paste/NewFolder while typing inside a text field.
        if window?.firstResponder is NSTextView {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if chars == "n" && mods == [.command, .shift] {
            if model.verdict(for: .newFolder, on: nil).isUsable {
                hooks.onNewFolder?(model.state.url)
                return true
            }
        }
        if chars == "z" && mods == [.command] {
            if canUndoFileChange {
                hooks.onUndo?()
                return true
            }
        }
        if chars == "u" && mods == [.command] {
            if model.place?.isLocal == false, model.verdict(for: .upload, on: nil).isUsable,
                let onUpload = hooks.onUploadFiles
            {
                onUpload(model.state.url)
                return true
            }
        }
        if chars == "v" && mods == [.command] {
            if let onPaste = hooks.onPaste, model.place?.isLocal == true {
                onPaste(model.state.url)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Drop Destination & Overlay

    func setDropOverlayVisible(_ visible: Bool, itemCount: Int = 1, targetFolder: URL? = nil) {
        guard visible, let place = model.place else {
            dropOverlay.isHidden = true
            return
        }
        let destination = targetFolder ?? model.state.url
        let folderName = FileMutationController.folderLabel(for: destination, place: place)
        let noun = itemCount == 1 ? "item" : "items"
        let verb = place.isLocal ? "Copy" : "Upload"
        let icon: Icon = place.isLocal ? .moveFolder : .upload
        dropOverlay.configure(
            icon: icon,
            message: "\(verb) \(itemCount) \(noun) to \(folderName)",
            style: FileBrowserStyle(interfaceTheme)
        )
        dropOverlay.isHidden = false
        needsLayout = true
    }

    var isDropOverlayVisible: Bool { !dropOverlay.isHidden }
    var dropOverlayMessage: String { dropOverlay.message }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let place = model.place else { return [] }
        let urls = FileMutationController.readFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        if !place.isLocal && !model.verdict(for: .upload, on: nil).isUsable {
            return []
        }
        setDropOverlayVisible(true, itemCount: urls.count, targetFolder: model.state.url)
        if !place.isLocal { return .copy }
        return NSEvent.modifierFlags.contains(.option) ? .copy : .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropOverlayVisible(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        setDropOverlayVisible(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { setDropOverlayVisible(false) }
        guard let place = model.place else { return false }
        let urls = FileMutationController.readFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        if !place.isLocal {
            guard model.verdict(for: .upload, on: nil).isUsable else { return false }
            if let onDropFiles = hooks.onDropFiles {
                onDropFiles(model.state.url, urls)
            } else {
                hooks.onDropInto?(model.state.url, urls, true)
            }
            return true
        }
        let isCopy =
            NSEvent.modifierFlags.contains(.option)
            || (!NSEvent.modifierFlags.contains(.command)
                && !sender.draggingSourceOperationMask.contains(.move))
        hooks.onDropInto?(model.state.url, urls, isCopy)
        return true
    }

    /// Key view entry point so Tab from toolbar or initial focus lands cleanly inside the folder view.
    override var nextValidKeyView: NSView? {
        model.isShowingTable ? table.tableView : (stateView.primaryButton ?? searchField.editor)
    }

    // MARK: - State Application

    private func applyState(_ state: FileFolderState, preservingSelection: Bool) {
        let changedFolder = model.state.url != state.url
        if changedFolder {
            searchController.cancelAndClear()
            searchField.text = ""
            searchField.showsFocus = nil
            searchScopeControl.selectedScope = .thisFolder
            searchScopeControl.isHidden = true
            model.filterQuery = ""
            isDetailsOpen = false
            quickLook.close()
        }

        model.update(state: state)
        mutationController?.place = model.place
        setAccessibilityLabel(state.folderName)

        rebuildBreadcrumbs()
        rebuildStatusChips()
        syncBanner()
        syncBody()
        table.update(model: model, preservingSelection: preservingSelection)
        if let pending = pendingRenameName {
            if table.beginInlineRename(forName: pending, in: model.state.url) {
                pendingRenameName = nil
            }
        }
        syncDetailsPanel()
        rebuildFooterActions()
        updateFooterTexts()
        configureDirectoryWatcher()
        refresh()
        needsLayout = true
    }

    private func configureDirectoryWatcher() {
        guard case .loaded(let url, let listing) = model.state,
            listing.place?.offers.contains(.liveUpdates) == true
        else {
            watcher.stop()
            return
        }
        watcher.watch(url: url)
    }

    private static func isSameOrDescendant(_ url: URL, of root: URL) -> Bool {
        let candidate = FileMutationController.normalizedURLPath(url)
        let base = FileMutationController.normalizedURLPath(root)
        if candidate == base { return true }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return candidate.hasPrefix(prefix)
    }

    private func handleMutationRefresh(for url: URL) {
        if model.isRecursiveSearchActive {
            guard Self.isSameOrDescendant(url, of: model.state.url) else { return }
            refreshRootListingInBackground()
            refreshActiveRecursiveSearch()
            return
        }
        guard
            FileMutationController.normalizedURLPath(model.state.url)
                == FileMutationController.normalizedURLPath(url)
        else { return }
        handleLiveDirectoryChange()
    }

    private func refreshRootListingInBackground() {
        guard case .loaded(let url, _) = model.state, let liveRefresh = hooks.onLiveRefresh else { return }
        liveRefreshTask?.cancel()
        liveRefreshTask = Task { @MainActor [weak self] in
            guard let listing = await liveRefresh(url), !Task.isCancelled, let self else { return }
            guard
                FileMutationController.normalizedURLPath(self.model.state.url)
                    == FileMutationController.normalizedURLPath(url)
            else { return }
            self.applyState(.loaded(url: url, listing: listing), preservingSelection: true)
        }
    }

    private func refreshActiveRecursiveSearch() {
        guard model.isRecursiveSearchActive else { return }
        let query = model.searchState.query
        guard !query.isEmpty, let start = hooks.onStartRecursiveSearch else { return }
        let rootURL = model.state.url
        model.beginRecursiveSearch(query: query)
        syncBody()
        table.update(model: model, preservingSelection: false)
        syncDetailsPanel()
        rebuildFooterActions()
        updateFooterTexts()
        needsLayout = true

        let stream = start(rootURL, query)
        searchController.start(stream: stream) { [weak self] event in
            self?.handleSearchEvent(event)
        }
    }

    private func handleLiveDirectoryChange() {
        if model.isRecursiveSearchActive {
            refreshRootListingInBackground()
            return
        }
        guard case .loaded(let url, _) = model.state, let liveRefresh = hooks.onLiveRefresh else { return }
        liveRefreshTask?.cancel()
        liveRefreshTask = Task { @MainActor [weak self] in
            guard let listing = await liveRefresh(url), !Task.isCancelled, let self else { return }
            guard
                FileMutationController.normalizedURLPath(self.model.state.url)
                    == FileMutationController.normalizedURLPath(url),
                !self.model.isRecursiveSearchActive
            else { return }
            self.applyState(.loaded(url: url, listing: listing), preservingSelection: true)
        }
    }

    // MARK: - Header Construction

    private func rebuildBreadcrumbs() {
        if let activeMenu, activeMenu.automationIdentifier == "file-crumb-overflow-popup" {
            activeMenu.dismiss()
            self.activeMenu = nil
            overflowCrumbButton.isMenuOpen = false
        }
        for view in crumbButtons { view.removeFromSuperview() }
        for view in crumbSeparators { view.removeFromSuperview() }
        crumbButtons.removeAll()
        crumbSeparators.removeAll()
        collapsedBreadcrumbs.removeAll()

        let style = FileBrowserStyle(interfaceTheme)
        let crumbs = model.state.breadcrumbs()
        let rootIcon: Icon = model.state.isLocal ? .mac : .server
        for (index, crumb) in crumbs.enumerated() {
            if index > 0 {
                let sep = IconView(.chevronRight, side: 12)
                sep.ink = style.text3
                breadcrumbBar.addSubview(sep)
                crumbSeparators.append(sep)
            }
            let isLast = index == crumbs.count - 1
            let button = BreadcrumbButton(
                title: crumb.label,
                icon: index == 0 ? rootIcon : nil,
                isCurrent: isLast
            )
            button.apply(style)
            button.setAccessibilityIdentifier("file-crumb-\(index)")
            button.onPress = { [weak self] in
                guard !isLast else { return }
                self?.hooks.onNavigate?(crumb.url)
            }
            breadcrumbBar.addSubview(button)
            crumbButtons.append(button)
        }
        overflowCrumbButton.apply(style)
    }

    /// Builds menu elements for the breadcrumb `…` overflow popover (testable directly).
    func breadcrumbOverflowMenuElements() -> [MenuElement] {
        collapsedBreadcrumbs.enumerated().map { offset, crumb in
            .item(
                MenuItem(
                    id: offset,
                    title: crumb.label,
                    leading: .icon(.folder),
                    identifier: "file-crumb-overflow.\(offset)",
                    action: { [weak self] in
                        self?.hooks.onNavigate?(crumb.url)
                    }
                )
            )
        }
    }

    private func rebuildStatusChips() {
        for chip in chipViews { chip.removeFromSuperview() }
        chipViews.removeAll()

        for chip in model.statusChips() {
            let view = FolderChipView(chip: chip)
            addSubview(view)
            chipViews.append(view)
        }
    }

    private func syncBanner() {
        if case .connectionLost(_, let previous, let host, _) = model.state, previous != nil {
            let timeText = previous.map { FileTimeFormatter.shortTime(for: $0.readAt) } ?? ""
            bannerView.configure(
                title: "\(host) stopped answering.",
                detail: timeText.isEmpty
                    ? "This list may be out of date."
                    : "This list is from \(timeText) and may be out of date."
            )
            bannerView.isHidden = false
        } else {
            bannerView.isHidden = true
        }
    }

    private func syncBody() {
        let showTable = model.isShowingTable || model.isRecursiveSearchActive
        table.isHidden = !showTable
        stateView.isHidden = showTable

        guard !showTable else { return }
        switch model.state {
        case .loaded(let url, let listing):
            let canAdd = model.verdict(for: .upload, on: nil).isUsable
            var buttons: [(title: String, isPrimary: Bool, id: String, action: () -> Void)] = []
            if let onNewFolder = hooks.onNewFolder, model.verdict(for: .newFolder, on: nil).isUsable {
                buttons.append(("New folder", false, "file-state-new-folder", { onNewFolder(url) }))
            }
            let detailText: String =
                if listing.place?.isLocal == true && canAdd {
                    "Drop files here to copy them in."
                } else if canAdd {
                    "Drop files here to upload them."
                } else {
                    "This folder has no items."
                }
            stateView.configure(
                icon: .folder,
                title: "This folder is empty",
                detail: detailText,
                quote: nil,
                actions: buttons
            )

        case .macOSPrivate(_, let folderName):
            stateView.configure(
                icon: .lock,
                title: "macOS keeps \(folderName) private",
                detail:
                    "Allow Browser under Files & Folders in System Settings to see what is in this folder.",
                quote: nil,
                actions: [
                    ("Try again", false, "file-state-try-again", { [weak self] in self?.hooks.onReload?() }),
                    (
                        "Open System Settings",
                        true,
                        "file-state-system-settings",
                        {
                            if let settingsURL = URL(
                                string:
                                    "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
                            ) {
                                NSWorkspace.shared.open(settingsURL)
                            }
                        }
                    ),
                ]
            )

        case .refused(let url, let place, let folderName, let parentURL, let parentName, let message):
            let subject = place?.serverAccountSubject ?? "Your account"
            var actions: [(String, Bool, String, () -> Void)] = []
            if let parentURL {
                let backTitle = parentName.map { "Back to \($0)" } ?? "Back"
                actions.append(
                    (
                        backTitle, false, "file-state-back",
                        { [weak self] in self?.hooks.onNavigate?(parentURL) }
                    )
                )
            }
            if place?.isLocal != true {
                actions.append(
                    (
                        "Log in as someone else",
                        true,
                        "file-state-switch-account",
                        { [weak self] in self?.hooks.onSwitchAccount?(url) }
                    )
                )
            } else {
                actions.append(
                    ("Try again", true, "file-state-try-again", { [weak self] in self?.hooks.onReload?() })
                )
            }
            let detail =
                place?.isLocal == true
                ? "Your account does not have permission to open this folder."
                : "The server refused. Another account may have access."
            stateView.configure(
                icon: .lock,
                title: "\(subject) may not open “\(folderName)”",
                detail: detail,
                quote: message,
                actions: actions
            )

        case .connectionLost(_, _, let host, let message):
            stateView.configure(
                icon: .warningMark,
                title: "\(host) stopped answering",
                detail: message ?? "The connection was lost before the folder could be listed.",
                quote: nil,
                actions: [
                    ("Try again", true, "file-state-try-again", { [weak self] in self?.hooks.onReload?() })
                ]
            )

        case .error(_, _, let folderName, let message):
            stateView.configure(
                icon: .warningMark,
                title: "Could not open “\(folderName)”",
                detail: message,
                quote: nil,
                actions: [
                    ("Try again", true, "file-state-try-again", { [weak self] in self?.hooks.onReload?() })
                ]
            )
        }
    }

    // MARK: - Selection, Details & Footer

    private func selectionChanged(_ selected: [FileEntryRecord]) {
        if selected.count != 1 {
            isDetailsOpen = false
        }
        syncDetailsPanel()
        rebuildFooterActions()
        updateFooterTexts()
        if model.place?.offers.contains(.quickLook) == true {
            quickLook.update(urls: selected.map(\.url))
        }
        needsLayout = true
    }

    private func syncDetailsPanel() {
        let selected = table.selectedRecords
        let show = isDetailsOpen && model.isShowingTable && selected.count == 1
        detailsPanel.isHidden = !show
        if show, let first = selected.first {
            detailsPanel.update(record: first, model: model, readLink: hooks.onReadLink)
        } else {
            detailsPanel.update(record: nil, model: model, readLink: nil)
        }
    }

    private func rebuildFooterActions() {
        for button in actionButtons { button.removeFromSuperview() }
        actionButtons.removeAll()

        let selected = table.selectedRecords
        let actions = model.bottomBarActions(for: selected, detailsOpen: isDetailsOpen, hooks: hooks)
        let style = FileBrowserStyle(interfaceTheme)
        for action in actions {
            let button = FooterActionButton(action: action)
            button.apply(style)
            button.onPress = { [weak self] in
                self?.performBarAction(action.id)
            }
            addSubview(button)
            actionButtons.append(button)
        }
        needsLayout = true
    }

    private func updateFooterTexts() {
        let selected = table.selectedRecords
        let style = FileBrowserStyle(interfaceTheme)
        statusLabel.stringValue = model.footerStatusText(selectedRows: selected)
        statusLabel.font = selected.isEmpty ? TextStyle.label.font : TextStyle.labelStrong.font
        statusLabel.textColor = selected.isEmpty ? style.text2.nsColor : style.text.nsColor
        placeSummaryLabel.stringValue = model.footerPlaceSummary()
        placeSummaryLabel.textColor = style.text2.nsColor
        needsLayout = true
    }

    private func recordsGroupedByDirectory(_ selected: [FileEntryRecord]) -> [(URL, [FileListing.Entry])] {
        var order: [String] = []
        var byKey: [String: (URL, [FileListing.Entry])] = [:]
        for record in selected {
            let key = FileMutationController.normalizedURLPath(record.directoryURL)
            if var existing = byKey[key] {
                existing.1.append(record.entry)
                byKey[key] = existing
            } else {
                order.append(key)
                byKey[key] = (record.directoryURL, [record.entry])
            }
        }
        return order.compactMap { byKey[$0] }
    }

    private func dispatchMove(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onMove != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onMove?(groups[0].0, groups[0].1)
        } else if let controller = mutationController {
            let items = selected.map { (entry: $0.entry, directoryURL: $0.directoryURL) }
            presentDestinationSheet(
                verb: "Move",
                items: items,
                currentFolder: model.state.url,
                controller: controller,
                isCopy: false
            )
        } else {
            for (dir, entries) in groups { hooks.onMove?(dir, entries) }
        }
    }

    private func dispatchCopyTo(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onCopyTo != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onCopyTo?(groups[0].0, groups[0].1)
        } else if let controller = mutationController {
            let items = selected.map { (entry: $0.entry, directoryURL: $0.directoryURL) }
            presentDestinationSheet(
                verb: "Copy",
                items: items,
                currentFolder: model.state.url,
                controller: controller,
                isCopy: true
            )
        } else {
            for (dir, entries) in groups { hooks.onCopyTo?(dir, entries) }
        }
    }

    private func dispatchDuplicate(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onDuplicate != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onDuplicate?(groups[0].0, groups[0].1)
        } else if let controller = mutationController {
            let items = selected.map { (entry: $0.entry, directoryURL: $0.directoryURL) }
            Task { @MainActor in
                _ = await controller.duplicate(items: items)
            }
        } else {
            for (dir, entries) in groups { hooks.onDuplicate?(dir, entries) }
        }
    }

    private func dispatchCopyItems(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onCopyItems != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onCopyItems?(groups[0].0, groups[0].1)
        } else if mutationController != nil, let place = model.place {
            let urls = selected.compactMap { place.entryURL(for: $0.entry, in: $0.directoryURL) }
            FileMutationController.writeFileURLs(urls, to: .general)
        } else {
            for (dir, entries) in groups { hooks.onCopyItems?(dir, entries) }
        }
    }

    private func dispatchTrash(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onTrash != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onTrash?(groups[0].0, groups[0].1)
        } else if let controller = mutationController {
            let items = selected.map { (entry: $0.entry, directoryURL: $0.directoryURL) }
            Task { @MainActor in
                _ = await controller.trashOrDelete(items: items)
            }
        } else {
            for (dir, entries) in groups { hooks.onTrash?(dir, entries) }
        }
    }

    private func dispatchDelete(_ selected: [FileEntryRecord]) {
        guard !selected.isEmpty, hooks.onDelete != nil else { return }
        let groups = recordsGroupedByDirectory(selected)
        if groups.count == 1 {
            hooks.onDelete?(groups[0].0, groups[0].1)
        } else if let controller = mutationController {
            let items = selected.map { (entry: $0.entry, directoryURL: $0.directoryURL) }
            Task { @MainActor in
                _ = await controller.trashOrDelete(items: items)
            }
        } else {
            for (dir, entries) in groups { hooks.onDelete?(dir, entries) }
        }
    }

    private func performBarAction(_ id: FileBarActionID) {
        let selected = table.selectedRecords
        switch id {
        case .download:
            downloadSelected()
        case .quickLook:
            triggerQuickLookOrDetails()
        case .rename:
            if let first = selected.first { hooks.onRename?(first.directoryURL, first.entry) }
        case .move:
            dispatchMove(selected)
        case .trash:
            dispatchTrash(selected)
        case .delete:
            dispatchDelete(selected)
        case .details:
            toggleDetails()
        case .stopSearch:
            stopRecursiveSearch()
        }
    }

    // MARK: - Actions

    @objc private func searchCommitted() {
        let query = searchField.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        startRecursiveSearch(query: query)
    }

    private func openSelected(inNewTab: Bool) {
        let selected = table.selectedRecords
        guard !selected.isEmpty else { return }
        if !inNewTab, selected.count == 1, let first = selected.first {
            hooks.onOpen?(first.url, false)
            return
        }
        for (index, record) in selected.enumerated() {
            hooks.onOpen?(record.url, inNewTab || index > 0)
        }
    }

    private func downloadSelected() {
        guard let place = model.place, place.offers.contains(.download) else { return }
        let urls = table.selectedRecords.map(\.url)
        guard !urls.isEmpty else { return }
        hooks.onDownload?(urls)
    }

    private func triggerQuickLookOrDetails() {
        guard let place = model.place else { return }
        let selected = table.selectedRecords
        guard !selected.isEmpty else { return }
        if place.offers.contains(.quickLook) {
            quickLook.toggle(urls: selected.map(\.url))
        } else if selected.count == 1 {
            toggleDetails()
        }
    }

    private func copySelectedOrFolderLocation() {
        guard let place = model.place else { return }
        let selected = table.selectedRecords
        let values: [String]
        if selected.isEmpty {
            values = [place.copyLocationValue(for: model.state.url)]
        } else {
            values = selected.map { place.copyLocationValue(for: $0.url) }
        }
        guard !values.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(values.joined(separator: "\n"), forType: .string)
    }

    private func revealInFinder(_ urls: [URL]) {
        guard model.place?.offers.contains(.revealInFinder) == true, !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func openInTerminal(_ folderURL: URL) {
        guard model.place?.offers.contains(.openInTerminal) == true else { return }
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([folderURL], withApplicationAt: terminalURL, configuration: config)
    }

    // MARK: - Menus (Item Context Menu & Folder `…` Menu)

    /// Builds menu elements for the folder `…` menu (testable directly).
    func folderMenuElements() -> [MenuElement] {
        guard let place = model.place else { return [] }
        let url = model.state.url
        var elements: [MenuElement] = []
        var nextID = 0
        func makeItem(
            _ title: String,
            shortcut: String? = nil,
            trailing: String? = nil,
            checked: Bool = false,
            enabled: Bool = true,
            id: String,
            action: (@MainActor () -> Void)? = nil
        ) -> MenuElement {
            defer { nextID += 1 }
            return .item(
                MenuItem(
                    id: nextID,
                    title: title,
                    trailing: trailing,
                    shortcut: shortcut,
                    isChecked: checked,
                    isEnabled: enabled,
                    identifier: "file-folder-menu.\(id)",
                    action: action
                )
            )
        }

        // Group 1: creation / upload / paste
        let newFolderVerdict = model.verdict(for: .newFolder, on: nil)
        if newFolderVerdict.isShownInMenu {
            if case .refused = newFolderVerdict {
                elements.append(
                    makeItem(
                        "New folder",
                        trailing: model.refusedTrailingText(for: .newFolder, on: nil),
                        enabled: false,
                        id: "new-folder"
                    )
                )
            } else if let onNewFolder = hooks.onNewFolder {
                elements.append(
                    makeItem("New folder", shortcut: "⇧⌘N", id: "new-folder") { onNewFolder(url) }
                )
            }
        }
        if let onPaste = hooks.onPaste, place.isLocal {
            elements.append(makeItem("Paste", shortcut: "⌘V", id: "paste") { onPaste(url) })
        }
        if !place.isLocal {
            let uploadVerdict = model.verdict(for: .upload, on: nil)
            if uploadVerdict.isShownInMenu {
                if case .refused = uploadVerdict {
                    elements.append(
                        makeItem(
                            "Upload files…",
                            trailing: model.refusedTrailingText(for: .upload, on: nil),
                            enabled: false,
                            id: "upload"
                        )
                    )
                } else if let onUpload = hooks.onUploadFiles {
                    elements.append(
                        makeItem("Upload files…", shortcut: "⌘U", id: "upload") { onUpload(url) }
                    )
                }
            }
        }
        if !elements.isEmpty { elements.append(.separator) }

        // Group 2: view & copy
        elements.append(
            makeItem(
                "Show hidden files",
                shortcut: "⇧⌘.",
                checked: model.showsHiddenFiles,
                id: "show-hidden"
            ) { [weak self] in
                self?.toggleHiddenFiles()
            }
        )
        elements.append(
            makeItem(place.copyLocationLabel, shortcut: "⌥⌘C", id: "copy-location") { [weak self] in
                guard let self else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(place.copyLocationValue(for: url), forType: .string)
            }
        )

        // Group 3: place-specific capabilities (Finder/Terminal vs Switch Account/Disconnect)
        var tail: [MenuElement] = []
        if place.offers.contains(.revealInFinder) {
            tail.append(
                makeItem("Show in Finder", id: "show-in-finder") { [weak self] in
                    self?.revealInFinder([url])
                }
            )
        }
        if place.offers.contains(.openInTerminal) {
            tail.append(
                makeItem("Open in Terminal", id: "open-in-terminal") { [weak self] in
                    self?.openInTerminal(url)
                }
            )
        }
        if !place.isLocal {
            tail.append(
                makeItem("Log in as someone else…", id: "switch-account") { [weak self] in
                    self?.hooks.onSwitchAccount?(url)
                }
            )
            tail.append(
                makeItem("Disconnect", id: "disconnect") { [weak self] in
                    self?.hooks.onDisconnect?(url)
                }
            )
        }
        if !tail.isEmpty {
            elements.append(.separator)
            elements.append(contentsOf: tail)
        }
        return elements
    }

    /// Builds context menu elements for the currently selected item(s), honoring the 4-rule verdict table.
    func itemMenuElements(for selected: [FileEntryRecord]) -> [MenuElement] {
        guard let place = model.place, !selected.isEmpty else { return [] }
        let single = selected.count == 1 ? selected[0] : nil
        let urls = selected.map(\.url)
        var elements: [MenuElement] = []
        var nextID = 0
        func makeItem(
            _ title: String,
            shortcut: String? = nil,
            trailing: String? = nil,
            enabled: Bool = true,
            submenu: [MenuElement]? = nil,
            id: String,
            action: (@MainActor () -> Void)? = nil
        ) -> MenuElement {
            defer { nextID += 1 }
            return .item(
                MenuItem(
                    id: nextID,
                    title: title,
                    trailing: trailing,
                    shortcut: shortcut,
                    isEnabled: enabled,
                    submenu: submenu,
                    identifier: "file-item-menu.\(id)",
                    action: action
                )
            )
        }

        // Open / Open in new tab
        let openVerdict = single.map { model.verdict(for: .open, on: $0.entry) } ?? .allowed
        if openVerdict.isShownInMenu {
            let canOpen = openVerdict.isUsable
            elements.append(
                makeItem(
                    "Open",
                    shortcut: canOpen ? "↩" : nil,
                    trailing: canOpen ? nil : "Not allowed",
                    enabled: canOpen,
                    id: "open"
                ) { [weak self] in
                    self?.openSelected(inNewTab: false)
                }
            )
            elements.append(
                makeItem(
                    "Open in new tab",
                    shortcut: canOpen ? "⌘↩" : nil,
                    trailing: canOpen ? nil : "Not allowed",
                    enabled: canOpen,
                    id: "open-new-tab"
                ) { [weak self] in
                    self?.openSelected(inNewTab: true)
                }
            )
        }

        // Open with (only when place offers .openWith and a single local file is selected)
        if place.offers.contains(.openWith), let single, single.entry.kind != .directory {
            let apps = openWithSubmenu(for: single.url, nextID: &nextID)
            if !apps.isEmpty {
                elements.append(makeItem("Open with", submenu: apps, id: "open-with"))
            }
        }

        // Quick Look (only when place offers .quickLook)
        if place.offers.contains(.quickLook) {
            elements.append(
                makeItem("Quick Look", shortcut: "Space", id: "quick-look") { [weak self] in
                    self?.triggerQuickLookOrDetails()
                }
            )
        }

        // Download (only when place offers .download)
        if place.offers.contains(.download) {
            let dlVerdict = single.map { model.verdict(for: .download, on: $0.entry) } ?? .allowed
            if dlVerdict.isShownInMenu {
                let canDownload = dlVerdict.isUsable
                elements.append(
                    makeItem(
                        "Download",
                        shortcut: canDownload ? "⌥⌘↓" : nil,
                        trailing: canDownload ? nil : "Not allowed",
                        enabled: canDownload,
                        id: "download"
                    ) { [weak self] in
                        self?.downloadSelected()
                    }
                )
            }
        }

        // Mutation section (shows refused actions greyed out with server words or "Not allowed")
        var mutationItems: [MenuElement] = []
        if let single, single.entry.kind != .directory, !place.isLocal {
            let replaceVerdict = model.verdict(for: .upload, on: single.entry)
            if case .refused = replaceVerdict {
                mutationItems.append(
                    makeItem(
                        "Replace…",
                        trailing: model.refusedTrailingText(for: .upload, on: single.entry),
                        enabled: false,
                        id: "replace"
                    )
                )
            } else if replaceVerdict.isUsable, let onReplace = hooks.onReplace {
                mutationItems.append(
                    makeItem("Replace…", id: "replace") { onReplace(single.directoryURL, single.entry) }
                )
            }
        }
        if let single {
            let renameVerdict = model.verdict(for: .rename, on: single.entry)
            if case .refused = renameVerdict {
                mutationItems.append(
                    makeItem(
                        "Rename",
                        trailing: model.refusedTrailingText(for: .rename, on: single.entry),
                        enabled: false,
                        id: "rename"
                    )
                )
            } else if renameVerdict.isUsable, let onRename = hooks.onRename {
                mutationItems.append(
                    makeItem("Rename", id: "rename") { onRename(single.directoryURL, single.entry) }
                )
            }
        }
        let moveVerdict = single.map { model.verdict(for: .move, on: $0.entry) } ?? model.verdict(for: .move)
        if case .refused = moveVerdict {
            mutationItems.append(
                makeItem(
                    "Move to…",
                    trailing: model.refusedTrailingText(for: .move, on: single?.entry),
                    enabled: false,
                    id: "move"
                )
            )
        } else if moveVerdict.isUsable, hooks.onMove != nil {
            mutationItems.append(
                makeItem("Move to…", id: "move") { [weak self] in
                    self?.dispatchMove(selected)
                }
            )
        }
        if place.isLocal, hooks.onCopyTo != nil {
            mutationItems.append(
                makeItem("Copy to…", id: "copy-to") { [weak self] in
                    self?.dispatchCopyTo(selected)
                }
            )
        }
        let dupVerdict =
            single.map { model.verdict(for: .duplicate, on: $0.entry) } ?? model.verdict(for: .duplicate)
        if dupVerdict.isUsable, hooks.onDuplicate != nil {
            mutationItems.append(
                makeItem("Duplicate", id: "duplicate") { [weak self] in
                    self?.dispatchDuplicate(selected)
                }
            )
        }
        if place.isLocal, hooks.onCopyItems != nil {
            mutationItems.append(
                makeItem("Copy", shortcut: "⌘C", id: "copy") { [weak self] in
                    self?.dispatchCopyItems(selected)
                }
            )
        }
        if place.offers.contains(.trash) {
            let trashVerdict =
                single.map { model.verdict(for: .trash, on: $0.entry) } ?? model.verdict(for: .trash)
            if case .refused = trashVerdict {
                mutationItems.append(
                    makeItem(
                        "Move to Trash",
                        trailing: model.refusedTrailingText(for: .trash, on: single?.entry),
                        enabled: false,
                        id: "trash"
                    )
                )
            } else if trashVerdict.isUsable, hooks.onTrash != nil {
                mutationItems.append(
                    makeItem("Move to Trash", shortcut: "⌘⌫", id: "trash") { [weak self] in
                        self?.dispatchTrash(selected)
                    }
                )
            }
        } else if place.offers.contains(.delete) {
            let delVerdict =
                single.map { model.verdict(for: .delete, on: $0.entry) } ?? model.verdict(for: .delete)
            if case .refused = delVerdict {
                mutationItems.append(
                    makeItem(
                        "Delete…",
                        trailing: model.refusedTrailingText(for: .delete, on: single?.entry),
                        enabled: false,
                        id: "delete"
                    )
                )
            } else if delVerdict.isUsable, hooks.onDelete != nil {
                mutationItems.append(
                    makeItem("Delete…", shortcut: "⌘⌫", id: "delete") { [weak self] in
                        self?.dispatchDelete(selected)
                    }
                )
            }
        }
        if !mutationItems.isEmpty {
            elements.append(.separator)
            elements.append(contentsOf: mutationItems)
        }

        // Info & system actions
        elements.append(.separator)
        elements.append(
            makeItem(place.copyLocationLabel, shortcut: "⌥⌘C", id: "copy-location") { [weak self] in
                self?.copySelectedOrFolderLocation()
            }
        )
        if place.offers.contains(.revealInFinder) {
            elements.append(
                makeItem("Show in Finder", id: "show-in-finder") { [weak self] in
                    self?.revealInFinder(urls)
                }
            )
        }
        if let single, place.offers.contains(.changePermissions) {
            let permVerdict = model.verdict(for: .changePermissions, on: single.entry)
            if case .refused = permVerdict {
                elements.append(
                    makeItem(
                        "Permissions…",
                        trailing: model.refusedTrailingText(for: .changePermissions, on: single.entry),
                        enabled: false,
                        id: "permissions"
                    )
                )
            } else if permVerdict.isUsable, let onPerm = hooks.onChangePermissions {
                elements.append(
                    makeItem("Permissions…", id: "permissions") {
                        onPerm(single.directoryURL, single.entry)
                    }
                )
            }
        }
        if single != nil {
            elements.append(
                makeItem("Details", shortcut: "⌘I", id: "details") { [weak self] in
                    self?.toggleDetails()
                }
            )
        }
        return elements
    }

    private func openWithSubmenu(for fileURL: URL, nextID: inout Int) -> [MenuElement] {
        let appURLs = NSWorkspace.shared.urlsForApplications(toOpen: fileURL)
        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: fileURL)
        var ordered = appURLs
        if let defaultApp, let idx = ordered.firstIndex(of: defaultApp) {
            ordered.remove(at: idx)
            ordered.insert(defaultApp, at: 0)
        }
        var items: [MenuElement] = []
        for appURL in ordered {
            let name = FileManager.default.displayName(atPath: appURL.path(percentEncoded: false))
            let title = appURL == defaultApp ? "\(name) (default)" : name
            let itemID = nextID
            nextID += 1
            items.append(
                .item(
                    MenuItem(
                        id: itemID,
                        title: title,
                        identifier: "file-open-with.\(KitMenu.slug(name))",
                        action: {
                            let config = NSWorkspace.OpenConfiguration()
                            NSWorkspace.shared.open(
                                [fileURL],
                                withApplicationAt: appURL,
                                configuration: config
                            )
                        }
                    )
                )
            )
        }
        return items
    }

    private func toggleBreadcrumbOverflowMenu() {
        if let activeMenu, activeMenu.isShown,
            activeMenu.automationIdentifier == "file-crumb-overflow-popup"
        {
            activeMenu.dismiss()
            self.activeMenu = nil
            overflowCrumbButton.isMenuOpen = false
            return
        }
        let elements = breadcrumbOverflowMenuElements()
        guard !elements.isEmpty else { return }
        activeMenu?.dismiss()
        let popup = PopupMenu(elements, label: "More parent folders")
        popup.automationIdentifier = "file-crumb-overflow-popup"
        popup.onDismiss = { [weak self, weak popup] in
            guard let self, self.activeMenu === popup else { return }
            self.activeMenu = nil
            self.overflowCrumbButton.isMenuOpen = false
        }
        activeMenu = popup
        overflowCrumbButton.isMenuOpen = true
        popup.show(relativeTo: overflowCrumbButton, edge: .below, alignment: .start)
    }

    private func toggleFolderMenu() {
        if let activeMenu, activeMenu.isShown {
            activeMenu.dismiss()
            self.activeMenu = nil
            folderMenuButton.isOn = false
            return
        }
        let elements = folderMenuElements()
        guard !elements.isEmpty else { return }
        let popup = PopupMenu(elements, label: "Folder")
        popup.automationIdentifier = "file-folder-menu-popup"
        popup.onDismiss = { [weak self, weak popup] in
            guard let self, self.activeMenu === popup else { return }
            self.activeMenu = nil
            self.folderMenuButton.isOn = false
        }
        activeMenu = popup
        folderMenuButton.isOn = true
        popup.show(relativeTo: folderMenuButton, alignment: .end)
    }

    private func showItemContextMenu(row: Int, event: NSEvent?) {
        activeMenu?.dismiss()
        let selected = table.selectedRecords
        guard !selected.isEmpty else { return }
        let elements = itemMenuElements(for: selected)
        guard !elements.isEmpty else { return }
        let title = selected.count == 1 ? selected[0].displayName : "\(selected.count) items"
        let popup = PopupMenu(elements, label: title)
        popup.automationIdentifier = "file-item-menu-popup"
        popup.onDismiss = { [weak self, weak popup] in
            guard let self, self.activeMenu === popup else { return }
            self.activeMenu = nil
        }
        activeMenu = popup
        let point =
            event.map { convert($0.locationInWindow, from: nil) }
            ?? NSPoint(x: 80, y: FileBrowserStyle.headerHeight + 48)
        popup.show(at: point, in: self)
    }

    // MARK: - Layout & Theme

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height

        headerBorder.frame = CGRect(x: 0, y: 0, width: width, height: 1)

        // Header right-to-left: folderMenuButton, searchField, then chips + breadcrumbs on the left.
        let headerY: CGFloat = 0
        let menuSize: CGFloat = 28
        let menuX = max(14, width - 12 - menuSize)
        folderMenuButton.frame = CGRect(
            x: menuX,
            y: headerY + ((FileBrowserStyle.headerHeight - menuSize) / 2).rounded(),
            width: menuSize,
            height: menuSize
        )

        let searchW = min(
            FileBrowserStyle.searchWidth,
            max(FileBrowserStyle.searchMinimumWidth, width * 0.25)
        )
        let searchX = max(14, folderMenuButton.frame.minX - 10 - searchW)
        searchField.frame = CGRect(
            x: searchX,
            y: headerY + ((FileBrowserStyle.headerHeight - FileBrowserStyle.searchHeight) / 2).rounded(),
            width: searchW,
            height: FileBrowserStyle.searchHeight
        )

        var leftBoundary = searchX - 10
        if !searchScopeControl.isHidden {
            let scopeSize = searchScopeControl.intrinsicContentSize
            let scopeX = max(14, searchX - 8 - scopeSize.width)
            searchScopeControl.frame = CGRect(
                x: scopeX,
                y: headerY + ((FileBrowserStyle.headerHeight - scopeSize.height) / 2).rounded(),
                width: scopeSize.width,
                height: scopeSize.height
            )
            leftBoundary = scopeX - 10
        }

        // Compute chips total width so breadcrumbs stay cleanly inside the remaining space.
        var chipsTotalWidth: CGFloat = 0
        for chip in chipViews {
            chipsTotalWidth += chip.intrinsicContentSize.width + 8
        }
        let maxBreadcrumbsWidth = max(60, leftBoundary - 14 - chipsTotalWidth)
        layoutBreadcrumbs(maxWidth: maxBreadcrumbsWidth)

        var chipX = breadcrumbBar.frame.maxX + 10
        for chip in chipViews {
            let size = chip.intrinsicContentSize
            chip.frame = CGRect(
                x: chipX,
                y: headerY + ((FileBrowserStyle.headerHeight - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            chipX += size.width + 8
        }

        // Body top starts after header (+ optional banner).
        var bodyTop = FileBrowserStyle.headerHeight
        if !bannerView.isHidden {
            let bannerHeight: CGFloat = 44
            bannerView.frame = CGRect(
                x: 14,
                y: bodyTop,
                width: max(0, width - 28),
                height: bannerHeight
            )
            bodyTop += bannerHeight + 10
        }

        let footerTop = max(bodyTop, height - FileBrowserStyle.footerHeight)
        let bodyHeight = max(0, footerTop - bodyTop)

        let detailsW: CGFloat = detailsPanel.isHidden ? 0 : min(FileBrowserStyle.detailsWidth, width * 0.4)
        let mainW = max(0, width - detailsW)

        table.frame = CGRect(x: 0, y: bodyTop, width: mainW, height: bodyHeight)
        stateView.frame = CGRect(x: 0, y: bodyTop, width: mainW, height: bodyHeight)
        dropOverlay.frame = CGRect(x: 0, y: bodyTop, width: mainW, height: bodyHeight)
        if !detailsPanel.isHidden {
            detailsPanel.frame = CGRect(x: mainW, y: bodyTop, width: detailsW, height: bodyHeight)
        }

        // Footer
        footerDivider.frame = CGRect(x: 0, y: footerTop, width: width, height: 1)
        let footerCenterY = footerTop + (FileBrowserStyle.footerHeight / 2)

        let statusSize = statusLabel.intrinsicContentSize
        let statusHeight = ceil(statusSize.height)
        statusLabel.frame = CGRect(
            x: 18,
            y: (footerCenterY - statusHeight / 2).rounded(),
            width: ceil(statusSize.width) + 2,
            height: statusHeight
        )

        var actionX = statusLabel.frame.maxX + (statusLabel.stringValue.isEmpty ? 0 : 12)
        for button in actionButtons {
            let size = button.intrinsicContentSize
            button.frame = CGRect(
                x: actionX,
                y: (footerCenterY - size.height / 2).rounded(),
                width: size.width,
                height: size.height
            )
            actionX += size.width + 4
        }

        let summaryWidth = max(0, width - 18 - actionX - 12)
        let summaryHeight = ceil(placeSummaryLabel.intrinsicContentSize.height)
        placeSummaryLabel.frame = CGRect(
            x: actionX + 12,
            y: (footerCenterY - summaryHeight / 2).rounded(),
            width: summaryWidth,
            height: summaryHeight
        )

        if !noticeBar.isHidden {
            let barSize = noticeBar.intrinsicContentSize
            let barW = min(max(220, barSize.width), max(220, mainW - 36))
            let barH: CGFloat = 34
            noticeBar.frame = CGRect(
                x: ((mainW - barW) / 2).rounded(),
                y: max(bodyTop + 8, footerTop - barH - 12),
                width: barW,
                height: barH
            )
        }
        activeOverlay?.frame = bounds
    }

    private func layoutBreadcrumbs(maxWidth: CGFloat) {
        let h = FileBrowserStyle.crumbHeight
        let crumbs = model.state.breadcrumbs()
        let widths = crumbButtons.map { $0.intrinsicContentSize.width }
        let overflowW = overflowCrumbButton.intrinsicContentSize.width
        let result = BreadcrumbLayout.compute(
            naturalWidths: widths,
            overflowButtonWidth: overflowW,
            maxWidth: maxWidth
        )
        currentBreadcrumbLayout = result

        for button in crumbButtons {
            button.isHidden = true
        }
        for placement in result.visibleCrumbs {
            guard placement.index >= 0, placement.index < crumbButtons.count else { continue }
            let button = crumbButtons[placement.index]
            button.isHidden = false
            button.frame = CGRect(x: placement.x, y: 0, width: placement.width, height: h)
        }

        if result.collapsedRange.isEmpty {
            overflowCrumbButton.isHidden = true
            collapsedBreadcrumbs = []
        } else {
            let safeLower = max(0, min(result.collapsedRange.lowerBound, crumbs.count))
            let safeUpper = max(safeLower, min(result.collapsedRange.upperBound, crumbs.count))
            collapsedBreadcrumbs = Array(crumbs[safeLower..<safeUpper])
            overflowCrumbButton.isHidden = false
            overflowCrumbButton.frame = CGRect(
                x: result.overflowX ?? 0,
                y: 0,
                width: result.overflowWidth ?? overflowW,
                height: h
            )
        }

        for (index, sep) in crumbSeparators.enumerated() {
            if index < result.separatorXs.count {
                sep.isHidden = false
                sep.frame = CGRect(
                    x: result.separatorXs[index] + 1,
                    y: ((h - 12) / 2).rounded(),
                    width: 12,
                    height: 12
                )
            } else {
                sep.isHidden = true
            }
        }

        breadcrumbBar.frame = CGRect(
            x: 14,
            y: ((FileBrowserStyle.headerHeight - h) / 2).rounded(),
            width: min(result.totalWidth, max(0, maxWidth)),
            height: h
        )
    }

    override func refresh() {
        let style = FileBrowserStyle(interfaceTheme)
        layer?.backgroundColor = style.page.cgColor
        headerBorder.backgroundColor = style.border.cgColor
        footerDivider.backgroundColor = style.border.cgColor

        for button in crumbButtons { button.apply(style) }
        overflowCrumbButton.apply(style)
        for sep in crumbSeparators { sep.ink = style.text3 }
        for chip in chipViews { chip.apply(style) }
        searchScopeControl.apply(style)
        bannerView.apply(style)
        table.applyStyle(style)
        stateView.apply(style)
        detailsPanel.refresh()
        noticeBar.refreshStyle(style)
        dropOverlay.apply(style)
        for button in actionButtons { button.apply(style) }
        updateFooterTexts()
    }
}

@MainActor
private final class FileDropOverlayView: NSView {
    private let borderLayer = CALayer()
    private let pill = NSView()
    private let iconView = IconView(.upload, side: 16)
    private let label = NSTextField(labelWithString: "")

    private(set) var message = ""

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-drop-overlay")

        borderLayer.borderWidth = 2
        borderLayer.cornerRadius = 10
        layer?.addSublayer(borderLayer)

        pill.wantsLayer = true
        pill.layer?.cornerRadius = 12
        pill.layer?.borderWidth = 1
        pill.layer?.shadowOpacity = 0.14
        pill.layer?.shadowRadius = 16
        pill.layer?.shadowOffset = CGSize(width: 0, height: -6)
        addSubview(pill)

        iconView.lineWidth = 2
        pill.addSubview(iconView)

        label.font = TextStyle.bodyStrong.font
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityIdentifier("file-drop-overlay-label")
        pill.addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(icon: Icon, message: String, style: FileBrowserStyle) {
        iconView.icon = icon
        self.message = message
        label.stringValue = message
        setAccessibilityLabel(message)
        apply(style)
        needsLayout = true
    }

    func apply(_ style: FileBrowserStyle) {
        let wash = style.accent.nsColor.withAlphaComponent(0.08)
        borderLayer.backgroundColor = wash.cgColor
        borderLayer.borderColor = style.accent.cgColor
        pill.layer?.backgroundColor = style.surface.cgColor
        pill.layer?.borderColor = style.border.cgColor
        pill.layer?.shadowColor = NSColor.black.cgColor
        iconView.ink = style.accent
        label.textColor = style.text.nsColor
    }

    override func layout() {
        super.layout()
        borderLayer.frame = bounds.insetBy(dx: 8, dy: 4)
        let textW =
            ceil(
                label.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24)).width
            ) + 6
        let pillW = min(max(120, 18 + 16 + 10 + textW + 18), max(120, bounds.width - 48))
        let pillH: CGFloat = 44
        pill.frame = CGRect(
            x: ((bounds.width - pillW) / 2).rounded(),
            y: ((bounds.height - pillH) / 2).rounded(),
            width: pillW,
            height: pillH
        )
        iconView.frame = CGRect(x: 18, y: ((pillH - 16) / 2).rounded(), width: 16, height: 16)
        let labelH = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 44,
            y: ((pillH - labelH) / 2).rounded(),
            width: max(0, pillW - 60),
            height: labelH
        )
    }
}

@MainActor
private final class FileMutationNoticeBar: NSView {
    private let iconView = IconView(.infoMark, side: 14)
    private let messageLabel = NSTextField(labelWithString: "")
    private let undoButton = Button("Undo", kind: .secondary, size: .small)
    private let stopButton = Button("Stop", kind: .secondary, size: .small)
    private let closeButton = IconButton(.close, label: "Dismiss", size: .strip)
    private var currentNotice: FileMutationNotice?
    private var isProgress = false

    var onUndo: (() -> Void)?
    var onStop: (() -> Void)?
    var onDismiss: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-mutation-notice")

        addSubview(iconView)

        messageLabel.font = TextStyle.compactStrong.font
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.setAccessibilityIdentifier("file-mutation-notice-text")
        addSubview(messageLabel)

        undoButton.setAccessibilityIdentifier("file-mutation-notice-undo")
        undoButton.onPress = { [weak self] in self?.onUndo?() }
        addSubview(undoButton)

        stopButton.setAccessibilityIdentifier("file-mutation-notice-stop")
        stopButton.onPress = { [weak self] in self?.onStop?() }
        stopButton.isHidden = true
        addSubview(stopButton)

        closeButton.setAccessibilityIdentifier("file-mutation-notice-close")
        closeButton.onPress = { [weak self] in self?.onDismiss?() }
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { nil }

    func configure(notice: FileMutationNotice, style: FileBrowserStyle) {
        currentNotice = notice
        isProgress = false
        iconView.icon = notice.isError ? .warningMark : .check
        messageLabel.stringValue = notice.message
        undoButton.isHidden = !notice.offersUndo
        stopButton.isHidden = true
        closeButton.isHidden = false
        setAccessibilityLabel(notice.message)
        refreshStyle(style)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func configureProgress(message: String, style: FileBrowserStyle) {
        currentNotice = nil
        isProgress = true
        iconView.icon = .trash
        messageLabel.stringValue = message
        undoButton.isHidden = true
        stopButton.isHidden = false
        stopButton.isEnabled = true
        closeButton.isHidden = true
        setAccessibilityLabel(message)
        refreshStyle(style)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func setStopEnabled(_ enabled: Bool) {
        stopButton.isEnabled = enabled
    }

    func refreshStyle(_ style: FileBrowserStyle) {
        let isError = currentNotice?.isError == true
        layer?.backgroundColor = (isError ? style.warnBg : style.surface).cgColor
        layer?.borderColor = (isError ? style.warnRing : style.border).cgColor
        iconView.ink = isProgress ? style.text2 : (isError ? style.warn : style.green)
        messageLabel.textColor = (isError ? style.warnInk : style.text).nsColor
        undoButton.isOnPanel = true
        stopButton.isOnPanel = true
    }

    override var intrinsicContentSize: NSSize {
        let msgW = ceil(messageLabel.intrinsicContentSize.width)
        let undoW: CGFloat = undoButton.isHidden ? 0 : undoButton.intrinsicContentSize.width + 8
        let stopW: CGFloat = stopButton.isHidden ? 0 : stopButton.intrinsicContentSize.width + 8
        return NSSize(width: 12 + 14 + 8 + msgW + undoW + stopW + 6 + 24 + 6, height: 34)
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 12, y: ((bounds.height - 14) / 2).rounded(), width: 14, height: 14)
        closeButton.frame = CGRect(
            x: bounds.width - 28,
            y: ((bounds.height - 24) / 2).rounded(),
            width: 24,
            height: 24
        )
        var rightEdge = closeButton.isHidden ? bounds.width - 8 : closeButton.frame.minX - 4
        if !stopButton.isHidden {
            let sw = stopButton.intrinsicContentSize.width
            stopButton.frame = CGRect(
                x: rightEdge - sw,
                y: ((bounds.height - 22) / 2).rounded(),
                width: sw,
                height: 22
            )
            rightEdge = stopButton.frame.minX - 8
        }
        if !undoButton.isHidden {
            let uw = undoButton.intrinsicContentSize.width
            undoButton.frame = CGRect(
                x: rightEdge - uw,
                y: ((bounds.height - 22) / 2).rounded(),
                width: uw,
                height: 22
            )
            rightEdge = undoButton.frame.minX - 8
        }
        let msgH = ceil(messageLabel.intrinsicContentSize.height)
        messageLabel.frame = CGRect(
            x: 34,
            y: ((bounds.height - msgH) / 2).rounded(),
            width: max(0, rightEdge - 34),
            height: msgH
        )
    }
}

// MARK: - Subcomponents

/// Pure geometry and middle-segment collapse calculation for the breadcrumb bar.
struct BreadcrumbLayout: Equatable, Sendable {
    struct Placement: Equatable, Sendable {
        let index: Int
        let x: CGFloat
        let width: CGFloat
    }

    let visibleCrumbs: [Placement]
    let collapsedRange: Range<Int>
    let overflowX: CGFloat?
    let overflowWidth: CGFloat?
    let separatorXs: [CGFloat]
    let totalWidth: CGFloat

    static let empty = BreadcrumbLayout(
        visibleCrumbs: [],
        collapsedRange: 0..<0,
        overflowX: nil,
        overflowWidth: nil,
        separatorXs: [],
        totalWidth: 0
    )

    static func compute(
        naturalWidths: [CGFloat],
        overflowButtonWidth: CGFloat,
        separatorSlotWidth: CGFloat = 14,
        maxWidth: CGFloat
    ) -> BreadcrumbLayout {
        let count = naturalWidths.count
        let limit = max(0, maxWidth)
        let sep = max(0, separatorSlotWidth)
        guard count > 0 else { return .empty }

        if count == 1 {
            let w = min(max(0, naturalWidths[0]), limit)
            return BreadcrumbLayout(
                visibleCrumbs: [Placement(index: 0, x: 0, width: w)],
                collapsedRange: 1..<1,
                overflowX: nil,
                overflowWidth: nil,
                separatorXs: [],
                totalWidth: w
            )
        }

        let naturalTotal =
            naturalWidths.reduce(0) { $0 + max(0, $1) } + CGFloat(count - 1) * sep
        if naturalTotal <= limit {
            var visible: [Placement] = []
            visible.reserveCapacity(count)
            var sepXs: [CGFloat] = []
            sepXs.reserveCapacity(count - 1)
            var x: CGFloat = 0
            for index in 0..<count {
                if index > 0 {
                    sepXs.append(x)
                    x += sep
                }
                let w = max(0, naturalWidths[index])
                visible.append(Placement(index: index, x: x, width: w))
                x += w
            }
            return BreadcrumbLayout(
                visibleCrumbs: visible,
                collapsedRange: count..<count,
                overflowX: nil,
                overflowWidth: nil,
                separatorXs: sepXs,
                totalWidth: x
            )
        }

        if count == 2 {
            let available = max(0, limit - sep)
            let rootNatural = max(0, naturalWidths[0])
            let lastNatural = max(0, naturalWidths[1])
            let half = (available / 2).rounded(.down)
            let reservedLast = min(lastNatural, half)
            let rootW = min(rootNatural, max(0, available - reservedLast))
            let lastW = min(lastNatural, max(0, available - rootW))
            let total = min(limit, rootW + sep + lastW)
            return BreadcrumbLayout(
                visibleCrumbs: [
                    Placement(index: 0, x: 0, width: rootW),
                    Placement(index: 1, x: rootW + sep, width: lastW),
                ],
                collapsedRange: 2..<2,
                overflowX: nil,
                overflowWidth: nil,
                separatorXs: [rootW],
                totalWidth: total
            )
        }

        // count > 2 and naturalTotal > limit: always keep root (0), `…`, and as many full-width
        // trailing segments from the right as fit (always including at least `count - 1`).
        var rootW = max(0, naturalWidths[0])
        var overflowW = max(0, overflowButtonWidth)
        let prefixSeparators = sep * 2

        if rootW + overflowW + prefixSeparators > limit {
            let budget = max(0, limit - prefixSeparators)
            overflowW = min(overflowW, budget)
            rootW = min(rootW, max(0, budget - overflowW))
        }

        let fixedPrefix = rootW + sep + overflowW + sep
        var firstVisibleTail = count - 1
        var tailNaturalSum = max(0, naturalWidths[count - 1])

        // Expand leftward while full-width trailing segments still fit (stop at 2 so collapsedRange is non-empty).
        var candidate = count - 2
        while candidate >= 2 {
            let candidateWidth = max(0, naturalWidths[candidate]) + sep
            if fixedPrefix + tailNaturalSum + candidateWidth <= limit {
                tailNaturalSum += candidateWidth
                firstVisibleTail = candidate
                candidate -= 1
            } else {
                break
            }
        }

        var visible: [Placement] = []
        var sepXs: [CGFloat] = []
        var x: CGFloat = 0

        visible.append(Placement(index: 0, x: x, width: rootW))
        x += rootW

        sepXs.append(x)
        x += sep

        let overflowX = x
        x += overflowW

        for index in firstVisibleTail..<count {
            sepXs.append(x)
            x += sep
            let natural = max(0, naturalWidths[index])
            let w = index == count - 1 ? min(natural, max(0, limit - x)) : natural
            visible.append(Placement(index: index, x: x, width: w))
            x += w
        }

        return BreadcrumbLayout(
            visibleCrumbs: visible,
            collapsedRange: 1..<firstVisibleTail,
            overflowX: overflowX,
            overflowWidth: overflowW,
            separatorXs: sepXs,
            totalWidth: min(x, limit)
        )
    }
}

@MainActor
private final class BreadcrumbButton: KitControl {
    private let titleText: String
    private let accessibilityLabelText: String
    private let isCurrent: Bool
    private let iconView: IconView?
    private let label = NSTextField(labelWithString: "")
    var isMenuOpen = false {
        didSet { if isMenuOpen != oldValue { refresh() } }
    }

    override var isFlipped: Bool { true }

    init(title: String, icon: Icon?, isCurrent: Bool, accessibilityLabel: String? = nil) {
        self.titleText = title
        self.accessibilityLabelText = accessibilityLabel ?? title
        self.isCurrent = isCurrent
        self.iconView = icon.map { IconView($0, side: 15) }
        super.init(frame: .zero)
        if let iconView { addSubview(iconView) }
        label.stringValue = title
        label.font = isCurrent ? TextStyle.labelStrong.font : TextStyle.body.font
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    override var intrinsicContentSize: NSSize {
        let iconW: CGFloat = iconView == nil ? 0 : 15 + 7
        let textW =
            ceil(label.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24)).width) + 4
        return NSSize(width: 7 + iconW + textW + 7, height: FileBrowserStyle.crumbHeight)
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 7
        if let iconView {
            iconView.frame = CGRect(
                x: x,
                y: ((bounds.height - 15) / 2).rounded(),
                width: 15,
                height: 15
            )
            x += 15 + 7
        }
        let lineH = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: x,
            y: ((bounds.height - lineH) / 2).rounded(),
            width: max(0, bounds.width - x - 7),
            height: lineH
        )
    }

    override func refresh() {
        apply(FileBrowserStyle(interfaceTheme))
    }

    func apply(_ style: FileBrowserStyle) {
        let hovered = interaction.contains(.hovered) || interaction.contains(.pressed) || isMenuOpen
        layer?.cornerRadius = 6
        layer?.backgroundColor = (!isCurrent && hovered) ? style.hover.cgColor : NSColor.clear.cgColor
        let ink = (isCurrent || hovered) ? style.text : style.text2
        label.textColor = ink.nsColor
        iconView?.ink = ink
        setGlow(interaction.contains(.focused) ? interfaceTheme.palette.glow : nil, cornerRadius: 6)
    }

    override func accessibilityLabel() -> String? { accessibilityLabelText }
}

@MainActor
private final class FolderChipView: NSView {
    private let chip: FileFolderChip
    private let iconView: IconView
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    init(chip: FileFolderChip) {
        self.chip = chip
        self.iconView = IconView(chip.icon, side: 13)
        self.iconView.lineWidth = 2
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        addSubview(iconView)
        label.stringValue = chip.title
        label.font = TextStyle.captionStrong.font
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(chip.title)
        setAccessibilityIdentifier(chip.identifier)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: 8 + 13 + 5 + ceil(label.intrinsicContentSize.width) + 8,
            height: FileBrowserStyle.chipHeight
        )
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 8, y: ((bounds.height - 13) / 2).rounded(), width: 13, height: 13)
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 8 + 13 + 5,
            y: ((bounds.height - h) / 2).rounded(),
            width: max(0, bounds.width - 34),
            height: h
        )
    }

    func apply(_ style: FileBrowserStyle) {
        layer?.backgroundColor = (chip.isWarning ? style.warnBg : style.tile).cgColor
        let fg = chip.isWarning ? style.warnInk : style.text2
        iconView.ink = fg
        label.textColor = fg.nsColor
    }
}

@MainActor
private final class ConnectionLostBannerView: NSView {
    private let iconView = IconView(.warningMark, side: 16)
    private let textLabel = NSTextField(labelWithString: "")
    private let reconnectButton = Button("Reconnect", kind: .secondary, size: .medium)
    private var titleText = ""
    private var detailText = ""

    var onReconnect: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-connection-lost-banner")

        iconView.lineWidth = 2
        addSubview(iconView)

        textLabel.lineBreakMode = .byTruncatingTail
        addSubview(textLabel)

        reconnectButton.setAccessibilityIdentifier("file-banner-reconnect")
        reconnectButton.onPress = { [weak self] in self?.onReconnect?() }
        addSubview(reconnectButton)
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, detail: String) {
        titleText = title
        detailText = detail
        setAccessibilityLabel("\(title) \(detail)")
    }

    func apply(_ style: FileBrowserStyle) {
        layer?.backgroundColor = style.warnBg.cgColor
        layer?.borderColor = style.warnRing.cgColor
        iconView.ink = style.warn
        let str = NSMutableAttributedString(
            string: titleText,
            attributes: [.font: TextStyle.labelStrong.font, .foregroundColor: style.text.nsColor]
        )
        if !detailText.isEmpty {
            str.append(
                NSAttributedString(
                    string: " " + detailText,
                    attributes: [.font: TextStyle.body.font, .foregroundColor: style.text2.nsColor]
                )
            )
        }
        textLabel.attributedStringValue = str
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 12, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
        let btnSize = reconnectButton.intrinsicContentSize
        reconnectButton.frame = CGRect(
            x: max(36, bounds.width - 8 - btnSize.width),
            y: ((bounds.height - btnSize.height) / 2).rounded(),
            width: btnSize.width,
            height: btnSize.height
        )
        let textH = ceil(textLabel.intrinsicContentSize.height)
        textLabel.frame = CGRect(
            x: 38,
            y: ((bounds.height - textH) / 2).rounded(),
            width: max(0, reconnectButton.frame.minX - 48),
            height: textH
        )
    }
}

@MainActor
private final class FooterActionButton: KitControl {
    private let barAction: FileBarAction
    private let iconView: IconView
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    init(action: FileBarAction) {
        self.barAction = action
        self.iconView = IconView(action.icon, side: 15)
        super.init(frame: .zero)
        addSubview(iconView)
        label.stringValue = action.title
        label.font = TextStyle.compactStrong.font
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityIdentifier("file-action-\(action.id.rawValue)")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: 10 + 15 + 6 + ceil(label.intrinsicContentSize.width) + 10,
            height: FileBrowserStyle.actionButtonHeight
        )
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 10, y: ((bounds.height - 15) / 2).rounded(), width: 15, height: 15)
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 10 + 15 + 6,
            y: ((bounds.height - h) / 2).rounded(),
            width: max(0, bounds.width - 41),
            height: h
        )
    }

    override func refresh() {
        apply(FileBrowserStyle(interfaceTheme))
    }

    func apply(_ style: FileBrowserStyle) {
        let hovered = interaction.contains(.hovered) || interaction.contains(.pressed)
        layer?.cornerRadius = 7
        layer?.backgroundColor = (barAction.isActive || hovered) ? style.hover.cgColor : NSColor.clear.cgColor
        let fg = barAction.isDestructive ? style.danger : style.text
        iconView.ink = fg
        label.textColor = fg.nsColor
        setGlow(interaction.contains(.focused) ? interfaceTheme.palette.glow : nil, cornerRadius: 7)
    }

    override func accessibilityLabel() -> String? { barAction.title }
    override func accessibilityValue() -> Any? { barAction.isActive ? 1 : 0 }
}

@MainActor
private final class FolderStateView: NSView {
    private let iconView = IconView(.folder, side: 36)
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let quoteContainer = NSView()
    private let quoteLabel = NSTextField(labelWithString: "")
    private var actionButtons: [Button] = []

    var primaryButton: Button? { actionButtons.last }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-state")

        iconView.lineWidth = 1.25
        addSubview(iconView)

        titleLabel.font = TextStyle.heading.font
        titleLabel.alignment = .center
        titleLabel.setAccessibilityIdentifier("file-state-title")
        addSubview(titleLabel)

        detailLabel.font = TextStyle.body.font
        detailLabel.alignment = .center
        detailLabel.setAccessibilityIdentifier("file-state-detail")
        addSubview(detailLabel)

        quoteContainer.wantsLayer = true
        quoteContainer.layer?.cornerRadius = 6
        quoteContainer.isHidden = true
        addSubview(quoteContainer)

        quoteLabel.font = NSFont.monospacedSystemFont(ofSize: TextStyle.caption.size, weight: .regular)
        quoteLabel.alignment = .center
        quoteLabel.setAccessibilityIdentifier("file-state-quote")
        quoteContainer.addSubview(quoteLabel)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        icon: Icon,
        title: String,
        detail: String,
        quote: String?,
        actions: [(title: String, isPrimary: Bool, id: String, action: () -> Void)]
    ) {
        iconView.icon = icon
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        setAccessibilityLabel("\(title). \(detail)")

        if let quote, !quote.isEmpty {
            quoteLabel.stringValue = quote
            quoteContainer.isHidden = false
        } else {
            quoteLabel.stringValue = ""
            quoteContainer.isHidden = true
        }

        for button in actionButtons { button.removeFromSuperview() }
        actionButtons.removeAll()
        for spec in actions {
            let button = Button(spec.title, kind: spec.isPrimary ? .primary : .secondary, size: .regular)
            button.setAccessibilityIdentifier(spec.id)
            button.onPress = spec.action
            addSubview(button)
            actionButtons.append(button)
        }
        needsLayout = true
    }

    func apply(_ style: FileBrowserStyle) {
        iconView.ink = style.text3
        titleLabel.textColor = style.text.nsColor
        detailLabel.textColor = style.text2.nsColor
        quoteContainer.layer?.backgroundColor = style.tile.cgColor
        quoteLabel.textColor = style.text2.nsColor
        for button in actionButtons { button.needsDisplay = true }
    }

    override func layout() {
        super.layout()
        let contentW = min(400, max(200, bounds.width - 48))
        let titleH = ceil(
            titleLabel.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height
        )
        let detailH = ceil(
            detailLabel.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height
        )
        let quoteSize = quoteLabel.intrinsicContentSize
        let quoteH: CGFloat = quoteContainer.isHidden ? 0 : ceil(quoteSize.height) + 12
        let buttonsH: CGFloat = actionButtons.isEmpty ? 0 : 32

        var totalH: CGFloat = 36 + 16 + titleH + 8 + detailH
        if quoteH > 0 { totalH += 12 + quoteH }
        if buttonsH > 0 { totalH += 20 + buttonsH }

        var y = max(24, ((bounds.height - totalH) / 2).rounded())
        iconView.frame = CGRect(x: ((bounds.width - 36) / 2).rounded(), y: y, width: 36, height: 36)
        y += 36 + 16

        titleLabel.frame = CGRect(
            x: ((bounds.width - contentW) / 2).rounded(),
            y: y,
            width: contentW,
            height: titleH
        )
        y += titleH + 8

        detailLabel.frame = CGRect(
            x: ((bounds.width - contentW) / 2).rounded(),
            y: y,
            width: contentW,
            height: detailH
        )
        y += detailH

        if quoteH > 0 {
            y += 12
            let qW = min(bounds.width - 48, ceil(quoteSize.width) + 20)
            quoteContainer.frame = CGRect(
                x: ((bounds.width - qW) / 2).rounded(),
                y: y,
                width: qW,
                height: quoteH
            )
            quoteLabel.frame = CGRect(x: 10, y: 6, width: qW - 20, height: quoteH - 12)
            y += quoteH
        }

        if !actionButtons.isEmpty {
            y += 20
            let widths = actionButtons.map { $0.intrinsicContentSize.width }
            let totalW = widths.reduce(0, +) + CGFloat(max(0, actionButtons.count - 1)) * 8
            var bx = ((bounds.width - totalW) / 2).rounded()
            for (index, button) in actionButtons.enumerated() {
                button.frame = CGRect(x: bx, y: y, width: widths[index], height: 32)
                bx += widths[index] + 8
            }
        }
    }
}
