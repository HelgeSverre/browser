import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// Parses an SVG `<filter>` element into a resolved `SVGFilterGraph` containing
/// the core Filter Effects 1 primitives and each primitive's resolved
/// `color-interpolation-filters` working space.
func svgFilterGraph(
    from element: Node,
    viewport: CGSize,
    lengths: CSSLength,
    currentColor: Color,
    styleOf: ((Node) -> ComputedStyle?)? = nil,
    resolveReference: ((String) -> Node?)? = nil
) -> SVGFilterGraph? {
    guard element.tag.lowercased() == "filter" else { return nil }

    // Filter Effects 1 / SVG 1.1 §15.3: follow `href` / `xlink:href` template chain
    // safely (stopping on cycles, missing targets, or non-`<filter>` elements).
    var templates: [Node] = [element]
    while let current = templates.last,
        let rawRef = filterHref(of: current)
    {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { break }
        let target: Node?
        if let resolveReference {
            target = resolveReference(trimmed)
        } else {
            target = svgFragmentElement(trimmed, tag: "filter", from: current)
        }
        guard let next = target, next.tag.lowercased() == "filter",
            !templates.contains(where: { $0 === next })
        else { break }
        templates.append(next)
    }

    func inheritedAttribute(_ name: String) -> String? {
        for template in templates {
            if let value = svgAttribute(template, name) { return value }
        }
        return nil
    }

    let filterUnits = SVGFilterUnitsKeyword(
        raw: inheritedAttribute("filterUnits"),
        default: .objectBoundingBox
    )
    .units
    let primitiveUnits = SVGFilterUnitsKeyword(
        raw: inheritedAttribute("primitiveUnits"),
        default: .userSpaceOnUse
    ).units

    let regionLengths = SVGLengthContext(
        viewport: filterUnits == .objectBoundingBox ? CGSize(width: 1, height: 1) : viewport,
        lengths: lengths
    )
    let rx = resolveFilterCoord(
        inheritedAttribute("x"),
        default: "-10%",
        axis: .horizontal,
        units: filterUnits,
        context: regionLengths
    )
    let ry = resolveFilterCoord(
        inheritedAttribute("y"),
        default: "-10%",
        axis: .vertical,
        units: filterUnits,
        context: regionLengths
    )
    let rw = resolveFilterCoord(
        inheritedAttribute("width"),
        default: "120%",
        axis: .horizontal,
        units: filterUnits,
        context: regionLengths
    )
    let rh = resolveFilterCoord(
        inheritedAttribute("height"),
        default: "120%",
        axis: .vertical,
        units: filterUnits,
        context: regionLengths
    )
    let region = CGRect(x: rx, y: ry, width: rw, height: rh)

    let primitiveLengths = SVGLengthContext(
        viewport: primitiveUnits == .objectBoundingBox ? CGSize(width: 1, height: 1) : viewport,
        lengths: lengths
    )

    // Filter primitive children come from the first `<filter>` in the template chain that defines any.
    let primitiveOwner =
        templates.first { template in
            template.children.contains { $0.isElement && SVGFilterPrimitiveTag(raw: $0.tag) != nil }
        } ?? element

    var steps: [SVGFilterGraph.Step] = []
    for child in primitiveOwner.children where child.isElement {
        guard let primitiveTag = SVGFilterPrimitiveTag(raw: child.tag) else { continue }
        let childStyle = styleOf?(child)
        let colorSpace = resolveColorSpace(for: child, style: childStyle)
        func append(_ primitive: SVGFilterGraph.Primitive) {
            steps.append(.init(primitive, colorSpace: colorSpace))
        }
        let subregion = parseSubregion(
            child,
            primitiveUnits: primitiveUnits,
            context: primitiveLengths
        )
        let result = svgAttribute(child, "result").flatMap { $0.isEmpty ? nil : $0 }

        switch primitiveTag {
        case .feGaussianBlur:
            let (sx, sy) = parseStdDeviation(svgAttribute(child, "stdDeviation"), default: 0)
            let edgeMode = SVGFilterEdgeModeKeyword(raw: svgAttribute(child, "edgeMode"), default: .none)
                .edgeMode
            append(
                .gaussianBlur(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    stdDeviationX: sx,
                    stdDeviationY: sy,
                    edgeMode: edgeMode,
                    subregion: subregion,
                    result: result
                )
            )

        case .feColorMatrix:
            let matrix = parseColorMatrix(
                type: svgAttribute(child, "type"),
                values: svgAttribute(child, "values")
            )
            append(
                .colorMatrix(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    matrix: matrix,
                    subregion: subregion,
                    result: result
                )
            )

        case .feOffset:
            let dx = parseSVGNumber(svgAttribute(child, "dx")) ?? 0
            let dy = parseSVGNumber(svgAttribute(child, "dy")) ?? 0
            append(
                .offset(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    dx: dx,
                    dy: dy,
                    subregion: subregion,
                    result: result
                )
            )

        case .feDropShadow:
            let dx = parseSVGNumber(svgAttribute(child, "dx")) ?? 2
            let dy = parseSVGNumber(svgAttribute(child, "dy")) ?? 2
            let (sx, sy) = parseStdDeviation(svgAttribute(child, "stdDeviation"), default: 2)
            let floodColor = resolveFloodColor(child, style: childStyle, currentColor: currentColor)
            append(
                .dropShadow(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    dx: dx,
                    dy: dy,
                    stdDeviationX: sx,
                    stdDeviationY: sy,
                    floodColor: floodColor,
                    subregion: subregion,
                    result: result
                )
            )

        case .feFlood:
            let floodColor = resolveFloodColor(child, style: childStyle, currentColor: currentColor)
            append(
                .flood(color: floodColor, subregion: subregion, result: result)
            )

        case .feBlend:
            let modeName = (svgAttribute(child, "mode") ?? "normal")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let mode = BlendMode(name: modeName) ?? .normal
            append(
                .blend(
                    input1: parseFilterInput(svgAttribute(child, "in")),
                    input2: parseFilterInput(svgAttribute(child, "in2")),
                    mode: mode,
                    subregion: subregion,
                    result: result
                )
            )

        case .feComposite:
            let opName = (svgAttribute(child, "operator") ?? "over")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let op: SVGFilterGraph.CompositeOperator
            switch opName {
            case "in": op = .in
            case "out": op = .out
            case "atop": op = .atop
            case "xor": op = .xor
            case "lighter": op = .lighter
            case "arithmetic":
                op = .arithmetic(
                    k1: Float(parseSVGNumber(svgAttribute(child, "k1")) ?? 0),
                    k2: Float(parseSVGNumber(svgAttribute(child, "k2")) ?? 0),
                    k3: Float(parseSVGNumber(svgAttribute(child, "k3")) ?? 0),
                    k4: Float(parseSVGNumber(svgAttribute(child, "k4")) ?? 0)
                )
            default:
                op = .over
            }
            append(
                .composite(
                    input1: parseFilterInput(svgAttribute(child, "in")),
                    input2: parseFilterInput(svgAttribute(child, "in2")),
                    op: op,
                    subregion: subregion,
                    result: result
                )
            )

        case .feMerge:
            let inputs = child.children
                .filter { $0.isElement && $0.tag.lowercased() == "femergenode" }
                .map { parseFilterInput(svgAttribute($0, "in")) }
            append(
                .merge(inputs: inputs, subregion: subregion, result: result)
            )

        case .feMorphology:
            let opName = (svgAttribute(child, "operator") ?? "erode")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let op: SVGFilterGraph.MorphologyOperator = opName == "dilate" ? .dilate : .erode
            let radii = parseSVGNumberList(svgAttribute(child, "radius"))
            let rx: Double
            let ry: Double
            if let first = radii.first {
                let second = radii.count > 1 ? radii[1] : first
                if first < 0 || second < 0 {
                    rx = 0
                    ry = 0
                } else {
                    rx = first
                    ry = second
                }
            } else {
                rx = 0
                ry = 0
            }
            append(
                .morphology(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    op: op,
                    radiusX: rx,
                    radiusY: ry,
                    subregion: subregion,
                    result: result
                )
            )

        case .feTile:
            append(
                .tile(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    subregion: subregion,
                    result: result
                )
            )

        case .feImage:
            // An absent or unusable reference leaves the output transparent (Filter Effects 1 §9.16).
            append(
                .image(
                    source: child.svgReference?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                    preserveAspectRatio: svgAttribute(child, "preserveAspectRatio"),
                    subregion: subregion,
                    result: result
                )
            )

        case .feConvolveMatrix:
            let orderNums = parseSVGNumberList(svgAttribute(child, "order"))
            let orderX: Int
            let orderY: Int
            if let first = orderNums.first {
                let second = orderNums.count > 1 ? orderNums[1] : first
                if first >= 1, second >= 1, first == first.rounded(), second == second.rounded(),
                    first <= 256, second <= 256
                {
                    orderX = Int(first)
                    orderY = Int(second)
                } else {
                    orderX = 0
                    orderY = 0
                }
            } else {
                orderX = 3
                orderY = 3
            }
            let kernel = parseSVGNumberList(svgAttribute(child, "kernelMatrix")).map(Float.init)
            let divisor = parseSVGNumber(svgAttribute(child, "divisor")).map(Float.init)
            let bias = Float(parseSVGNumber(svgAttribute(child, "bias")) ?? 0)
            func parseOptionalInt(_ name: String) -> Int? {
                guard let value = parseSVGNumber(svgAttribute(child, name)),
                    value == value.rounded(), value >= Double(Int.min / 2), value <= Double(Int.max / 2)
                else { return nil }
                return Int(value)
            }
            let targetX = parseOptionalInt("targetX")
            let targetY = parseOptionalInt("targetY")
            let edgeMode = SVGFilterEdgeModeKeyword(
                raw: svgAttribute(child, "edgeMode"),
                default: .duplicate
            ).edgeMode
            let kernelUnitLength = parseKernelUnitLength(svgAttribute(child, "kernelUnitLength"))
            let preserveAlpha =
                svgAttribute(child, "preserveAlpha")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() == "true"
            append(
                .convolveMatrix(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    orderX: orderX,
                    orderY: orderY,
                    kernel: kernel,
                    divisor: divisor,
                    bias: bias,
                    targetX: targetX,
                    targetY: targetY,
                    edgeMode: edgeMode,
                    kernelUnitLengthX: kernelUnitLength?.x,
                    kernelUnitLengthY: kernelUnitLength?.y,
                    preserveAlpha: preserveAlpha,
                    subregion: subregion,
                    result: result
                )
            )

        case .feComponentTransfer:
            var red: SVGFilterGraph.TransferFunction = .identity
            var green: SVGFilterGraph.TransferFunction = .identity
            var blue: SVGFilterGraph.TransferFunction = .identity
            var alpha: SVGFilterGraph.TransferFunction = .identity
            for funcNode in child.children where funcNode.isElement {
                switch funcNode.tag.lowercased() {
                case "fefuncr":
                    red = parseTransferFunction(funcNode)
                case "fefuncg":
                    green = parseTransferFunction(funcNode)
                case "fefuncb":
                    blue = parseTransferFunction(funcNode)
                case "fefunca":
                    alpha = parseTransferFunction(funcNode)
                default:
                    continue
                }
            }
            append(
                .componentTransfer(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    red: red,
                    green: green,
                    blue: blue,
                    alpha: alpha,
                    subregion: subregion,
                    result: result
                )
            )

        case .feTurbulence:
            let typeName = (svgAttribute(child, "type") ?? "turbulence")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let turbType: SVGFilterGraph.TurbulenceType =
                typeName == "fractalnoise" ? .fractalNoise : .turbulence
            let freqs = parseSVGNumberList(svgAttribute(child, "baseFrequency"))
            let fx: Double
            let fy: Double
            if let first = freqs.first {
                let second = freqs.count > 1 ? freqs[1] : first
                fx = first
                fy = second
            } else {
                fx = 0
                fy = 0
            }
            let numOctaves: Int
            if let rawOctaves = parseSVGNumber(svgAttribute(child, "numOctaves")), rawOctaves.isFinite {
                // Clamp in Double before Int conversion to avoid trapping on huge values; amplitudes decay by 2^-n.
                numOctaves = Int(max(0, min(32, rawOctaves.rounded(.towardZero))))
            } else {
                numOctaves = 1
            }
            let rawSeed = parseSVGNumber(svgAttribute(child, "seed")) ?? 0
            let seed = Float(rawSeed)
            let stitchName = (svgAttribute(child, "stitchTiles") ?? "nostitch")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let stitchTiles = stitchName == "stitch"
            append(
                .turbulence(
                    type: turbType,
                    baseFrequencyX: fx,
                    baseFrequencyY: fy,
                    numOctaves: numOctaves,
                    seed: seed.isFinite ? seed : 0,
                    stitchTiles: stitchTiles,
                    subregion: subregion,
                    result: result
                )
            )

        case .feDisplacementMap:
            let scale = parseSVGNumber(svgAttribute(child, "scale")) ?? 0
            append(
                .displacementMap(
                    input1: parseFilterInput(svgAttribute(child, "in")),
                    input2: parseFilterInput(svgAttribute(child, "in2")),
                    scale: scale,
                    xChannelSelector: parseColorChannel(svgAttribute(child, "xChannelSelector")),
                    yChannelSelector: parseColorChannel(svgAttribute(child, "yChannelSelector")),
                    subregion: subregion,
                    result: result
                )
            )

        case .feDiffuseLighting:
            let surfaceScale = parseSVGNumber(svgAttribute(child, "surfaceScale")) ?? 1
            let diffuseConstant = max(0, parseSVGNumber(svgAttribute(child, "diffuseConstant")) ?? 1)
            let lightingColor = resolveFilterColor(
                child,
                property: "lighting-color",
                fallback: Color(1, 1, 1, 1),
                style: childStyle,
                currentColor: currentColor
            )
            let kernelUnitLength = parseKernelUnitLength(svgAttribute(child, "kernelUnitLength"))
            append(
                .diffuseLighting(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    surfaceScale: surfaceScale,
                    diffuseConstant: diffuseConstant,
                    lightingColor: lightingColor,
                    light: parseLightSource(child),
                    kernelUnitLengthX: kernelUnitLength?.x,
                    kernelUnitLengthY: kernelUnitLength?.y,
                    subregion: subregion,
                    result: result
                )
            )

        case .feSpecularLighting:
            let surfaceScale = parseSVGNumber(svgAttribute(child, "surfaceScale")) ?? 1
            let specularConstant = max(0, parseSVGNumber(svgAttribute(child, "specularConstant")) ?? 1)
            let specularExponent = max(0, parseSVGNumber(svgAttribute(child, "specularExponent")) ?? 1)
            let lightingColor = resolveFilterColor(
                child,
                property: "lighting-color",
                fallback: Color(1, 1, 1, 1),
                style: childStyle,
                currentColor: currentColor
            )
            let kernelUnitLength = parseKernelUnitLength(svgAttribute(child, "kernelUnitLength"))
            append(
                .specularLighting(
                    input: parseFilterInput(svgAttribute(child, "in")),
                    surfaceScale: surfaceScale,
                    specularConstant: specularConstant,
                    specularExponent: specularExponent,
                    lightingColor: lightingColor,
                    light: parseLightSource(child),
                    kernelUnitLengthX: kernelUnitLength?.x,
                    kernelUnitLengthY: kernelUnitLength?.y,
                    subregion: subregion,
                    result: result
                )
            )
        }
    }

    return SVGFilterGraph(
        regionUnits: filterUnits,
        primitiveUnits: primitiveUnits,
        region: region,
        steps: steps
    )
}

