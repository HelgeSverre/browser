import CoreGraphics
import CoreText
import Foundation
import Graphics
import os
import simd

/// Glyph masks hold full coverage in white.
private let maskInk = CGColor(gray: 1, alpha: 1)

extension CGContext {
    func configureTextRasterization() {
        setShouldAntialias(true)
        setAllowsAntialiasing(true)
        setShouldSubpixelPositionFonts(true)
        setShouldSubpixelQuantizeFonts(false)
        setShouldSmoothFonts(false)
        setAllowsFontSmoothing(false)
    }
}

struct ShapedRunKey: Hashable {
    let font: ObjectIdentifier
    let text: String
    let spacing: TextSpacing
}

struct ShapedRun {
    let font: CTFont
    let glyphs: [CGGlyph]
    let relativeX: [CGFloat]
    let glyphBounds: [CGRect]
}

struct ShapedLine {
    // Keep the key's font identity alive for the lifetime of the cached entry.
    let font: CTFont
    let runs: [ShapedRun]
    let localBounds: CGRect
    let cost: Int
}

struct GlyphCoverageKey: Hashable {
    let font: ObjectIdentifier
    let glyph: CGGlyph
    let phase: UInt8
    let scale: Double
}

struct RasterizedGlyph {
    // Keep the key's font identity alive for the lifetime of the cached entry.
    let font: CTFont
    let offsetX: Int
    let offsetY: Int
    let width: Int
    let height: Int
    let coverage: [UInt8]

    var isEmpty: Bool { width == 0 || height == 0 }
}

/// Reusable 8-bit grayscale bitmap for single-glyph and whole-run mask rasterization.
struct GrayScratchContext {
    private var context: CGContext?

    mutating func bitmap(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        if let context, context.width >= width, context.height >= height { return context }
        let allocWidth = max(width, context?.width ?? 0)
        let allocHeight = max(height, context?.height ?? 0)
        guard
            let mask = CGContext(
                data: nil,
                width: allocWidth,
                height: allocHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        else { return nil }
        mask.configureTextRasterization()
        mask.setFillColor(gray: 1, alpha: 1)
        context = mask
        return mask
    }

    /// Rasterize a single glyph at subpixel horizontal phase `0...3` and invoke `consume`
    /// with its trimmed tight non-zero pixel rectangle and row pointer.
    mutating func rasterizeGlyph(
        font: CTFont,
        glyph: CGGlyph,
        glyphBounds: CGRect,
        phase: UInt8,
        scale: Double,
        consume: (
            _ offsetX: Int, _ offsetY: Int, _ width: Int, _ height: Int,
            _ baseAddress: UnsafeRawPointer?, _ bytesPerRow: Int
        ) throws -> Void
    ) rethrows -> Bool {
        if glyphBounds.isNull || glyphBounds.isEmpty {
            try consume(0, 0, 0, 0, nil, 0)
            return true
        }
        let subpixelOffset = CGFloat(phase) * 0.25
        let padMargin = 3
        let minXVal = floor(glyphBounds.minX * scale + subpixelOffset) - CGFloat(padMargin)
        let maxXVal = ceil(glyphBounds.maxX * scale + subpixelOffset) + CGFloat(padMargin)
        let minYVal = floor(-glyphBounds.maxY * scale) - CGFloat(padMargin)
        let maxYVal = ceil(-glyphBounds.minY * scale) + CGFloat(padMargin)
        guard minXVal.isFinite, maxXVal.isFinite, minYVal.isFinite, maxYVal.isFinite else {
            return false
        }
        let widthDouble = maxXVal - minXVal
        let heightDouble = maxYVal - minYVal
        guard widthDouble >= 1, heightDouble >= 1,
            widthDouble <= RenderLimits.maximumDimension,
            heightDouble <= RenderLimits.maximumDimension
        else { return false }
        let padMinX = Int(minXVal)
        let padMinY = Int(minYVal)
        let padW = Int(widthDouble)
        let padH = Int(heightDouble)

        guard let mask = bitmap(width: padW, height: padH), let buffer = mask.data else {
            return false
        }
        let pitch = mask.bytesPerRow
        for y in 0..<padH { memset(buffer + y * pitch, 0, padW) }

        mask.saveGState()
        mask.translateBy(x: -CGFloat(padMinX), y: CGFloat(mask.height) + CGFloat(padMinY))
        mask.scaleBy(x: scale, y: scale)
        mask.textMatrix = .identity
        mask.textPosition = .zero
        var g = glyph
        var pos = CGPoint(x: subpixelOffset / scale, y: 0)
        let style = GlyphStyle(font)
        if style.isPlain {
            CTFontDrawGlyphs(font, &g, &pos, 1, mask)
        } else {
            style.draw([g], of: font, at: [pos], color: maskInk, in: mask)
        }
        mask.restoreGState()
        mask.textMatrix = .identity
        mask.textPosition = .zero
        mask.flush()

        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var tightMinX = padW
        var tightMaxX = 0
        var tightMinY = padH
        var tightMaxY = 0
        for y in 0..<padH {
            let row = bytes + y * pitch
            for x in 0..<padW where row[x] != 0 {
                if x < tightMinX { tightMinX = x }
                if x + 1 > tightMaxX { tightMaxX = x + 1 }
                if y < tightMinY { tightMinY = y }
                if y + 1 > tightMaxY { tightMaxY = y + 1 }
            }
        }
        if tightMinX >= tightMaxX || tightMinY >= tightMaxY {
            try consume(0, 0, 0, 0, nil, 0)
            return true
        }
        let tightW = tightMaxX - tightMinX
        let tightH = tightMaxY - tightMinY
        let tightPtr = buffer.advanced(by: tightMinY * pitch + tightMinX)
        try consume(padMinX + tightMinX, padMinY + tightMinY, tightW, tightH, tightPtr, pitch)
        return true
    }
}

/// Process-wide bounded L2 cache for shaped horizontal runs and software R8 glyph masks.
/// Protected by an unfair lock so concurrent `SoftwareRenderer.render` calls stay thread-safe;
/// callers layer a lock-free L1 dictionary in front for zero-lock hits within a pass.
private final class SharedTextCache: @unchecked Sendable {
    static let shared = SharedTextCache()

