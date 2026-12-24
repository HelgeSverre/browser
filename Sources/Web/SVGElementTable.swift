import DOM
import Foundation
import JavaScript
import Layout

/// One reflected attribute of an SVG element interface.
struct SVGReflection: Sendable {
    enum Kind: Sendable {
        case string
        /// The initial value applies while the attribute is absent or invalid.
        case length(SVGAxis, initial: String)
        case angle
        case number(Double)
        case integer(Int)
        /// One half of a `number-optional-number` attribute. A missing second number repeats the first.
        case numberPair(Int, Double)
        case integerPair(Int, Int)
        case boolean
        /// Keywords in the order of their constants, which start at 1.
        case enumeration([String], initial: Int)
        case orientType
        case lengthList(SVGAxis)
        case numberList
        case transformList
        case rect
        case aspectRatio
        /// These lists are members themselves, without an animated wrapper.
        case points(animated: Bool)
        case strings(separator: String)
    }

    let property: String
    let attribute: String
    let kind: Kind
    let slot: JSHostSlot

    init(_ property: String, _ kind: Kind, attribute: String? = nil) {
        self.property = property
        self.attribute = attribute ?? property
        self.kind = kind
        slot = JSHostSlot(property)
    }

    var interface: String {
        switch kind {
        case .string: "SVGAnimatedString"
        case .length: "SVGAnimatedLength"
        case .angle: "SVGAnimatedAngle"
        case .number, .numberPair: "SVGAnimatedNumber"
        case .integer, .integerPair: "SVGAnimatedInteger"
        case .boolean: "SVGAnimatedBoolean"
        case .enumeration, .orientType: "SVGAnimatedEnumeration"
        case .lengthList: "SVGAnimatedLengthList"
        case .numberList: "SVGAnimatedNumberList"
        case .transformList: "SVGAnimatedTransformList"
        case .rect: "SVGAnimatedRect"
        case .aspectRatio: "SVGAnimatedPreserveAspectRatio"
        case .points: "SVGPointList"
        case .strings: "SVGStringList"
        }
    }
}

/// An element interface from SVG 2, Filter Effects or CSS Masking.
struct SVGElementInterface: Sendable {
    let name: String
    let parent: String?
    let tags: [String]
    let members: [SVGReflection]
    let constants: [String]
    let schema: JSLazyPropertySchema
    let constantSchema: JSLazyPropertySchema

    /// Each group of constants starts at zero with a name that ends in `_UNKNOWN`.
    init(
        _ name: String,
        _ parent: String?,
        _ tags: [String],
        _ members: [SVGReflection] = [],
        constants: [String] = []
    ) {
        self.name = name
        self.parent = parent
        self.tags = tags
        self.members = members
        self.constants = constants
        schema = JSLazyPropertySchema(members.map { JSString($0.property) })
        constantSchema = JSLazyPropertySchema(constants.map { JSString($0) })
    }

    func constant(_ index: Int) -> Int {
        let group = constants[...index].lastIndex { $0.hasSuffix("_UNKNOWN") } ?? 0
        return index - group
    }
}

extension SVGElementInterface {
    /// Parents precede the interfaces that inherit from them.
    static let all: [SVGElementInterface] =
        structure + shapes + text + paintServers + filters + primitives + transferFunctions + lights

    /// The interface of each element name. The HTML parser keeps lowercase names, so both spellings count.
    static let byTag: [String: String] = {
        var result: [String: String] = [:]
        for interface in all {
            for tag in interface.tags {
                result[tag] = interface.name
                result[tag.asciiLowercased] = interface.name
            }
        }
        return result
    }()