/// Filter Effects 1 filter primitive element tags.
private enum SVGFilterPrimitiveTag: String, CaseIterable {
    case feBlend
    case feColorMatrix
    case feComponentTransfer
    case feComposite
    case feConvolveMatrix
    case feDiffuseLighting
    case feDisplacementMap
    case feDropShadow
    case feFlood
    case feGaussianBlur
    case feImage
    case feMerge
    case feMorphology
    case feOffset
    case feSpecularLighting
    case feTile
    case feTurbulence

    init?(raw: String) {
        guard
            let match = Self.allCases.first(where: { raw.caseInsensitiveCompare($0.rawValue) == .orderedSame }
            )
        else { return nil }
        self = match
    }
}

/// Filter Effects 1 `filterUnits` / `primitiveUnits` keywords.
private enum SVGFilterUnitsKeyword: String, CaseIterable {
    case userSpaceOnUse
    case objectBoundingBox

    init(raw: String?, default fallback: Self) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !keyword.isEmpty,
            let match = Self.allCases.first(where: {
                keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else {
            self = fallback
            return
        }
        self = match
    }

    var units: SVGFilterGraph.Units {
        self == .userSpaceOnUse ? .userSpaceOnUse : .objectBoundingBox
    }
}

/// Filter Effects 1 `edgeMode` keywords for `<feGaussianBlur>` and `<feConvolveMatrix>`.
private enum SVGFilterEdgeModeKeyword: String, CaseIterable {
    case duplicate
    case wrap
    case none

