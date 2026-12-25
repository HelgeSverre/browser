import DOM
import Foundation
import Graphics

extension Box {
    var rowLabel: String {
        node.tag == "optgroup" ? node["label"] ?? "" : node.optionLabel
    }

    var rowIndent: Double {
        node.tag == "option" && node.optionGroup != nil ? ceil(fontSize) : 0
    }

    /// List boxes expose an integral number of rows even when a group uses
    /// larger type. Author dimensions can override this intrinsic height.
    func layoutListBox(width: Double) -> Double {
        let height = ceil(children.reduce(lineHeight) { max($0, $1.lineHeight) }) + 2
        for (index, row) in children.enumerated() {
            row.frame = CGRect(x: 0, y: Double(index) * height, width: width, height: height)
            let baseline = (height + row.fontMetrics.ascent - row.fontMetrics.descent) / 2
            let x = row.rowIndent + 2
            row.lines = [
                .text(
                    row.rowLabel,
                    row.font,
                    row.textInk,
                    origin: CGPoint(x: x, y: baseline),
                    spacing: row.spacing
                )
            ]
            if row.node.userActionState.contains(.listBoxCursor) {
                let marker = CGRect(x: 0, y: 0, width: 2, height: height)
                row.lines.append(.fill(marker, row.color, radii: .zero))
            }
        }
        let count = usesContentFieldSizing ? max(1, children.count) : node.listBoxSize
        return height * Double(count)
    }
}

extension Engine {
    func buildRows(in box: Box) -> [Box] {
        // Preserve style inheritance through optgroups and other wrappers,
        // while placing each row in the select's own scrolling content.
        var ancestors = [ObjectIdentifier: Box]()
        func styled(_ node: Node) -> Box? {
            if node === box.node { return box }
            let id = ObjectIdentifier(node)
            if let cached = ancestors[id] { return cached }
            guard node["hidden"] == nil, let parent = node.parent, let container = styled(parent) else {
                return nil
            }
            var style = cascadedStyle(for: node, parent: container)
            guard style["display"] != "none" else { return nil }
            style["display"] = "block"
            style["position"] = "static"
            style["float"] = "none"
            let row = Box(
                node: node,
                style: resolvedFontSize(in: style, parent: container),
                parent: box,
                engine: self
            )
            if node.tag != "option" { ancestors[id] = row }
            return row
        }
        return box.node.listBoxItems.compactMap { item in
            guard let row = styled(item), !Box.isVisibilityHidden(row["visibility"]) else {
                return nil
            }
            return row
        }
    }
}

/// A list box and its rows can cross the document boundary without exposing
/// nodes. Row rectangles are relative to the control, including its scroll.
package struct ListBoxSnapshot: Sendable {
    package struct Row: Sendable {
        package let id: ObjectIdentifier
        package let rect: CGRect
        package let label: String
        package let group: Bool
        package let enabled: Bool
        package let selected: Bool
    }

    package let id: ObjectIdentifier
    package var rect: CGRect
    package let label: String?
    package let enabled: Bool
    package let multiple: Bool
    package let rows: [Row]

    init(_ box: Box, rect: CGRect) {
        id = ObjectIdentifier(box.node)
        self.rect = rect
        label = box.node["aria-label"] ?? box.node["title"] ?? box.node["name"]
        let usable = !box.node.excludedFromInteraction
        enabled = usable
        multiple = box.node["multiple"] != nil
        let origin = box.scrolledContent(in: CGRect(origin: .zero, size: rect.size)).origin
        rows = box.children.map { row in
            let group = row.node.tag == "optgroup"
            return Row(
                id: ObjectIdentifier(row.node),
                rect: row.frame.offsetBy(dx: origin.x, dy: origin.y),
                label: row.rowLabel,
                group: group,
                enabled: usable && !group && !row.node.optionDisabled && !row.node.excludedFromInteraction,
                selected: row.node.optionSelected
            )
        }
    }
}
