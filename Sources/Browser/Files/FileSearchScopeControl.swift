import AppKit
import Interface

/// Segmented scope toggle ("This folder" | "Folders below too") displayed beside the search field
/// when filtering or recursively searching a folder.
@MainActor
final class FileSearchScopeControl: NSView {
    enum Scope: Equatable, Sendable {
        case thisFolder
        case subfoldersToo
    }

    private let thisFolderButton = ScopeSegmentButton(title: "This folder", id: "file-search-scope-folder")
    private let subfoldersButton = ScopeSegmentButton(
        title: "Folders below too",
        id: "file-search-scope-below"
    )
    private var style = FileBrowserStyle(Theme.resolve(scheme: .dark, accent: .blue))

    var selectedScope: Scope = .thisFolder {
        didSet {
            guard selectedScope != oldValue else { return }
            applySelection()
        }
    }

    var onSelectScope: ((Scope) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Where to search")
        setAccessibilityIdentifier("file-search-scope")

        thisFolderButton.onPress = { [weak self] in
            guard let self else { return }
            self.onSelectScope?(.thisFolder)
        }
        subfoldersButton.onPress = { [weak self] in
            guard let self else { return }
            self.onSelectScope?(.subfoldersToo)
        }
        addSubview(thisFolderButton)
        addSubview(subfoldersButton)
        applySelection()
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ newStyle: FileBrowserStyle) {
        style = newStyle
        layer?.backgroundColor = style.tile.cgColor
        applySelection()
    }

    private func applySelection() {
        thisFolderButton.isSelectedSegment = (selectedScope == .thisFolder)
        subfoldersButton.isSelectedSegment = (selectedScope == .subfoldersToo)
        thisFolderButton.apply(style)
        subfoldersButton.apply(style)
    }

    override var intrinsicContentSize: NSSize {
        let w1 = thisFolderButton.intrinsicContentSize.width
        let w2 = subfoldersButton.intrinsicContentSize.width
        return NSSize(width: 2 + w1 + 2 + w2 + 2, height: FileBrowserStyle.searchHeight)
    }

    override func layout() {
        super.layout()
        let h: CGFloat = max(0, bounds.height - 4)
        let w1 = thisFolderButton.intrinsicContentSize.width
        let w2 = subfoldersButton.intrinsicContentSize.width
        thisFolderButton.frame = CGRect(x: 2, y: 2, width: w1, height: h)
        subfoldersButton.frame = CGRect(x: 2 + w1 + 2, y: 2, width: w2, height: h)
    }
}

@MainActor
private final class ScopeSegmentButton: KitControl {
    private let titleText: String
    private let label = NSTextField(labelWithString: "")
    var isSelectedSegment = false

    override var isFlipped: Bool { true }

    init(title: String, id: String) {
        self.titleText = title
        super.init(frame: .zero)
        label.stringValue = title
        label.font = TextStyle.label.font
        label.alignment = .center
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityIdentifier(id)
    }

    override var intrinsicContentSize: NSSize {
        let textW =
            ceil(label.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 24)).width) + 2
        return NSSize(width: textW + 20, height: 24)
    }

    override func layout() {
        super.layout()
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 10,
            y: ((bounds.height - h) / 2).rounded(),
            width: max(0, bounds.width - 20),
            height: h
        )
    }

    override func refresh() {
        apply(FileBrowserStyle(interfaceTheme))
    }

    func apply(_ style: FileBrowserStyle) {
        layer?.cornerRadius = 6
        if isSelectedSegment {
            layer?.backgroundColor = style.surface.cgColor
            layer?.borderWidth = 0.5
            layer?.borderColor = style.border.cgColor
            label.textColor = style.text.nsColor
        } else {
            let hovered = interaction.contains(.hovered) || interaction.contains(.pressed)
            layer?.backgroundColor = hovered ? style.hover.cgColor : NSColor.clear.cgColor
            layer?.borderWidth = 0
            label.textColor = hovered ? style.text.nsColor : style.text2.nsColor
        }
        setGlow(interaction.contains(.focused) ? interfaceTheme.palette.glow : nil, cornerRadius: 6)
    }

    override func accessibilityLabel() -> String? { titleText }
    override func accessibilityValue() -> Any? { isSelectedSegment ? 1 : 0 }
}