    private let lock = OSAllocatedUnfairLock()
    private let shaped = ResourceCache<ShapedRunKey, ShapedLine>(
        totalCostLimit: 8 * 1024 * 1024,
        countLimit: 4096
    )
    private let glyphs = ResourceCache<GlyphCoverageKey, RasterizedGlyph>(
        totalCostLimit: 8 * 1024 * 1024,
        countLimit: 4096
    )
    private var scratch = GrayScratchContext()

    func lookupShaped(_ key: ShapedRunKey) -> ShapedLine? {
        lock.lock()
        defer { lock.unlock() }
        return shaped.existingValue(for: key)
    }

    func storeShaped(_ line: ShapedLine, for key: ShapedRunKey) {
        lock.lock()
        defer { lock.unlock() }
        shaped.setValue(line, cost: line.cost, for: key)
    }

    func rasterizedGlyph(
        key: GlyphCoverageKey,
        font: CTFont,
        glyphBounds: CGRect
    ) -> RasterizedGlyph? {
        lock.lock()
        defer { lock.unlock() }
        if let hit = glyphs.existingValue(for: key) {
            return hit
        }
        var built: RasterizedGlyph?
        let ok = scratch.rasterizeGlyph(
            font: font,
            glyph: key.glyph,
            glyphBounds: glyphBounds,
            phase: key.phase,
            scale: key.scale
        ) { offsetX, offsetY, width, height, basePtr, bytesPerRow in
            if width == 0 || height == 0 || basePtr == nil {
                built = RasterizedGlyph(
                    font: font,
                    offsetX: 0,
                    offsetY: 0,
                    width: 0,
                    height: 0,
                    coverage: []
                )
                return
            }
            var packed = [UInt8](repeating: 0, count: width * height)
            let src = basePtr!.assumingMemoryBound(to: UInt8.self)
            packed.withUnsafeMutableBufferPointer { dst in
                for y in 0..<height {
                    memcpy(dst.baseAddress! + y * width, src + y * bytesPerRow, width)
                }
            }
            built = RasterizedGlyph(
                font: font,
                offsetX: offsetX,
                offsetY: offsetY,
                width: width,
                height: height,
                coverage: packed
            )
        }
        guard ok, let built else { return nil }
        glyphs.setValue(built, cost: built.coverage.count + 64, for: key)
        return built
    }
}

/// Shape simple LTR horizontal runs from a `CTLine`, returning `nil` for color fonts,
/// bidirectional text, vertical-offset marks, missing glyphs, or transformed runs.
private func extractShapedLine(in line: CTLine, inputFont: CTFont, textByteCount: Int) -> ShapedLine? {
    var result: [ShapedRun] = []
    let runs = CTLineGetGlyphRuns(line) as NSArray
    var totalGlyphs = 0
    var minX = CGFloat.infinity
    var minY = CGFloat.infinity
    var maxX = -CGFloat.infinity
    var maxY = -CGFloat.infinity
    for index in 0..<runs.count {
        let run = runs[index] as! CTRun
        let count = CTRunGetGlyphCount(run)
        guard count > 0, !CTRunGetStatus(run).contains(.rightToLeft),
            CTRunGetTextMatrix(run).isIdentity,
            let fontValue = (CTRunGetAttributes(run) as NSDictionary).object(forKey: kCTFontAttributeName)
        else { return nil }
        let font = fontValue as! CTFont
        guard CTFontGetMatrix(font).isIdentity,
            !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        else { return nil }
        // Glyphs are cached by font. Only the requested font tells how to style them.
        let style = GlyphStyle(run, font: font)
        guard style == GlyphStyle(font) else { return nil }
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        var relativeX = [CGFloat](repeating: 0, count: count)
        for i in 0..<count {
            guard glyphs[i] != 0, positions[i].y == 0 else { return nil }
            relativeX[i] = positions[i].x
        }
        var glyphBounds = [CGRect](repeating: .zero, count: count)
        _ = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &glyphBounds, count)
        if !style.isPlain { glyphBounds = glyphBounds.map(style.bounds) }
        for i in 0..<count {
            let b = glyphBounds[i]
            if b.isNull || b.isEmpty { continue }
            let gx0 = relativeX[i] + b.minX
            let gx1 = relativeX[i] + b.maxX
            let gy0 = -b.maxY
            let gy1 = -b.minY
            if gx0 < minX { minX = gx0 }
            if gx1 > maxX { maxX = gx1 }
            if gy0 < minY { minY = gy0 }
            if gy1 > maxY { maxY = gy1 }
        }
        result.append(
            ShapedRun(
                font: font,
                glyphs: glyphs,
                relativeX: relativeX,
                glyphBounds: glyphBounds
            )
        )
        totalGlyphs += count
    }
    guard !result.isEmpty else { return nil }
    let localBounds =
        minX <= maxX && minY <= maxY
        ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        : .null
    let cost = textByteCount + totalGlyphs * 48 + 64
    return ShapedLine(font: inputFont, runs: result, localBounds: localBounds, cost: cost)
}

