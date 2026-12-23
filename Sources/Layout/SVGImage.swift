import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Platform

/// A small SVG image rasterizer for document inline icons and diagrams.
/// It intentionally has no document side effects and never follows SVG links.
package enum SVGImage {
    /// A standalone image has no enclosing document styles or resource loader.
    package static func rasterizeStandalone(_ node: Node, size: CGSize) -> CGImage? {
        rasterize(
            node,
            size: size,
            currentColor: Color(0, 0, 0, 1),
            sheet: StyleSheet("", viewportWidth: size.width),
            fallbackSize: CGSize(
                width: svgNumber(node["width"]) ?? size.width,
                height: svgNumber(node["height"]) ?? size.height
            )
        )
    }

    package static func standalone(_ node: Node) -> DecodedImage? {
        let size = intrinsicSize(node)
        // Use the CSS default object size for a preview of large vectors.
        // Paint requests the actual backing dimensions after layout.
        let preview = size.fittedImageSize(in: CGSize(width: 300, height: 150), fit: "scale-down")
        guard let bitmap = rasterizeStandalone(node, size: preview) else { return nil }
        var image = DecodedImage(bitmap: bitmap, naturalSize: size)
        image.hasIntrinsicDimensions = node["width"] != nil || node["height"] != nil
        var cached: CGImage?
        image.rasterize = { target in
            if let cached, CGFloat(cached.width) == target.width, CGFloat(cached.height) == target.height {
                return cached
            }
            cached = rasterizeStandalone(node, size: target)
            return cached
        }
        return image
    }

    static func intrinsicSize(_ node: Node) -> CGSize {
        let viewBox = ViewBox(node["viewBox"])
        let width = svgNumber(node["width"]) ?? viewBox?.width ?? 300
        let height = svgNumber(node["height"]) ?? viewBox?.height ?? 150
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            return CGSize(width: 300, height: 150)
        }
        return CGSize(width: width, height: height)
    }

    /// SVG 2 §8.12. Two definite dimensions supply the natural ratio.
    /// Percentages size the viewport but cannot supply intrinsic dimensions.
    /// Default object dimensions fill missing axes without creating a ratio.
    static func inlineDimensions(_ node: Node, lengths: CSSLength) -> (size: CGSize, ratio: Double?) {
        func definite(_ axis: String) -> Double? {
            guard let raw = node[axis], let text = svgPresentationValue(raw, for: axis),
                !text.contains("%"), let value = lengths.resolve(text, basis: 0)
            else { return nil }
            return max(0, value)
        }
        let width = definite("width")
        let height = definite("height")
        if let width, let height, width > 0, height > 0 {
            return (CGSize(width: width, height: height), width / height)
        }
        if let viewBox = ViewBox(node["viewBox"]) {
            let ratio = viewBox.width / viewBox.height
            let w = width ?? height.map { $0 * ratio } ?? viewBox.width
            return (CGSize(width: w, height: height ?? w / ratio), ratio)
        }
        return (CGSize(width: width ?? 300, height: height ?? 150), nil)
    }

    static func rasterize(
        _ node: Node,
        size viewport: CGSize,
        scale: Double = 1,
        currentColor: Color,
        sheet: StyleSheet,
        rootStyle: [String: String]? = nil,
        fallbackSize: CGSize? = nil
    ) -> CGImage? {
        guard node.tag == "svg",
            let width = Int(exactly: (viewport.width * scale).rounded(.up)), width > 0,
            let height = Int(exactly: (viewport.height * scale).rounded(.up)), height > 0,
            width <= Int.max / 4 / height,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }

        // SVG 2 §8.4. The initial coordinate system uses CSS pixels. Only
        // the bitmap allocation rounds up, never the viewport for viewBox.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        // Without a viewBox a standalone image is scaled from its declared dimensions.
        let fallback = fallbackSize ?? viewport
        let viewBox =
            ViewBox(node["viewBox"]) ?? ViewBox(x: 0, y: 0, width: fallback.width, height: fallback.height)
        guard viewBox.width > 0, viewBox.height > 0 else { return nil }
        applyViewport(
            viewBox,
            to: viewport,
            preserveAspectRatio: node["preserveAspectRatio"],
            context: context
        )
        var root = PaintStyle(currentColor: currentColor).applying(rootStyle ?? sheet.style(for: node))
        // The enclosing layout box already composites its computed opacity.
        if rootStyle != nil { root.opacity = 1 }
        render(node, in: context, style: root, sheet: sheet, stack: NativeStackLimit())
        return context.makeImage()
    }

    private static func render(
        _ node: Node,
        in context: CGContext,
        style: PaintStyle,
        sheet: StyleSheet,
        stack: NativeStackLimit
    ) {
        guard stack.hasSpace, style.visible else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform(of: node))

        if style.opacity < 1 {
            context.setAlpha(CGFloat(style.opacity))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawContents(node, in: context, style: style, sheet: sheet, stack: stack)
            context.endTransparencyLayer()
        } else {
            drawContents(node, in: context, style: style, sheet: sheet, stack: stack)
        }
    }

    private static func drawContents(
        _ node: Node,
        in context: CGContext,
        style: PaintStyle,
        sheet: StyleSheet,
        stack: NativeStackLimit
    ) {
        switch node.tag {
        case "svg", "g", "a", "switch":
            for child in node.children where child.tag != "#text" && child.tag != "#comment" {
                let properties = sheet.style(for: child, inheriting: style.properties)
                render(child, in: context, style: style.applying(properties), sheet: sheet, stack: stack)
            }
        case "defs", "title", "desc", "metadata", "style", "script", "symbol", "marker", "clippath":
            break
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            guard let path = path(for: node) else { return }
            paint(path, style: style, in: context)
        default:
            break
        }
    }

    private static func paint(_ path: CGPath, style: PaintStyle, in context: CGContext) {
        let fill = style.fill
        let stroke = style.stroke
        if let fill {
            context.addPath(path)
            context.setFillColor(fill.with(alpha: fill.w * style.fillOpacity).cgColor)
            context.drawPath(using: style.fillRule == .evenOdd ? .eoFill : .fill)
        }
        if let stroke, style.strokeWidth > 0 {
            context.addPath(path)
            context.setStrokeColor(stroke.with(alpha: stroke.w * style.strokeOpacity).cgColor)
            context.setLineWidth(CGFloat(style.strokeWidth))
            context.setLineCap(style.lineCap)
            context.setLineJoin(style.lineJoin)
            context.setMiterLimit(CGFloat(style.miterLimit))
            context.strokePath()
        }
    }

    static func transform(of node: Node) -> CGAffineTransform {
        Transform(node["transform"])?.affine ?? .identity
    }

    static func path(for node: Node) -> CGPath? {
        switch node.tag {
        case "path": return node["d"].flatMap(svgPathData)
        case "rect":
            let x = svgNumber(node["x"]) ?? 0
            let y = svgNumber(node["y"]) ?? 0
            let width = svgNumber(node["width"]) ?? 0
            let height = svgNumber(node["height"]) ?? 0
            guard width >= 0, height >= 0 else { return nil }
            let rx = min(svgNumber(node["rx"]) ?? 0, width / 2)
            let ry = min(svgNumber(node["ry"]) ?? rx, height / 2)
            return rx > 0 || ry > 0
                ? CGPath(
                    roundedRect: CGRect(x: x, y: y, width: width, height: height),
                    cornerWidth: rx,
                    cornerHeight: ry,
                    transform: nil
                )
                : CGPath(rect: CGRect(x: x, y: y, width: width, height: height), transform: nil)
        case "circle":
            let radius = svgNumber(node["r"]) ?? 0
            guard radius >= 0 else { return nil }
            return CGPath(
                ellipseIn: CGRect(
                    x: (svgNumber(node["cx"]) ?? 0) - radius,
                    y: (svgNumber(node["cy"]) ?? 0) - radius,
                    width: radius * 2,
                    height: radius * 2
                ),
                transform: nil
            )
        case "ellipse":
            let rx = svgNumber(node["rx"]) ?? 0
            let ry = svgNumber(node["ry"]) ?? 0
            guard rx >= 0, ry >= 0 else { return nil }
            return CGPath(
                ellipseIn: CGRect(
                    x: (svgNumber(node["cx"]) ?? 0) - rx,
                    y: (svgNumber(node["cy"]) ?? 0) - ry,
                    width: rx * 2,
                    height: ry * 2
                ),
                transform: nil
            )
        case "line":
            let path = CGMutablePath()
            path.move(to: CGPoint(x: svgNumber(node["x1"]) ?? 0, y: svgNumber(node["y1"]) ?? 0))
            path.addLine(to: CGPoint(x: svgNumber(node["x2"]) ?? 0, y: svgNumber(node["y2"]) ?? 0))
            return path
        case "polyline", "polygon":
            let numbers = SVGNumbers(node["points"] ?? "").values
            guard numbers.count >= 4, numbers.count.isMultiple(of: 2) else { return nil }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: numbers[0], y: numbers[1]))
            for index in stride(from: 2, to: numbers.count, by: 2) {
                path.addLine(to: CGPoint(x: numbers[index], y: numbers[index + 1]))
            }
            if node.tag == "polygon" { path.closeSubpath() }
            return path
        default: return nil
        }
    }

    private static func applyViewport(
        _ viewBox: ViewBox,
        to viewport: CGSize,
        preserveAspectRatio: String?,
        context: CGContext
    ) {
        let sx = viewport.width / viewBox.width
        let sy = viewport.height / viewBox.height
        let parts = preserveAspectRatio?.lowercased().split(whereSeparator: \.isWhitespace) ?? []
        let none = parts.first == "none"
        let meet = parts.last != "slice"
        let scaleX = none ? sx : (meet ? min(sx, sy) : max(sx, sy))
        let scaleY = none ? sy : scaleX
        let excessX = viewport.width - viewBox.width * scaleX
        let excessY = viewport.height - viewBox.height * scaleY
        let align = parts.first ?? "xmidymid"
        let offsetX = align.contains("xmin") ? 0 : align.contains("xmax") ? excessX : excessX / 2
        let offsetY = align.contains("ymin") ? 0 : align.contains("ymax") ? excessY : excessY / 2
        context.translateBy(x: offsetX - viewBox.x * scaleX, y: offsetY - viewBox.y * scaleY)
        context.scaleBy(x: scaleX, y: scaleY)
    }
}