    /// The element names that implement each interface, including through inheritance.
    static let tagsByInterface: [String: Set<String>] = {
        let parents = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0.parent) })
        var result: [String: Set<String>] = [:]
        for (tag, name) in byTag {
            var current: String? = name
            while let interface = current {
                result[interface, default: []].insert(tag)
                current = parents[interface] ?? nil
            }
        }
        return result
    }()

    private static func length(
        _ property: String,
        _ axis: SVGAxis,
        _ initial: String = "0"
    ) -> SVGReflection {
        SVGReflection(property, .length(axis, initial: initial))
    }

    private static func area(
        _ position: String = "0",
        _ size: String = "0"
    ) -> [SVGReflection] {
        [
            length("x", .horizontal, position), length("y", .vertical, position),
            length("width", .horizontal, size), length("height", .vertical, size),
        ]
    }

    private static func number(_ property: String, _ initial: Double = 0) -> SVGReflection {
        SVGReflection(property, .number(initial))
    }

    private static func numberPair(
        _ first: String,
        _ second: String,
        _ attribute: String,
        _ initial: Double = 0
    ) -> [SVGReflection] {
        [
            SVGReflection(first, .numberPair(0, initial), attribute: attribute),
            SVGReflection(second, .numberPair(1, initial), attribute: attribute),
        ]
    }

    private static func keyword(
        _ property: String,
        _ keywords: [String],
        _ initial: Int
    ) -> SVGReflection {
        SVGReflection(property, .enumeration(keywords, initial: initial))
    }

    private static func units(_ property: String, _ initial: Int) -> SVGReflection {
        keyword(property, ["userSpaceOnUse", "objectBoundingBox"], initial)
    }

    private static let href = SVGReflection("href", .string)
    private static let fitToViewBox = [
        SVGReflection("viewBox", .rect), SVGReflection("preserveAspectRatio", .aspectRatio),
    ]

    private static let structure: [Self] = [
        Self("SVGElement", nil, [], [SVGReflection("className", .string, attribute: "class")]),
        Self(
            "SVGGraphicsElement",
            "SVGElement",
            [],
            [
                SVGReflection("transform", .transformList),
                SVGReflection("requiredExtensions", .strings(separator: " ")),
                SVGReflection("systemLanguage", .strings(separator: ",")),
            ]
        ),
        Self(
            "SVGGeometryElement",
            "SVGGraphicsElement",
            [],
            [SVGReflection("pathLength", .number(0))]
        ),
        Self("SVGSVGElement", "SVGGraphicsElement", ["svg"], area("0", "100%") + fitToViewBox),
        Self("SVGGElement", "SVGGraphicsElement", ["g"]),
        Self("SVGDefsElement", "SVGGraphicsElement", ["defs"]),
        Self("SVGSwitchElement", "SVGGraphicsElement", ["switch"]),
        Self("SVGSymbolElement", "SVGGraphicsElement", ["symbol"], fitToViewBox),
        Self("SVGUseElement", "SVGGraphicsElement", ["use"], area() + [href]),
        Self(
            "SVGAElement",
            "SVGGraphicsElement",
            ["a"],
            [SVGReflection("target", .string), href]
        ),
        Self(
            "SVGImageElement",
            "SVGGraphicsElement",
            ["image"],
            area() + [SVGReflection("preserveAspectRatio", .aspectRatio), href]
        ),
        Self("SVGForeignObjectElement", "SVGGraphicsElement", ["foreignObject"], area()),
        Self("SVGDescElement", "SVGElement", ["desc"]),
        Self("SVGMetadataElement", "SVGElement", ["metadata"]),
        Self("SVGTitleElement", "SVGElement", ["title"]),
        Self("SVGStyleElement", "SVGElement", ["style"]),
        Self("SVGScriptElement", "SVGElement", ["script"], [href]),
        Self("SVGViewElement", "SVGElement", ["view"], fitToViewBox),
    ]

    private static let points = [
        SVGReflection("points", .points(animated: false)),
        SVGReflection("animatedPoints", .points(animated: true), attribute: "points"),
    ]

    private static let shapes: [Self] = [
        Self("SVGPathElement", "SVGGeometryElement", ["path"]),
        Self(
            "SVGRectElement",
            "SVGGeometryElement",
            ["rect"],
            area() + [length("rx", .horizontal), length("ry", .vertical)]
        ),
        Self(
            "SVGCircleElement",
            "SVGGeometryElement",
            ["circle"],
            [length("cx", .horizontal), length("cy", .vertical), length("r", .other)]
        ),
        Self(
            "SVGEllipseElement",
            "SVGGeometryElement",
            ["ellipse"],
            [
                length("cx", .horizontal), length("cy", .vertical), length("rx", .horizontal),
                length("ry", .vertical),
            ]
        ),
        Self(
            "SVGLineElement",
            "SVGGeometryElement",
            ["line"],
            [
                length("x1", .horizontal), length("y1", .vertical), length("x2", .horizontal),
                length("y2", .vertical),
            ]
        ),
        Self("SVGPolylineElement", "SVGGeometryElement", ["polyline"], points),
        Self("SVGPolygonElement", "SVGGeometryElement", ["polygon"], points),
    ]

    private static let text: [Self] = [
        Self(
            "SVGTextContentElement",
            "SVGGraphicsElement",
            [],
            [
                length("textLength", .horizontal),
                keyword("lengthAdjust", ["spacing", "spacingAndGlyphs"], 1),
            ],
            constants: ["LENGTHADJUST_UNKNOWN", "LENGTHADJUST_SPACING", "LENGTHADJUST_SPACINGANDGLYPHS"]
        ),
        Self(
            "SVGTextPositioningElement",
            "SVGTextContentElement",
            [],
            [
                SVGReflection("x", .lengthList(.horizontal)), SVGReflection("y", .lengthList(.vertical)),
                SVGReflection("dx", .lengthList(.horizontal)), SVGReflection("dy", .lengthList(.vertical)),
                SVGReflection("rotate", .numberList),
            ]
        ),
        Self("SVGTextElement", "SVGTextPositioningElement", ["text"]),
        Self("SVGTSpanElement", "SVGTextPositioningElement", ["tspan"]),
        Self(
            "SVGTextPathElement",
            "SVGTextContentElement",
            ["textPath"],
            [
                length("startOffset", .horizontal), keyword("method", ["align", "stretch"], 1),
                keyword("spacing", ["auto", "exact"], 2), href,
            ],
            constants: [
                "TEXTPATH_METHODTYPE_UNKNOWN", "TEXTPATH_METHODTYPE_ALIGN", "TEXTPATH_METHODTYPE_STRETCH",
                "TEXTPATH_SPACINGTYPE_UNKNOWN", "TEXTPATH_SPACINGTYPE_AUTO", "TEXTPATH_SPACINGTYPE_EXACT",
            ]
        ),
    ]

    private static let paintServers: [Self] = [
        Self(
            "SVGGradientElement",
            "SVGElement",
            [],
            [
                units("gradientUnits", 2), SVGReflection("gradientTransform", .transformList),
                keyword("spreadMethod", ["pad", "reflect", "repeat"], 1), href,
            ],
            constants: [
                "SVG_SPREADMETHOD_UNKNOWN", "SVG_SPREADMETHOD_PAD", "SVG_SPREADMETHOD_REFLECT",
                "SVG_SPREADMETHOD_REPEAT",
            ]
        ),
        Self(
            "SVGLinearGradientElement",
            "SVGGradientElement",
            ["linearGradient"],
            [
                length("x1", .horizontal, "0%"), length("y1", .vertical, "0%"),
                length("x2", .horizontal, "100%"), length("y2", .vertical, "0%"),
            ]
        ),
        Self(
            "SVGRadialGradientElement",
            "SVGGradientElement",
            ["radialGradient"],
            [
                length("cx", .horizontal, "50%"), length("cy", .vertical, "50%"), length("r", .other, "50%"),
                length("fx", .horizontal, "50%"), length("fy", .vertical, "50%"), length("fr", .other, "0%"),
            ]
        ),
        Self("SVGStopElement", "SVGElement", ["stop"], [number("offset")]),
        Self(
            "SVGPatternElement",
            "SVGElement",
            ["pattern"],
            [
                units("patternUnits", 2), units("patternContentUnits", 1),
                SVGReflection("patternTransform", .transformList), href,
            ] + area() + fitToViewBox
        ),
        Self(
            "SVGMarkerElement",
            "SVGElement",
            ["marker"],
            [
                length("refX", .horizontal), length("refY", .vertical),
                keyword("markerUnits", ["userSpaceOnUse", "strokeWidth"], 2),
                length("markerWidth", .horizontal, "3"), length("markerHeight", .vertical, "3"),
                SVGReflection("orientType", .orientType, attribute: "orient"),
                SVGReflection("orientAngle", .angle, attribute: "orient"),
            ] + fitToViewBox,
            constants: [
                "SVG_MARKERUNITS_UNKNOWN", "SVG_MARKERUNITS_USERSPACEONUSE", "SVG_MARKERUNITS_STROKEWIDTH",
                "SVG_MARKER_ORIENT_UNKNOWN", "SVG_MARKER_ORIENT_AUTO", "SVG_MARKER_ORIENT_ANGLE",
            ]
        ),
        Self(
            "SVGClipPathElement",
            "SVGElement",
            ["clipPath"],
            [units("clipPathUnits", 1), SVGReflection("transform", .transformList)]
        ),
        Self(
            "SVGMaskElement",
            "SVGElement",
            ["mask"],
            [units("maskUnits", 2), units("maskContentUnits", 1)] + area("-10%", "120%")
        ),
    ]

    private static let filters: [Self] = [
        Self(
            "SVGFilterElement",
            "SVGElement",
            ["filter"],
            [units("filterUnits", 2), units("primitiveUnits", 1)] + area("-10%", "120%") + [href]
        )
    ]

    private static let input = SVGReflection("in1", .string, attribute: "in")
    private static let secondInput = SVGReflection("in2", .string)
    private static let edgeModes = [
        "SVG_EDGEMODE_UNKNOWN", "SVG_EDGEMODE_DUPLICATE", "SVG_EDGEMODE_WRAP", "SVG_EDGEMODE_NONE",
    ]

    /// Every filter primitive has a subregion and a named result.
    private static func primitive(
        _ name: String,
        _ tag: String,
        _ members: [SVGReflection],
        constants: [String] = []
    ) -> Self {
        Self(
            name,
            "SVGElement",
            [tag],
            members + area("0%", "100%") + [SVGReflection("result", .string)],
            constants: constants
        )
    }

    private static let blendModes = [
        "normal", "multiply", "screen", "darken", "lighten", "overlay", "color-dodge", "color-burn",
        "hard-light", "soft-light", "difference", "exclusion", "hue", "saturation", "color", "luminosity",
    ]

    private static let primitives: [Self] = [
        primitive(
            "SVGFEBlendElement",
            "feBlend",
            [input, secondInput, keyword("mode", blendModes, 1)],
            constants: ["SVG_FEBLEND_MODE_UNKNOWN"]
                + blendModes.map {
                    "SVG_FEBLEND_MODE_" + $0.uppercased().replacingOccurrences(of: "-", with: "_")
                }
        ),
        primitive(
            "SVGFEColorMatrixElement",
            "feColorMatrix",
            [
                input, keyword("type", ["matrix", "saturate", "hueRotate", "luminanceToAlpha"], 1),
                SVGReflection("values", .numberList),
            ],
            constants: [
                "SVG_FECOLORMATRIX_TYPE_UNKNOWN", "SVG_FECOLORMATRIX_TYPE_MATRIX",
                "SVG_FECOLORMATRIX_TYPE_SATURATE", "SVG_FECOLORMATRIX_TYPE_HUEROTATE",
                "SVG_FECOLORMATRIX_TYPE_LUMINANCETOALPHA",
            ]
        ),
        primitive("SVGFEComponentTransferElement", "feComponentTransfer", [input]),
        primitive(
            "SVGFECompositeElement",
            "feComposite",
            [
                input, secondInput,
                keyword("operator", ["over", "in", "out", "atop", "xor", "arithmetic"], 1),
                number("k1"), number("k2"), number("k3"), number("k4"),
            ],
            constants: [
                "SVG_FECOMPOSITE_OPERATOR_UNKNOWN", "SVG_FECOMPOSITE_OPERATOR_OVER",
                "SVG_FECOMPOSITE_OPERATOR_IN", "SVG_FECOMPOSITE_OPERATOR_OUT",
                "SVG_FECOMPOSITE_OPERATOR_ATOP", "SVG_FECOMPOSITE_OPERATOR_XOR",
                "SVG_FECOMPOSITE_OPERATOR_ARITHMETIC",
            ]
        ),
        primitive(
            "SVGFEConvolveMatrixElement",
            "feConvolveMatrix",
            [
                input, SVGReflection("orderX", .integerPair(0, 3), attribute: "order"),
                SVGReflection("orderY", .integerPair(1, 3), attribute: "order"),
                SVGReflection("kernelMatrix", .numberList), number("divisor", 1), number("bias"),
                SVGReflection("targetX", .integer(0)), SVGReflection("targetY", .integer(0)),
                keyword("edgeMode", ["duplicate", "wrap", "none"], 1),
            ] + numberPair("kernelUnitLengthX", "kernelUnitLengthY", "kernelUnitLength")
                + [SVGReflection("preserveAlpha", .boolean)],
            constants: edgeModes
        ),
        primitive(
            "SVGFEDiffuseLightingElement",
            "feDiffuseLighting",
            [input, number("surfaceScale", 1), number("diffuseConstant", 1)]
                + numberPair("kernelUnitLengthX", "kernelUnitLengthY", "kernelUnitLength")
        ),
        primitive(
            "SVGFEDisplacementMapElement",
            "feDisplacementMap",
            [
                input, secondInput, number("scale"), keyword("xChannelSelector", ["R", "G", "B", "A"], 4),
                keyword("yChannelSelector", ["R", "G", "B", "A"], 4),
            ],
            constants: [
                "SVG_CHANNEL_UNKNOWN", "SVG_CHANNEL_R", "SVG_CHANNEL_G", "SVG_CHANNEL_B", "SVG_CHANNEL_A",
            ]
        ),
        primitive(
            "SVGFEDropShadowElement",
            "feDropShadow",
            [input, number("dx", 2), number("dy", 2)]
                + numberPair("stdDeviationX", "stdDeviationY", "stdDeviation", 2)
        ),
        primitive("SVGFEFloodElement", "feFlood", []),
        primitive(
            "SVGFEGaussianBlurElement",
            "feGaussianBlur",
            [input] + numberPair("stdDeviationX", "stdDeviationY", "stdDeviation")
                + [keyword("edgeMode", ["duplicate", "wrap", "none"], 3)],
            constants: edgeModes
        ),
        primitive(
            "SVGFEImageElement",
            "feImage",
            [SVGReflection("preserveAspectRatio", .aspectRatio), href]
        ),
        primitive("SVGFEMergeElement", "feMerge", []),
        Self("SVGFEMergeNodeElement", "SVGElement", ["feMergeNode"], [input]),
        primitive(
            "SVGFEMorphologyElement",
            "feMorphology",
            [input, keyword("operator", ["erode", "dilate"], 1)]
                + numberPair("radiusX", "radiusY", "radius"),
            constants: [
                "SVG_MORPHOLOGY_OPERATOR_UNKNOWN", "SVG_MORPHOLOGY_OPERATOR_ERODE",
                "SVG_MORPHOLOGY_OPERATOR_DILATE",
            ]
        ),
        primitive("SVGFEOffsetElement", "feOffset", [input, number("dx"), number("dy")]),
        primitive(
            "SVGFESpecularLightingElement",
            "feSpecularLighting",
            [
                input, number("surfaceScale", 1), number("specularConstant", 1),
                number("specularExponent", 1),
            ] + numberPair("kernelUnitLengthX", "kernelUnitLengthY", "kernelUnitLength")
        ),
        primitive("SVGFETileElement", "feTile", [input]),
        primitive(
            "SVGFETurbulenceElement",
            "feTurbulence",
            numberPair("baseFrequencyX", "baseFrequencyY", "baseFrequency")
                + [
                    SVGReflection("numOctaves", .integer(1)), number("seed"),
                    keyword("stitchTiles", ["stitch", "noStitch"], 2),
                    keyword("type", ["fractalNoise", "turbulence"], 2),
                ],
            constants: [
                "SVG_TURBULENCE_TYPE_UNKNOWN", "SVG_TURBULENCE_TYPE_FRACTALNOISE",
                "SVG_TURBULENCE_TYPE_TURBULENCE", "SVG_STITCHTYPE_UNKNOWN", "SVG_STITCHTYPE_STITCH",
                "SVG_STITCHTYPE_NOSTITCH",
            ]
        ),
    ]

    private static let transferFunctions: [Self] =
        [
            Self(
                "SVGComponentTransferFunctionElement",
                "SVGElement",
                [],
                [
                    keyword("type", ["identity", "table", "discrete", "linear", "gamma"], 1),
                    SVGReflection("tableValues", .numberList), number("slope", 1), number("intercept"),
                    number("amplitude", 1), number("exponent", 1), number("offset"),
                ],
                constants: [
                    "SVG_FECOMPONENTTRANSFER_TYPE_UNKNOWN", "SVG_FECOMPONENTTRANSFER_TYPE_IDENTITY",
                    "SVG_FECOMPONENTTRANSFER_TYPE_TABLE", "SVG_FECOMPONENTTRANSFER_TYPE_DISCRETE",
                    "SVG_FECOMPONENTTRANSFER_TYPE_LINEAR", "SVG_FECOMPONENTTRANSFER_TYPE_GAMMA",
                ]
            )
        ]
        + ["R", "G", "B", "A"].map {
            Self("SVGFEFunc\($0)Element", "SVGComponentTransferFunctionElement", ["feFunc\($0)"])
        }

    private static let lights: [Self] = [
        Self(
            "SVGFEDistantLightElement",
            "SVGElement",
            ["feDistantLight"],
            [number("azimuth"), number("elevation")]
        ),
        Self(
            "SVGFEPointLightElement",
            "SVGElement",
            ["fePointLight"],
            [number("x"), number("y"), number("z")]
        ),
        Self(
            "SVGFESpotLightElement",
            "SVGElement",
            ["feSpotLight"],
            [
                number("x"), number("y"), number("z"), number("pointsAtX"), number("pointsAtY"),
                number("pointsAtZ"), number("specularExponent", 1), number("limitingConeAngle"),
            ]
        ),
    ]
}