/// A shaped line with one set of glyph positions for immediate and texture drawing.
struct GlyphLine {
    private let line: CTLine?
    /// Whether runs of the unshaped line can have a synthetic style.
    private let isStyled: Bool
    let color: Color
    let origin: CGPoint
    let scale: Double
    let shaped: ShapedLine?
    let stroke: TextStroke?

    init(
        _ string: String,
        font: CTFont,
        color: Color,
        origin: CGPoint,
        spacing: TextSpacing,
        scale: Double,
        stroke: TextStroke? = nil,
        shapedCache: ResourceCache<ShapedRunKey, ShapedLine>? = nil
    ) {
        self.color = color
        self.origin = origin
        self.scale = scale
        self.stroke = stroke
        isStyled = fontSynthesis(of: font) != nil

        let key = ShapedRunKey(font: ObjectIdentifier(font), text: string, spacing: spacing)
        if let shapedCache {
            if let hit = shapedCache.existingValue(for: key) {
                self.shaped = hit
                self.line = nil
                return
            }
        } else if let hit = SharedTextCache.shared.lookupShaped(key) {
            self.shaped = hit
            self.line = nil
            return
        }

        // Simple horizontal glyphs take ink from the drawing context. Keep the
        // foreground attribute up front for potential bidi, mark and color runs
        // so whole-line drawing doesn't need to shape them a second time.
        let deferInk =
            string.utf8.allSatisfy { $0 < 0x80 } && CTFontGetMatrix(font).isIdentity
            && !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        func shape(_ ink: CGColor?) -> CTLine {
            CTLineCreateWithAttributedString(attributedText(string, font: font, spacing: spacing, color: ink))
        }
        let ctLine = shape(deferInk ? nil : color.cgColor)
        if let extracted = extractShapedLine(in: ctLine, inputFont: font, textByteCount: string.utf8.count) {
            self.shaped = extracted
            self.line = nil
            if let shapedCache {
                shapedCache.setValue(extracted, cost: extracted.cost, for: key)
            } else {
                SharedTextCache.shared.storeShaped(extracted, for: key)
            }
        } else {
            self.shaped = nil
            self.line = deferInk ? shape(color.cgColor) : ctLine
        }
    }

