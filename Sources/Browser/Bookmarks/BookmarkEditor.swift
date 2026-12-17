import AppKit
import Interface
import Profile
import UniformTypeIdentifiers
import Web
import Workspace

/// The panel that edits one bookmark or names a new folder: a title, an address for a link, and
/// the buttons that end it.
@MainActor
final class BookmarkEditor {
    enum Subject: Equatable {
        case bookmark(Bookmark)
        case newFolder(parent: BookmarkID, index: Int?)
    }

    let subject: Subject
    let title: TextField
    let url: TextField
    let remove = Button("Remove", kind: .quiet, size: .medium)
    let cancel = Button("Cancel", kind: .secondary, size: .medium)
    let done = Button("Done", kind: .primary, size: .medium)
    let panel: PopoverPanel
    /// Write the fields to the tree. False keeps the panel open.
    var onCommit: () -> Bool = { true }
    var onRemove: (BookmarkID) -> Void = { _ in }

    private let content: Content
    private weak var anchor: NSView?
    private var placement: (rect: NSRect?, edge: PopoverEdge, alignment: PopoverAlignment) = (
        nil, .below, .start
    )

    init(_ subject: Subject) {
        self.subject = subject
        let heading: String
        var showsURL = false
        switch subject {
        case .bookmark(let bookmark) where bookmark.isFolder:
            heading = "Rename Folder"
            title = TextField(bookmark.title, placeholder: "Name", label: "Name")
        case .bookmark(let bookmark):
            heading = "Edit Bookmark"
            title = TextField(bookmark.title, placeholder: "Title", label: "Title")
            showsURL = true
        case .newFolder:
            heading = "New Folder"
            title = TextField("New Folder", placeholder: "Name", label: "Name")
        }
        if case .bookmark(let bookmark) = subject, let address = bookmark.url {
            url = TextField(address.absoluteString, placeholder: "Address", label: "Address")
        } else {
            url = TextField(placeholder: "Address", label: "Address")
        }
        if case .newFolder = subject {
            remove.isHidden = true
            done.title = "Add"
        }
        url.isHidden = !showsURL
        content = Content(
            heading: Label(heading, style: .labelStrong, tone: .tertiary),
            title: title,
            url: url,
            buttons: [remove, cancel, done]
        )
        panel = PopoverPanel(content: content, mode: .interactive)
        panel.label = heading
        panel.automationIdentifier = "bookmark-editor"
        panel.initialFirstResponder = title.editor
        title.setAccessibilityIdentifier("bookmark-title-field")
        url.setAccessibilityIdentifier("bookmark-url-field")
        remove.setAccessibilityIdentifier("bookmark-remove")
        cancel.setAccessibilityIdentifier("bookmark-cancel")
        done.setAccessibilityIdentifier("bookmark-done")
        if showsURL {
            title.editor.nextKeyView = url.editor
            url.editor.nextKeyView = title.editor
        }

        for field in [title, url] {
            field.onCommand = { [weak self] command in
                guard command == .commit else { return false }
                self?.commit()
                return true
            }
            // Typing takes the complaint away; the next commit judges the new text.
            field.onChange = { [weak self, weak field] _ in
                guard let self, let field, field.invalidMessage != nil else { return }
                field.invalidMessage = nil
                fit()
            }
        }
        done.onPress = { [weak self] in self?.commit() }
        cancel.onPress = { [weak self] in self?.panel.dismiss() }
        remove.onPress = { [weak self] in
            guard let self, case .bookmark(let bookmark) = subject else { return }
            panel.dismiss()
            onRemove(bookmark.id)
        }
    }

    /// - Parameter rect: The part of the anchor to open from; nil means all of it.
    func show(relativeTo anchor: NSView, rect: NSRect? = nil, edge: PopoverEdge, alignment: PopoverAlignment)
    {
        self.anchor = anchor
        placement = (rect, edge, alignment)
        panel.show(relativeTo: anchor, rect: rect, edge: edge, alignment: alignment)
        title.editor.selectText(nil)
    }

    /// Give the panel the height its content now needs.
    private func fit() {
        content.needsLayout = true
        guard panel.isShown, let anchor else { return }
        panel.show(
            relativeTo: anchor,
            rect: placement.rect,
            edge: placement.edge,
            alignment: placement.alignment
        )
    }

    /// Commit the fields and close. A refused commit keeps the panel open, with the field marked.
    @discardableResult
    func commit() -> Bool {
        guard onCommit() else {
            fit()
            return false
        }
        panel.dismiss()
        return true
    }

    /// The fields in a column with the buttons under them.
    @MainActor
    private final class Content: NSView {
        static let width: CGFloat = 300
        static let padding = Space.x14

        private let heading: Label
        private let title: TextField
        private let url: TextField
        private let buttons: [Button]

        init(heading: Label, title: TextField, url: TextField, buttons: [Button]) {
            self.heading = heading
            self.title = title
            self.url = url
            self.buttons = buttons
            super.init(frame: .zero)
            heading.setAccessibilityElement(false)
            addSubview(heading)
            addSubview(title)
            addSubview(url)
            for button in buttons { addSubview(button) }
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        private var fields: [TextField] { [title, url].filter { !$0.isHidden } }

        override var fittingSize: NSSize {
            var height = Self.padding + heading.fittingSize.height + Space.x10
            for field in fields { height += field.intrinsicContentSize.height + Space.x8 }
            height += Space.x6 + Button.Size.medium.height + Self.padding
            return NSSize(width: Self.width, height: height)
        }

        override func layout() {
            super.layout()
            let width = bounds.width - 2 * Self.padding
            var y = Self.padding
            let size = heading.fittingSize
            // The label's cell insets its text by two points.
            heading.frame = NSRect(
                x: Self.padding - 2,
                y: y,
                width: min(size.width, width + 4),
                height: size.height
            )
            y += size.height + Space.x10
            for field in fields {
                let height = field.intrinsicContentSize.height
                field.frame = NSRect(x: Self.padding, y: y, width: width, height: height)
                y += height + Space.x8
            }
            y += Space.x6
            // The buttons that end the panel sit at the trailing edge; removing sits apart.
            var end = bounds.width - Self.padding
            for button in buttons.reversed() where !button.isHidden {
                let size = button.intrinsicContentSize
                if button === buttons.first {
                    button.frame = NSRect(x: Self.padding, y: y, width: size.width, height: size.height)
                } else {
                    button.frame = NSRect(x: end - size.width, y: y, width: size.width, height: size.height)
                    end -= size.width + Space.x8
                }
            }
        }

        // The surface is the panel's group and is named after the heading, so the content is not a
        // second group of the same name: its fields and buttons are listed straight in the surface.
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityLabel() -> String? { heading.text }

        override func accessibilityChildren() -> [Any]? {
            NSAccessibility.unignoredChildren(from: fields.map(\.editor) + buttons.filter { !$0.isHidden })
        }
    }
}
