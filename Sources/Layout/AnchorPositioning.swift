import CSS
import DOM
import Foundation
import Graphics

/// Collects `anchor-name` border-boxes in unscrolled page coordinates and
/// resolves CSS Anchor Positioning 1 `anchor()`, `anchor-size()`, and
/// `position-area`.
final class AnchorRegistry {
    /// CSS Anchor Positioning 1 §4.1 built-in flip tactics for `position-try-fallbacks`.
    enum FlipTactic: String, Equatable, Sendable {
        case flipBlock = "flip-block"
        case flipInline = "flip-inline"
        case flipStart = "flip-start"
    }

    private struct ResolvedAnchorSide {
        let name: String?
        var side: CSSAnchorFunction.Side
        let fallback: String?
    }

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
    private static let marginProperties = ["margin-top", "margin-right", "margin-bottom", "margin-left"]
    private static let sizeProperties = [
        "width", "height", "min-width", "max-width", "min-height", "max-height",
    ]
    private static let sizePairs = [
        ("width", "height"),
        ("min-width", "min-height"),
        ("max-width", "max-height"),
    ]

    /// Parses built-in flip tactics from `position-try-fallbacks`, skipping any
    /// `@position-try` dashed-ident references (outside scope) and rejecting
    /// malformed or duplicate-tactic options.
    static func parseTryFallbacks(_ raw: String) -> [[FlipTactic]] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.asciiLowercased != "none" else { return [] }
        var options: [[FlipTactic]] = []
        for entry in trimmed.split(separator: ",") {
            let tokens = splitWhitespace(String(entry).asciiLowercased)
            guard !tokens.isEmpty, tokens.count <= 3 else { continue }
            var tactics: [FlipTactic] = []
            var valid = true
            for token in tokens {
                guard let tactic = FlipTactic(rawValue: token), !tactics.contains(tactic) else {
                    valid = false
                    break
                }
                tactics.append(tactic)
            }
            if valid, !tactics.isEmpty {
                options.append(tactics)
            }
        }
        return options
    }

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
                } else if !parseTryFallbacks(box["position-try-fallbacks"]).isEmpty {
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
    /// coordinates), optionally applying a `position-try-fallbacks` flip-tactic
    /// sequence. Returns any modified containing block and a restore closure so
    /// subsequent attempts and relayouts keep the original specified expressions.
    func apply(
        to box: Box,
        in containingBlock: CGRect,
        containerDirection: String,
        tactics: [FlipTactic] = []
    ) -> (area: CGRect?, restore: () -> Void) {
        let defaultAnchor = CSSPositionAnchor.name(from: box["position-anchor"])
        let containerRTL = containerDirection == "rtl"
        let selfRTL = box["direction"] == "rtl"
        var originals: [(String, String?)] = []
        var overridden: Set<String> = []
        func override(_ property: String, with value: String?) {
            if overridden.insert(property).inserted {
                originals.append((property, box.style[property]))
            }
            box.style[property] = value
        }

        // Capture base alignment, insets, margins, and sizes before applying any flip tactics.
        var justifySelf = box.style["justify-self"]
        var alignSelf = box.style["align-self"]

        var effectiveArea: CGRect?
        let rawArea = box["position-area"]
        if !rawArea.isEmpty, rawArea != "none",
            let positionArea = CSSPositionArea(rawArea),
            let name = defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        {
            var (rowRange, colRange) = Self.gridRanges(
                for: positionArea,
                containerRTL: containerRTL,
                selfRTL: selfRTL
            )
            for tactic in tactics {
                switch tactic {
                case .flipBlock:
                    rowRange = Self.flipRange(rowRange)
                case .flipInline:
                    colRange = Self.flipRange(colRange)
                case .flipStart:
                    if containerRTL {
                        let logicalCol = Self.flipRange(colRange)
                        colRange = Self.flipRange(rowRange)
                        rowRange = logicalCol
                    } else {
                        swap(&rowRange, &colRange)
                    }
                }
            }
            let xs = [containingBlock.minX, anchor.minX, anchor.maxX, containingBlock.maxX]
            let ys = [containingBlock.minY, anchor.minY, anchor.maxY, containingBlock.maxY]
            let minX = xs[colRange.lowerBound]
            let maxX = xs[colRange.upperBound]
            let minY = ys[rowRange.lowerBound]
            let maxY = ys[rowRange.upperBound]
            effectiveArea = CGRect(
                x: minX,
                y: minY,
                width: max(0, maxX - minX),
                height: max(0, maxY - minY)
            )
            let normalizedJustify = (justifySelf ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if normalizedJustify.isEmpty || normalizedJustify == "auto" || normalizedJustify == "normal" {
                override("justify-self", with: Self.defaultAlignment(for: colRange, horizontal: true))
                justifySelf = nil
            }
            let normalizedAlign = (alignSelf ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if normalizedAlign.isEmpty || normalizedAlign == "auto" || normalizedAlign == "normal" {
                override("align-self", with: Self.defaultAlignment(for: rowRange, horizontal: false))
                alignSelf = nil
            }
        }

        // Track insets and optional parsed anchor() functions so flip tactics transform both together.
        var insets: [String: String?] = [:]
        var anchorInsets: [String: ResolvedAnchorSide] = [:]
        for property in Self.insetProperties {
            let raw = box.style[property]
            insets[property] = raw
            if let text = raw, text.asciiLowercased.hasPrefix("anchor("),
                let function = CSSAnchorFunction(text)
            {
                anchorInsets[property] = ResolvedAnchorSide(
                    name: function.name,
                    side: function.side,
                    fallback: function.fallback
                )
            }
        }

        var margins: [String: String?] = [:]
        var resolvedSizes: [String: String?] = [:]
        for property in Self.marginProperties {
            margins[property] = box.style[property]
        }
        for property in Self.sizeProperties {
            let raw = box[property]
            if raw.asciiLowercased.hasPrefix("anchor-size("),
                let function = CSSAnchorSizeFunction(raw)
            {
                resolvedSizes[property] = resolveSize(
                    function,
                    for: property,
                    of: box,
                    defaultAnchor: defaultAnchor
                )
            } else {
                resolvedSizes[property] = box.style[property]
            }
        }

        for tactic in tactics {
            Self.applyTactic(
                tactic,
                containerRTL: containerRTL,
                insets: &insets,
                anchorInsets: &anchorInsets,
                margins: &margins,
                sizes: &resolvedSizes,
                justifySelf: &justifySelf,
                alignSelf: &alignSelf
            )
        }

        let insetArea = effectiveArea ?? containingBlock
        if !tactics.isEmpty {
            for property in Self.insetProperties {
                if let side = anchorInsets[property] {
                    override(
                        property,
                        with: resolve(
                            name: side.name,
                            side: side.side,
                            fallback: side.fallback,
                            for: property,
                            of: box,
                            defaultAnchor: defaultAnchor,
                            in: insetArea,
                            containerDirection: containerDirection
                        )
                    )
                } else {
                    override(property, with: insets[property] ?? nil)
                }
            }
            for property in Self.marginProperties {
                if margins[property] ?? nil != box.style[property] {
                    override(property, with: margins[property] ?? nil)
                }
            }
            for property in Self.sizeProperties {
                if resolvedSizes[property] ?? nil != box.style[property] {
                    override(property, with: resolvedSizes[property] ?? nil)
                }
            }
            if let value = justifySelf, value != box.style["justify-self"] {
                override("justify-self", with: value)
            }
            if let value = alignSelf, value != box.style["align-self"] {
                override("align-self", with: value)
            }
        } else {
            for property in Self.insetProperties {
                guard let side = anchorInsets[property] else { continue }
                override(
                    property,
                    with: resolve(
                        name: side.name,
                        side: side.side,
                        fallback: side.fallback,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor,
                        in: insetArea,
                        containerDirection: containerDirection
                    )
                )
            }
            for property in Self.sizeProperties {
                let raw = box[property]
                guard raw.asciiLowercased.hasPrefix("anchor-size(") else { continue }
                override(property, with: resolvedSizes[property] ?? nil)
            }
        }

        if effectiveArea != nil {
            for property in Self.insetProperties {
                let current = box[property]
                if current.isEmpty || current == "auto" {
                    override(property, with: "0px")
                }
            }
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

    private static func gridRanges(
        for area: CSSPositionArea,
        containerRTL: Bool,
        selfRTL: Bool
    ) -> (row: ClosedRange<Int>, column: ClosedRange<Int>) {
        // Probe with non-degenerate synthetic coordinates so degenerate real
        // anchors (touching containing block edges) never make ranges ambiguous.
        let sample = area.resolve(
            in: CGRect(x: 0, y: 0, width: 300, height: 300),
            anchor: CGRect(x: 100, y: 100, width: 100, height: 100),
            containerRTL: containerRTL,
            selfRTL: selfRTL
        ).area
        let col = Int((sample.minX / 100).rounded())...Int((sample.maxX / 100).rounded())
        let row = Int((sample.minY / 100).rounded())...Int((sample.maxY / 100).rounded())
        return (row, col)
    }

    private static func flipRange(_ range: ClosedRange<Int>) -> ClosedRange<Int> {
        (3 - range.upperBound)...(3 - range.lowerBound)
    }

    private static func defaultAlignment(for range: ClosedRange<Int>, horizontal: Bool) -> String {
        switch (range.lowerBound, range.upperBound) {
        case (0, 1), (0, 2): horizontal ? "right" : "bottom"
        case (2, 3), (1, 3): horizontal ? "left" : "top"
        default: "center"
        }
    }

    private static func applyTactic(
        _ tactic: FlipTactic,
        containerRTL: Bool,
        insets: inout [String: String?],
        anchorInsets: inout [String: ResolvedAnchorSide],
        margins: inout [String: String?],
        sizes: inout [String: String?],
        justifySelf: inout String?,
        alignSelf: inout String?
    ) {
        func swapPair(_ dict: inout [String: String?], _ a: String, _ b: String) {
            let tmp = dict[a] ?? nil
            dict[a] = dict[b] ?? nil
            dict[b] = tmp
        }
        func swapAnchorPair(_ a: String, _ b: String) {
            var first = anchorInsets[b]
            var second = anchorInsets[a]
            if let side = first?.side {
                first?.side = flipSide(side, tactic: tactic, containerRTL: containerRTL)
            }
            if let side = second?.side {
                second?.side = flipSide(side, tactic: tactic, containerRTL: containerRTL)
            }
            anchorInsets[a] = first
            anchorInsets[b] = second
        }
        switch tactic {
        case .flipBlock:
            swapPair(&insets, "top", "bottom")
            swapAnchorPair("top", "bottom")
            swapPair(&margins, "margin-top", "margin-bottom")
            alignSelf = alignSelf.map { flipAlignment($0, horizontal: false) }
        case .flipInline:
            swapPair(&insets, "left", "right")
            swapAnchorPair("left", "right")
            swapPair(&margins, "margin-left", "margin-right")
            justifySelf = justifySelf.map { flipAlignment($0, horizontal: true) }
        case .flipStart:
            if containerRTL {
                swapPair(&insets, "top", "right")
                swapPair(&insets, "bottom", "left")
                swapAnchorPair("top", "right")
                swapAnchorPair("bottom", "left")
                swapPair(&margins, "margin-top", "margin-right")
                swapPair(&margins, "margin-bottom", "margin-left")
            } else {
                swapPair(&insets, "top", "left")
                swapPair(&insets, "bottom", "right")
                swapAnchorPair("top", "left")
                swapAnchorPair("bottom", "right")
                swapPair(&margins, "margin-top", "margin-left")
                swapPair(&margins, "margin-bottom", "margin-right")
            }
            for (w, h) in sizePairs {
                swapPair(&sizes, w, h)
            }
            let oldJustify = justifySelf
            justifySelf = alignSelf.map {
                transposeAlignment($0, toHorizontal: true, containerRTL: containerRTL)
            }
            alignSelf = oldJustify.map {
                transposeAlignment($0, toHorizontal: false, containerRTL: containerRTL)
            }
        }
    }

    private static func flipSide(
        _ side: CSSAnchorFunction.Side,
        tactic: FlipTactic,
        containerRTL: Bool
    ) -> CSSAnchorFunction.Side {
        switch tactic {
        case .flipBlock:
            switch side {
            case .top: .bottom
            case .bottom: .top
            case .start: .end
            case .end: .start
            case .selfStart: .selfEnd
            case .selfEnd: .selfStart
            case .percentage(let p): .percentage(100 - p)
            default: side
            }
        case .flipInline:
            switch side {
            case .left: .right
            case .right: .left
            case .start: .end
            case .end: .start
            case .selfStart: .selfEnd
            case .selfEnd: .selfStart
            case .percentage(let p): .percentage(100 - p)
            default: side
            }
        case .flipStart:
            if containerRTL {
                switch side {
                case .top: .right
                case .right: .top
                case .bottom: .left
                case .left: .bottom
                default: side
                }
            } else {
                switch side {
                case .top: .left
                case .left: .top
                case .bottom: .right
                case .right: .bottom
                default: side
                }
            }
        }
    }

    private static func flipAlignment(_ value: String, horizontal: Bool) -> String {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "start": return "end"
        case "end": return "start"
        case "self-start": return "self-end"
        case "self-end": return "self-start"
        case "flex-start": return "flex-end"
        case "flex-end": return "flex-start"
        case "left" where horizontal: return "right"
        case "right" where horizontal: return "left"
        case "top" where !horizontal: return "bottom"
        case "bottom" where !horizontal: return "top"
        default: return value
        }
    }

    private static func transposeAlignment(
        _ value: String,
        toHorizontal: Bool,
        containerRTL: Bool
    ) -> String {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if toHorizontal {
            switch lower {
            case "top": return containerRTL ? "right" : "left"
            case "bottom": return containerRTL ? "left" : "right"
            default: return value
            }
        } else {
            switch lower {
            case "left": return containerRTL ? "bottom" : "top"
            case "right": return containerRTL ? "top" : "bottom"
            default: return value
            }
        }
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
        name functionName: String?,
        side: CSSAnchorFunction.Side,
        fallback rawFallback: String?,
        for property: String,
        of box: Box,
        defaultAnchor: String?,
        in area: CGRect,
        containerDirection: String
    ) -> String {
        let fallback = rawFallback ?? "auto"
        guard let name = functionName ?? defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        else {
            return fallback
        }
        let isHorizontal = property == "left" || property == "right"
        let containerRTL = containerDirection == "rtl"
        let selfRTL = box["direction"] == "rtl"

        let coordinate: Double
        if isHorizontal {
            switch side {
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
            switch side {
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