    init(
        shaped: ShapedLine,
        color: Color,
        origin: CGPoint,
        scale: Double,
        stroke: TextStroke? = nil
    ) {
        self.line = nil
        isStyled = false
        self.shaped = shaped
        self.color = color
        self.origin = origin
        self.scale = scale
        self.stroke = stroke
    }

    var canUseMask: Bool {
        stroke == nil && shaped != nil && color.w == 1 && color.x.isFinite && color.y.isFinite
            && color.z.isFinite
    }

    /// Tight device-pixel bounds padded by 2 backing pixels (plus stroke half-width) on each side.
    /// Returns `.null` when a shaped line contains only zero-area glyphs (e.g. spaces).
    var bounds: CGRect {
        let strokePad = (stroke?.width ?? 0) * 0.5 * scale
        if let shaped {
            let local = shaped.localBounds
            guard !local.isNull else { return .null }
            let baselinePx = floor(origin.y * scale + 0.5)
            let originX = origin.x * scale
            // Account for <=0.25px quarter-pixel glyph snapping plus the 2px antialias margin.
            return CGRect(
                x: originX + local.minX * scale - 2.25 - strokePad,
                y: baselinePx + local.minY * scale - 2 - strokePad,
                width: local.width * scale + 4.5 + strokePad * 2,
                height: local.height * scale + 4 + strokePad * 2
            ).integral
        }
        guard let line else { return .null }
        let padding = 2 / scale + (stroke?.width ?? 0) * 0.5
        let snappedOrigin = CGPoint(x: origin.x, y: origin.y.snapped(to: scale))
        return pixelRect(
            textBounds(line, at: snappedOrigin).insetBy(dx: -padding, dy: -padding),
            scale: scale
        )
        .integral
    }

    func rasterize(in bounds: CGRect) throws -> Raster {
        _ = try rasterDimensions(size: bounds.size, scale: 1)
        return try SoftwareRenderer.bitmap(in: bounds, scale: scale) { draw(in: $0) }
    }

    func draw(in context: CGContext, maskBounds: CGRect? = nil) {
        context.saveGState()
        defer {
            context.restoreGState()
            // The text matrix and position are separate from the saved graphics state.
            context.textMatrix = .identity
            context.textPosition = .zero
        }
        let baseline = origin.y.snapped(to: scale)
        guard let shaped else {
            guard let line else { return }
            if let stroke, stroke.width > 0 {
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                func drawFill() {
                    guard color.w > 0 else { return }
                    context.setTextDrawingMode(.fill)
                    context.setFillColor(color.cgColor)
                    context.textPosition = CGPoint(x: origin.x, y: baseline)
                    CTLineDraw(line, context)
                }
                func drawStroke() {
                    guard stroke.color.w > 0 else { return }
                    context.setTextDrawingMode(.stroke)
                    context.setLineWidth(stroke.width)
                    context.setStrokeColor(stroke.color.cgColor)
                    context.textPosition = CGPoint(x: origin.x, y: baseline)
                    CTLineDraw(line, context)
                }
                if stroke.strokeFirst {
                    drawStroke()
                    drawFill()
                } else {
                    drawFill()
                    drawStroke()
                }
                return
            }
            if isStyled {
                context.translateBy(x: origin.x, y: baseline)
                context.scaleBy(x: 1, y: -1)
                return drawStyledLine(line, color: color.cgColor, in: context)
            }
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: origin.x, y: baseline)
            CTLineDraw(line, context)
            return
        }
        if let maskBounds {
            // The reusable mask is already y-up, unlike the display list.
            context.translateBy(
                x: -maskBounds.minX,
                y: CGFloat(context.height) + maskBounds.minY - baseline * scale
            )
            context.scaleBy(x: scale, y: scale)
        } else {
            context.translateBy(x: 0, y: baseline)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(color.cgColor)
        }
        context.textMatrix = .identity
        context.textPosition = .zero
        let snapScale = scale * 4
        let ink = maskBounds == nil ? color.cgColor : maskInk
        var positions: [CGPoint] = []
        for run in shaped.runs {
            let count = run.glyphs.count
            positions.removeAll(keepingCapacity: true)
            positions.reserveCapacity(count)
            for i in 0..<count {
                positions.append(CGPoint(x: (origin.x + run.relativeX[i]).snapped(to: snapScale), y: 0))
            }
            if let stroke, stroke.width > 0, maskBounds == nil {
                func drawFill() {
                    guard color.w > 0 else { return }
                    context.setTextDrawingMode(.fill)
                    GlyphStyle(run.font).draw(
                        run.glyphs,
                        of: run.font,
                        at: positions,
                        color: ink,
                        in: context
                    )
                }
                func drawStroke() {
                    guard stroke.color.w > 0 else { return }
                    context.setTextDrawingMode(.stroke)
                    context.setLineWidth(stroke.width)
                    context.setStrokeColor(stroke.color.cgColor)
                    CTFontDrawGlyphs(run.font, run.glyphs, positions, count, context)
                }
                if stroke.strokeFirst {
                    drawStroke()
                    drawFill()
                } else {
                    drawFill()
                    drawStroke()
                }
                continue
            }
            GlyphStyle(run.font).draw(
                run.glyphs,
                of: run.font,
                at: positions,
                color: ink,
                in: context
            )
        }
    }
}

