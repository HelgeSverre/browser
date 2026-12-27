import AppKit
import Interface
import Networking

@MainActor
private final class FlippedCardView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Conflict Sheet (matching FilesConflict.png)

/// Modal overlay asking the user to Skip, Replace, or Keep both when a destination name exists.
@MainActor
final class FileConflictOverlayView: KitView {
    private let card = FlippedCardView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let incomingBox = FileComparisonBox()
    private let existingBox = FileComparisonBox()
    private let applyAllCheckbox = CompactCheckbox("Do the same for more")
    private let skipButton = Button("Skip", kind: .secondary, size: .regular)
    private let replaceButton = Button("Replace", kind: .secondary, size: .regular)
    private let keepBothButton = Button("Keep both", kind: .primary, size: .regular)

    private var prompt: FileConflictPrompt
    var onDecision: ((FileConflictDecision) -> Void)?

    override var isFlipped: Bool { true }

    init(prompt: FileConflictPrompt) {
        self.prompt = prompt
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("File already exists")
        setAccessibilityIdentifier("file-conflict-sheet")

        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.masksToBounds = false
        addSubview(card)

        titleLabel.font = TextStyle.heading.font
        titleLabel.maximumNumberOfLines = 2
        titleLabel.setAccessibilityIdentifier("file-conflict-title")
        card.addSubview(titleLabel)

        subtitleLabel.font = TextStyle.body.font
        subtitleLabel.maximumNumberOfLines = 2
        card.addSubview(subtitleLabel)

        card.addSubview(incomingBox)
        card.addSubview(existingBox)

        applyAllCheckbox.setAccessibilityIdentifier("file-conflict-apply-all")
        applyAllCheckbox.isHidden = prompt.remainingCount <= 0
        if prompt.remainingCount > 0 {
            applyAllCheckbox.title =
                prompt.remainingCount == 1
                ? "Do the same for 1 more"
                : "Do the same for \(prompt.remainingCount) more"
        }
        card.addSubview(applyAllCheckbox)

        skipButton.setAccessibilityIdentifier("file-conflict-skip")
        skipButton.onPress = { [weak self] in
            guard let self else { return }
            self.onDecision?(.skip(applyToAll: self.applyAllCheckbox.isChecked))
        }
        card.addSubview(skipButton)

        replaceButton.setAccessibilityIdentifier("file-conflict-replace")
        replaceButton.isHidden = !prompt.allowsReplace
        replaceButton.onPress = { [weak self] in
            guard let self else { return }
            self.onDecision?(.replace(applyToAll: self.applyAllCheckbox.isChecked))
        }
        card.addSubview(replaceButton)

        keepBothButton.setAccessibilityIdentifier("file-conflict-keep-both")
        keepBothButton.onPress = { [weak self] in
            guard let self else { return }
            self.onDecision?(.keepBoth(applyToAll: self.applyAllCheckbox.isChecked))
        }
        card.addSubview(keepBothButton)

        configureContent()
        refresh()
    }

    private func configureContent() {
        titleLabel.stringValue = "“\(prompt.itemName)” is already in \(prompt.destinationName)"
        let actionWord: String =
            switch prompt.verb {
            case "Copy": "Copying"
            case "Rename": "Renaming"
            case "Upload": "Uploading"
            case "Download": "Downloading"
            case "New folder": "Creating"
            default: "Moving"
            }
        let kindWord = prompt.existing.kind == .directory ? "folder" : "file"
        subtitleLabel.stringValue =
            "\(actionWord) it there would replace the \(kindWord) with the same name."

        let incomingLabel =
            actionWord == "Copying" ? "Copying" : (actionWord == "New folder" ? "New" : "Moving")
        incomingBox.configure(
            label: incomingLabel,
            sizeText: prompt.incoming?.size.map(FileBrowserModel.formatSize) ?? "—",
            dateText: FileTimeFormatter.string(for: prompt.incoming?.modified)
        )

        var existingHeader = "Already there"
        if case .instant(let existingDate) = prompt.existing.modified,
            case .instant(let incomingDate) = prompt.incoming?.modified
        {
            if existingDate > incomingDate {
                existingHeader = "Already there, newer"
            } else if existingDate < incomingDate {
                existingHeader = "Already there, older"
            } else {
                existingHeader = "Already there, same date"
            }
        }
        existingBox.configure(
            label: existingHeader,
            sizeText: prompt.existing.size.map(FileBrowserModel.formatSize) ?? "—",
            dateText: FileTimeFormatter.string(for: prompt.existing.modified)
        )
    }

