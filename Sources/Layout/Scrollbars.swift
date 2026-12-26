import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// CSS Scrollbars 1 §2: `scrollbar-width` keyword controlling thickness and visibility.
enum ScrollbarWidth: String, Sendable, Equatable {
    case auto
    case thin
    case none

    init(_ raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "thin": self = .thin
        case "none": self = .none
        default: self = .auto
        }
    }
}

/// CSS Overflow 4 §2.2: `scrollbar-gutter` keywords controlling gutter reservation.
struct ScrollbarGutter: Sendable, Equatable {
    let stable: Bool
    let bothEdges: Bool

    static let auto = ScrollbarGutter(stable: false, bothEdges: false)

    init(stable: Bool, bothEdges: Bool) {
        self.stable = stable
        self.bothEdges = stable && bothEdges
    }

    init(_ raw: String) {
        let tokens = splitWhitespace(raw.lowercased())
        let stable = tokens.contains("stable")
        let bothEdges = stable && tokens.contains("both-edges")
        self.init(stable: stable, bothEdges: bothEdges)
    }
}

/// Resolved scrollbar reservation and visual chrome geometry in padding-box coordinates.
struct ScrollbarGeometry: Sendable, Equatable {
    let gutters: Edges
    let verticalTrack: CGRect?
    let verticalThumb: CGRect?
    let horizontalTrack: CGRect?
    let horizontalThumb: CGRect?
    let corner: CGRect?
    let verticalReservesSpace: Bool
    let horizontalReservesSpace: Bool

    static let empty = ScrollbarGeometry(
        gutters: Edges(),
        verticalTrack: nil,
        verticalThumb: nil,
        horizontalTrack: nil,
        horizontalThumb: nil,
        corner: nil,
        verticalReservesSpace: false,
        horizontalReservesSpace: false
    )
}

/// Gutter reservation, track/thumb geometry, and paint commands for scroll containers.
enum Scrollbar {
    static let classicThickness: Double = 15
    static let thinThickness: Double = 8
    static let overlayThickness: Double = 6
    static let overlayThinThickness: Double = 4
    static let visualInset: Double = 2
    static let minThumbLength: Double = 24

    static func trackThickness(
        for width: ScrollbarWidth,
        style: ScrollbarStyle,
        reservesSpace: Bool
    ) -> Double {
        switch width {
        case .none:
            return 0
        case .thin:
            return reservesSpace || style == .classic ? thinThickness : overlayThinThickness + visualInset * 2
        case .auto:
            return reservesSpace || style == .classic ? classicThickness : overlayThickness + visualInset * 2
        }
    }

    static func reservedThickness(for width: ScrollbarWidth) -> Double {
        switch width {
        case .none: return 0
        case .thin: return thinThickness
        case .auto: return classicThickness
        }
    }

    static func isVerticalWritingMode(_ value: String) -> Bool {
        let mode = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-")
    }

    /// Computes reserved gutter edges inside the padding box according to CSS Overflow 4 §2.2
    /// and CSS Scrollbars 1 §2.
    static func reservedGutters(
        width: ScrollbarWidth,
        gutter: ScrollbarGutter,
        style: ScrollbarStyle,
        overflow: Overflow,
        isTextEntryControl: Bool,
        overflowsX: Bool,
        overflowsY: Bool,
        direction: String,
        writingMode: String
    ) -> Edges {
        guard width != .none else { return Edges() }
        let thickness = reservedThickness(for: width)
        guard thickness > 0 else { return Edges() }

        let verticalMode = isVerticalWritingMode(writingMode)
        let mode = writingMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rtl = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "rtl"

        let yIsGutterAxis =
            overflow.y == "scroll" || overflow.y == "auto" || overflow.y == "hidden"
            || (isTextEntryControl && overflow.allowsWheelY)
        let xIsGutterAxis =
            overflow.x == "scroll" || overflow.x == "auto" || overflow.x == "hidden"
            || (isTextEntryControl && overflow.allowsWheelX)

        let blockAxisIsGutter = verticalMode ? xIsGutterAxis : yIsGutterAxis
        let reserveStable = gutter.stable && blockAxisIsGutter

        let reservesVertical =
            (style == .classic && (overflow.y == "scroll" || (overflow.allowsWheelY && overflowsY)))
            || (!verticalMode && reserveStable)
        let reservesHorizontal =
            (style == .classic && (overflow.x == "scroll" || (overflow.allowsWheelX && overflowsX)))
            || (verticalMode && reserveStable)

        var edges = Edges()
        if verticalMode {
            // In vertical writing modes, the inline axis is vertical.
            let inlineEndOnTop = (mode == "sideways-lr") != rtl
            if reservesHorizontal {
                if inlineEndOnTop {
                    edges.top = thickness
                } else {
                    edges.bottom = thickness
                }
                if gutter.bothEdges && reserveStable {
                    if inlineEndOnTop {
                        edges.bottom = thickness
                    } else {
                        edges.top = thickness
                    }
                }
            }
            if reservesVertical {
                let blockEndOnLeft = mode == "vertical-rl" || mode == "sideways-rl"
                if blockEndOnLeft {
                    edges.left = thickness
                } else {
                    edges.right = thickness
                }
            }
        } else {
            // In horizontal writing modes, the inline axis is horizontal.
            if reservesVertical {
                if rtl {
                    edges.left = thickness
                } else {
                    edges.right = thickness
                }
                if gutter.bothEdges && reserveStable {
                    if rtl {
                        edges.right = thickness
                    } else {
                        edges.left = thickness
                    }
                }
            }
            if reservesHorizontal {
                edges.bottom = thickness
            }
        }
        return edges
    }

