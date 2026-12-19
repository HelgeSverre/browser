import CoreGraphics
import CoreText
import Foundation
import Graphics
import simd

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

/// A shaped line with one set of glyph positions for immediate and texture drawing.
struct GlyphLine {
    private let line: CTLine
    fileprivate let color: Color
    private let origin: CGPoint
    fileprivate let scale: Double
    private let runs: [HorizontalRun]?

    init(_ string: String, font: CTFont, color: Color, origin: CGPoint, spacing: TextSpacing, scale: Double) {
        // Simple horizontal glyphs take ink from the drawing context. Keep the
        // foreground attribute up front for potential bidi, mark and color runs
        // so whole-line drawing doesn't need to shape them a second time.
        let deferInk =
            string.utf8.allSatisfy { $0 < 0x80 } && CTFontGetMatrix(font).isIdentity
            && !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        func shape(_ ink: CGColor?) -> CTLine {
            CTLineCreateWithAttributedString(attributedText(string, font: font, spacing: spacing, color: ink))
        }
        let shaped = shape(deferInk ? nil : color.cgColor)
        runs = horizontalRuns(in: shaped, origin: origin.x, scale: scale)
        line = deferInk && runs == nil ? shape(color.cgColor) : shaped
        self.color = color
        self.origin = origin
        self.scale = scale
    }

    var canUseMask: Bool {
        runs != nil && color.w == 1 && color.x.isFinite && color.y.isFinite && color.z.isFinite
    }

    var bounds: CGRect {
        let padding = 2 / scale
        return pixelRect(textBounds(line, at: origin).insetBy(dx: -padding, dy: -padding), scale: scale)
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
        guard let runs else {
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
        for run in runs {
            CTFontDrawGlyphs(run.font, run.glyphs, run.positions, run.glyphs.count, context)
        }
    }
}

private struct HorizontalRun {
    let font: CTFont
    let glyphs: [CGGlyph]
    let positions: [CGPoint]
}

/// Keep color fonts, bidirectional text, marks and transformed runs on Core Text's
/// whole-line path. Check every run before painting any glyphs.
/// Snap the final position of each shaped glyph independently in backing pixels.
private func horizontalRuns(in line: CTLine, origin: CGFloat, scale: Double) -> [HorizontalRun]? {
    var result: [HorizontalRun] = []
    let runs = CTLineGetGlyphRuns(line) as NSArray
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
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        for index in positions.indices {
            guard glyphs[index] != 0, positions[index].y == 0 else { return nil }
            positions[index].x = (origin + positions[index].x).snapped(to: scale * 4)
        }
        result.append(HorizontalRun(font: font, glyphs: glyphs, positions: positions))
    }
    return result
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
        opacity == 1 && !hasSpatialFilters && (colorMatrices?.isEmpty ?? false) && !needsRasterization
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

/// Reuse one 8-bit coverage bitmap within a software pass. Only clear and read
/// the visible part of the current line, even if an earlier line was larger.
struct GlyphMask {
    private var scratch: CGContext?

    private mutating func bitmap(width: Int, height: Int) -> CGContext? {
        if let scratch, scratch.width >= width, scratch.height >= height { return scratch }
        guard
            let mask = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        else { return nil }
        mask.configureTextRasterization()
        mask.setFillColor(gray: 1, alpha: 1)
        scratch = mask
        return mask
    }

    mutating func composite(
        _ line: GlyphLine,
        into context: CGContext,
        origin: CGPoint,
        clips: [BitmapClip],
        checkOpacity: Bool,
        isolated: Bool
    ) -> Bool {
        let bounds = line.bounds
        guard clips.allSatisfy({ $0.allowsGlyphMask(in: bounds) }) else { return false }
        let clip = pixelRect(context.boundingBoxOfClipPath, scale: line.scale).integral
        let visible = bounds.intersection(clip)
        guard !visible.isEmpty else { return true }
        let target = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        guard target.minX >= 0, target.minY >= 0, target.maxX <= CGFloat(context.width),
            target.maxY <= CGFloat(context.height), let storage = context.data
        else { return false }

        let width = Int(visible.width)
        let height = Int(visible.height)
        let pitch = context.bytesPerRow / MemoryLayout<Raster.Pixel>.stride
        let start = Int(target.minY) * pitch + Int(target.minX)
        context.flush()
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

            guard let mask = bitmap(width: width, height: height), let buffer = mask.data else {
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