    override func mouseDown(with event: NSEvent) {
        // Consume clicks on the dimmed backdrop so the modal stays focused.
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Escape
            onDecision?(.cancel)
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {  // Return
            onDecision?(.keepBoth(applyToAll: applyAllCheckbox.isChecked))
            return
        }
        super.keyDown(with: event)
    }

    override func layout() {
        super.layout()
        let cardW = min(440, max(320, bounds.width - 48))
        let pad: CGFloat = 24
        let innerW = cardW - pad * 2
        let titleH = ceil(
            titleLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height
        )
        let subH = ceil(
            subtitleLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height
        )
        let boxGap: CGFloat = 12
        let boxW = floor((innerW - boxGap) / 2)
        let boxH: CGFloat = 76
        let checkH: CGFloat = applyAllCheckbox.isHidden ? 0 : 28
        let buttonsH: CGFloat = 32

        let cardH =
            pad + titleH + 6 + subH + 18 + boxH + (checkH > 0 ? 14 + checkH : 0) + 20 + buttonsH + pad

        card.frame = CGRect(
            x: ((bounds.width - cardW) / 2).rounded(),
            y: ((bounds.height - cardH) / 2).rounded(),
            width: cardW,
            height: cardH
        )

        var y = pad
        titleLabel.frame = CGRect(x: pad, y: y, width: innerW, height: titleH)
        y += titleH + 6
        subtitleLabel.frame = CGRect(x: pad, y: y, width: innerW, height: subH)
        y += subH + 18

        incomingBox.frame = CGRect(x: pad, y: y, width: boxW, height: boxH)
        existingBox.frame = CGRect(x: pad + boxW + boxGap, y: y, width: boxW, height: boxH)
        y += boxH

        if !applyAllCheckbox.isHidden {
            y += 14
            applyAllCheckbox.frame = CGRect(
                x: pad - CompactCheckboxStyle.padding,
                y: y,
                width: applyAllCheckbox.intrinsicContentSize.width,
                height: checkH
            )
            y += checkH
        }

        y += 20
        let keepW = keepBothButton.intrinsicContentSize.width
        let replaceW = replaceButton.intrinsicContentSize.width
        let skipW = skipButton.intrinsicContentSize.width
        var bx = cardW - pad - keepW
        keepBothButton.frame = CGRect(x: bx, y: y, width: keepW, height: buttonsH)
        bx -= 8 + replaceW
        replaceButton.frame = CGRect(x: bx, y: y, width: replaceW, height: buttonsH)
        bx -= 8 + skipW
        skipButton.frame = CGRect(x: bx, y: y, width: skipW, height: buttonsH)
    }

    override func refresh() {
        let style = FileBrowserStyle(interfaceTheme)
        let isDark = interfaceTheme.scheme == .dark
        layer?.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.50 : 0.25).cgColor
        card.layer?.backgroundColor = style.surface.cgColor
        card.layer?.borderColor = style.border.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = isDark ? 0.45 : 0.16
        card.layer?.shadowRadius = 24
        card.layer?.shadowOffset = CGSize(width: 0, height: -8)

        titleLabel.textColor = style.text.nsColor
        subtitleLabel.textColor = style.text2.nsColor
        incomingBox.apply(style)
        existingBox.apply(style)
        applyAllCheckbox.needsDisplay = true
        skipButton.isOnPanel = true
        replaceButton.isOnPanel = true
        keepBothButton.needsDisplay = true
    }
}

