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
        WritingMode(value).isVertical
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
        writingMode: String,
        customSize: CGSize? = nil
    ) -> Edges {
        guard width != .none else { return Edges() }
        let thickness = reservedThickness(for: width)
        guard thickness > 0 else { return Edges() }

        let verticalThickness = customSize.map { Double($0.width) } ?? thickness
        let horizontalThickness = customSize.map { Double($0.height) } ?? thickness
        let reservesSpace = style == .classic || customSize != nil
        let mode = WritingMode(writingMode)
        let verticalMode = mode.isVertical
        let rtl = TextDirection(direction).isRTL

        let yIsGutterAxis =
            overflow.y.isScrollContainerAxis || (isTextEntryControl && overflow.allowsWheelY)
        let xIsGutterAxis =
            overflow.x.isScrollContainerAxis || (isTextEntryControl && overflow.allowsWheelX)

        let blockAxisIsGutter = verticalMode ? xIsGutterAxis : yIsGutterAxis
        let reserveStable = gutter.stable && blockAxisIsGutter

        let reservesVertical =
            (reservesSpace
                && (overflow.y == .scroll || (overflow.allowsWheelY && overflowsY)))
            || (!verticalMode && reserveStable)
        let reservesHorizontal =
            (reservesSpace && (overflow.x == .scroll || (overflow.allowsWheelX && overflowsX)))
            || (verticalMode && reserveStable)

        var edges = Edges()
        if verticalMode {
            // In vertical writing modes, the inline axis is vertical.
            let inlineEndOnTop = mode.isSidewaysLR != rtl
            if reservesHorizontal {
                if inlineEndOnTop {
                    edges.top = horizontalThickness
                } else {
                    edges.bottom = horizontalThickness
                }
                if gutter.bothEdges && reserveStable {
                    if inlineEndOnTop {
                        edges.bottom = horizontalThickness
                    } else {
                        edges.top = horizontalThickness
                    }
                }
            }
            if reservesVertical {
                let blockEndOnLeft = mode.isBlockRightToLeft
                if blockEndOnLeft {
                    edges.left = verticalThickness
                } else {
                    edges.right = verticalThickness
                }
            }
        } else {
            // In horizontal writing modes, the inline axis is horizontal.
            if reservesVertical {
                if rtl {
                    edges.left = verticalThickness
                } else {
                    edges.right = verticalThickness
                }
                if gutter.bothEdges && reserveStable {
                    if rtl {
                        edges.right = verticalThickness
                    } else {
                        edges.left = verticalThickness
                    }
                }
            }
            if reservesHorizontal {
                edges.bottom = horizontalThickness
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
            writingMode: box["writing-mode"],
            customSize: box.scrollbarState?.parts?.size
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

        let custom = box.scrollbarState?.parts
        let hasVerticalBar = (overflow.y == .scroll || overflowsY) && custom?.size.width != 0
        let hasHorizontalBar = (overflow.x == .scroll || overflowsX) && custom?.size.height != 0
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

        let mode = box.writingModeKind
        let verticalMode = mode.isVertical
        let rtl = box.directionKind.isRTL

        let verticalOnLeft: Bool
        let horizontalOnTop: Bool
        if verticalMode {
            verticalOnLeft = mode.isBlockRightToLeft
            horizontalOnTop = mode.isSidewaysLR != rtl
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
                let fromBottom = verticalMode && (rtl != mode.isSidewaysLR)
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
                    progress: progress,
                    custom: custom != nil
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
                let fromRight = verticalMode ? mode.isBlockRightToLeft : rtl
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
                    progress: progress,
                    custom: custom != nil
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
        progress: Double,
        custom: Bool
    ) -> CGRect? {
        let inset = custom ? 0 : min(visualInset, max(0, min(track.width, track.height) / 4))
        let crossSize = max(1, (vertical ? track.width : track.height) - inset * 2)
        let available = max(0, (vertical ? track.height : track.width) - inset * 2)
        guard available > 0, contentSize > 0 else { return nil }
        let ratio = min(1, max(0, viewportSize / contentSize))
        // Styled thumbs fill the track cross-section. Round their length
        // to whole pixels and preserve the first pixel of nonzero travel.
        let thumbLength = min(
            available,
            custom
                ? max(20, (available * ratio).rounded())
                : max(minThumbLength, available * ratio)
        )
        let travel = max(0, available - thumbLength)
        var offset = inset + min(1, max(0, progress)) * travel
        if custom, offset > 0 { offset = min(travel, max(1, floor(offset))) }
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
        scale: Double,
        overlayVisible: Bool = false
    ) -> [DrawCommand] {
        let geom = geometry(for: box, in: paddingBox, style: style)
        guard
            geom.verticalTrack != nil || geom.horizontalTrack != nil || geom.verticalThumb != nil
                || geom.horizontalThumb != nil
        else { return [] }

        guard overlayVisible || geom.verticalReservesSpace || geom.horizontalReservesSpace else { return [] }
        let custom = box.scrollbarState?.parts
        let customColors = parseScrollbarColor(box["scrollbar-color"], currentColor: box.color)
        let isDark = box.usesDarkControlScheme
        let trackColor =
            custom?.track ?? customColors?.track
            ?? (isDark ? Color(0.16, 0.16, 0.16, 0.85) : Color(0.95, 0.95, 0.95, 0.85))
        let reservedThumbColor =
            custom?.thumb ?? customColors?.thumb
            ?? (isDark ? Color(0.65, 0.65, 0.65, 0.65) : Color(0.45, 0.45, 0.45, 0.65))
        let overlayThumbColor =
            customColors?.thumb
            ?? (isDark ? Color(1.0, 1.0, 1.0, 0.42) : Color(0.0, 0.0, 0.0, 0.40))

        func shouldPaintTrack(_ reservesSpace: Bool) -> Bool {
            (reservesSpace || (overlayVisible && customColors != nil)) && trackColor.w > 0
        }

        var commands: [DrawCommand] = []
        if shouldPaintTrack(geom.verticalReservesSpace), let track = geom.verticalTrack {
            commands.append(.fill(track.snapped(to: scale), trackColor, radius: 0))
        }
        if shouldPaintTrack(geom.horizontalReservesSpace), let track = geom.horizontalTrack {
            commands.append(.fill(track.snapped(to: scale), trackColor, radius: 0))
        }
        if let corner = geom.corner {
            let color = custom == nil ? trackColor : Color(1, 1, 1, 1)
            if color.w > 0 { commands.append(.fill(corner.snapped(to: scale), color, radius: 0)) }
        }
        func paintThumb(_ thumb: CGRect?, reserved: Bool) {
            guard let thumb, reserved || overlayVisible else { return }
            let color = reserved ? reservedThumbColor : overlayThumbColor
            guard color.w > 0 else { return }
            let snapped = thumb.snapped(to: scale)
            let radius = custom == nil ? min(snapped.width, snapped.height) / 2 : 0
            commands.append(.fill(snapped, color, radius: radius))
        }
        paintThumb(geom.verticalThumb, reserved: geom.verticalReservesSpace)
        paintThumb(geom.horizontalThumb, reserved: geom.horizontalReservesSpace)
        return commands
    }
}

/// Allocate only for boxes that actually reserve a gutter or style a part.
final class ScrollbarState {
    var gutters = Edges()
    var parts: ScrollbarParts? {
        didSet {
            if parts != oldValue {
                layoutGutters = Edges()
                measurement = nil
            }
        }
    }
    var layoutGutters = Edges()
    var measurement: (generation: UInt64, width: Double, height: Double?)?
}

/// An explicit width or height gives both scrollbars their own layout space,
/// even when the platform would otherwise overlay them on the content.
struct ScrollbarParts: Equatable {
    let size: CGSize
    let track: Color
    let thumb: Color

    init?(box: Box, style: ComputedStyle, sheet: StyleSheet) {
        guard box.overflow.allowsWheelX || box.overflow.allowsWheelY,
            sheet.hasPseudoElementRules("-webkit-scrollbar"),
            box.isScrollContainer, !box.usesTextControl,
            ScrollbarWidth(style["scrollbar-width"] ?? "") == .auto,
            (style["scrollbar-color"] ?? "auto") == "auto"
        else { return nil }

        func part(_ name: String) -> ComputedStyle {
            let rules = sheet.match(box.node, pseudoElement: name)
            return sheet.style(
                for: rules,
                inheriting: style,
                containers: box.childContainers,
                rootFontSize: box.rootFontSize
            )
        }

        let bar = part("-webkit-scrollbar")
        if bar.displayKind == .none {
            size = .zero
        } else {
            func dimension(_ name: String) -> Double? {
                guard let value = bar.resolveDimension(name, using: box.lengths, basis: 0), value.isFinite
                else { return nil }
                return max(0, value.rounded())
            }
            let width = dimension("width")
            let height = dimension("height")
            guard width != nil || height != nil else { return nil }
            size = CGSize(
                width: width ?? Scrollbar.classicThickness,
                height: height ?? Scrollbar.classicThickness
            )
        }
        func background(_ name: String) -> Color {
            let pseudo = part(name)
            let current = pseudo.resolvedColorProperty("color", currentColor: box.color) ?? box.color
            return pseudo.resolvedColorProperty("background-color", currentColor: current) ?? .zero
        }
        track = background("-webkit-scrollbar-track")
        thumb = background("-webkit-scrollbar-thumb")
    }

}

extension Box {
    var scrollbarWidth: ScrollbarWidth { ScrollbarWidth(self["scrollbar-width"]) }
    var scrollbarGutter: ScrollbarGutter { ScrollbarGutter(self["scrollbar-gutter"]) }

    var scrollbarGutters: Edges { scrollbarState?.gutters ?? Edges() }

    func setScrollbarGutters(_ gutters: Edges) {
        if scrollbarState == nil && gutters != Edges() { scrollbarState = ScrollbarState() }
        scrollbarState?.gutters = gutters
    }

    func scrollbarGeometry(in paddingBox: CGRect, style: ScrollbarStyle) -> ScrollbarGeometry {
        Scrollbar.geometry(for: self, in: paddingBox, style: style)
    }
}
