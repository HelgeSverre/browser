import AppKit

/// The content of a settings section: its title, then a header over a card for each group of
/// settings, spaced as the settings page spaces them.
public final class SettingsColumn: NSView {
    public let title: Label
    public private(set) var groups: [(header: SectionHeader, card: Card)] = []

    public init(title: String, groups: [(name: String, rows: [NSView])] = []) {
        self.title = Label(title, style: SettingsPageStyle.title)
        super.init(frame: .zero)
        addSubview(self.title)
        setGroups(groups)
    }

    /// Replaces the groups under the title.
    /// - Parameter groups: Each group's name, shown in its header and read as its card's label, and
    ///   the rows of its card.
    public func setGroups(_ groups: [(name: String, rows: [NSView])]) {
        for (header, card) in self.groups {
            header.removeFromSuperview()
            card.removeFromSuperview()
        }
        self.groups = groups.map { name, rows in
            let card = Card(rows: rows)
            card.label = name
            return (SectionHeader(name), card)
        }
        for (header, card) in self.groups {
            addSubview(header)
            addSubview(card)
        }
        needsLayout = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    /// The title, then each group's header and card, as assistive technology meets them.
    public override func accessibilityChildren() -> [Any]? {
        let groupViews: [NSView] = groups.flatMap { [$0.header, $0.card] }
        return [title] + groupViews
    }

    /// Places the title with its top at `top` and its text at `left`, and the groups under it, at
    /// most `SettingsPageStyle.contentMaxWidth` wide.
    /// - Returns: The bottom of the last card, or of the title when there are no groups.
    @discardableResult
    public func arrange(left: CGFloat, top: CGFloat, width: CGFloat) -> CGFloat {
        let style = SettingsPageStyle.self
        let width = max(0, min(style.contentMaxWidth, width))
        let titleSize = title.fittingSize
        title.frame = NSRect(
            x: left - Label.inset,
            y: top,
            width: min(titleSize.width, width + 2 * Label.inset),
            height: titleSize.height
        )
        var y = title.frame.maxY
        for (header, card) in groups {
            y += style.sectionGap
            let height = header.fittingSize.height
            header.frame = NSRect(x: left, y: y, width: width, height: height)
            y += height + style.headerGap
            let cardHeight = card.height(forWidth: width)
            card.frame = NSRect(x: left, y: y, width: width, height: cardHeight)
            y += cardHeight
        }
        return y
    }
}
