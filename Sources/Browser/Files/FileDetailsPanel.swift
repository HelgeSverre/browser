import AppKit
import ImageIO
import Interface
import Networking

/// Right-hand inspector showing metadata, preview, link target, and "What <account> can do here"
/// for the single selected item.
@MainActor
final class FileDetailsPanel: KitView {
    private let borderLayer = CALayer()
    private let scrollView = NSScrollView()
    private let contentView = FlippedContentView()

    private let previewTile = PreviewTileView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let kindLabel = NSTextField(wrappingLabelWithString: "")

    private var factViews: [(key: NSTextField, value: NSTextField)] = []
    private let capabilityDivider = CALayer()
    private let capabilityTitle = NSTextField(wrappingLabelWithString: "")
    private var capabilityRowViews: [CapabilityRowView] = []
    private let capabilityNote = NSTextField(wrappingLabelWithString: "")

    private var entry: FileListing.Entry?
    private var place: FilePlace?
    private var folderURL: URL?
    private var capabilities: [FileCapabilityRow] = []
    private var resolvedLinkTarget: String?
    private var imageDimensions: String?
    private var asyncTask: Task<Void, Never>?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Details")
        setAccessibilityIdentifier("file-details")

        layer?.addSublayer(borderLayer)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = contentView
        addSubview(scrollView)

        contentView.wantsLayer = true
        contentView.addSubview(previewTile)

        nameLabel.font = TextStyle.subheading.font
        nameLabel.maximumNumberOfLines = 0
        nameLabel.lineBreakMode = .byCharWrapping
        nameLabel.isSelectable = true
        nameLabel.setAccessibilityIdentifier("file-details-name")
        contentView.addSubview(nameLabel)

        kindLabel.font = TextStyle.label.font
        kindLabel.maximumNumberOfLines = 2
        kindLabel.setAccessibilityIdentifier("file-details-kind")
        contentView.addSubview(kindLabel)

        contentView.layer?.addSublayer(capabilityDivider)

        capabilityTitle.font = TextStyle.labelStrong.font
        capabilityTitle.setAccessibilityIdentifier("file-details-capabilities-title")
        contentView.addSubview(capabilityTitle)