private struct ViewBox {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    init?(_ text: String?) {
        let values = SVGNumbers(text ?? "").values
        guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
            return nil
        }
        self.init(x: values[0], y: values[1], width: values[2], height: values[3])
    }
}

private struct PaintStyle {
    var properties: [String: String]
    var currentColor: Color
    var fill: Color?
    var stroke: Color?
    var opacity: Float
    var fillOpacity: Float
    var strokeOpacity: Float
    var strokeWidth: Double
    var fillRule: CGPathFillRule
    var lineCap: CGLineCap
    var lineJoin: CGLineJoin
    var miterLimit: Double
    var visible: Bool

    init(currentColor: Color) {
        properties = [:]
        self.currentColor = currentColor
        fill = Color(0, 0, 0, 1)
        stroke = nil
        opacity = 1
        fillOpacity = 1
        strokeOpacity = 1
        strokeWidth = 1
        fillRule = .winding
        lineCap = .butt
        lineJoin = .miter
        miterLimit = 4
        visible = true
    }

    func applying(_ properties: [String: String]) -> PaintStyle {
        var output = self
        output.properties = properties
        if let color = paintColor(properties["color"], currentColor: currentColor) {
            output.currentColor = color
        }
        output.fill = paintColor(properties["fill"], currentColor: output.currentColor, fallback: output.fill)
        output.stroke = paintColor(
            properties["stroke"],
            currentColor: output.currentColor,
            fallback: output.stroke
        )
        output.opacity = svgOpacity(properties["opacity"], default: 1)
        output.fillOpacity = svgOpacity(properties["fill-opacity"], default: output.fillOpacity)
        output.strokeOpacity = svgOpacity(properties["stroke-opacity"], default: output.strokeOpacity)
        output.strokeWidth = max(0, svgNumber(properties["stroke-width"]) ?? output.strokeWidth)
        output.fillRule = properties["fill-rule"]?.lowercased() == "evenodd" ? .evenOdd : .winding
        output.lineCap =
            ["round": CGLineCap.round, "square": .square][properties["stroke-linecap"]?.lowercased() ?? ""]
            ?? .butt
        output.lineJoin =
            ["round": CGLineJoin.round, "bevel": .bevel][properties["stroke-linejoin"]?.lowercased() ?? ""]
            ?? .miter
        output.miterLimit = max(1, svgNumber(properties["stroke-miterlimit"]) ?? output.miterLimit)
        output.visible =
            properties["display"]?.lowercased() != "none"
            && properties["visibility"]?.lowercased() != "hidden"
        return output
    }
}

