import CSS
import DOM
import Foundation
import Graphics

/// Collects `anchor-name` border-boxes in unscrolled page coordinates and
/// resolves CSS Anchor Positioning 1 `anchor()`, `anchor-size()`, and
/// `position-area`.
final class AnchorRegistry {
    private final class Entry {
        weak var box: Box?
        let node: Node
        var borderBox: CGRect?

        init(box: Box, borderBox: CGRect?) {
            self.box = box
            self.node = box.node
            self.borderBox = borderBox
        }
    }

    private static let insetProperties = ["top", "right", "bottom", "left"]
    private static let sizeProperties = [
        "width", "height", "min-width", "max-width", "min-height", "max-height",
    ]

    private var entriesByName: [String: [Entry]] = [:]
    private var entriesByBox: [ObjectIdentifier: [Entry]] = [:]
    let hasAnchors: Bool

    private init(entriesByName: [String: [Entry]], entriesByBox: [ObjectIdentifier: [Entry]]) {
        self.entriesByName = entriesByName
        self.entriesByBox = entriesByBox
        self.hasAnchors = !entriesByName.isEmpty
    }

    static func collect(from root: Box) -> AnchorRegistry? {
        var needsAnchors = false
        var byName: [String: [Entry]] = [:]
        var byBox: [ObjectIdentifier: [Entry]] = [:]

        func visit(_ box: Box, frame: CGRect) {
            let names = CSSAnchorName.parseList(box["anchor-name"])
            if !names.isEmpty {
                let borderBox: CGRect? = box.outOfFlow ? nil : frame
                let entry = Entry(box: box, borderBox: borderBox)
                for name in names {
                    byName[name, default: []].append(entry)
                }
                if box.outOfFlow {
                    byBox[ObjectIdentifier(box), default: []].append(entry)
                }
            }
            if !needsAnchors, box.outOfFlow {
                let positionArea = box["position-area"]
                if !positionArea.isEmpty, positionArea != "none" {
                    needsAnchors = true
                } else if insetProperties.contains(where: {
                    box[$0].asciiLowercased.hasPrefix("anchor(")
                }) {
                    needsAnchors = true
                } else if sizeProperties.contains(where: {
                    box[$0].asciiLowercased.hasPrefix("anchor-size(")
                }) {
                    needsAnchors = true
                }
            }
            guard !box.children.isEmpty else { return }
            let content = box.formattingContent(in: frame)
            for child in box.children {
                let local =
                    child.isTopLayer || child.isViewportFixed
                    ? child.frame
                    : child.positionedFrame(at: content.origin, parentSize: frame.size)
                visit(child, frame: local)
            }
        }

        visit(root, frame: root.frame)
        guard needsAnchors else { return nil }
        return AnchorRegistry(entriesByName: byName, entriesByBox: byBox)
    }

    func updatePositioned(_ box: Box, borderBox: CGRect) {
        guard let entries = entriesByBox[ObjectIdentifier(box)] else { return }
        for entry in entries {
            entry.borderBox = borderBox
        }
    }