        capabilityNote.font = TextStyle.caption.font
        capabilityNote.maximumNumberOfLines = 0
        capabilityNote.setAccessibilityIdentifier("file-details-capabilities-note")
        contentView.addSubview(capabilityNote)
    }

    deinit {
        asyncTask?.cancel()
    }

    func update(
        record: FileEntryRecord?,
        model: FileBrowserModel,
        readLink: ((URL) async -> Data?)?
    ) {
        asyncTask?.cancel()
        asyncTask = nil
        resolvedLinkTarget = nil
        imageDimensions = nil
        previewTile.setPreviewImage(nil)

        guard let record, let place = model.place else {
            entry = nil
            self.place = nil
            folderURL = nil
            capabilities = []
            rebuildContent()
            return
        }

        let item = record.entry
        entry = item
        self.place = place
        folderURL = record.directoryURL
        capabilities = model.capabilityRows(for: item)

        let icon = FileBrowserModel.icon(for: item, displayName: record.displayName)
        previewTile.setIcon(icon, isFolder: item.kind == .directory)

        nameLabel.stringValue = record.displayName
        let kind = FileBrowserModel.kindLabel(for: item, displayName: record.displayName)
        if let size = item.size {
            kindLabel.stringValue = "\(kind), \(FileBrowserModel.formatSize(size))"
        } else {
            kindLabel.stringValue = kind
        }

        rebuildContent()

        // Load link target on demand for symlinks without a target (e.g. SFTP readlink).
        if item.kind == .link, item.target == nil, let readLink {
            let itemURL = record.url
            resolvedLinkTarget = "Loading…"
            rebuildContent()
            asyncTask = Task { @MainActor [weak self] in
                let targetData = await readLink(itemURL)
                guard !Task.isCancelled, let self, self.entry == item else { return }
                self.resolvedLinkTarget = targetData.map(FileBrowserModel.decodeName) ?? "Unknown"
                self.rebuildContent()
            }
            return
        }

        // Load thumbnail & pixel dimensions asynchronously for local image files.
        if place.isLocal, item.kind == .file, icon == .fileImage {
            let itemURL = record.url
            asyncTask = Task { @MainActor [weak self] in
                let loaded = await Task.detached(priority: .utility) {
                    Self.loadLocalImagePreview(at: itemURL)
                }.value
                guard !Task.isCancelled, let self, self.entry == item else { return }
                if let loaded {
                    let image = NSImage(
                        cgImage: loaded.cgImage,
                        size: NSSize(width: loaded.cgImage.width, height: loaded.cgImage.height)
                    )
                    self.previewTile.setPreviewImage(image)
                    self.imageDimensions = "\(loaded.width) × \(loaded.height)"
                    self.rebuildContent()
                }
            }
        }
    }

    private nonisolated static func loadLocalImagePreview(
        at url: URL
    ) -> (cgImage: CGImage, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let w = width > 0 ? width : cgImage.width
        let h = height > 0 ? height : cgImage.height
        return (cgImage, w, h)
    }

    private func rebuildContent() {
        for pair in factViews {
            pair.key.removeFromSuperview()
            pair.value.removeFromSuperview()
        }
        factViews.removeAll()

        for row in capabilityRowViews {
            row.removeFromSuperview()
        }
        capabilityRowViews.removeAll()

        guard let entry, let place, let folderURL else {
            needsLayout = true
            needsDisplay = true
            return
        }

        let facts = buildFacts(entry: entry, place: place, folderURL: folderURL)
        for (index, fact) in facts.enumerated() {
            let keyField = NSTextField(labelWithString: fact.key)
            keyField.font = TextStyle.label.font
            keyField.setAccessibilityElement(false)
            let valueField = NSTextField(wrappingLabelWithString: fact.value)
            valueField.font = TextStyle.label.font
            valueField.isSelectable = true
            valueField.setAccessibilityLabel("\(fact.key): \(fact.value)")
            valueField.setAccessibilityIdentifier("file-details-fact-\(index)")
            contentView.addSubview(keyField)
            contentView.addSubview(valueField)
            factViews.append((keyField, valueField))
        }

        let hasCaps = !capabilities.isEmpty
        capabilityDivider.isHidden = !hasCaps
        capabilityTitle.isHidden = !hasCaps
        capabilityNote.isHidden = !hasCaps

        if hasCaps {
            let subject = place.serverAccountSubject ?? "this account"
            capabilityTitle.stringValue = "What \(subject) can do here"
            capabilityNote.stringValue = place.accessExplanation
            for (index, row) in capabilities.enumerated() {
                let rowView = CapabilityRowView(row: row)
                rowView.setAccessibilityIdentifier("file-details-capability-\(index)")
                contentView.addSubview(rowView)
                capabilityRowViews.append(rowView)
            }
        }

        refresh()
        needsLayout = true
    }

    private func buildFacts(
        entry: FileListing.Entry,
        place: FilePlace,
        folderURL: URL
    ) -> [(key: String, value: String)] {
        var facts: [(String, String)] = []
        if let modified = entry.modified {
            let text = FileTimeFormatter.string(for: modified)
            if !text.isEmpty { facts.append(("Changed", text)) }
        }
        if let created = entry.created {
            let text = FileTimeFormatter.string(for: created)
            if !text.isEmpty { facts.append(("Created", text)) }
        }
        if let dims = imageDimensions {
            facts.append(("Dimensions", dims))
        }
        if entry.kind == .link {
            if let target = entry.target {
                facts.append(("Points to", FileBrowserModel.decodeName(target)))
            } else if let resolved = resolvedLinkTarget {
                facts.append(("Points to", resolved))
            }
        }
        if !place.isLocal {
            if let host = place.serverHost {
                facts.append(("Server", host))
            }
            if let account = place.serverAccount {
                facts.append(("Account", account))
            }
            if let mode = entry.mode {
                var modeDesc: String
                if place.offers.contains(.reportAccess) {
                    modeDesc = String(format: "%04o", mode)
                } else {
                    modeDesc = FileBrowserModel.formatMode(mode)
                }
                if let owner = entry.owner, !owner.isEmpty {
                    modeDesc += ", owner \(owner)"
                } else if let group = entry.group, !group.isEmpty {
                    modeDesc += ", group \(group)"
                }
                facts.append(("Mode", modeDesc))
            } else if let owner = entry.owner, !owner.isEmpty {
                facts.append(("Owner", owner))
            }
        } else {
            facts.append(("Permissions", FileBrowserModel.localPermissionsSummary(for: entry)))
            let crumbs = place.breadcrumbs(for: folderURL).map(\.label)
            let tail = crumbs.count > 3 ? Array(crumbs.suffix(3)) : crumbs
            facts.append(("Where", tail.joined(separator: " / ")))
            if let mode = entry.mode {
                let ownerPart = entry.owner.map { ", owner \($0)" } ?? ""
                facts.append(("Mode", FileBrowserModel.formatMode(mode) + ownerPart))
            }
        }
        return facts
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        borderLayer.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        scrollView.frame = CGRect(x: 1, y: 0, width: max(0, width - 1), height: bounds.height)

        let innerWidth = max(0, scrollView.frame.width - 32)
        var y: CGFloat = 4

        previewTile.frame = CGRect(x: 16, y: y, width: innerWidth, height: FileBrowserStyle.previewHeight)
        y += FileBrowserStyle.previewHeight + 16

        let nameHeight = ceil(
            nameLabel.sizeThatFits(NSSize(width: innerWidth, height: .greatestFiniteMagnitude)).height
        )
        nameLabel.frame = CGRect(x: 16, y: y, width: innerWidth, height: max(18, nameHeight))
        y += nameLabel.frame.height + 3

        let kindHeight = ceil(
            kindLabel.sizeThatFits(NSSize(width: innerWidth, height: .greatestFiniteMagnitude)).height
        )
        kindLabel.frame = CGRect(x: 16, y: y, width: innerWidth, height: max(16, kindHeight))
        y += kindLabel.frame.height + 16

        let keyWidth: CGFloat = 84
        let gap: CGFloat = 10
        let valWidth = max(40, innerWidth - keyWidth - gap)
        for pair in factViews {
            let valHeight = ceil(
                pair.value.sizeThatFits(NSSize(width: valWidth, height: .greatestFiniteMagnitude)).height
            )
            let rowHeight = max(16, valHeight)
            pair.key.frame = CGRect(x: 16, y: y, width: keyWidth, height: 16)
            pair.value.frame = CGRect(x: 16 + keyWidth + gap, y: y, width: valWidth, height: rowHeight)
            y += rowHeight + 7
        }

        if !capabilities.isEmpty {
            y += 9
            capabilityDivider.frame = CGRect(x: 16, y: y, width: innerWidth, height: 1)
            y += 15

            capabilityTitle.frame = CGRect(x: 16, y: y, width: innerWidth, height: 16)
            y += 24

            for rowView in capabilityRowViews {
                rowView.frame = CGRect(x: 16, y: y, width: innerWidth, height: 18)
                y += 25
            }

            y += 2
            let noteHeight = ceil(
                capabilityNote.sizeThatFits(NSSize(width: innerWidth, height: .greatestFiniteMagnitude))
                    .height
            )
            capabilityNote.frame = CGRect(x: 16, y: y, width: innerWidth, height: max(16, noteHeight))
            y += capabilityNote.frame.height
        }

        y += 16
        contentView.frame = CGRect(
            x: 0,
            y: 0,
            width: scrollView.frame.width,
            height: max(y, scrollView.frame.height)
        )
    }

    override func refresh() {
        let style = FileBrowserStyle(interfaceTheme)
        layer?.backgroundColor = style.page.cgColor
        borderLayer.backgroundColor = style.border.cgColor
        capabilityDivider.backgroundColor = style.border.cgColor
        previewTile.apply(style)
        nameLabel.textColor = style.text.nsColor
        kindLabel.textColor = style.text2.nsColor
        for pair in factViews {
            pair.key.textColor = style.text3.nsColor
            pair.value.textColor = style.text.nsColor
        }
        capabilityTitle.textColor = style.text.nsColor
        capabilityNote.textColor = style.text3.nsColor
        for row in capabilityRowViews {
            row.apply(style)
        }
    }
}