private func paintColor(_ value: String?, currentColor: Color, fallback: Color? = nil) -> Color? {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty || value != nil
    else { return fallback }
    if raw.lowercased() == "none" { return nil }
    if raw.lowercased() == "currentcolor" { return currentColor }
    if raw.lowercased() == "inherit" { return fallback }
    return parseColor(raw) ?? fallback
}

private func svgOpacity(_ value: String?, default fallback: Float) -> Float {
    value.flatMap(normalizedComponent).map(Float.init) ?? fallback
}

func svgNumber(_ value: String?) -> Double? {
    guard let text = value, let value = SVGNumbers(text).values.first, value.isFinite else { return nil }
    return value
}

extension SIMD4 where Scalar == Float {
    fileprivate func with(alpha: Float) -> Color { Color(x, y, z, alpha) }
}

private struct Transform {
    let affine: CGAffineTransform
    init?(_ source: String?) {
        guard let source else { return nil }
        var remaining = source[...]
        var output = CGAffineTransform.identity
        while let open = remaining.firstIndex(of: "(") {
            let name = remaining[..<open].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let close = remaining[open...].firstIndex(of: ")") else { return nil }
            let values = SVGNumbers(String(remaining[remaining.index(after: open)..<close])).values
            let transform: CGAffineTransform
            switch name {
            case "translate" where (1...2).contains(values.count):
                transform = CGAffineTransform(translationX: values[0], y: values.count > 1 ? values[1] : 0)
            case "scale" where (1...2).contains(values.count):
                transform = CGAffineTransform(scaleX: values[0], y: values.count > 1 ? values[1] : values[0])
            case "rotate" where [1, 3].contains(values.count):
                let angle = values[0] * .pi / 180
                if values.count == 3 {
                    transform = CGAffineTransform(translationX: values[1], y: values[2])
                        .rotated(by: angle).translatedBy(x: -values[1], y: -values[2])
                } else {
                    transform = CGAffineTransform(rotationAngle: angle)
                }
            case "matrix" where values.count == 6:
                transform = CGAffineTransform(
                    a: values[0],
                    b: values[1],
                    c: values[2],
                    d: values[3],
                    tx: values[4],
                    ty: values[5]
                )
            default: return nil
            }
            // CSS Transforms §3, §7. Each function acts in the coordinate
            // system established by its predecessors, like nested SVG groups.
            output = transform.concatenating(output)
            remaining = remaining[remaining.index(after: close)...].drop(while: \.isWhitespace)
            if remaining.first == "," {
                remaining = remaining.dropFirst().drop(while: \.isWhitespace)
                guard !remaining.isEmpty else { return nil }
            }
        }
        guard remaining.allSatisfy(\.isWhitespace) else { return nil }
        affine = output
    }
}

