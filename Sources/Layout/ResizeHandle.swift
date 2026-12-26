import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// Resolved physical axes along which CSS UI 4 §3.1 `resize` allows dragging.
package struct ResizeAxes: Sendable, Equatable {
    package let horizontal: Bool
    package let vertical: Bool

    package var isEmpty: Bool { !horizontal && !vertical }

    package static let none = ResizeAxes(horizontal: false, vertical: false)
    package static let both = ResizeAxes(horizontal: true, vertical: true)
    package static let horizontalOnly = ResizeAxes(horizontal: true, vertical: false)
    package static let verticalOnly = ResizeAxes(horizontal: false, vertical: true)

    package init(horizontal: Bool, vertical: Bool) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    /// Parse a CSS `resize` keyword and map logical `block`/`inline` values to physical axes.
    package static func parse(_ raw: String, writingMode: String) -> ResizeAxes {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "both":
            return .both
        case "horizontal":
            return .horizontalOnly
        case "vertical":
            return .verticalOnly
        case "block":
            return ResizeHandle.isVerticalWritingMode(writingMode) ? .horizontalOnly : .verticalOnly
        case "inline":
            return ResizeHandle.isVerticalWritingMode(writingMode) ? .verticalOnly : .horizontalOnly
        default:
            return .none
        }
    }

    /// CSS cursor keyword representing resizing along these axes from `corner`.
    package func cursor(for corner: ResizeCorner) -> String {
        if horizontal && vertical {
            return corner == .bottomRight ? "nwse-resize" : "nesw-resize"
        }
        if horizontal { return "ew-resize" }
        if vertical { return "ns-resize" }
        return "auto"
    }
}

/// Physical corner hosting a box's resize grip.
package enum ResizeCorner: Sendable, Equatable {
    case bottomRight
    case bottomLeft
}

/// Snapshot of an interactive CSS resize handle in viewport CSS coordinates.
package struct ResizeHandleTarget: Sendable, Equatable {
    package let nodeID: ObjectIdentifier
    package let rect: CGRect
    package let borderSize: CGSize
    package let horizontal: Bool
    package let vertical: Bool
    package let isRTL: Bool
    package let cursor: String
    package let minSize: CGSize
    package let maxSize: CGSize
    package let borderBoxSizing: Bool
    package let extras: CGSize
    package let isFixed: Bool

    package init(
        nodeID: ObjectIdentifier,
        rect: CGRect,
        borderSize: CGSize,
        horizontal: Bool,
        vertical: Bool,
        isRTL: Bool,
        cursor: String,
        minSize: CGSize,
        maxSize: CGSize,
        borderBoxSizing: Bool,
        extras: CGSize,
        isFixed: Bool = false
    ) {
        self.nodeID = nodeID
        self.rect = rect
        self.borderSize = borderSize
        self.horizontal = horizontal
        self.vertical = vertical
        self.isRTL = isRTL
        self.cursor = cursor
        self.minSize = minSize
        self.maxSize = maxSize
        self.borderBoxSizing = borderBoxSizing
        self.extras = extras
        self.isFixed = isFixed
    }

    package func offset(by delta: CGPoint) -> ResizeHandleTarget {
        ResizeHandleTarget(
            nodeID: nodeID,
            rect: rect.offsetBy(dx: delta.x, dy: delta.y),
            borderSize: borderSize,
            horizontal: horizontal,
            vertical: vertical,
            isRTL: isRTL,
            cursor: cursor,
            minSize: minSize,
            maxSize: maxSize,
            borderBoxSizing: borderBoxSizing,
            extras: extras,
            isFixed: isFixed
        )
    }

    /// Compute the clamped border-box size after a pointer drag of `delta` CSS px.
    /// Locked axes stay at `initialBorderSize`; content dimensions never drop below zero.
    package func resizedBorderSize(from initialBorderSize: CGSize, delta: CGSize) -> CGSize {
        let rawWidth =
            horizontal
            ? initialBorderSize.width + (isRTL ? -delta.width : delta.width)
            : initialBorderSize.width
        let rawHeight =
            vertical
            ? initialBorderSize.height + delta.height
            : initialBorderSize.height
        let minW = max(extras.width, minSize.width)
        let minH = max(extras.height, minSize.height)
        let maxW = max(minW, maxSize.width)
        let maxH = max(minH, maxSize.height)
        return CGSize(
            width: horizontal ? min(maxW, max(minW, rawWidth)) : initialBorderSize.width,
            height: vertical ? min(maxH, max(minH, rawHeight)) : initialBorderSize.height
        )
    }

    /// Convert a dragged border-box size into inline CSS `width`/`height` pixel values,
    /// returning `nil` for locked axes so their declarations remain untouched.
    package func inlineStyleSize(for borderSize: CGSize) -> (width: Double?, height: Double?) {
        let w: Double? =
            horizontal
            ? Double(
                max(0, (borderBoxSizing ? borderSize.width : borderSize.width - extras.width).rounded())
            )
            : nil
        let h: Double? =
            vertical
            ? Double(
                max(0, (borderBoxSizing ? borderSize.height : borderSize.height - extras.height).rounded())
            )
            : nil
        return (w, h)
    }
}