private final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PreviewTileView: NSView {
    private let iconView = IconView(.file, side: 48)
    private let imageView = NSImageView()
    private var isFolder = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        iconView.lineWidth = 1.1
        addSubview(iconView)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.isHidden = true
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { nil }

    func setIcon(_ icon: Icon, isFolder: Bool) {
        self.isFolder = isFolder
        iconView.icon = icon
        imageView.image = nil
        imageView.isHidden = true
        iconView.isHidden = false
    }

    func setPreviewImage(_ image: NSImage?) {
        imageView.image = image
        let hasImage = image != nil
        imageView.isHidden = !hasImage
        iconView.isHidden = hasImage
    }

    func apply(_ style: FileBrowserStyle) {
        layer?.backgroundColor = style.tile.cgColor
        iconView.ink = isFolder ? style.folder : style.text2
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(
            x: ((bounds.width - 48) / 2).rounded(),
            y: ((bounds.height - 48) / 2).rounded(),
            width: 48,
            height: 48
        )
        imageView.frame = bounds.insetBy(dx: 12, dy: 12)
    }
}

@MainActor
private final class CapabilityRowView: NSView {
    private let row: FileCapabilityRow
    private let iconView: IconView
    private let titleLabel: NSTextField
    private let noteLabel: NSTextField