private struct SVGNumbers {
    let values: [Double]
    init(_ text: String) {
        var scanner = Scanner(text)
        var output: [Double] = []
        while let value = scanner.number() { output.append(value) }
        values = scanner.invalid ? [] : output
    }
}

/// Parses SVG path data into a Core Graphics path.
///
/// This owns the shared syntax used by inline SVG and Canvas Path2D. A `nil`
/// result means no valid initial moveto was found. SVG error handling retains
/// the complete command prefix before an incomplete trailing command.
package func svgPathData(_ text: String) -> CGPath? {
    var scanner = Scanner(text)
    let path = CGMutablePath()
    var command: Character?
    var current = CGPoint.zero
    var start = CGPoint.zero
    var previousCubicControl: CGPoint?
    var previousQuadraticControl: CGPoint?
    func point(_ relative: Bool) -> CGPoint? {
        guard let x = scanner.number(), let y = scanner.number() else { return nil }
        return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
    }
    func validPrefix() -> CGPath? {
        path.isEmpty ? nil : path
    }
    while scanner.more() {
        if let letter = scanner.command() { command = letter }
        guard let activeCommand = command else { return validPrefix() }
        let relative = activeCommand.isLowercase
        guard activeCommand.lowercased() == "m" || !path.isEmpty else { return nil }
        let cubic = previousCubicControl
        let quadratic = previousQuadraticControl
        previousCubicControl = nil
        previousQuadraticControl = nil
        switch activeCommand.lowercased() {
        case "m":
            guard let next = point(relative) else { return validPrefix() }
            path.move(to: next)
            current = next
            start = next
            command = relative ? "l" : "L"
        case "l":
            guard let next = point(relative) else { return validPrefix() }
            path.addLine(to: next)
            current = next
        case "h":
            guard let x = scanner.number() else { return validPrefix() }
            current.x = relative ? current.x + x : x
            path.addLine(to: current)
        case "v":
            guard let y = scanner.number() else { return validPrefix() }
            current.y = relative ? current.y + y : y
            path.addLine(to: current)
        case "c":
            guard let a = point(relative), let b = point(relative), let next = point(relative) else {
                return validPrefix()
            }
            path.addCurve(to: next, control1: a, control2: b)
            current = next
            previousCubicControl = b
        case "s":
            guard let b = point(relative), let next = point(relative) else { return validPrefix() }
            let a =
                cubic.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) }
                ?? current
            path.addCurve(to: next, control1: a, control2: b)
            current = next
            previousCubicControl = b
        case "q":
            guard let control = point(relative), let next = point(relative) else { return validPrefix() }
            path.addQuadCurve(to: next, control: control)
            current = next
            previousQuadraticControl = control
        case "t":
            guard let next = point(relative) else { return validPrefix() }
            let control =
                quadratic.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) }
                ?? current
            path.addQuadCurve(to: next, control: control)
            current = next
            previousQuadraticControl = control
        case "a":
            guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                let large = scanner.flag(), let sweep = scanner.flag(), let next = point(relative)
            else { return validPrefix() }
            addArc(
                from: current,
                to: next,
                rx: rx,
                ry: ry,
                rotation: rotation,
                large: large,
                sweep: sweep,
                path: path
            )
            current = next
        case "z":
            path.closeSubpath()
            current = start
            command = nil
        default: return validPrefix()
        }
    }
    return path.isEmpty ? nil : path
}