@MainActor
private final class FileComparisonBox: NSView {
    private let headerLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        headerLabel.font = TextStyle.label.font
        addSubview(headerLabel)
        sizeLabel.font = TextStyle.bodyStrong.font
        addSubview(sizeLabel)
        dateLabel.font = TextStyle.label.font
        dateLabel.lineBreakMode = .byTruncatingTail
        addSubview(dateLabel)
    }

    required init?(coder: NSCoder) { nil }

    func configure(label: String, sizeText: String, dateText: String) {
        headerLabel.stringValue = label
        sizeLabel.stringValue = sizeText
        dateLabel.stringValue = dateText.isEmpty ? "Unknown date" : dateText
    }

    func apply(_ style: FileBrowserStyle) {
        layer?.backgroundColor = style.tile.cgColor
        layer?.borderColor = style.border.cgColor
        headerLabel.textColor = style.text3.nsColor
        sizeLabel.textColor = style.text.nsColor
        dateLabel.textColor = style.text2.nsColor
    }

    override func layout() {
        super.layout()
        let innerW = max(0, bounds.width - 24)
        headerLabel.frame = CGRect(x: 12, y: 10, width: innerW, height: 16)
        sizeLabel.frame = CGRect(x: 12, y: 29, width: innerW, height: 18)
        dateLabel.frame = CGRect(x: 12, y: 49, width: innerW, height: 16)
    }
}

// MARK: - Move / Copy Folder Chooser (matching FilesMove.png)

/// Floating folder chooser card for Move To… and Copy To….
@MainActor
final class FileMovePopoverView: KitView, NSTableViewDataSource, NSTableViewDelegate {
    private let card = FlippedCardView()
    private let titleLabel = NSTextField(labelWithString: "")
    let searchField = CompactField(.search, placeholder: "Folder name or path", label: "Folder name or path")
    private let scrollView = NSScrollView()
    let tableView = NSTableView()
    private let newFolderButton = Button("New folder…", kind: .quiet, size: .regular)
    private let cancelButton = Button("Cancel", kind: .secondary, size: .regular)
    private let confirmButton: Button

    private let verb: String
    private let currentFolder: URL
    private let disablingSources: [URL]
    private var rows: [FileDestinationRow] = []
    private var style = FileBrowserStyle(Theme.resolve(scheme: .dark, accent: .blue))
    private let loadRows: (String) async -> [FileDestinationRow]
    private var loadTask: Task<Void, Never>?

    var onConfirm: ((URL) -> Void)?
    var onCancel: (() -> Void)?
    var onNewFolder: ((URL) async -> URL?)?

    override var isFlipped: Bool { true }

    init(
        verb: String,
        itemCount: Int,
        itemName: String?,
        currentFolder: URL,
        disablingSources: [URL],
        loadRows: @escaping (String) async -> [FileDestinationRow]
    ) {
        self.verb = verb
        self.currentFolder = currentFolder
        self.disablingSources = disablingSources
        self.loadRows = loadRows
        self.confirmButton = Button(verb, kind: .primary, size: .regular)
        super.init(frame: .zero)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(verb) to folder")
        setAccessibilityIdentifier("file-move-sheet")

        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        addSubview(card)

        let subject: String =
            if itemCount == 1, let itemName {
                "“\(itemName)”"
            } else {
                "\(itemCount) items"
            }
        titleLabel.stringValue = "\(verb) \(subject) to"
        titleLabel.font = TextStyle.subheading.font
        titleLabel.lineBreakMode = .byTruncatingMiddle
        card.addSubview(titleLabel)

        searchField.setAccessibilityIdentifier("file-move-search")
        searchField.onChange = { [weak self] query in
            self?.reloadRows(query: query)
        }
        card.addSubview(searchField)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        card.addSubview(scrollView)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("dest"))
        column.minWidth = 100
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 28
        tableView.usesAutomaticRowHeights = false
        tableView.intercellSpacing = .zero
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        tableView.setAccessibilityIdentifier("file-move-list")
        scrollView.documentView = tableView

        newFolderButton.setAccessibilityIdentifier("file-move-new-folder")
        newFolderButton.onPress = { [weak self] in
            self?.createSubfolderInSelected()
        }
        card.addSubview(newFolderButton)

        cancelButton.setAccessibilityIdentifier("file-move-cancel")
        cancelButton.onPress = { [weak self] in self?.onCancel?() }
        card.addSubview(cancelButton)

