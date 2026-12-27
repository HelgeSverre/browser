import CSS
import Foundation
import Graphics

extension CGSize {
    /// CSS Images §4.3. Backgrounds and replaced elements share cover and contain sizing.
    func fittedImageSize(in area: CGSize, fit: String) -> CGSize {
        let factor: CGFloat
        switch fit {
        case "none": return self
        case "cover": factor = max(area.width / width, area.height / height)
        case "contain": factor = min(area.width / width, area.height / height)
        case "scale-down": factor = min(1, area.width / width, area.height / height)
        default: return area
        }
        return CGSize(width: width * factor, height: height * factor)
    }
}

extension Box {
    /// A position is relative to the space left after sizing the image. A radial
    /// gradient uses the whole image as the reference for its center.
    func position(_ components: [String], in space: CGSize, background: Bool = false) -> CGPoint {
        CSSPosition(components, background: background)?.resolve(in: space, lengths: lengths)
            ?? (background ? .zero : CGPoint(x: space.width / 2, y: space.height / 2))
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
        positionX: String,
        positionY: String,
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
                tile = image.fittedImageSize(in: area.size, fit: size)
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
        let xPosition =
            CSSPositionAxis(positionX, axis: .horizontal)?.resolve(remaining.width, lengths: box.lengths) ?? 0
        let yPosition =
            CSSPositionAxis(positionY, axis: .vertical)?.resolve(remaining.height, lengths: box.lengths) ?? 0
        let offset = CGPoint(
            x: CGFloat(xPosition).snapped(to: scale),
            y: CGFloat(yPosition).snapped(to: scale)
        )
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
