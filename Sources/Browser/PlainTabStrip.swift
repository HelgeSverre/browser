import AppKit
import Workspace

/// The interim tab strip: one plain button per tab and a button for a new tab.
/// It draws what it is given and reports clicks; the window owns the model.
@MainActor
final class PlainTabStrip: NSView {
    struct Item: Equatable {
        let id: TabID
        let title: String
    }

    var onSelect: (TabID) -> Void = { _ in }
    private(set) var items: [Item] = []
    private(set) var selected: TabID?
    private let stack = NSStackView()

    init() {
        super.init(frame: .zero)
        let add = NSButton(
            image: NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab") ?? NSImage(),
            target: nil,
            action: #selector(BrowserWindow.newTab(_:))
        )
        add.bezelStyle = .accessoryBarAction
        add.toolTip = "New Tab"
        stack.orientation = .horizontal
        stack.spacing = 4
        for view in [stack, add] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            add.leadingAnchor.constraint(equalTo: stack.trailingAnchor, constant: 6),
            add.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            add.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ items: [Item], selected: TabID?) {
        guard items != self.items || selected != self.selected else { return }
        self.items = items
        self.selected = selected
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        for (index, item) in items.enumerated() {
            let button = NSButton(title: item.title, target: self, action: #selector(select(_:)))
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .accessoryBarAction
            button.state = item.id == selected ? .on : .off
            button.tag = index
            button.toolTip = item.title
            button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(button)
            let preferred = button.widthAnchor.constraint(equalToConstant: 180)
            preferred.priority = .defaultLow
            let equal = stack.arrangedSubviews.first.map {
                button.widthAnchor.constraint(equalTo: $0.widthAnchor)
            }
            NSLayoutConstraint.activate(
                [button.widthAnchor.constraint(lessThanOrEqualToConstant: 180), preferred]
                    + (index > 0 ? [equal].compactMap(\.self) : [])
            )
        }
    }

    @objc private func select(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        // The model decides; redraw from it even when the selection does not change.
        sender.state = items[sender.tag].id == selected ? .on : .off
        onSelect(items[sender.tag].id)
    }
}