/// Integral rectangles already crop the bitmap and texture. For antialiased
/// clips the entire padded glyph run must clear each corner on at least one axis.
enum BitmapClip: Equatable {
    case integral
    case antialiased(CGRect, CornerRadii)
    case exclusion

    init(_ bounds: CGRect, radii: CornerRadii) {
        self = radii == .zero && bounds.integral == bounds ? .integral : .antialiased(bounds, radii)
    }

    func allowsGlyphMask(in bounds: CGRect) -> Bool {
        switch self {
        case .integral: return true
        case .exclusion: return false
        case .antialiased(let rect, let radii):
            guard rect.contains(bounds) else { return false }
            let corners = radii.inset(from: rect, to: bounds)
            return simd_min(corners.x, corners.y) == .zero
        }
    }
}

extension GroupEffects {
    var isPlainLayer: Bool {
        opacity == 1 && blendMode == .normal && !hasSpatialFilters && (colorMatrices?.isEmpty ?? false)
            && !needsRasterization && backdrop == nil
    }
}

extension DrawCommand {
    /// A single run can combine the mask and the layer composite in one
    /// operation if the existing clip already bounds the whole layer.
    func isolatedText(underIntegralClip clip: @autoclosure () -> CGRect?) -> DrawCommand? {
        guard case .group(let bounds, let effects, let contents) = self, effects.isPlainLayer,
            contents.count == 1, case .text = contents[0], let visible = clip(), bounds.contains(visible)
        else { return nil }
        return contents[0]
    }
}

/// Reuse one 8-bit coverage bitmap and lock-free L1 caches within a software pass.
/// Non-overlapping glyphs composite directly from cached tight R8 masks; overlapping
/// runs fall back to the whole-run scratch mask.
struct GlyphMask {
    private struct PlacedGlyph {
        let glyph: RasterizedGlyph
        let destX: Int
        let destY: Int
    }

    private var scratch = GrayScratchContext()
    private var l1Glyphs: [GlyphCoverageKey: RasterizedGlyph] = [:]
    private var l1Shaped: [ShapedRunKey: ShapedLine] = [:]
    private var placedGlyphs: [PlacedGlyph] = []

    mutating func makeGlyphLine(
        _ string: String,
        font: CTFont,
        color: Color,
        origin: CGPoint,
        spacing: TextSpacing,
        scale: Double,
        stroke: TextStroke? = nil
    ) -> GlyphLine {
        let key = ShapedRunKey(font: ObjectIdentifier(font), text: string, spacing: spacing)
        if let hit = l1Shaped[key] {
            return GlyphLine(shaped: hit, color: color, origin: origin, scale: scale, stroke: stroke)
        }
        let line = GlyphLine(
            string,
            font: font,
            color: color,
            origin: origin,
            spacing: spacing,
            scale: scale,
            stroke: stroke
        )
        if let shaped = line.shaped {
            l1Shaped[key] = shaped
        }
        return line
    }