        confirmButton.setAccessibilityIdentifier("file-move-confirm")
        confirmButton.onPress = { [weak self] in self?.confirmSelection() }
        card.addSubview(confirmButton)

        refresh()
        reloadRows(query: "")
    }

    deinit {
        loadTask?.cancel()
    }

    func setRowsForDisplay(_ newRows: [FileDestinationRow], selecting index: Int? = nil) {
        rows = newRows
        tableView.reloadData()
        if let index, rows.indices.contains(index), !rows[index].isDisabled {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if let firstEnabled = rows.firstIndex(where: { !$0.isDisabled }) {
            let usedLast = rows.firstIndex(where: { !$0.isDisabled && $0.badge == "Used last" })
            tableView.selectRowIndexes(
                IndexSet(integer: usedLast ?? firstEnabled),
                byExtendingSelection: false
            )
        }
        confirmButton.isEnabled = selectedDestinationURL() != nil
        needsLayout = true
    }

    func reloadRows(query: String) {
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let next = await self.loadRows(query)
            guard !Task.isCancelled else { return }
            self.setRowsForDisplay(next)
        }
    }

    private func selectedDestinationURL() -> URL? {
        let row = tableView.selectedRow
        guard rows.indices.contains(row), !rows[row].isDisabled else { return nil }
        return rows[row].url
    }

    private func confirmSelection() {
        guard let url = selectedDestinationURL() else { return }
        onConfirm?(url)
    }

    private func createSubfolderInSelected() {
        let base = selectedDestinationURL() ?? currentFolder
        guard let onNewFolder else { return }
        Task { @MainActor [weak self] in
            guard let created = await onNewFolder(base), let self else { return }
            let next = await self.loadRows(self.searchField.text)
            let createdKey = FileMutationController.normalizedURLPath(created)
            let createdIndex = next.firstIndex(where: {
                FileMutationController.normalizedURLPath($0.url) == createdKey
            })
            self.setRowsForDisplay(next, selecting: createdIndex)
        }
    }

    @objc private func handleDoubleClick() {
        confirmSelection()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !card.frame.contains(point) {
            onCancel?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Escape
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {  // Return
            confirmSelection()
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows.indices.contains(row) && !rows[row].isDisabled
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("move-row")
        let view = (tableView.makeView(withIdentifier: id, owner: self) as? MoveRowView) ?? MoveRowView()
        view.identifier = id
        view.selectionColor = style.selection
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("move-cell")
        let cell =
            (tableView.makeView(withIdentifier: id, owner: self) as? MoveDestinationCellView)
            ?? MoveDestinationCellView()
        cell.identifier = id
        cell.configure(row: rows[row], style: style, isSelected: tableView.isRowSelected(row))
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        confirmButton.isEnabled = selectedDestinationURL() != nil
        tableView.enumerateAvailableRowViews { rowView, row in
            if let cell = rowView.view(atColumn: 0) as? MoveDestinationCellView,
                rows.indices.contains(row)
            {
                cell.configure(row: rows[row], style: style, isSelected: rowView.isSelected)
            }
        }
    }

    override func layout() {
        super.layout()
        let cardW = min(340, max(280, bounds.width - 40))
        let cardH = min(370, max(260, bounds.height - 60))
        let pad: CGFloat = 14

        // Place near bottom-left when roomy, matching FilesMove.png.
        let cardX = min(max(20, 210), max(20, bounds.width - cardW - 20))
        let cardY = max(20, bounds.height - cardH - 54)
        card.frame = CGRect(x: cardX.rounded(), y: cardY.rounded(), width: cardW, height: cardH)

        titleLabel.frame = CGRect(x: pad, y: pad, width: cardW - pad * 2, height: 20)
        searchField.frame = CGRect(x: pad, y: pad + 28, width: cardW - pad * 2, height: 30)

        let footerY = cardH - pad - 32
        let scrollY = pad + 28 + 38
        scrollView.frame = CGRect(
            x: pad - 4,
            y: scrollY,
            width: cardW - (pad - 4) * 2,
            height: max(40, footerY - scrollY - 10)
        )
        let listW = max(100, scrollView.bounds.width)
        tableView.tableColumns.first?.width = listW
        tableView.tile()
        tableView.setFrameSize(
            NSSize(width: listW, height: max(scrollView.bounds.height, CGFloat(rows.count) * 28))
        )

        let confirmW = confirmButton.intrinsicContentSize.width
        let cancelW = cancelButton.intrinsicContentSize.width
        let newW = newFolderButton.intrinsicContentSize.width
        confirmButton.frame = CGRect(x: cardW - pad - confirmW, y: footerY, width: confirmW, height: 32)
        cancelButton.frame = CGRect(
            x: confirmButton.frame.minX - 8 - cancelW,
            y: footerY,
            width: cancelW,
            height: 32
        )
        newFolderButton.frame = CGRect(x: pad - 8, y: footerY, width: newW, height: 32)
    }

    override func refresh() {
        style = FileBrowserStyle(interfaceTheme)
        let isDark = interfaceTheme.scheme == .dark
        layer?.backgroundColor = NSColor.clear.cgColor
        card.layer?.backgroundColor = style.surface.cgColor
        card.layer?.borderColor = style.border.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = isDark ? 0.45 : 0.16
        card.layer?.shadowRadius = 20
        card.layer?.shadowOffset = CGSize(width: 0, height: -6)
        titleLabel.textColor = style.text.nsColor
        cancelButton.isOnPanel = true
        tableView.enumerateAvailableRowViews { rowView, row in
            (rowView as? MoveRowView)?.selectionColor = style.selection
            rowView.needsDisplay = true
            if let cell = rowView.view(atColumn: 0) as? MoveDestinationCellView,
                rows.indices.contains(row)
            {
                cell.configure(row: rows[row], style: style, isSelected: rowView.isSelected)
            }
        }
    }
}

@MainActor
private final class MoveRowView: NSTableRowView {
    var selectionColor = RGBA(0x26304F)
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        selectionColor.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}

@MainActor
private final class MoveDestinationCellView: NSTableCellView {
    private let iconView = IconView(.folder, side: 15)
    private let nameLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private var depth: Int = 0

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(iconView)
        nameLabel.font = TextStyle.compact.font
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)
        badgeLabel.font = TextStyle.caption.font
        badgeLabel.alignment = .right
        addSubview(badgeLabel)
    }

    required init?(coder: NSCoder) { nil }

    func configure(row: FileDestinationRow, style: FileBrowserStyle, isSelected: Bool) {
        depth = row.depth
        nameLabel.stringValue = row.name
        badgeLabel.stringValue = row.badge ?? ""
        badgeLabel.isHidden = row.badge == nil
        let ink = row.isDisabled ? style.text3 : (isSelected ? style.text : style.text)
        iconView.ink = row.isDisabled ? style.text3 : style.text2
        nameLabel.textColor = ink.nsColor
        badgeLabel.textColor = style.text3.nsColor
        setAccessibilityLabel(row.badge.map { "\(row.name), \($0)" } ?? row.name)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let indent = CGFloat(depth) * 16 + 10
        iconView.frame = CGRect(x: indent, y: ((bounds.height - 15) / 2).rounded(), width: 15, height: 15)
        let badgeW: CGFloat = badgeLabel.isHidden ? 0 : ceil(badgeLabel.intrinsicContentSize.width) + 6
        badgeLabel.frame = CGRect(
            x: bounds.width - 10 - badgeW,
            y: ((bounds.height - 15) / 2).rounded(),
            width: badgeW,
            height: 15
        )
        let textX = indent + 15 + 8
        let textH = ceil(nameLabel.intrinsicContentSize.height)
        nameLabel.frame = CGRect(
            x: textX,
            y: ((bounds.height - textH) / 2).rounded(),
            width: max(0, bounds.width - textX - 10 - badgeW - 6),
            height: textH
        )
    }
}