    init(raw: String?, default fallback: Self) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !keyword.isEmpty,
            let match = Self.allCases.first(where: {
                keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else {
            self = fallback
            return
        }
        self = match
    }

    var edgeMode: SVGFilterGraph.EdgeMode {
        switch self {
        case .duplicate: .duplicate
        case .wrap: .wrap
        case .none: .none
        }
    }
}

private func filterHref(of element: Node) -> String? {
    if let href = element["href"] { return href }
    return element.svgReference ?? element["xlink:href"]
}

/// Filter Effects 1 `<number-optional-number>` for `kernelUnitLength`.
/// Non-positive or non-finite values are invalid and fall back to `nil` (default 1 device pixel).
private func parseKernelUnitLength(_ raw: String?) -> (x: Double, y: Double)? {
    let numbers = parseSVGNumberList(raw)
    guard let first = numbers.first, first.isFinite, first > 0 else { return nil }
    let second = numbers.count > 1 ? numbers[1] : first
    guard second.isFinite, second > 0 else { return nil }
    return (first, second)
}

/// Filter Effects 1 §12. The values of `color-interpolation-filters`, matched case-insensitively.
private enum ColorInterpolationFilters: String, CaseIterable {
    case auto
    case sRGB
    case linearRGB

    init?(raw: String?) {
        guard let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !keyword.isEmpty else {
            return nil
        }
        guard
            let match = Self.allCases.first(where: {
                keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }

    var colorSpace: SVGFilterGraph.ColorSpace {
        self == .sRGB ? .sRGB : .linearRGB
    }
}

private func resolveColorSpace(
    for element: Node,
    style: ComputedStyle?
) -> SVGFilterGraph.ColorSpace {
    if let style {
        if let value = ColorInterpolationFilters(raw: style["color-interpolation-filters"]) {
            return value.colorSpace
        }
        return .linearRGB
    }
    for ancestor in element.elementAncestors {
        if let inline = inlineStyleValue(ancestor, property: "color-interpolation-filters") {
            let trimmed = inline.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.caseInsensitiveCompare("initial") == .orderedSame {
                return .linearRGB
            }
            if let value = ColorInterpolationFilters(raw: trimmed) {
                return value.colorSpace
            }
        }
        if let value = ColorInterpolationFilters(raw: svgAttribute(ancestor, "color-interpolation-filters")) {
            return value.colorSpace
        }
    }
    return .linearRGB
}

private func resolveFilterCoord(
    _ raw: String?,
    default fallback: String,
    axis: SVGAxis,
    units: SVGFilterGraph.Units,
    context: SVGLengthContext
) -> Double {
    let text = (raw ?? fallback).trimmingCharacters(in: .whitespacesAndNewlines)
    if units == .objectBoundingBox {
        if text.hasSuffix("%"), let number = parseSVGNumber(String(text.dropLast())) {
            return number / 100
        }
        if let number = parseSVGNumber(text) {
            return number
        }
    }
    return context.value(text, axis) ?? context.value(fallback, axis) ?? 0
}

private func parseSubregion(
    _ element: Node,
    primitiveUnits: SVGFilterGraph.Units,
    context: SVGLengthContext
) -> SVGFilterGraph.Subregion? {
    let rawX = svgAttribute(element, "x")
    let rawY = svgAttribute(element, "y")
    let rawW = svgAttribute(element, "width")
    let rawH = svgAttribute(element, "height")
    guard rawX != nil || rawY != nil || rawW != nil || rawH != nil else { return nil }
    func coord(_ raw: String?, axis: SVGAxis) -> Double? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if primitiveUnits == .objectBoundingBox {
            if text.hasSuffix("%"), let number = parseSVGNumber(String(text.dropLast())) {
                return number / 100
            }
            if let number = parseSVGNumber(text) {
                return number
            }
        }
        return context.value(text, axis)
    }
    let x = coord(rawX, axis: .horizontal)
    let y = coord(rawY, axis: .vertical)
    let w = coord(rawW, axis: .horizontal)
    let h = coord(rawH, axis: .vertical)
    guard x != nil || y != nil || w != nil || h != nil else { return nil }
    return SVGFilterGraph.Subregion(x: x, y: y, width: w, height: h)
}

private func parseFilterInput(_ raw: String?) -> SVGFilterGraph.Input {
    guard let raw else { return .previous }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .previous }
    switch trimmed {
    case "SourceGraphic": return .sourceGraphic
    case "SourceAlpha": return .sourceAlpha
    case "FillPaint": return .fillPaint
    case "StrokePaint": return .strokePaint
    default: return .named(trimmed)
    }
}

private func parseSVGNumber(_ raw: String?) -> Double? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = cssNumber(trimmed), value.isFinite else { return nil }
    return value
}

private func parseSVGNumberList(_ raw: String?) -> [Double] {
    guard let raw else { return [] }
    return splitTopLevel(raw, separator: ",")
        .flatMap { splitWhitespace($0) }
        .compactMap { parseSVGNumber($0) }
}

private func parseStdDeviation(_ raw: String?, default fallback: Double) -> (Double, Double) {
    let numbers = parseSVGNumberList(raw)
    guard let first = numbers.first else { return (fallback, fallback) }
    let x = max(0, first)
    let y = numbers.count > 1 ? max(0, numbers[1]) : x
    return (x, y)
}

private let identityColorMatrix: [Float] = [
    1, 0, 0, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0,
]

private func parseColorMatrix(type rawType: String?, values rawValues: String?) -> [Float] {
    let type = (rawType ?? "matrix").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let numbers = parseSVGNumberList(rawValues)
    switch type {
    case "saturate":
        let s = Float(numbers.first ?? 1)
        return [
            0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0, 0,
            0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0, 0,
            0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0, 0,
            0, 0, 0, 1, 0,
        ]
    case "huerotate":
        let degrees = (numbers.first ?? 0).truncatingRemainder(dividingBy: 360)
        let radians = Float(degrees * .pi / 180)
        let c = cos(radians)
        let s = sin(radians)
        return [
            0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928, 0, 0,
            0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283, 0, 0,
            0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072, 0, 0,
            0, 0, 0, 1, 0,
        ]
    case "luminancetoalpha":
        return [
            0, 0, 0, 0, 0,
            0, 0, 0, 0, 0,
            0, 0, 0, 0, 0,
            0.2126, 0.7152, 0.0722, 0, 0,
        ]
    default:
        guard numbers.count == 20 else { return identityColorMatrix }
        return numbers.map(Float.init)
    }
}

private func inlineStyleValue(_ element: Node, property: String) -> String? {
    guard let styleAttr = element["style"] else { return nil }
    var matched: String?
    for part in splitTopLevel(styleAttr, separator: ";") {
        guard let colon = part.firstIndex(of: ":") else { continue }
        let name = part[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name == property {
            matched = part[part.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    return matched
}

private func resolveFilterColor(
    _ element: Node,
    property: String,
    fallback: Color,
    style: ComputedStyle?,
    currentColor: Color
) -> Color {
    let rawColor =
        style?[property]
        ?? inlineStyleValue(element, property: property)
        ?? svgAttribute(element, property)
    return rawColor.flatMap { parseColor($0, currentColor: currentColor) } ?? fallback
}

private func resolveFloodColor(_ element: Node, style: ComputedStyle?, currentColor: Color) -> Color {
    let rawOpacity =
        style?["flood-opacity"]
        ?? inlineStyleValue(element, property: "flood-opacity")
        ?? svgAttribute(element, "flood-opacity")
    var color = resolveFilterColor(
        element,
        property: "flood-color",
        fallback: Color(0, 0, 0, 1),
        style: style,
        currentColor: currentColor
    )
    if let rawOpacity {
        let trimmed = rawOpacity.trimmingCharacters(in: .whitespacesAndNewlines)
        let alpha: Double?
        if trimmed.hasSuffix("%"), let pct = parseSVGNumber(String(trimmed.dropLast())) {
            alpha = pct / 100
        } else {
            alpha = parseSVGNumber(trimmed)
        }
        if let alpha {
            color.w *= Float(min(1, max(0, alpha)))
        }
    }
    return color
}

private func parseLightSource(_ element: Node) -> SVGFilterGraph.LightSource? {
    for child in element.children where child.isElement {
        switch child.tag.lowercased() {
        case "fedistantlight":
            return .distant(
                azimuth: parseSVGNumber(svgAttribute(child, "azimuth")) ?? 0,
                elevation: parseSVGNumber(svgAttribute(child, "elevation")) ?? 0
            )
        case "fepointlight":
            return .point(
                x: parseSVGNumber(svgAttribute(child, "x")) ?? 0,
                y: parseSVGNumber(svgAttribute(child, "y")) ?? 0,
                z: parseSVGNumber(svgAttribute(child, "z")) ?? 0
            )
        case "fespotlight":
            return .spot(
                x: parseSVGNumber(svgAttribute(child, "x")) ?? 0,
                y: parseSVGNumber(svgAttribute(child, "y")) ?? 0,
                z: parseSVGNumber(svgAttribute(child, "z")) ?? 0,
                pointsAtX: parseSVGNumber(svgAttribute(child, "pointsAtX")) ?? 0,
                pointsAtY: parseSVGNumber(svgAttribute(child, "pointsAtY")) ?? 0,
                pointsAtZ: parseSVGNumber(svgAttribute(child, "pointsAtZ")) ?? 0,
                specularExponent: max(0, parseSVGNumber(svgAttribute(child, "specularExponent")) ?? 1),
                limitingConeAngle: parseSVGNumber(svgAttribute(child, "limitingConeAngle"))
            )
        default:
            continue
        }
    }
    return nil
}

private func parseTransferFunction(_ element: Node) -> SVGFilterGraph.TransferFunction {
    let type = (svgAttribute(element, "type") ?? "identity")
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch type {
    case "table":
        return .table(parseSVGNumberList(svgAttribute(element, "tableValues")).map(Float.init))
    case "discrete":
        return .discrete(parseSVGNumberList(svgAttribute(element, "tableValues")).map(Float.init))
    case "linear":
        let slope = Float(parseSVGNumber(svgAttribute(element, "slope")) ?? 1)
        let intercept = Float(parseSVGNumber(svgAttribute(element, "intercept")) ?? 0)
        return .linear(slope: slope, intercept: intercept)
    case "gamma":
        let amplitude = Float(parseSVGNumber(svgAttribute(element, "amplitude")) ?? 1)
        let exponent = Float(parseSVGNumber(svgAttribute(element, "exponent")) ?? 1)
        let offset = Float(parseSVGNumber(svgAttribute(element, "offset")) ?? 0)
        return .gamma(amplitude: amplitude, exponent: exponent, offset: offset)
    default:
        return .identity
    }
}

private func parseColorChannel(_ raw: String?) -> SVGFilterGraph.ColorChannel {
    guard let raw else { return .a }
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "r": return .r
    case "g": return .g
    case "b": return .b
    default: return .a
    }
}