    static func reservedGutters(
        for box: Box,
        style: ScrollbarStyle,
        overflowsX: Bool,
        overflowsY: Bool
    ) -> Edges {
        guard box.isScrollContainer else { return Edges() }
        return reservedGutters(
            width: box.scrollbarWidth,
            gutter: box.scrollbarGutter,
            style: style,
            overflow: box.overflow,
            isTextEntryControl: box.node.isTextEntryControl,
            overflowsX: overflowsX,
            overflowsY: overflowsY,
            direction: box["direction"],
            writingMode: box["writing-mode"]
        )
    }

    static func geometry(
        for box: Box,
        in paddingBox: CGRect,
        style: ScrollbarStyle
    ) -> ScrollbarGeometry {
        guard box.isScrollContainer, paddingBox.width > 0, paddingBox.height > 0 else { return .empty }
        let width = box.scrollbarWidth
        guard width != .none else { return .empty }

        let overflow = box.overflow
        let extent = box.scrollableExtent
        let gutters = reservedGutters(
            for: box,
            style: style,
            overflowsX: extent.width > 0,
            overflowsY: extent.height > 0
        )

        let innerWidth = max(0, paddingBox.width - gutters.left - gutters.right)
        let innerHeight = max(0, paddingBox.height - gutters.top - gutters.bottom)

        let overflowsX = overflow.allowsWheelX && extent.width > 0
        let overflowsY = overflow.allowsWheelY && extent.height > 0

        let hasVerticalBar = overflow.y == "scroll" || overflowsY
        let hasHorizontalBar = overflow.x == "scroll" || overflowsX
        guard hasVerticalBar || hasHorizontalBar else {
            return ScrollbarGeometry(
                gutters: gutters,
                verticalTrack: nil,
                verticalThumb: nil,
                horizontalTrack: nil,
                horizontalThumb: nil,
                corner: nil,
                verticalReservesSpace: gutters.left > 0 || gutters.right > 0,
                horizontalReservesSpace: gutters.top > 0 || gutters.bottom > 0
            )
        }

        let mode = box["writing-mode"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let verticalMode = isVerticalWritingMode(mode)
        let rtl = box["direction"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "rtl"

        let verticalOnLeft: Bool
        let horizontalOnTop: Bool
        if verticalMode {
            verticalOnLeft = mode == "vertical-rl" || mode == "sideways-rl"
            horizontalOnTop = (mode == "sideways-lr") != rtl
        } else {
            verticalOnLeft = rtl
            horizontalOnTop = false
        }

        let verticalReservesSpace = verticalOnLeft ? gutters.left > 0 : gutters.right > 0
        let horizontalReservesSpace = horizontalOnTop ? gutters.top > 0 : gutters.bottom > 0

        let vThickness =
            hasVerticalBar
            ? min(
                paddingBox.width,
                verticalReservesSpace
                    ? (verticalOnLeft ? gutters.left : gutters.right)
                    : trackThickness(for: width, style: style, reservesSpace: false)
            )
            : 0
        let hThickness =
            hasHorizontalBar
            ? min(
                paddingBox.height,
                horizontalReservesSpace
                    ? (horizontalOnTop ? gutters.top : gutters.bottom)
                    : trackThickness(for: width, style: style, reservesSpace: false)
            )
            : 0

        let reserveCorner = verticalReservesSpace && horizontalReservesSpace

        let verticalTrack: CGRect?
        let verticalThumb: CGRect?
        if hasVerticalBar, vThickness > 0 {
            let trackY = paddingBox.minY + (horizontalOnTop && reserveCorner ? hThickness : 0)
            let trackH = max(0, paddingBox.height - (reserveCorner ? hThickness : 0))
            let trackX = verticalOnLeft ? paddingBox.minX : paddingBox.maxX - vThickness
            let track = CGRect(x: trackX, y: trackY, width: vThickness, height: trackH)
            verticalTrack = track.isEmpty ? nil : track
            if let track = verticalTrack, overflowsY {
                let fromBottom = verticalMode && (rtl != (mode == "sideways-lr"))
                let limitY = fromBottom ? -extent.height : extent.height
                let progress: Double
                if limitY != 0 {
                    let ratio = min(1, max(0, box.scrollOffset.y / limitY))
                    progress = fromBottom ? 1 - ratio : ratio
                } else {
                    progress = 0
                }
                verticalThumb = thumbRect(
                    in: track,
                    vertical: true,
                    viewportSize: innerHeight,
                    contentSize: innerHeight + extent.height,
                    progress: progress
                )
            } else {
                verticalThumb = nil
            }
        } else {
            verticalTrack = nil
            verticalThumb = nil
        }

        let horizontalTrack: CGRect?
        let horizontalThumb: CGRect?
        if hasHorizontalBar, hThickness > 0 {
            let trackX = paddingBox.minX + (verticalOnLeft && reserveCorner ? vThickness : 0)
            let trackW = max(0, paddingBox.width - (reserveCorner ? vThickness : 0))
            let trackY = horizontalOnTop ? paddingBox.minY : paddingBox.maxY - hThickness
            let track = CGRect(x: trackX, y: trackY, width: trackW, height: hThickness)
            horizontalTrack = track.isEmpty ? nil : track
            if let track = horizontalTrack, overflowsX {
                let fromRight = verticalMode ? mode.hasSuffix("-rl") : rtl
                let limitX = fromRight ? -extent.width : extent.width
                let progress: Double
                if limitX != 0 {
                    let ratio = min(1, max(0, box.scrollOffset.x / limitX))
                    progress = fromRight ? 1 - ratio : ratio
                } else {
                    progress = 0
                }
                horizontalThumb = thumbRect(
                    in: track,
                    vertical: false,
                    viewportSize: innerWidth,
                    contentSize: innerWidth + extent.width,
                    progress: progress
                )
            } else {
                horizontalThumb = nil
            }
        } else {
            horizontalTrack = nil
            horizontalThumb = nil
        }

        let corner: CGRect?
        if reserveCorner, vThickness > 0, hThickness > 0 {
            let cornerX = verticalOnLeft ? paddingBox.minX : paddingBox.maxX - vThickness
            let cornerY = horizontalOnTop ? paddingBox.minY : paddingBox.maxY - hThickness
            corner = CGRect(x: cornerX, y: cornerY, width: vThickness, height: hThickness)
        } else {
            corner = nil
        }

        return ScrollbarGeometry(
            gutters: gutters,
            verticalTrack: verticalTrack,
            verticalThumb: verticalThumb,
            horizontalTrack: horizontalTrack,
            horizontalThumb: horizontalThumb,
            corner: corner,
            verticalReservesSpace: verticalReservesSpace,
            horizontalReservesSpace: horizontalReservesSpace
        )
    }

    private static func thumbRect(
        in track: CGRect,
        vertical: Bool,
        viewportSize: Double,
        contentSize: Double,
        progress: Double
    ) -> CGRect? {
        let inset = min(visualInset, max(0, min(track.width, track.height) / 4))
        let crossSize = max(1, (vertical ? track.width : track.height) - inset * 2)
        let available = max(0, (vertical ? track.height : track.width) - inset * 2)
        guard available > 0, contentSize > 0 else { return nil }
        let ratio = min(1, max(0, viewportSize / contentSize))
        let thumbLength = min(available, max(minThumbLength, available * ratio))
        let travel = max(0, available - thumbLength)
        let offset = inset + min(1, max(0, progress)) * travel
        if vertical {
            return CGRect(
                x: track.minX + inset,
                y: track.minY + offset,
                width: crossSize,
                height: thumbLength
            )
        } else {
            return CGRect(
                x: track.minX + offset,
                y: track.minY + inset,
                width: thumbLength,
                height: crossSize
            )
        }
    }

    static func drawCommands(
        for box: Box,
        in paddingBox: CGRect,
        style: ScrollbarStyle,
        scale: Double
    ) -> [DrawCommand] {
        let geom = geometry(for: box, in: paddingBox, style: style)
        guard
            geom.verticalTrack != nil || geom.horizontalTrack != nil || geom.verticalThumb != nil
                || geom.horizontalThumb != nil
        else { return [] }

        let customColors = parseScrollbarColor(box["scrollbar-color"], currentColor: box.color)
        let isDark = box.usesDarkControlScheme
        let trackColor =
            customColors?.track
            ?? (isDark ? Color(0.16, 0.16, 0.16, 0.85) : Color(0.95, 0.95, 0.95, 0.85))
        let reservedThumbColor =
            customColors?.thumb
            ?? (isDark ? Color(0.65, 0.65, 0.65, 0.65) : Color(0.45, 0.45, 0.45, 0.65))
        let overlayThumbColor =
            customColors?.thumb
            ?? (isDark ? Color(1.0, 1.0, 1.0, 0.42) : Color(0.0, 0.0, 0.0, 0.40))

        func shouldPaintTrack(_ reservesSpace: Bool) -> Bool {
            (reservesSpace || customColors != nil) && trackColor.w > 0
        }
        func shouldPaintThumb(_ reservesSpace: Bool) -> Bool {
            reservesSpace || customColors != nil
        }

        var commands: [DrawCommand] = []
        if shouldPaintTrack(geom.verticalReservesSpace), let track = geom.verticalTrack {
            commands.append(.fill(track.snapped(to: scale), trackColor, radius: 0))
        }
        if shouldPaintTrack(geom.horizontalReservesSpace), let track = geom.horizontalTrack {
            commands.append(.fill(track.snapped(to: scale), trackColor, radius: 0))
        }
        if let corner = geom.corner, trackColor.w > 0 {
            commands.append(.fill(corner.snapped(to: scale), trackColor, radius: 0))
        }
        if shouldPaintThumb(geom.verticalReservesSpace), let thumb = geom.verticalThumb {
            let snapped = thumb.snapped(to: scale)
            let radius = min(snapped.width, snapped.height) / 2
            let color = geom.verticalReservesSpace ? reservedThumbColor : overlayThumbColor
            if color.w > 0 {
                commands.append(.fill(snapped, color, radius: radius))
            }
        }
        if shouldPaintThumb(geom.horizontalReservesSpace), let thumb = geom.horizontalThumb {
            let snapped = thumb.snapped(to: scale)
            let radius = min(snapped.width, snapped.height) / 2
            let color = geom.horizontalReservesSpace ? reservedThumbColor : overlayThumbColor
            if color.w > 0 {
                commands.append(.fill(snapped, color, radius: radius))
            }
        }
        return commands
    }
}

/// Weak-keyed cache storing resolved scrollbar gutters per `Box` without adding stored
/// properties to `Box` in `Layout.swift`.
final class ScrollbarGutterCache: @unchecked Sendable {
    static let shared = ScrollbarGutterCache()

    private final class Entry {
        let edges: Edges
        init(_ edges: Edges) { self.edges = edges }
    }

    private let lock = NSLock()
    private let table = NSMapTable<Box, Entry>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    func gutters(for box: Box) -> Edges {
        lock.lock()
        defer { lock.unlock() }
        return table.object(forKey: box)?.edges ?? Edges()
    }

    func setGutters(_ edges: Edges, for box: Box) {
        lock.lock()
        defer { lock.unlock() }
        if edges == Edges() {
            table.removeObject(forKey: box)
        } else {
            table.setObject(Entry(edges), forKey: box)
        }
    }
}

extension Box {
    var scrollbarWidth: ScrollbarWidth { ScrollbarWidth(self["scrollbar-width"]) }
    var scrollbarGutter: ScrollbarGutter { ScrollbarGutter(self["scrollbar-gutter"]) }

    var scrollbarGutters: Edges {
        ScrollbarGutterCache.shared.gutters(for: self)
    }

    func setScrollbarGutters(_ gutters: Edges) {
        ScrollbarGutterCache.shared.setGutters(gutters, for: self)
    }

    func scrollbarGeometry(in paddingBox: CGRect, style: ScrollbarStyle) -> ScrollbarGeometry {
        Scrollbar.geometry(for: self, in: paddingBox, style: style)
    }
}