// MARK: - Permanent Delete Confirmation (Server or Disk without Trash, matching FilesDelete.png)

@MainActor
final class FileDeleteConfirmOverlayView: KitView {
    private let card = FlippedCardView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let listBox = FlippedCardView()
    private let listScroll = NSScrollView()
    private let listContent = FlippedCardView()
    private var itemRows: [(name: NSTextField, meta: NSTextField)] = []
    private let cancelButton = Button("Cancel", kind: .secondary, size: .regular)
    private let deleteButton: Button

    private let hasItemList: Bool
    private let itemCount: Int
    var onDecision: ((Bool) -> Void)?

    override var isFlipped: Bool { true }

    convenience init(itemCount: Int, itemName: String?) {
        let placeholder: [FileListing.Entry] =
            if itemCount == 1, let itemName {
                [FileListing.Entry(name: Data(itemName.utf8), kind: .file)]
            } else {
                []
            }
        self.init(items: placeholder, host: nil, fallbackCount: itemCount)
    }

    init(items: [FileListing.Entry], host: String?, fallbackCount: Int? = nil) {
        let count = fallbackCount ?? items.count
        self.itemCount = count
        self.hasItemList = host != nil && !items.isEmpty
        let firstName = count == 1 ? items.first.map { FileBrowserModel.decodeName($0.name) } : nil
        let buttonTitle: String =
            if let host, !host.isEmpty {
                count == 1 ? "Delete" : "Delete \(count) items"
            } else {
                "Delete"
            }
        self.deleteButton = Button(buttonTitle, kind: .destructive, size: .regular)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-delete-confirm")

        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        addSubview(card)

        let subject = (count == 1 && firstName != nil) ? "“\(firstName!)”" : "\(count) items"
        if let host, !host.isEmpty {
            titleLabel.stringValue = "Delete \(subject) from \(host)?"
            detailLabel.stringValue = "The server has no Trash, so this cannot be undone."
        } else {
            titleLabel.stringValue = "Delete \(subject) permanently?"
            detailLabel.stringValue =
                "This disk does not have a Trash. The items will be removed right away, and you cannot undo this."
        }
        titleLabel.font = TextStyle.heading.font
        titleLabel.setAccessibilityIdentifier("file-delete-title")
        card.addSubview(titleLabel)

        detailLabel.font = TextStyle.body.font
        detailLabel.setAccessibilityIdentifier("file-delete-detail")
        card.addSubview(detailLabel)

        if hasItemList {
            listBox.wantsLayer = true
            listBox.layer?.cornerRadius = 9
            listBox.layer?.borderWidth = 1
            listBox.layer?.masksToBounds = true
            card.addSubview(listBox)

            listScroll.drawsBackground = false
            listScroll.borderType = .noBorder
            listScroll.hasVerticalScroller = true
            listScroll.autohidesScrollers = true
            listScroll.scrollerStyle = .overlay
            listScroll.setAccessibilityIdentifier("file-delete-items")
            listScroll.documentView = listContent
            listBox.addSubview(listScroll)

            for entry in items {
                let nameLabel = NSTextField(labelWithString: FileBrowserModel.decodeName(entry.name))
                nameLabel.font = TextStyle.compactStrong.font
                nameLabel.lineBreakMode = .byTruncatingMiddle
                listContent.addSubview(nameLabel)

                let metaText: String
                switch entry.kind {
                case .directory:
                    metaText = "Folder"
                case .link:
                    metaText = "Link"
                default:
                    metaText = entry.size.map(FileBrowserModel.formatSize) ?? ""
                }
                let metaLabel = NSTextField(labelWithString: metaText)
                metaLabel.font = TextStyle.compact.font
                metaLabel.alignment = .right
                listContent.addSubview(metaLabel)
                itemRows.append((nameLabel, metaLabel))
            }
        }

        cancelButton.setAccessibilityIdentifier("file-delete-cancel")
        cancelButton.onPress = { [weak self] in self?.onDecision?(false) }
        card.addSubview(cancelButton)

        deleteButton.setAccessibilityIdentifier("file-delete-confirm-button")
        deleteButton.onPress = { [weak self] in self?.onDecision?(true) }
        card.addSubview(deleteButton)
        refresh()
    }