    override var isFlipped: Bool { true }

    init(row: FileCapabilityRow) {
        self.row = row
        let icon: Icon =
            switch row.verdict {
            case .allowed: .check
            case .unknown: .questionMark
            case .refused, .notPossible: .close
            }
        iconView = IconView(icon, side: 14)
        iconView.lineWidth = 2.25
        titleLabel = NSTextField(labelWithString: row.label)
        titleLabel.font = TextStyle.label.font
        titleLabel.setAccessibilityElement(false)

        let noteText: String =
            switch row.verdict {
            case .unknown: "Try"
            case .refused: row.detail ?? ""
            default: ""
            }
        noteLabel = NSTextField(labelWithString: noteText)
        noteLabel.font = TextStyle.label.font
        noteLabel.alignment = .right
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setAccessibilityElement(false)
        if let detail = row.detail, !detail.isEmpty {
            noteLabel.toolTip = detail
        }

        super.init(frame: .zero)
        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(noteLabel)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(row.label): \(row.accessibilityValue)")
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ style: FileBrowserStyle) {
        switch row.verdict {
        case .allowed:
            iconView.ink = style.green
            titleLabel.textColor = style.text.nsColor
        case .unknown:
            iconView.ink = style.text3
            titleLabel.textColor = style.text.nsColor
        case .refused, .notPossible:
            iconView.ink = style.text3
            titleLabel.textColor = style.text3.nsColor
        }
        noteLabel.textColor = style.text3.nsColor
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 0, y: ((bounds.height - 14) / 2).rounded(), width: 14, height: 14)
        let titleNatural = ceil(titleLabel.intrinsicContentSize.width)
        let noteWidth: CGFloat =
            noteLabel.stringValue.isEmpty
            ? 0
            : min(
                max(34, ceil(noteLabel.intrinsicContentSize.width) + 6),
                max(34, bounds.width - 22 - min(titleNatural, bounds.width * 0.48) - 8)
            )
        noteLabel.frame = CGRect(x: bounds.width - noteWidth, y: 1, width: noteWidth, height: 16)
        titleLabel.frame = CGRect(
            x: 22,
            y: 1,
            width: max(0, bounds.width - 22 - (noteWidth > 0 ? noteWidth + 8 : 0)),
            height: 16
        )
    }
}
