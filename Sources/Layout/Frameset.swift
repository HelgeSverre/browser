import CSS
import CoreGraphics
import DOM
import Graphics

/// A single track specification from a legacy HTML `<frameset>` `rows` or `cols` attribute.
enum FramesetTrack: Equatable {
    case pixels(Double)
    case percent(Double)
    case relative(Double)

    static func parseList(_ attribute: String?) -> [FramesetTrack] {
        guard let attribute else { return [.relative(1)] }
        let items = attribute.split(separator: ",", omittingEmptySubsequences: false)
        var tracks: [FramesetTrack] = []
        tracks.reserveCapacity(items.count)
        for raw in items {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                tracks.append(.relative(1))
                continue
            }
            if token.hasSuffix("*") {
                let prefix = String(token.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.isEmpty {
                    tracks.append(.relative(1))
                } else if let weight = parseNonNegativePrefix(prefix) {
                    tracks.append(.relative(weight))
                } else {
                    tracks.append(.relative(1))
                }
            } else if token.hasSuffix("%") {
                let prefix = String(token.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if let pct = parseNonNegativePrefix(prefix) {
                    tracks.append(.percent(pct))
                } else {
                    tracks.append(.relative(1))
                }
            } else if let px = parseNonNegativePrefix(token) {
                tracks.append(.pixels(px))
            } else {
                tracks.append(.relative(1))
            }
        }
        return tracks.isEmpty ? [.relative(1)] : tracks
    }

    private static func parseNonNegativePrefix(_ text: String) -> Double? {
        var end = text.startIndex
        var seenDigit = false
        var seenDot = false
        while end < text.endIndex {
            let ch = text[end]
            if ch.isASCII && ch.isNumber {
                seenDigit = true
            } else if ch == ".", !seenDot {
                seenDot = true
            } else {
                break
            }
            end = text.index(after: end)
        }
        guard seenDigit, let value = Double(text[..<end]), value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }

    /// Allocates track lengths so they fill `total` after subtracting inter-track `spacing`.
    static func resolve(_ tracks: [FramesetTrack], total: Double, spacing: Double) -> [Double] {
        let count = max(1, tracks.count)
        let list = tracks.isEmpty ? [.relative(1)] : tracks
        let gapTotal = spacing * Double(max(0, count - 1))
        let available = max(0, total - gapTotal)
        var sizes = [Double](repeating: 0, count: list.count)
        var fixedSum = 0.0
        var weightSum = 0.0
        for (index, track) in list.enumerated() {
            switch track {
            case .pixels(let px):
                let size = max(0, px)
                sizes[index] = size
                fixedSum += size
            case .percent(let pct):
                let size = max(0, available * pct / 100)
                sizes[index] = size
                fixedSum += size
            case .relative(let weight):
                weightSum += max(0, weight)
            }
        }
        let remaining = available - fixedSum
        if remaining > 0 {
            if weightSum > 0 {
                for (index, track) in list.enumerated() {
                    if case .relative(let weight) = track, weight > 0 {
                        sizes[index] = remaining * weight / weightSum
                    }
                }
            } else if fixedSum > 0 {
                let scale = available / fixedSum
                for index in sizes.indices { sizes[index] *= scale }
            } else {
                let equal = available / Double(sizes.count)
                for index in sizes.indices { sizes[index] = equal }
            }
        } else if remaining < 0, fixedSum > 0 {
            let scale = available / fixedSum
            for index in sizes.indices { sizes[index] *= scale }
        }
        // Snap edges sequentially to layout units so tracks never drift past `total`.
        var cursor = 0.0
        var snapped = [Double](repeating: 0, count: sizes.count)
        for index in sizes.indices {
            if index == sizes.count - 1 {
                snapped[index] = max(0, total - cursor)
            } else {
                let edge = (cursor + sizes[index]).layoutUnit()
                snapped[index] = max(0, edge - cursor)
                cursor = edge + spacing
            }
        }
        return snapped
    }
}

/// A divider bar painted between adjacent tracks inside a `<frameset>`.
struct FramesetRuleSegment {
    let rect: CGRect
    let color: SIMD4<Float>
}

enum FramesetBorder {
    static let defaultWidth = 6.0
    static let defaultColor = SIMD4<Float>(0.8, 0.8, 0.8, 1)

    static func width(of node: Node) -> Double {
        var current: Node? = node
        while let element = current, element.tag == "frameset" {
            if let frameborder = element["frameborder"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                frameborder == "0" || frameborder == "no"
            {
                return 0
            }
            if let border = element["border"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                let value = Double(border), value.isFinite, value >= 0
            {
                return value
            }
            current = element.parent
        }
        return defaultWidth
    }

    static func color(of node: Node) -> SIMD4<Float> {
        var current: Node? = node
        while let element = current, element.tag == "frameset" {
            if let value = element["bordercolor"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                let parsed = parseColor(value)
            {
                return parsed
            }
            current = element.parent
        }
        return defaultColor
    }
}

extension Box {
    func paintFramesetRules(
        in content: CGRect,
        viewport: CGRect,
        commands: inout [DrawCommand]
    ) {
        for rule in framesetRules {
            let rect = rule.rect.offsetBy(dx: content.minX, dy: content.minY)
            guard rect.width > 0, rect.height > 0, rect.intersects(viewport) else { continue }
            commands.append(.fill(rect, rule.color, radii: .zero))
        }
    }
}

extension Engine {
    func frameset(_ box: Box, width: Double, height: Double?) -> Double {
        let totalWidth = max(0, width)
        let totalHeight = max(0, height ?? (box.node.parent?.tag == "html" ? viewport.height : 0))
        let rows = FramesetTrack.parseList(box.node["rows"])
        let cols = FramesetTrack.parseList(box.node["cols"])
        let spacing = FramesetBorder.width(of: box.node)
        let borderColor = FramesetBorder.color(of: box.node)

        let rowSizes = FramesetTrack.resolve(rows, total: totalHeight, spacing: spacing)
        let colSizes = FramesetTrack.resolve(cols, total: totalWidth, spacing: spacing)

        let cells = box.children.filter {
            $0.node.namespace == .html && ($0.node.tag == "frame" || $0.node.tag == "frameset")
        }
        var cellIndex = 0
        var y = 0.0
        for (row, rowHeight) in rowSizes.enumerated() {
            var x = 0.0
            for (col, colWidth) in colSizes.enumerated() {
                if cellIndex < cells.count {
                    let child = cells[cellIndex]
                    cellIndex += 1
                    layout(
                        child,
                        width: colWidth,
                        height: rowHeight,
                        forcedWidth: colWidth,
                        forcedHeight: rowHeight
                    )
                    child.frame = CGRect(x: x, y: y, width: colWidth, height: rowHeight)
                }
                if col < colSizes.count - 1, spacing > 0 {
                    box.framesetRules.append(
                        FramesetRuleSegment(
                            rect: CGRect(x: x + colWidth, y: y, width: spacing, height: rowHeight),
                            color: borderColor
                        )
                    )
                }
                x += colWidth + spacing
            }
            if row < rowSizes.count - 1, spacing > 0 {
                box.framesetRules.append(
                    FramesetRuleSegment(
                        rect: CGRect(x: 0, y: y + rowHeight, width: totalWidth, height: spacing),
                        color: borderColor
                    )
                )
            }
            y += rowHeight + spacing
        }
        while cellIndex < cells.count {
            cells[cellIndex].frame = .zero
            cellIndex += 1
        }
        return totalHeight
    }
}