/// Compact SVG number and command scanner. It accepts sign-separated numbers
/// and exponents without splitting a valid path token on its sign.
private struct Scanner {
    let characters: [Character]
    var index = 0
    var invalid = false
    init(_ source: String) { characters = Array(source) }
    mutating func more() -> Bool {
        skip()
        return index < characters.count
    }
    mutating func command() -> Character? {
        skip()
        guard index < characters.count, characters[index].isLetter else { return nil }
        defer { index += 1 }
        return characters[index]
    }
    mutating func flag() -> Bool? {
        skip()
        guard index < characters.count, characters[index] == "0" || characters[index] == "1" else {
            return nil
        }
        defer { index += 1 }
        return characters[index] == "1"
    }
    mutating func number() -> Double? {
        skip()
        guard index < characters.count else { return nil }
        let start = index
        if "+-".contains(characters[index]) { index += 1 }
        var digits = 0
        while index < characters.count, characters[index].isNumber {
            index += 1
            digits += 1
        }
        if index < characters.count, characters[index] == "." {
            index += 1
            while index < characters.count, characters[index].isNumber {
                index += 1
                digits += 1
            }
        }
        guard digits > 0 else {
            index = start
            return nil
        }
        if index < characters.count, characters[index] == "e" || characters[index] == "E" {
            let exponent = index
            index += 1
            if index < characters.count, "+-".contains(characters[index]) { index += 1 }
            let digitsStart = index
            while index < characters.count, characters[index].isNumber { index += 1 }
            if index == digitsStart { index = exponent }
        }
        guard let value = Double(String(characters[start..<index])), value.isFinite else {
            invalid = true
            return nil
        }
        return value
    }
    private mutating func skip() {
        while index < characters.count, characters[index].isWhitespace || characters[index] == "," {
            index += 1
        }
    }
}

