import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Platform

/// Draws SVG fragments of a document and SVG images into bitmaps.
package enum SVGImage {
    /// A standalone image has no enclosing document styles or resource loader.
    package static func rasterizeStandalone(_ node: Node, size: CGSize) -> CGImage? {
        SVGFile(node).rasterize(size: size, scale: 1, stretches: false)
    }

    /// `resource` decodes the images that the file contains in `data:` URLs. A file can refer to
    /// nothing else outside itself.
    package static func standalone(
        _ node: Node,
        resource: (String) -> DecodedImage? = { _ in nil }
    ) -> DecodedImage? {
        let file = SVGFile(node, resource: resource)
        let natural = file.natural
        // Use the CSS default object size for a preview of large vectors.
        // Paint requests the actual backing dimensions after layout.
        let preview = natural.size.fittedImageSize(in: CGSize(width: 300, height: 150), fit: "scale-down")
        // An image without an area still loads.
        let visible = CGSize(width: max(1, preview.width), height: max(1, preview.height))
        guard let bitmap = file.rasterize(size: visible, scale: 1) else { return nil }
        var image = DecodedImage(bitmap: bitmap, naturalSize: natural.size)
        image.hasIntrinsicDimensions = natural.hasDimensions
        image.hasNaturalRatio = natural.ratio != nil
        var cached: (size: CGSize, scale: Double, bitmap: CGImage)?
        image.rasterize = { size, scale in
            if let cached, cached.size == size, cached.scale == scale { return cached.bitmap }
            let bitmap = file.rasterize(size: size, scale: scale)
            cached = bitmap.map { (size, scale, $0) }
            return bitmap
        }
        return image
    }

    /// Without a `viewBox` the contents are scaled from `contentSize`, or not at all. An image
    /// element then stretches them, as it does with a bitmap.
    static func rasterize(
        _ node: Node,
        size: CGSize,
        scale: Double = 1,
        currentColor: Color,
        sheet: StyleSheet,
        rootStyle: ComputedStyle? = nil,
        contentSize: CGSize? = nil,
        stretches: Bool = false,
        fonts: FontBook = FontBook(fonts: [:]),
        animationTime: Double = 0,
        image: @escaping (String) -> DecodedImage? = { _ in nil }
    ) -> CGImage? {
        var style = rootStyle ?? sheet.style(for: node)
        let lengths = CSSLength(fontSize: 16, viewport: size)
        style["font-size"] = "\(lengths.resolve(style["font-size"] ?? "", basis: 16) ?? 16)px"
        let fragment = SVGBounds(
            node,
            style: style,
            size: size,
            contentSize: contentSize ?? size,
            sheet: sheet,
            fonts: fonts,
            viewport: size,
            image: image
        )
        return SVGRenderer.rasterize(
            fragment,
            scale: scale,
            currentColor: currentColor,
            contentSize: contentSize,
            stretches: stretches,
            // The enclosing layout box already composites its computed opacity.
            appliesRootOpacity: rootStyle == nil,
            animationTime: animationTime
        )?.bitmap
    }

    static func transform(of node: Node) -> CGAffineTransform {
        node["transform"].flatMap(SVGTransformFunction.parse).map(SVGTransformFunction.combined) ?? .identity
    }

    /// The equivalent path of a basic shape or path element, given its geometry in user units.
    static func path(for node: Node, number: (String, SVGAxis) -> Double?) -> CGPath? {
        /// SVG 2 §10.2. An automatic radius uses the other axis. Negative radii are automatic.
        func radii() -> (Double, Double) {
            let rx = number("rx", .horizontal).flatMap { $0 < 0 ? nil : $0 }
            let ry = number("ry", .vertical).flatMap { $0 < 0 ? nil : $0 }
            return (rx ?? ry ?? 0, ry ?? rx ?? 0)
        }
        switch node.tag {
        case "path": return node["d"].flatMap(svgPathData)
        case "rect":
            let x = number("x", .horizontal) ?? 0
            let y = number("y", .vertical) ?? 0
            let width = number("width", .horizontal) ?? 0
            let height = number("height", .vertical) ?? 0
            guard width >= 0, height >= 0 else { return nil }
            var (rx, ry) = radii()
            rx = min(rx, width / 2)
            ry = min(ry, height / 2)
            return rx > 0 && ry > 0
                ? CGPath(
                    roundedRect: CGRect(x: x, y: y, width: width, height: height),
                    cornerWidth: rx,
                    cornerHeight: ry,
                    transform: nil
                )
                : CGPath(rect: CGRect(x: x, y: y, width: width, height: height), transform: nil)
        case "circle":
            let radius = number("r", .other) ?? 0
            guard radius >= 0 else { return nil }
            return CGPath(
                ellipseIn: CGRect(
                    x: (number("cx", .horizontal) ?? 0) - radius,
                    y: (number("cy", .vertical) ?? 0) - radius,
                    width: radius * 2,
                    height: radius * 2
                ),
                transform: nil
            )
        case "ellipse":
            let (rx, ry) = radii()
            return CGPath(
                ellipseIn: CGRect(
                    x: (number("cx", .horizontal) ?? 0) - rx,
                    y: (number("cy", .vertical) ?? 0) - ry,
                    width: rx * 2,
                    height: ry * 2
                ),
                transform: nil
            )
        case "line":
            let path = CGMutablePath()
            path.move(to: CGPoint(x: number("x1", .horizontal) ?? 0, y: number("y1", .vertical) ?? 0))
            path.addLine(to: CGPoint(x: number("x2", .horizontal) ?? 0, y: number("y2", .vertical) ?? 0))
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

    /// SVG 2 §8.2. Maps user units of the viewBox to the coordinates of its viewport.
    static func viewportTransform(
        _ viewBox: SVGViewBox,
        to viewport: CGSize,
        preserveAspectRatio: String?
    ) -> CGAffineTransform {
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
        return CGAffineTransform(
            translationX: offsetX - viewBox.x * scaleX,
            y: offsetY - viewBox.y * scaleY
        ).scaledBy(x: scaleX, y: scaleY)
    }
}

struct SVGViewBox {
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

    var size: CGSize { CGSize(width: width, height: height) }

    /// SVG 2 §8.6. A width or height of zero disables the rendering of the element. A negative
    /// one makes the attribute invalid, which has no effect.
    static func disablesRendering(_ text: String?) -> Bool {
        guard let text else { return false }
        let values = SVGNumbers(text).values
        return values.count == 4 && min(values[2], values[3]) == 0
    }
}

/// An SVG document used as an image. Its own style sheets apply.
private final class SVGFile {
    let natural: SVGNaturalSize
    private let node: Node
    private let sheet: StyleSheet
    private var images: [String: DecodedImage] = [:]
    private let fonts = FontBook(fonts: [:])

    init(_ node: Node, resource: (String) -> DecodedImage? = { _ in nil }) {
        self.node = node
        natural = SVGNaturalSize(node, lengths: CSSLength(fontSize: 16, viewport: .zero))
        var css = ""
        for element in node.descendants where element.namespace == .svg {
            if element.tag == "style", ["", "text/css"].contains(element["type"]?.lowercased() ?? "") {
                css += element.children.map(\.data).joined() + "\n"
            } else if let source = element.svgImageSource, source.prefix(5).lowercased() == "data:",
                images[source] == nil
            {
                images[source] = resource(source)
            }
        }
        sheet = StyleSheet(css, viewportWidth: natural.size.width)
    }

    func rasterize(size: CGSize, scale: Double, stretches: Bool = true) -> CGImage? {
        SVGImage.rasterize(
            node,
            size: size,
            scale: scale,
            currentColor: Color(0, 0, 0, 1),
            sheet: sheet,
            contentSize: CGSize(
                width: natural.width ?? size.width,
                height: natural.height ?? size.height
            ),
            stretches: stretches,
            fonts: fonts,
            image: { [images] in images[$0] }
        )
    }
}

/// SVG 2 §8.5. One function of a `transform` attribute.
package struct SVGTransformFunction: Equatable, Sendable {
    package enum Kind: String, Sendable {
        case matrix, translate, scale, rotate, skewX, skewY
    }

    package let kind: Kind
    package let values: [Double]

    package init?(_ kind: Kind, _ values: [Double]) {
        let counts: ClosedRange<Int> =
            switch kind {
            case .matrix: 6...6
            case .translate, .scale: 1...2
            case .rotate: 1...3
            case .skewX, .skewY: 1...1
            }
        guard counts.contains(values.count), kind != .rotate || values.count != 2 else { return nil }
        self.kind = kind
        self.values = values
    }

    package init(_ affine: CGAffineTransform) {
        kind = .matrix
        values = [affine.a, affine.b, affine.c, affine.d, affine.tx, affine.ty]
    }

    package var affine: CGAffineTransform {
        switch kind {
        case .matrix:
            return CGAffineTransform(
                a: values[0],
                b: values[1],
                c: values[2],
                d: values[3],
                tx: values[4],
                ty: values[5]
            )
        case .translate:
            return CGAffineTransform(translationX: values[0], y: values.count > 1 ? values[1] : 0)
        case .scale:
            return CGAffineTransform(scaleX: values[0], y: values.count > 1 ? values[1] : values[0])
        case .rotate:
            let angle = values[0] * .pi / 180
            guard values.count == 3 else { return CGAffineTransform(rotationAngle: angle) }
            return CGAffineTransform(translationX: values[1], y: values[2])
                .rotated(by: angle).translatedBy(x: -values[1], y: -values[2])
        case .skewX:
            return CGAffineTransform(a: 1, b: 0, c: tan(values[0] * .pi / 180), d: 1, tx: 0, ty: 0)
        case .skewY:
            return CGAffineTransform(a: 1, b: tan(values[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
        }
    }

    /// CSS Transforms §3, §7. Each function acts in the coordinate
    /// system established by its predecessors, like nested SVG groups.
    package static func combined(_ functions: [Self]) -> CGAffineTransform {
        functions.reduce(.identity) { $1.affine.concatenating($0) }
    }

    private static let kinds = Dictionary(
        uniqueKeysWithValues: [Kind.matrix, .translate, .scale, .rotate, .skewX, .skewY].map {
            ($0.rawValue.lowercased(), $0)
        }
    )

    /// Returns nil when any part of the list is invalid, which discards the whole attribute.
    package static func parse(_ source: String) -> [Self]? {
        var remaining = source[...]
        var output: [Self] = []
        while let open = remaining.firstIndex(of: "(") {
            let name = remaining[..<open].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let close = remaining[open...].firstIndex(of: ")"), let kind = kinds[name],
                let function = Self(
                    kind,
                    SVGNumbers(String(remaining[remaining.index(after: open)..<close])).values
                )
            else { return nil }
            output.append(function)
            remaining = remaining[remaining.index(after: close)...].drop(while: \.isWhitespace)
            if remaining.first == "," {
                remaining = remaining.dropFirst().drop(while: \.isWhitespace)
                guard !remaining.isEmpty else { return nil }
            }
        }
        return remaining.allSatisfy(\.isWhitespace) ? output : nil
    }
}

/// A number and the unit after it, such as `12.5` and `px`. A plain number has an empty unit.
package func svgDimension(_ text: String) -> (number: Double, unit: String)? {
    var scanner = Scanner(text.trimmingCharacters(in: .whitespacesAndNewlines))
    guard scanner.characters.first != ",", let number = scanner.number() else { return nil }
    let unit = String(scanner.characters[scanner.index...])
    guard unit == "%" || unit.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else {
        return nil
    }
    return (number, unit.lowercased())
}

/// The numbers of a list, or none when any part of it is invalid.
package func svgNumbers(_ text: String) -> [Double] { SVGNumbers(text).values }

struct SVGNumbers {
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
            addSVGArc(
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

func addSVGArc(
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
