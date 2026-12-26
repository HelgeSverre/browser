import CSS
import CoreText
import DOM
import Foundation
import Graphics

/// Resolved styling for a form control internal pseudo-element such as
/// `::-webkit-slider-thumb`, `::-webkit-slider-runnable-track`,
/// `::-webkit-progress-bar`, `::-webkit-progress-value`, `::-webkit-meter-bar`,
/// `::-webkit-meter-*-value`, or `::file-selector-button`.
struct FormPartStyle {
    let style: ComputedStyle
    let lengths: CSSLength
    let color: Color
    let backgroundColor: Color?
    let hasExplicitBackground: Bool
    let width: Double?
    let height: Double?
    let opacity: Double
    let padding: Edges?
    let fontSize: Double
    let fontCascade: FontCascade
    let fontMetrics: FontMetrics
    let spacing: TextSpacing

    init?(
        box: Box,
        pseudoElement: String,
        sheet: StyleSheet,
        viewport: CGSize,
        fonts: FontBook,
        scale: Double
    ) {
        let rules = sheet.match(box.node, pseudoElement: pseudoElement)
        guard !rules.isEmpty else { return nil }
        let resolved = sheet.style(
            for: rules,
            inheriting: box.style,
            containers: box.childContainers,
            rootFontSize: box.rootFontSize
        )
        let color =
            resolved["color"].flatMap { parseColor($0, currentColor: box.color) } ?? box.color
        let rawBackground = resolved["background-color"]
        let backgroundColor = rawBackground.flatMap { parseColor($0, currentColor: color) }
        let hasExplicitBackground = backgroundColor != nil
        let opacity = normalizedComponent(resolved["opacity"] ?? "") ?? 1

        let parentLengths = CSSLength(
            fontSize: box.fontSize,
            viewport: viewport,
            rootFontSize: box.rootFontSize,
            containerWidth: box.ancestorContainerWidth,
            containerHeight: box.ancestorContainerHeight
        )
        let fontSize = max(
            parentLengths.resolve(resolved["font-size"] ?? "", basis: box.fontSize) ?? box.fontSize,
            0
        )
        let fontCascade = fonts.cascade(for: FontRequest(style: resolved, size: fontSize))
        let fontMetrics = fontCascade.metrics(scale: scale)
        let lengths = CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: box.rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            containerWidth: box.ancestorContainerWidth,
            containerHeight: box.ancestorContainerHeight
        )
        let width = resolved["width"].flatMap { raw -> Double? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty, trimmed != "auto" else { return nil }
            return lengths.resolve(trimmed, basis: 0).map { max(0, $0) }
        }
        let height = resolved["height"].flatMap { raw -> Double? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty, trimmed != "auto" else { return nil }
            return lengths.resolve(trimmed, basis: 0).map { max(0, $0) }
        }
        let hasPadding =
            resolved["padding-top"] != nil || resolved["padding-right"] != nil
            || resolved["padding-bottom"] != nil || resolved["padding-left"] != nil
        let padding: Edges? =
            hasPadding
            ? Edges(
                top: max(0, lengths.resolve(resolved["padding-top"] ?? "", basis: 0) ?? 0),
                right: max(0, lengths.resolve(resolved["padding-right"] ?? "", basis: 0) ?? 0),
                bottom: max(0, lengths.resolve(resolved["padding-bottom"] ?? "", basis: 0) ?? 0),
                left: max(0, lengths.resolve(resolved["padding-left"] ?? "", basis: 0) ?? 0)
            )
            : nil
        let spacing = TextSpacing(
            letter: lengths.resolve(resolved["letter-spacing"] ?? "", basis: 0) ?? 0,
            word: lengths.resolve(resolved["word-spacing"] ?? "", basis: 0) ?? 0
        )