    override func mouseDown(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onDecision?(false)
            return
        }
        super.keyDown(with: event)
    }

    override func layout() {
        super.layout()
        let cardW = min(440, max(320, bounds.width - 48))
        let pad: CGFloat = 24
        let innerW = cardW - pad * 2
        let titleH = ceil(
            titleLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height
        )
        let detailH = ceil(
            detailLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height
        )
        let rowH: CGFloat = 30
        let listPad: CGFloat = 6
        let contentH = CGFloat(itemRows.count) * rowH + listPad * 2
        let maxListH: CGFloat = min(180, max(rowH + listPad * 2, bounds.height - 220))
        let listH: CGFloat = hasItemList ? min(contentH, maxListH) : 0
        let cardH =
            pad + titleH + 8 + detailH + (hasItemList ? 14 + listH : 0) + 20 + 32 + pad

        card.frame = CGRect(
            x: ((bounds.width - cardW) / 2).rounded(),
            y: ((bounds.height - cardH) / 2).rounded(),
            width: cardW,
            height: cardH
        )
        var y = pad
        titleLabel.frame = CGRect(x: pad, y: y, width: innerW, height: titleH)
        y += titleH + 8
        detailLabel.frame = CGRect(x: pad, y: y, width: innerW, height: detailH)
        y += detailH

        if hasItemList {
            y += 14
            listBox.frame = CGRect(x: pad, y: y, width: innerW, height: listH)
            listScroll.frame = listBox.bounds
            listContent.frame = CGRect(x: 0, y: 0, width: innerW, height: max(listH, contentH))
            for (index, row) in itemRows.enumerated() {
                let ry = listPad + CGFloat(index) * rowH
                let metaW: CGFloat =
                    row.meta.stringValue.isEmpty
                    ? 0
                    : min(140, ceil(row.meta.intrinsicContentSize.width) + 4)
                row.meta.frame = CGRect(
                    x: innerW - 12 - metaW,
                    y: ry + ((rowH - 16) / 2).rounded(),
                    width: metaW,
                    height: 16
                )
                row.name.frame = CGRect(
                    x: 12,
                    y: ry + ((rowH - 16) / 2).rounded(),
                    width: max(0, innerW - 24 - (metaW > 0 ? metaW + 8 : 0)),
                    height: 16
                )
            }
            y += listH
        }

        let delW = deleteButton.intrinsicContentSize.width
        let cancelW = cancelButton.intrinsicContentSize.width
        let by = cardH - pad - 32
        deleteButton.frame = CGRect(x: cardW - pad - delW, y: by, width: delW, height: 32)
        cancelButton.frame = CGRect(
            x: deleteButton.frame.minX - 8 - cancelW,
            y: by,
            width: cancelW,
            height: 32
        )
    }

    override func refresh() {
        let style = FileBrowserStyle(interfaceTheme)
        let isDark = interfaceTheme.scheme == .dark
        layer?.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.50 : 0.25).cgColor
        card.layer?.backgroundColor = style.surface.cgColor
        card.layer?.borderColor = style.border.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = isDark ? 0.45 : 0.16
        card.layer?.shadowRadius = 24
        card.layer?.shadowOffset = CGSize(width: 0, height: -8)
        titleLabel.textColor = style.text.nsColor
        detailLabel.textColor = style.text2.nsColor
        listBox.layer?.backgroundColor = style.tile.cgColor
        listBox.layer?.borderColor = style.border.cgColor
        listBox.needsDisplay = true
        for row in itemRows {
            row.name.textColor = style.text.nsColor
            row.meta.textColor = style.text2.nsColor
        }
        cancelButton.isOnPanel = true
    }
}