    private mutating func cachedGlyph(
        font: CTFont,
        fontID: ObjectIdentifier,
        glyph: CGGlyph,
        glyphBounds: CGRect,
        phase: UInt8,
        scale: Double
    ) -> RasterizedGlyph? {
        let key = GlyphCoverageKey(font: fontID, glyph: glyph, phase: phase, scale: scale)
        if let hit = l1Glyphs[key] { return hit }
        guard
            let rasterized = SharedTextCache.shared.rasterizedGlyph(
                key: key,
                font: font,
                glyphBounds: glyphBounds
            )
        else { return nil }
        l1Glyphs[key] = rasterized
        return rasterized
    }

    mutating func composite(
        _ line: GlyphLine,
        into context: CGContext,
        origin: CGPoint,
        clips: [BitmapClip],
        clipPixels: CGRect,
        needsFlush: inout Bool,
        checkOpacity: Bool,
        isolated: Bool
    ) -> Bool {
        let bounds = line.bounds
        guard !bounds.isNull, !bounds.isEmpty else { return true }
        guard clips.allSatisfy({ $0.allowsGlyphMask(in: bounds) }) else { return false }
        let visible = bounds.intersection(clipPixels)
        guard !visible.isEmpty, !visible.isNull else { return true }
        let target = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        guard target.minX >= 0, target.minY >= 0, target.maxX <= CGFloat(context.width),
            target.maxY <= CGFloat(context.height), let storage = context.data
        else { return false }

        if let shaped = line.shaped,
            origin.x.rounded() == origin.x, origin.y.rounded() == origin.y
        {
            let baselineScaled = floor(line.origin.y * line.scale + 0.5)
            let snapScale = line.scale * 4
            let limit = Double(Int.max / 8)
            if baselineScaled.isFinite, abs(baselineScaled) < limit {
                let baselinePx = Int(baselineScaled)
                placedGlyphs.removeAll(keepingCapacity: true)
                var runningMaxX = Int.min
                var overlapped = false
                outer: for run in shaped.runs {
                    let fontID = ObjectIdentifier(run.font)
                    let count = run.glyphs.count
                    for i in 0..<count {
                        let qVal = floor((line.origin.x + run.relativeX[i]) * snapScale + 0.5)
                        guard qVal.isFinite, abs(qVal) < limit else {
                            overlapped = true
                            break outer
                        }
                        let q = Int(qVal)
                        let intPx = q >> 2
                        let phase = UInt8(q & 3)
                        guard
                            let cached = cachedGlyph(
                                font: run.font,
                                fontID: fontID,
                                glyph: run.glyphs[i],
                                glyphBounds: run.glyphBounds[i],
                                phase: phase,
                                scale: line.scale
                            )
                        else {
                            overlapped = true
                            break outer
                        }
                        if cached.isEmpty { continue }
                        let gx = intPx + cached.offsetX
                        let gy = baselinePx + cached.offsetY
                        if gx < runningMaxX {
                            overlapped = true
                            break outer
                        }
                        runningMaxX = gx + cached.width
                        placedGlyphs.append(PlacedGlyph(glyph: cached, destX: gx, destY: gy))
                    }
                }
                if !overlapped {
                    if placedGlyphs.isEmpty { return true }
                    if needsFlush {
                        context.flush()
                        needsFlush = false
                    }
                    let originX = Int(origin.x)
                    let originY = Int(origin.y)
                    let clipMinX = max(0, Int(visible.minX) - originX)
                    let clipMinY = max(0, Int(visible.minY) - originY)
                    let clipMaxX = min(context.width, Int(visible.maxX) - originX)
                    let clipMaxY = min(context.height, Int(visible.maxY) - originY)
                    let pitch = context.bytesPerRow / MemoryLayout<Raster.Pixel>.stride
                    let bytes = UnsafeMutableRawBufferPointer(
                        start: storage,
                        count: context.bytesPerRow * context.height
                    )
                    return bytes.withMemoryRebound(to: Raster.Pixel.self) { pixels in
                        // Keep Core Graphics source-over on translucent surfaces. Check before writing.
                        if checkOpacity {
                            for placed in placedGlyphs {
                                let dstX0 = placed.destX - originX
                                let dstY0 = placed.destY - originY
                                let x0 = max(clipMinX, dstX0)
                                let y0 = max(clipMinY, dstY0)
                                let x1 = min(clipMaxX, dstX0 + placed.glyph.width)
                                let y1 = min(clipMaxY, dstY0 + placed.glyph.height)
                                guard x0 < x1, y0 < y1 else { continue }
                                for y in y0..<y1 {
                                    let row = y * pitch
                                    var alpha = UInt8.max
                                    for x in x0..<x1 { alpha &= pixels[row + x].w }
                                    if alpha != .max { return false }
                                }
                            }
                        }

                        let ink = SIMD4<UInt16>(
                            (simd_clamp(line.color, .zero, Color(repeating: 1)) * 255)
                                .rounded(.toNearestOrAwayFromZero)
                        )
                        for placed in placedGlyphs {
                            let g = placed.glyph
                            let dstX0 = placed.destX - originX
                            let dstY0 = placed.destY - originY
                            let x0 = max(clipMinX, dstX0)
                            let y0 = max(clipMinY, dstY0)
                            let x1 = min(clipMaxX, dstX0 + g.width)
                            let y1 = min(clipMaxY, dstY0 + g.height)
                            guard x0 < x1, y0 < y1 else { continue }
                            let srcOffsetX = x0 - dstX0
                            let srcOffsetY = y0 - dstY0
                            let spanW = x1 - x0
                            g.coverage.withUnsafeBufferPointer { cov in
                                for dy in 0..<(y1 - y0) {
                                    let dstRow = (y0 + dy) * pitch + x0
                                    let srcRow = (srcOffsetY + dy) * g.width + srcOffsetX
                                    for dx in 0..<spanW {
                                        let raw = cov[srcRow + dx]
                                        if raw == 0 { continue }
                                        // Within a layer each contribution truncates separately.
                                        // Compositing the finished layer uses rounded source-over.
                                        let a = UInt16(raw)
                                        let foreground = (ink &* (a + 1)) &>> 8
                                        let bg = SIMD4<UInt16>(truncatingIfNeeded: pixels[dstRow + dx])
                                        let background =
                                            isolated
                                            ? (bg &* (255 - a) &+ 127) / 255
                                            : (bg &* (256 - a)) &>> 8
                                        pixels[dstRow + dx] = SIMD4<UInt8>(
                                            truncatingIfNeeded: foreground &+ background
                                        )
                                    }
                                }
                            }
                        }
                        return true
                    }
                }
            }
        }

        // Whole-run scratch mask fallback for overlapping glyphs (italics, negative tracking).
        let width = Int(visible.width)
        let height = Int(visible.height)
        let pitch = context.bytesPerRow / MemoryLayout<Raster.Pixel>.stride
        let start = Int(target.minY) * pitch + Int(target.minX)
        if needsFlush {
            context.flush()
            needsFlush = false
        }
        let bytes = UnsafeMutableRawBufferPointer(start: storage, count: context.bytesPerRow * context.height)
        return bytes.withMemoryRebound(to: Raster.Pixel.self) { pixels in
            // Keep Core Graphics source-over on translucent surfaces. Check before writing.
            if checkOpacity {
                for y in 0..<height {
                    let row = start + y * pitch
                    var alpha = UInt8.max
                    for x in 0..<width { alpha &= pixels[row + x].w }
                    if alpha != .max { return false }
                }
            }

            guard let mask = scratch.bitmap(width: width, height: height), let buffer = mask.data else {
                return false
            }
            // Reuse the same top-left rows we read below, even when the mask is larger.
            let maskPitch = mask.bytesPerRow
            for y in 0..<height { memset(buffer + y * maskPitch, 0, width) }
            line.draw(in: mask, maskBounds: visible)
            mask.flush()

            let ink = SIMD4<UInt16>(
                (simd_clamp(line.color, .zero, Color(repeating: 1)) * 255).rounded(.toNearestOrAwayFromZero)
            )
            let coverage = UnsafeRawBufferPointer(start: buffer, count: maskPitch * height)
            for y in 0..<height {
                let row = start + y * pitch
                let alpha = y * maskPitch
                for x in 0..<width where coverage[alpha + x] > 0 {
                    // Within a layer each contribution truncates separately.
                    // Compositing the finished layer uses rounded source-over.
                    let a = UInt16(coverage[alpha + x])
                    let foreground = (ink &* (a + 1)) &>> 8
                    let bg = SIMD4<UInt16>(truncatingIfNeeded: pixels[row + x])
                    let background = isolated ? (bg &* (255 - a) &+ 127) / 255 : (bg &* (256 - a)) &>> 8
                    pixels[row + x] = SIMD4<UInt8>(truncatingIfNeeded: foreground &+ background)
                }
            }
            return true
        }
    }
}