/// Geometry, rendering, and inline-style helpers for CSS UI 4 §3.1 `resize` handles.
package enum ResizeHandle {
    package static let gripSize: Double = 14

    static func isVerticalWritingMode(_ value: String) -> Bool {
        let mode = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-")
    }

    /// Compute the corner grip rectangle inside `borderRect`'s padding edge.
    static func gripRect(in borderRect: CGRect, border: Edges, corner: ResizeCorner) -> CGRect? {
        let paddingBox = borderRect.inset(by: border)
        let w = min(gripSize, paddingBox.width)
        let h = min(gripSize, paddingBox.height)
        guard w > 0, h > 0 else { return nil }
        let x = corner == .bottomRight ? paddingBox.maxX - w : paddingBox.minX
        let y = paddingBox.maxY - h
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Emit subtle diagonal corner grip draw commands appropriate for the color scheme.
    package static func drawCommands(in rect: CGRect, corner: ResizeCorner, isDark: Bool) -> [DrawCommand] {
        guard !rect.isEmpty, let image = gripImage(corner: corner, isDark: isDark) else { return [] }
        return [.image(image, rect)]
    }

    /// Update `existing` inline CSS declarations with optional `width`/`height` pixel values,
    /// preserving unrelated declarations and leaving locked (`nil`) axes untouched.
    package static func updatingInlineStyle(
        _ existing: String?,
        width: Double?,
        height: Double?
    ) -> String {
        var declarations: [String] = []
        if let existing, !existing.isEmpty {
            for part in splitDeclarations(existing) {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let colon = trimmed.firstIndex(of: ":") {
                    let name = trimmed[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if width != nil && name == "width" { continue }
                    if height != nil && name == "height" { continue }
                }
                declarations.append(trimmed)
            }
        }
        if let width {
            declarations.append("width: \(formatPixels(width))")
        }
        if let height {
            declarations.append("height: \(formatPixels(height))")
        }
        return declarations.joined(separator: "; ")
    }

    private static func formatPixels(_ value: Double) -> String {
        let clamped = value.isFinite ? max(0, value) : 0
        if clamped == clamped.rounded() && clamped <= Double(Int.max) {
            return "\(Int(clamped))px"
        }
        var formatted = String(format: "%.2f", clamped)
        while formatted.hasSuffix("0") { formatted.removeLast() }
        if formatted.hasSuffix(".") { formatted.removeLast() }
        return "\(formatted)px"
    }

    /// Split an inline style attribute on top-level semicolons outside quotes and parentheses.
    private static func splitDeclarations(_ style: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var parenDepth = 0
        var escaped = false
        for char in style {
            if escaped {
                current.append(char)
                escaped = false
                continue
            }
            if let activeQuote = quote {
                current.append(char)
                if char == "\\" {
                    escaped = true
                } else if char == activeQuote {
                    quote = nil
                }
                continue
            }
            switch char {
            case "\"", "'":
                quote = char
                current.append(char)
            case "(":
                parenDepth += 1
                current.append(char)
            case ")":
                if parenDepth > 0 { parenDepth -= 1 }
                current.append(char)
            case ";" where parenDepth == 0:
                result.append(current)
                current = ""
            default:
                current.append(char)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static let lightBottomRightGrip = makeGripImage(corner: .bottomRight, isDark: false)
    private static let lightBottomLeftGrip = makeGripImage(corner: .bottomLeft, isDark: false)
    private static let darkBottomRightGrip = makeGripImage(corner: .bottomRight, isDark: true)
    private static let darkBottomLeftGrip = makeGripImage(corner: .bottomLeft, isDark: true)

    private static func gripImage(corner: ResizeCorner, isDark: Bool) -> CGImage? {
        switch (corner, isDark) {
        case (.bottomRight, false): return lightBottomRightGrip
        case (.bottomLeft, false): return lightBottomLeftGrip
        case (.bottomRight, true): return darkBottomRightGrip
        case (.bottomLeft, true): return darkBottomLeftGrip
        }
    }

    private static func makeGripImage(corner: ResizeCorner, isDark: Bool) -> CGImage? {
        let pixels = 28
        guard
            let context = CGContext(
                data: nil,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        let gray: CGFloat = isDark ? 1.0 : 0.0
        let alpha: CGFloat = isDark ? 0.45 : 0.35
        context.setStrokeColor(red: gray, green: gray, blue: gray, alpha: alpha)
        context.setLineCap(.round)
        context.setLineWidth(2.0)

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: corner == .bottomRight ? x : CGFloat(pixels) - x, y: y)
        }
        // Two parallel diagonal grip lines anchored near the bottom corner (CG y=0 is bottom).
        context.move(to: point(17, 4))
        context.addLine(to: point(24, 11))
        context.move(to: point(9, 4))
        context.addLine(to: point(24, 19))
        context.strokePath()
        return context.makeImage()
    }
}