// MARK: - Permissions Sheet

@MainActor
final class FilePermissionsOverlayView: KitView {
    private let card = FlippedCardView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let octalLabel = NSTextField(labelWithString: "")
    private var roleLabels: [NSTextField] = []
    private var boxes: [[CompactCheckbox]] = []
    private let cancelButton = Button("Cancel", kind: .secondary, size: .regular)
    private let applyButton = Button("Apply", kind: .primary, size: .regular)

    private var currentMode: UInt16
    var onApply: ((UInt16) -> Void)?
    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }

    init(itemName: String, initialMode: UInt16) {
        self.currentMode = initialMode & 0o7777
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("file-permissions-sheet")

        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        addSubview(card)

        titleLabel.stringValue = "Permissions for “\(itemName)”"
        titleLabel.font = TextStyle.heading.font
        titleLabel.lineBreakMode = .byTruncatingMiddle
        card.addSubview(titleLabel)

        octalLabel.font = NSFont.monospacedSystemFont(ofSize: TextStyle.label.size, weight: .medium)
        card.addSubview(octalLabel)

        let roles = ["Owner", "Group", "Everyone"]
        let perms = ["Read", "Write", "Execute"]
        for (rIdx, role) in roles.enumerated() {
            let lbl = NSTextField(labelWithString: role)
            lbl.font = TextStyle.labelStrong.font
            card.addSubview(lbl)
            roleLabels.append(lbl)

            var rowBoxes: [CompactCheckbox] = []
            for (pIdx, perm) in perms.enumerated() {
                let bit: UInt16 = 0o400 >> (rIdx * 3 + pIdx)
                let box = CompactCheckbox(perm, isChecked: (currentMode & bit) != 0)
                box.setAccessibilityIdentifier("file-perm-\(role.lowercased())-\(perm.lowercased())")
                box.onChange = { [weak self] checked in
                    guard let self else { return }
                    if checked {
                        self.currentMode |= bit
                    } else {
                        self.currentMode &= ~bit
                    }
                    self.updateOctalLabel()
                }
                card.addSubview(box)
                rowBoxes.append(box)
            }
            boxes.append(rowBoxes)
        }

        cancelButton.setAccessibilityIdentifier("file-perm-cancel")
        cancelButton.onPress = { [weak self] in self?.onCancel?() }
        card.addSubview(cancelButton)

        applyButton.setAccessibilityIdentifier("file-perm-apply")
        applyButton.onPress = { [weak self] in
            guard let self else { return }
            self.onApply?(self.currentMode)
        }
        card.addSubview(applyButton)

        updateOctalLabel()
        refresh()
    }

    private func updateOctalLabel() {
        octalLabel.stringValue = String(
            format: "%04o  %@",
            currentMode,
            FileBrowserModel.formatMode(currentMode)
        )
    }

    override func mouseDown(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            onApply?(currentMode)
            return
        }
        super.keyDown(with: event)
    }

    override func layout() {
        super.layout()
        let cardW: CGFloat = 390
        let pad: CGFloat = 24
        let cardH: CGFloat = 236
        card.frame = CGRect(
            x: ((bounds.width - cardW) / 2).rounded(),
            y: ((bounds.height - cardH) / 2).rounded(),
            width: cardW,
            height: cardH
        )
        titleLabel.frame = CGRect(x: pad, y: pad, width: cardW - pad * 2, height: 22)
        octalLabel.frame = CGRect(x: pad, y: pad + 26, width: cardW - pad * 2, height: 18)

        var y = pad + 56
        for rIdx in roleLabels.indices {
            roleLabels[rIdx].frame = CGRect(x: pad, y: y + 4, width: 76, height: 16)
            var x = pad + 82
            for box in boxes[rIdx] {
                let w = max(72, box.intrinsicContentSize.width)
                box.frame = CGRect(x: x, y: y, width: w, height: 24)
                x += w + 6
            }
            y += 32
        }

        let by = cardH - pad - 32
        let applyW = applyButton.intrinsicContentSize.width
        let cancelW = cancelButton.intrinsicContentSize.width
        applyButton.frame = CGRect(x: cardW - pad - applyW, y: by, width: applyW, height: 32)
        cancelButton.frame = CGRect(
            x: applyButton.frame.minX - 8 - cancelW,
            y: by,
            width: cancelW,
            height: 32
        )
    }

    override func refresh() {
        let style = FileBrowserStyle(interfaceTheme)
        let isDark = interfaceTheme.scheme == .dark
        layer?.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.50 : 0.25).cgColor
        card.layer?.backgroundColor = style.surface.cgColor
        card.layer?.borderColor = style.border.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = isDark ? 0.45 : 0.16
        card.layer?.shadowRadius = 24
        card.layer?.shadowOffset = CGSize(width: 0, height: -8)
        titleLabel.textColor = style.text.nsColor
        octalLabel.textColor = style.text2.nsColor
        for lbl in roleLabels { lbl.textColor = style.text.nsColor }
        cancelButton.isOnPanel = true
    }
}