private func addArc(
    from start: CGPoint,
    to end: CGPoint,
    rx rawX: Double,
    ry rawY: Double,
    rotation: Double,
    large: Bool,
    sweep: Bool,
    path: CGMutablePath
) {
    var rx = abs(rawX)
    var ry = abs(rawY)
    guard rx > 0, ry > 0, start != end, rotation.isFinite else {
        path.addLine(to: end)
        return
    }
    let phi = rotation.truncatingRemainder(dividingBy: 360) * .pi / 180
    let cosine = cos(phi)
    let sine = sin(phi)
    let dx = (start.x - end.x) / 2
    let dy = (start.y - end.y) / 2
    let x1 = cosine * dx + sine * dy
    let y1 = -sine * dx + cosine * dy
    let lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
    if lambda > 1 {
        let scale = sqrt(lambda)
        rx *= scale
        ry *= scale
    }
    let numerator = max(0, rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1)
    let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
    let sign: Double = large == sweep ? -1 : 1
    let factor = denominator == 0 ? 0 : sign * sqrt(numerator / denominator)
    let cx1 = factor * rx * y1 / ry
    let cy1 = -factor * ry * x1 / rx
    let center = CGPoint(
        x: cosine * cx1 - sine * cy1 + (start.x + end.x) / 2,
        y: sine * cx1 + cosine * cy1 + (start.y + end.y) / 2
    )
    let startAngle = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
    var delta = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - startAngle
    guard delta.isFinite else { return }
    if !sweep, delta > 0 { delta -= .pi * 2 }
    if sweep, delta < 0 { delta += .pi * 2 }
    let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
    for index in 0..<segments {
        let a0 = startAngle + delta * Double(index) / Double(segments)
        let a1 = startAngle + delta * Double(index + 1) / Double(segments)
        let alpha = 4.0 / 3.0 * tan((a1 - a0) / 4.0)
        func point(_ angle: Double) -> CGPoint {
            CGPoint(
                x: center.x + rx * cos(angle) * cosine - ry * sin(angle) * sine,
                y: center.y + rx * cos(angle) * sine + ry * sin(angle) * cosine
            )
        }
        let p0 = index == 0 ? start : point(a0)
        let p3 = index + 1 == segments ? end : point(a1)
        let c1 = CGPoint(
            x: p0.x + alpha * (-rx * sin(a0) * cosine - ry * cos(a0) * sine),
            y: p0.y + alpha * (-rx * sin(a0) * sine + ry * cos(a0) * cosine)
        )
        let c2 = CGPoint(
            x: p3.x - alpha * (-rx * sin(a1) * cosine - ry * cos(a1) * sine),
            y: p3.y - alpha * (-rx * sin(a1) * sine + ry * cos(a1) * cosine)
        )
        path.addCurve(to: p3, control1: c1, control2: c2)
    }
}
