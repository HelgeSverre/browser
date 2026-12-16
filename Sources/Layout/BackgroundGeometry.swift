import CSS
import Foundation
import Graphics

extension Box {
    /// A position is relative to the space left after sizing the image. A radial
    /// gradient uses the whole image as the reference for its center.
    func position(_ components: [String], in space: CGSize) -> CGPoint {
        func resolve(_ component: String, _ basis: Double) -> Double {
            switch component {
            case "left", "top": 0
            case "right", "bottom": basis
            case "center": basis / 2
            default: lengths.resolve(component, basis: basis) ?? 0
            }
        }
        if components.isEmpty { return .zero }
        if components.count <= 2 {
            var x = components[0]
            var y = components.count == 2 ? components[1] : "center"
            if x == "top" || x == "bottom" || y == "left" || y == "right" { swap(&x, &y) }
            return CGPoint(x: resolve(x, space.width), y: resolve(y, space.height))
        }

        // Three- and four-value syntax associates each offset with an edge.
        var point = CGPoint(x: space.width / 2, y: space.height / 2)
        var words = components[...]
        while let edge = words.popFirst() {
            let horizontal = edge == "left" || edge == "right"
            guard horizontal || edge == "top" || edge == "bottom" else { continue }
            let basis = horizontal ? space.width : space.height
            let offset = words.first.flatMap { lengths.resolve($0, basis: basis) }
            if offset != nil { words.removeFirst() }
            let fromEnd = edge == "right" || edge == "bottom"
            let value = fromEnd ? basis - (offset ?? 0) : (offset ?? 0)
            if horizontal { point.x = value } else { point.y = value }
        }
        return point
    }
}

/// Resolve a single background layer. One command covers all visible repeats,
/// including the portions of tiles that extend under a transparent border.
struct BackgroundGeometry {
    let bounds: CGRect
    let pattern: TilePattern

    init?(
        box: Box,
        area: CGRect,
        visible: CGRect,
        intrinsic: CGSize?,
        scale: Double,
        size: String,
        position: String,
        repeatValue: String
    ) {
        // A propagated canvas background can have a zero-height positioning
        // area while a natural or explicitly sized image remains visible.
        guard !visible.isEmpty, !area.isNull, area.width >= 0, area.height >= 0 else { return nil }
        let repeatTokens = splitWhitespace(repeatValue)
        let first = repeatTokens.first ?? "repeat"
        let horizontal = first == "repeat-y" ? "no-repeat" : first
        let vertical = first == "repeat-x" ? "no-repeat" : (repeatTokens.dropFirst().first ?? first)
        let sizes = splitWhitespace(size)
        let width = sizes.first.flatMap { box.length($0, area.width) }
        let height = sizes.dropFirst().first.flatMap { box.length($0, area.height) }

        var tile: CGSize
        if let image = intrinsic {
            let ratio = image.width / image.height
            if size == "contain" || size == "cover" {
                let x = area.width / image.width
                let y = area.height / image.height
                let factor = size == "cover" ? max(x, y) : min(x, y)
                tile = CGSize(width: image.width * factor, height: image.height * factor)
            } else {
                tile = CGSize(
                    width: width ?? height.map { $0 * ratio } ?? image.width,
                    height: height ?? width.map { $0 / ratio } ?? image.height
                )
            }
        } else {
            tile = CGSize(width: width ?? area.width, height: height ?? area.height)
        }
        guard tile.width > 0, tile.height > 0, tile.width.isFinite, tile.height.isFinite else { return nil }

        if horizontal == "round" {
            let adjusted = area.width / max(1, (area.width / tile.width).rounded())
            if vertical != "round", height == nil, intrinsic != nil { tile.height *= adjusted / tile.width }
            tile.width = adjusted
        }
        if vertical == "round" {
            let adjusted = area.height / max(1, (area.height / tile.height).rounded())
            if horizontal != "round", width == nil, intrinsic != nil { tile.width *= adjusted / tile.height }
            tile.height = adjusted
        }
        guard tile.width > 0, tile.height > 0 else { return nil }
        let remaining = CGSize(width: area.width - tile.width, height: area.height - tile.height)
        let position = box.position(splitWhitespace(position), in: remaining)
        let offset = CGPoint(x: position.x.snapped(to: scale), y: position.y.snapped(to: scale))
        let x = Self.axis(
            repeatMode: horizontal,
            start: area.minX,
            length: area.width,
            tile: tile.width,
            offset: offset.x,
            visible: visible.minX...visible.maxX
        )
        let y = Self.axis(
            repeatMode: vertical,
            start: area.minY,
            length: area.height,
            tile: tile.height,
            offset: offset.y,
            visible: visible.minY...visible.maxY
        )
        bounds = CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
        guard bounds.intersects(visible) else { return nil }
        pattern = TilePattern(size: tile, spacing: CGSize(width: x.gap, height: y.gap))
    }

    private static func axis(
        repeatMode: String,
        start: Double,
        length: Double,
        tile: Double,
        offset: Double,
        visible: ClosedRange<Double>
    ) -> (start: Double, length: Double, gap: Double) {
        let count = floor(length / tile)
        if repeatMode == "no-repeat" || (repeatMode == "space" && count < 2) {
            return (start + offset, tile, 0)
        }
        let gap = repeatMode == "space" ? max(0, (length - count * tile) / (count - 1)) : 0
        let step = tile + gap
        let origin = start + (repeatMode == "space" ? 0 : offset)
        let first = origin + floor((visible.lowerBound - origin) / step) * step
        let extent = ceil((visible.upperBound - first) / step) * step
        return (first, extent, gap)
    }
}