    /// Resolves `position-area`, `anchor()` insets, and `anchor-size()` sizing
    /// values on `box` against `containingBlock` (in unscrolled page
    /// coordinates), temporarily storing resolved values on `box.style`.
    /// Returns any modified containing block and a restore closure so
    /// subsequent relayouts keep the original specified expressions.
    func apply(
        to box: Box,
        in containingBlock: CGRect,
        containerDirection: String
    ) -> (area: CGRect?, restore: () -> Void) {
        let defaultAnchor = CSSPositionAnchor.name(from: box["position-anchor"])
        var originals: [(String, String?)] = []
        var overridden: Set<String> = []
        func override(_ property: String, with value: String?) {
            if overridden.insert(property).inserted {
                originals.append((property, box.style[property]))
            }
            box.style[property] = value
        }

        var effectiveArea: CGRect?
        let rawArea = box["position-area"]
        if !rawArea.isEmpty, rawArea != "none",
            let positionArea = CSSPositionArea(rawArea),
            let name = defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        {
            let resolved = positionArea.resolve(
                in: containingBlock,
                anchor: anchor,
                containerRTL: containerDirection == "rtl",
                selfRTL: box["direction"] == "rtl"
            )
            effectiveArea = resolved.area
            let justify = box["justify-self"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if justify.isEmpty || justify == "auto" || justify == "normal" {
                override("justify-self", with: resolved.justifySelf)
            }
            let align = box["align-self"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if align.isEmpty || align == "auto" || align == "normal" {
                override("align-self", with: resolved.alignSelf)
            }
        }

        let insetArea = effectiveArea ?? containingBlock
        for property in Self.insetProperties {
            let raw = box[property]
            guard raw.asciiLowercased.hasPrefix("anchor("),
                let function = CSSAnchorFunction(raw)
            else { continue }
            override(
                property,
                with: resolve(
                    function,
                    for: property,
                    of: box,
                    defaultAnchor: defaultAnchor,
                    in: insetArea,
                    containerDirection: containerDirection
                )
            )
        }

        if effectiveArea != nil {
            for property in Self.insetProperties {
                let current = box[property]
                if current.isEmpty || current == "auto" {
                    override(property, with: "0px")
                }
            }
        }

        for property in Self.sizeProperties {
            let raw = box[property]
            guard raw.asciiLowercased.hasPrefix("anchor-size("),
                let function = CSSAnchorSizeFunction(raw)
            else { continue }
            override(
                property,
                with: resolveSize(
                    function,
                    for: property,
                    of: box,
                    defaultAnchor: defaultAnchor
                )
            )
        }

        guard !originals.isEmpty || effectiveArea != nil else { return (nil, {}) }
        return (
            area: effectiveArea,
            restore: {
                for (property, value) in originals {
                    box.style[property] = value
                }
            }
        )
    }

    private func resolveSize(
        _ function: CSSAnchorSizeFunction,
        for property: String,
        of box: Box,
        defaultAnchor: String?
    ) -> String {
        let fallback = function.fallback ?? (property.hasPrefix("max-") ? "none" : "auto")
        guard let name = function.name ?? defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        else {
            return fallback
        }
        let dimension: Double =
            switch function.size {
            case .width, .inline, .selfInline: anchor.width
            case .height, .block, .selfBlock: anchor.height
            case nil: property.hasSuffix("width") ? anchor.width : anchor.height
            }
        return "\(cssOMNumber(dimension))px"
    }

    private func resolve(
        _ function: CSSAnchorFunction,
        for property: String,
        of box: Box,
        defaultAnchor: String?,
        in area: CGRect,
        containerDirection: String
    ) -> String {
        let fallback = function.fallback ?? "auto"
        guard let name = function.name ?? defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        else {
            return fallback
        }
        let isHorizontal = property == "left" || property == "right"
        let containerRTL = containerDirection == "rtl"
        let selfRTL = box["direction"] == "rtl"

        let coordinate: Double
        if isHorizontal {
            switch function.side {
            case .top, .bottom:
                return fallback
            case .left:
                coordinate = anchor.minX
            case .right:
                coordinate = anchor.maxX
            case .inside:
                coordinate = property == "left" ? anchor.minX : anchor.maxX
            case .outside:
                coordinate = property == "left" ? anchor.maxX : anchor.minX
            case .start:
                coordinate = containerRTL ? anchor.maxX : anchor.minX
            case .end:
                coordinate = containerRTL ? anchor.minX : anchor.maxX
            case .selfStart:
                coordinate = selfRTL ? anchor.maxX : anchor.minX
            case .selfEnd:
                coordinate = selfRTL ? anchor.minX : anchor.maxX
            case .center:
                coordinate = anchor.midX
            case .percentage(let percent):
                let fraction = percent / 100.0
                coordinate =
                    containerRTL
                    ? anchor.maxX - fraction * anchor.width
                    : anchor.minX + fraction * anchor.width
            }
            let offset = property == "left" ? coordinate - area.minX : area.maxX - coordinate
            return "\(cssOMNumber(offset))px"
        } else {
            switch function.side {
            case .left, .right:
                return fallback
            case .top:
                coordinate = anchor.minY
            case .bottom:
                coordinate = anchor.maxY
            case .inside:
                coordinate = property == "top" ? anchor.minY : anchor.maxY
            case .outside:
                coordinate = property == "top" ? anchor.maxY : anchor.minY
            case .start, .selfStart:
                coordinate = anchor.minY
            case .end, .selfEnd:
                coordinate = anchor.maxY
            case .center:
                coordinate = anchor.midY
            case .percentage(let percent):
                coordinate = anchor.minY + (percent / 100.0) * anchor.height
            }
            let offset = property == "top" ? coordinate - area.minY : area.maxY - coordinate
            return "\(cssOMNumber(offset))px"
        }
    }

    /// CSS Anchor Positioning 1 §3.1: among acceptable anchors matching `name`,
    /// the last one in tree order wins. The positioned element itself and its
    /// descendants are never acceptable anchors.
    private func acceptableAnchor(named name: String, for box: Box) -> CGRect? {
        guard let entries = entriesByName[name] else { return nil }
        let positionedNode = box.node
        for entry in entries.reversed() {
            guard let borderBox = entry.borderBox,
                entry.box !== box,
                entry.node !== positionedNode,
                !positionedNode.contains(entry.node)
            else { continue }
            return borderBox
        }
        return nil
    }
}