        self.style = resolved
        self.lengths = lengths
        self.color = color
        self.backgroundColor = backgroundColor
        self.hasExplicitBackground = hasExplicitBackground
        self.width = width
        self.height = height
        self.opacity = opacity
        self.padding = padding
        self.fontSize = fontSize
        self.fontCascade = fontCascade
        self.fontMetrics = fontMetrics
        self.spacing = spacing
    }

    var hasBorderRadius: Bool {
        style["border-top-left-radius"] != nil || style["border-top-right-radius"] != nil
            || style["border-bottom-right-radius"] != nil || style["border-bottom-left-radius"] != nil
    }

    func cornerRadii(in size: CGSize) -> CornerRadii? {
        guard hasBorderRadius, size.width > 0, size.height > 0 else { return nil }
        func corner(_ key: String) -> CGSize {
            guard let value = style[key] else { return .zero }
            let pair = splitWhitespace(value)
            guard let horizontal = pair.first, let vertical = pair.last,
                let x = lengths.resolve(horizontal, basis: size.width),
                let y = lengths.resolve(vertical, basis: size.height)
            else { return .zero }
            return CGSize(width: max(0, x), height: max(0, y))
        }
        return CornerRadii(
            topLeft: corner("border-top-left-radius"),
            topRight: corner("border-top-right-radius"),
            bottomRight: corner("border-bottom-right-radius"),
            bottomLeft: corner("border-bottom-left-radius")
        ).fitted(to: size)
    }

    func borderSides(scale: Double) -> (
        top: BorderSide, right: BorderSide, bottom: BorderSide, left: BorderSide
    )? {
        func side(_ prefix: String) -> BorderSide {
            let rawStyle = (style["border-\(prefix)-style"] ?? "").lowercased()
            guard !rawStyle.isEmpty, rawStyle != "none", rawStyle != "hidden" else {
                return BorderSide(width: 0, style: "none", color: Color(repeating: 0))
            }
            let rawWidth = (style["border-\(prefix)-width"] ?? "").lowercased()
            let base: Double =
                switch rawWidth {
                case "", "medium": 3
                case "thin": 1
                case "thick": 5
                default: lengths.resolve(rawWidth, basis: 0) ?? 0
                }
            let width = base > 0 ? max(1, floor(base * scale)) / scale : 0
            let sideColor =
                style["border-\(prefix)-color"].flatMap { parseColor($0, currentColor: color) } ?? color
            return BorderSide(width: width, style: rawStyle, color: sideColor)
        }
        let top = side("top")
        let right = side("right")
        let bottom = side("bottom")
        let left = side("left")
        guard top.width + right.width + bottom.width + left.width > 0 else { return nil }
        return (top, right, bottom, left)
    }

    func shadows(in rect: CGRect, radii: CornerRadii) -> [BoxShadow] {
        guard let value = style["box-shadow"], !value.isEmpty, value != "none" else { return [] }
        return splitTopLevel(value, separator: ",").reversed().compactMap { entry in
            let tokens = splitWhitespace(entry)
            let inset = tokens.contains("inset")
            var sizes: [Double] = []
            for token in tokens {
                guard let size = lengths.resolve(token, basis: rect.width) else { continue }
                sizes.append(sizes.count == 2 ? max(0, size) : size)
            }
            guard (2...4).contains(sizes.count), sizes.count == 2 || sizes[2] >= 0 else { return nil }
            let ink = tokens.compactMap { parseColor($0, currentColor: color) }.first ?? color
            return BoxShadow(
                rect,
                color: ink,
                radii: radii,
                blur: sizes.count > 2 ? sizes[2] : 0,
                offset: CGSize(width: sizes[0], height: sizes[1]),
                spread: sizes.count > 3 ? sizes[3] : 0,
                inset: inset
            )
        }
    }

    func paintBox(
        in rect: CGRect,
        defaultFill: Color?,
        defaultRadii: CornerRadii,
        defaultBorders: (top: BorderSide, right: BorderSide, bottom: BorderSide, left: BorderSide)? = nil,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) -> CornerRadii {
        let radii = cornerRadii(in: rect.size) ?? defaultRadii
        let fill = hasExplicitBackground ? backgroundColor : defaultFill
        for shadow in shadows(in: rect, radii: radii) where !shadow.inset {
            commands.append(.shadow(shadow))
        }
        if let fill, fill.w > 0 {
            commands.append(.fill(rect, fill, radii: radii))
        }
        for shadow in shadows(in: rect, radii: radii) where shadow.inset {
            commands.append(.shadow(shadow))
        }
        if let borders = borderSides(scale: scale) ?? defaultBorders {
            paintBorderFrame(
                in: rect,
                top: borders.top,
                right: borders.right,
                bottom: borders.bottom,
                left: borders.left,
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
        return radii
    }
}

/// Both paint and pointer input use the thumb's center-to-center travel.
package struct RangeGeometry {
    let bounds: CGRect
    package let rightToLeft: Bool

    var diameter: Double { min(bounds.width, bounds.height, RangeControl.defaultSize.height) }
    private var start: Double { bounds.minX + diameter / 2 }
    private var travel: Double { bounds.width - diameter }

    func center(at fraction: Double) -> Double {
        start + travel * (rightToLeft ? 1 - fraction : fraction)
    }

    package func grabOffset(at x: Double, fraction: Double) -> Double? {
        let offset = x - center(at: fraction)
        return abs(offset) <= diameter / 2 ? offset : nil
    }

    package func fraction(at x: Double) -> Double? {
        guard travel > 0, x.isFinite else { return nil }
        let position = (x - start) / travel
        return rightToLeft ? 1 - position : position
    }
}

extension ClientBox {
    package func rangeGeometry(scale: Double) -> RangeGeometry? {
        guard let box = control, box.node.isRangeInput, let frame = rects.first else { return nil }
        return box.rangeGeometry(in: box.contentBox(in: frame).snapped(to: scale))
    }
}

struct RangeControl {
    static let defaultSize = CGSize(width: 129, height: 16)

    let value: RangeInputValue
    let geometry: RangeGeometry
    let disabled: Bool
    let accent: Color
    var isDark = false

    func paint(
        nativeAppearance: Bool = true,
        trackStyle: FormPartStyle? = nil,
        thumbStyle: FormPartStyle? = nil,
        viewport: CGRect = .null,
        scale: Double = 1,
        commands: inout [DrawCommand]
    ) {
        let bounds = geometry.bounds
        let rightToLeft = geometry.rightToLeft
        let diameter = geometry.diameter
        guard diameter > 0 else { return }
        let radius = diameter / 2
        let fraction = value.fraction
        let center = geometry.center(at: fraction)
        let trackHeight = min(
            bounds.height,
            max(0, trackStyle?.height ?? min(6, diameter))
        )
        let track = CGRect(
            x: bounds.minX,
            y: bounds.midY - trackHeight / 2,
            width: bounds.width,
            height: trackHeight
        )

        let defaultTrackColor =
            if isDark {
                disabled ? Color(0.24, 0.24, 0.24, 1) : Color(0.32, 0.32, 0.32, 1)
            } else {
                disabled ? Color(0.9, 0.9, 0.9, 1) : Color(0.83, 0.83, 0.83, 1)
            }
        let ink =
            disabled
            ? (isDark ? Color(0.48, 0.48, 0.48, 1) : Color(0.62, 0.62, 0.62, 1))
            : accent
        let trackStart = commands.count
        if let trackStyle {
            if track.height > 0 {
                let defaultRadii = CornerRadii(trackHeight / 2).fitted(to: track.size)
                _ = trackStyle.paintBox(
                    in: track,
                    defaultFill: nativeAppearance ? defaultTrackColor : nil,
                    defaultRadii: defaultRadii,
                    viewport: viewport,
                    scale: scale,
                    commands: &commands
                )
            }
            if trackStyle.opacity < 1 {
                commands.isolate(GroupEffects(opacity: trackStyle.opacity), from: trackStart)
            }
        } else if nativeAppearance {
            commands.append(.fill(track, defaultTrackColor, radius: trackHeight / 2))
            if fraction > 0 {
                let progress = CGRect(
                    x: rightToLeft ? center : track.minX,
                    y: track.minY,
                    width: rightToLeft ? track.maxX - center : center - track.minX,
                    height: track.height
                )
                commands.append(.fill(progress, ink, radius: trackHeight / 2))
            }
        }

        if let thumbStyle {
            let thumbWidth = thumbStyle.width ?? diameter
            let thumbHeight = thumbStyle.height ?? diameter
            let thumbStartX = bounds.minX + thumbWidth / 2
            let thumbTravel = max(0, bounds.width - thumbWidth)
            let thumbCenter =
                thumbStyle.width != nil
                ? thumbStartX + thumbTravel * (rightToLeft ? 1 - fraction : fraction)
                : center
            let thumb = CGRect(
                x: thumbCenter - thumbWidth / 2,
                y: bounds.midY - thumbHeight / 2,
                width: thumbWidth,
                height: thumbHeight
            )
            let thumbStart = commands.count
            let defaultRadii = CornerRadii(min(thumbWidth, thumbHeight) / 2).fitted(to: thumb.size)
            _ = thumbStyle.paintBox(
                in: thumb,
                defaultFill: nativeAppearance ? ink : nil,
                defaultRadii: defaultRadii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            if thumbStyle.opacity < 1 {
                commands.isolate(GroupEffects(opacity: thumbStyle.opacity), from: thumbStart)
            }
        } else if nativeAppearance {
            let thumb = CGRect(x: center - radius, y: bounds.midY - radius, width: diameter, height: diameter)
            commands.append(.fill(thumb, ink, radius: radius))
        }
    }
}

extension Box {
    private var usesNativeAppearance: Bool {
        appearanceKind != .none && webkitAppearanceKind != .none
    }

    var usesNativeRange: Bool {
        node.isRangeInput && usesNativeAppearance
    }

    var usesNativeProgress: Bool {
        node.namespace == .html && node.tag == "progress" && usesNativeAppearance
    }

    var isProgressElement: Bool {
        node.namespace == .html && node.tag == "progress"
    }

    var isFileInput: Bool {
        node.namespace == .html && node.tag == "input" && node.inputType == "file"
    }

    var isMeterElement: Bool {
        node.namespace == .html && node.tag == "meter"
    }

    var nativeControlSize: CGSize? {
        if usesNativeRange { return RangeControl.defaultSize }
        if nativeCheckable != nil { return CGSize(width: 13, height: 13) }
        guard node.namespace == .html, node.tag == "input" else { return nil }
        switch node.inputType {
        case "color":
            return CGSize(width: 38, height: 19)
        case "file":
            return CGSize(width: (zeroAdvance * 34).rounded(), height: textControlLineHeight + 6)
        case "number":
            return CGSize(width: textControlWidth, height: textControlHeight)
        case "date":
            return CGSize(width: (zeroAdvance * 17).rounded(), height: textControlLineHeight)
        case "time":
            return CGSize(width: (zeroAdvance * 13).rounded(), height: textControlLineHeight)
        case "month":
            return CGSize(width: (zeroAdvance * 20).rounded(), height: textControlLineHeight)
        case "week":
            return CGSize(width: (zeroAdvance * 18).rounded(), height: textControlLineHeight)
        case "datetime-local":
            return CGSize(width: (zeroAdvance * 26).rounded(), height: textControlLineHeight)
        default:
            return nil
        }
    }

    /// HTML `<progress>` and `<meter>` widgets do not lay out fallback DOM children.
    var hidesElementChildren: Bool {
        node.namespace == .html && (node.tag == "progress" || node.tag == "meter")
    }

    private var explicitControlAccent: Color? {
        let specified = self["accent-color"]
        guard !specified.isEmpty, specified.lowercased() != "auto",
            let accent = parseColor(specified, currentColor: color)
        else { return nil }
        // Accents on native widgets are opaque. Composite authored alpha over the active canvas.
        let canvas: Float = usesDarkControlScheme ? Float(0x12) / 255 : 1
        let opaque = accent * accent.w + Color(repeating: canvas * (1 - accent.w))
        return Color(opaque.x, opaque.y, opaque.z, 1)
    }

    var controlAccent: Color {
        explicitControlAccent ?? Color(0, 0.46, 1, 1)
    }

    func rangeGeometry(in bounds: CGRect) -> RangeGeometry {
        RangeGeometry(bounds: bounds, rightToLeft: directionKind.isRTL)
    }

    func paintRange(
        in bounds: CGRect,
        trackStyle: FormPartStyle? = nil,
        thumbStyle: FormPartStyle? = nil,
        viewport: CGRect = .null,
        scale: Double = 1,
        commands: inout [DrawCommand]
    ) {
        let native = usesNativeAppearance
        guard native || trackStyle != nil || thumbStyle != nil else { return }
        RangeControl(
            value: node.rangeValue,
            geometry: rangeGeometry(in: bounds),
            disabled: node.isDisabledFormControl,
            accent: controlAccent,
            isDark: usesDarkControlScheme
        )
        .paint(
            nativeAppearance: native,
            trackStyle: trackStyle,
            thumbStyle: thumbStyle,
            viewport: viewport,
            scale: scale,
            commands: &commands
        )
    }

    func paintProgress(
        in bounds: CGRect,
        barStyle: FormPartStyle? = nil,
        valueStyle: FormPartStyle? = nil,
        viewport: CGRect = .null,
        scale: Double = 1,
        commands: inout [DrawCommand]
    ) {
        let native = usesNativeAppearance
        guard native || barStyle != nil || valueStyle != nil else { return }
        guard let track = barTrack(in: bounds) else { return }
        let bar: CGRect?
        if let rawValue = node["value"] {
            // HTML §4.10.13: max defaults to 1 (when missing/invalid/<=0); value defaults to 0.
            let parsedMax = htmlFloat(node["max"])
            let maximum = parsedMax.flatMap { $0 > 0 ? $0 : nil } ?? 1
            let value = min(maximum, max(0, htmlFloat(rawValue) ?? 0))
            bar = valueBar(in: track, fraction: value / maximum)
        } else {
            // Indeterminate <progress>: deterministic accent segment inside the track.
            let width = track.width * 0.3
            bar = CGRect(
                x: track.minX + (track.width - width) / 2,
                y: track.minY,
                width: width,
                height: track.height
            )
        }
        paintBarParts(
            track: track,
            bar: bar,
            valueFill: controlAccent,
            barStyle: barStyle,
            valueStyle: valueStyle,
            viewport: viewport,
            scale: scale,
            commands: &commands
        )
    }

    /// The part of a `<progress>` or `<meter>` track that its value covers, from the inline start.
    private func valueBar(in track: CGRect, fraction: Double) -> CGRect? {
        guard fraction > 0 else { return nil }
        let width = track.width * fraction
        return CGRect(
            x: directionKind.isRTL ? track.maxX - width : track.minX,
            y: track.minY,
            width: width,
            height: track.height
        )
    }

    /// Paints the `::-webkit-progress-bar` or `::-webkit-meter-bar` track and the value part over it.
    private func paintBarParts(
        track: CGRect,
        bar: CGRect?,
        valueFill: Color,
        barStyle: FormPartStyle?,
        valueStyle: FormPartStyle?,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        let native = usesNativeAppearance
        let radius = track.height / 2
        let defaultTrackRadii = CornerRadii(radius).fitted(to: track.size)
        let barStart = commands.count
        let trackColor = usesDarkControlScheme ? Color(0.28, 0.28, 0.28, 1) : Color(0.87, 0.87, 0.87, 1)
        if let barStyle {
            _ = barStyle.paintBox(
                in: track,
                defaultFill: native ? trackColor : nil,
                defaultRadii: defaultTrackRadii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            if barStyle.opacity < 1 {
                commands.isolate(GroupEffects(opacity: barStyle.opacity), from: barStart)
            }
        } else if native {
            commands.append(.fill(track, trackColor, radius: radius))
        }

        guard let bar else { return }
        let valueStart = commands.count
        if let valueStyle {
            let defaultValueRadii = CornerRadii(min(radius, bar.width / 2)).fitted(to: bar.size)
            _ = valueStyle.paintBox(
                in: bar,
                defaultFill: native ? valueFill : nil,
                defaultRadii: defaultValueRadii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            if valueStyle.opacity < 1 {
                commands.isolate(GroupEffects(opacity: valueStyle.opacity), from: valueStart)
            }
        } else if native {
            commands.append(.fill(bar, valueFill, radius: min(radius, bar.width / 2)))
        }
    }

    func paintFileInput(
        in bounds: CGRect,
        buttonStyle: FormPartStyle? = nil,
        viewport: CGRect = .null,
        scale: Double = 1,
        commands: inout [DrawCommand]
    ) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let disabled = node.isDisabledFormControl
        let isDark = usesDarkControlScheme
        let native = usesNativeAppearance
        let rightToLeft = directionKind.isRTL
        let label = "Choose File"
        let buttonFont = buttonStyle?.fontCascade.primary ?? fontCascade.primary
        let buttonMetrics = buttonStyle?.fontMetrics ?? fontMetrics
        let buttonSpacing = buttonStyle?.spacing ?? spacing
        let buttonPadding = buttonStyle?.padding ?? Edges(top: 2, right: 8, bottom: 2, left: 8)
        let labelWidth = controlTextWidth(label, font: buttonFont, spacing: buttonSpacing)
        let defaultBorderSide = BorderSide(
            width: 1,
            style: "solid",
            color: isDark
                ? (disabled ? Color(0.38, 0.38, 0.38, 1) : Color(0.52, 0.52, 0.52, 1))
                : (disabled ? Color(0.68, 0.68, 0.68, 1) : Color(0.46, 0.46, 0.46, 1))
        )
        let resolvedBorders = buttonStyle?.borderSides(scale: scale)
        let borderEdges: Edges =
            if let resolvedBorders {
                Edges(
                    top: resolvedBorders.top.width,
                    right: resolvedBorders.right.width,
                    bottom: resolvedBorders.bottom.width,
                    left: resolvedBorders.left.width
                )
            } else if native {
                Edges(top: 1, right: 1, bottom: 1, left: 1)
            } else {
                Edges()
            }
        let buttonWidth = min(
            bounds.width,
            labelWidth + buttonPadding.horizontal + borderEdges.horizontal
        )
        let buttonHeight = min(
            bounds.height,
            buttonMetrics.normalHeight + buttonPadding.vertical + borderEdges.vertical
        )
        let buttonX = rightToLeft ? bounds.maxX - buttonWidth : bounds.minX
        let buttonRect = CGRect(
            x: buttonX,
            y: bounds.midY - buttonHeight / 2,
            width: buttonWidth,
            height: buttonHeight
        )
        let defaultButtonFill =
            if isDark {
                disabled ? Color(0.20, 0.20, 0.20, 1) : Color(0.23, 0.23, 0.23, 1)
            } else {
                disabled ? Color(0.96, 0.96, 0.96, 1) : Color(0.94, 0.94, 0.94, 1)
            }
        let defaultButtonRadii = CornerRadii(3).fitted(to: buttonRect.size)
        let defaultTextColor =
            disabled ? (isDark ? Color(0.56, 0.56, 0.56, 1) : Color(0.55, 0.55, 0.55, 1)) : color
        let buttonTextColor =
            buttonStyle?.style["color"] != nil ? (buttonStyle?.color ?? defaultTextColor) : defaultTextColor

        let buttonStart = commands.count
        if let buttonStyle {
            _ = buttonStyle.paintBox(
                in: buttonRect,
                defaultFill: native ? defaultButtonFill : nil,
                defaultRadii: defaultButtonRadii,
                defaultBorders: native
                    ? (defaultBorderSide, defaultBorderSide, defaultBorderSide, defaultBorderSide)
                    : nil,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        } else if native {
            commands.append(.fill(buttonRect, defaultButtonFill, radii: defaultButtonRadii))
            paintBorderFrame(
                in: buttonRect,
                top: defaultBorderSide,
                right: defaultBorderSide,
                bottom: defaultBorderSide,
                left: defaultBorderSide,
                radii: defaultButtonRadii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
        let buttonBaseline =
            buttonRect.minY + borderEdges.top + buttonPadding.top
            + buttonMetrics.baseline(lineHeight: buttonMetrics.normalHeight)
        commands.append(
            .text(
                label,
                buttonFont,
                buttonTextColor,
                origin: CGPoint(
                    x: buttonRect.minX + borderEdges.left + buttonPadding.left,
                    y: buttonBaseline
                ),
                spacing: buttonSpacing
            )
        )
        if let buttonStyle, buttonStyle.opacity < 1 {
            commands.isolate(GroupEffects(opacity: buttonStyle.opacity), from: buttonStart)
        }

        let rawValue = node.controlValue
        let status: String
        if !rawValue.isEmpty {
            status =
                rawValue.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                ?? rawValue
        } else {
            status = "No file chosen"
        }
        let gap = 6.0
        let statusWidth = controlTextWidth(status, font: fontCascade.primary, spacing: spacing)
        let statusX = rightToLeft ? buttonRect.minX - gap - statusWidth : buttonRect.maxX + gap
        if rightToLeft ? statusX >= bounds.minX : statusX < bounds.maxX {
            let statusBaseline =
                bounds.minY + (bounds.height - fontMetrics.normalHeight) / 2
                + fontMetrics.baseline(lineHeight: fontMetrics.normalHeight)
            commands.append(
                .text(
                    status,
                    fontCascade.primary,
                    defaultTextColor,
                    origin: CGPoint(x: statusX, y: statusBaseline),
                    spacing: spacing
                )
            )
        }
    }

    private func controlTextWidth(_ text: String, font: CTFont, spacing: TextSpacing) -> Double {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let extra =
            spacing.letter * Double(max(0, text.count - 1))
            + spacing.word * Double(text.filter { $0 == " " }.count)
        return max(0, width + extra)
    }

    /// The pseudo-element that styles the value part, which depends on where the value lies.
    var meterValuePseudoElement: String {
        switch MeterState(node: node).region {
        case .optimum: "-webkit-meter-optimum-value"
        case .suboptimum: "-webkit-meter-suboptimum-value"
        case .evenLessGood: "-webkit-meter-even-less-good-value"
        }
    }

    func paintMeter(
        in bounds: CGRect,
        barStyle: FormPartStyle? = nil,
        valueStyle: FormPartStyle? = nil,
        viewport: CGRect = .null,
        scale: Double = 1,
        commands: inout [DrawCommand]
    ) {
        guard usesNativeAppearance || barStyle != nil || valueStyle != nil else { return }
        guard let track = barTrack(in: bounds) else { return }
        let meter = MeterState(node: node)
        let ink =
            explicitControlAccent
            ?? {
                switch meter.region {
                case .optimum: Color(0.18, 0.67, 0.30, 1)
                case .suboptimum: Color(0.95, 0.68, 0.08, 1)
                case .evenLessGood: Color(0.88, 0.24, 0.22, 1)
                }
            }()
        paintBarParts(
            track: track,
            bar: valueBar(in: track, fraction: meter.fraction),
            valueFill: ink,
            barStyle: barStyle,
            valueStyle: valueStyle,
            viewport: viewport,
            scale: scale,
            commands: &commands
        )
    }

    private func barTrack(in bounds: CGRect) -> CGRect? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let height = min(bounds.height, max(6, bounds.height * 0.75))
        return CGRect(x: bounds.minX, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }
}

private struct MeterState {
    enum Region {
        case optimum, suboptimum, evenLessGood
    }

    let fraction: Double
    let region: Region

    /// HTML §4.10.14 clamping and region classification for `<meter>`.
    init(node: Node) {
        let minimum = htmlFloat(node["min"]) ?? 0
        let rawMax = htmlFloat(node["max"]) ?? max(1, minimum)
        let maximum = max(minimum, rawMax)
        let value = min(maximum, max(minimum, htmlFloat(node["value"]) ?? 0))
        let low = min(maximum, max(minimum, htmlFloat(node["low"]) ?? minimum))
        let high = min(maximum, max(low, htmlFloat(node["high"]) ?? maximum))
        let optimum = min(maximum, max(minimum, htmlFloat(node["optimum"]) ?? (minimum + maximum) / 2))
        fraction = maximum > minimum ? (value - minimum) / (maximum - minimum) : 0
        if optimum < low {
            if value <= low {
                region = .optimum
            } else if value <= high {
                region = .suboptimum
            } else {
                region = .evenLessGood
            }
        } else if optimum > high {
            if value >= high {
                region = .optimum
            } else if value >= low {
                region = .suboptimum
            } else {
                region = .evenLessGood
            }
        } else {
            region = value >= low && value <= high ? .optimum : .suboptimum
        }
    }
}

private func htmlFloat(_ raw: String?) -> Double? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
        let value = Double(trimmed), value.isFinite
    else { return nil }
    return value
}
