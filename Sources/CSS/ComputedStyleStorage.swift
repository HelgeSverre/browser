import Foundation

/// Fast classification of CSS property names for `ComputedStyle` dispatch.
enum StylePropertySlot: UInt8, Sendable {
    case custom

    // Typed inherited properties (all in `inheritedProperties`)
    case color
    case fontFamily
    case fontSize
    case fontWeight
    case fontWidth
    case fontStyle
    case lineHeight
    case letterSpacing
    case wordSpacing
    case visibility
    case direction
    case writingMode
    case textAlign
    case textAlignLast
    case whiteSpaceCollapse
    case textWrapMode
    case textWrapStyle
    case textTransform
    case wordBreak
    case overflowWrap
    case lineBreak
    case hyphens
    case pointerEvents
    case captionSide
    case emptyCells
    case listStylePosition
    case rubyAlign
    case rubyPosition
    case imageRendering
    case imageOrientation
    case fillRule

    // Typed non-inherited core properties
    case display
    case position
    case overflowX
    case overflowY
    case floatSide
    case clearSide
    case boxSizing
    case unicodeBidi
    case flexDirection
    case flexWrap
    case textOverflow
    case verticalAlign
    case borderCollapse
    case tableLayout
    case objectFit
    case isolation
    case mixBlendMode
    case transformStyle
    case backfaceVisibility
    case boxDecorationBreak
    case maskMode
    case backgroundAttachment
    case backgroundClip
    case backgroundOrigin
    case outlineStyle
    case vectorEffect
    case appearance
    case webkitAppearance
    case resize
    case scrollBehavior
    case containerType
    case contentVisibility
    case userSelect
    case marginTrim
    case opacity
    case zIndex
    case order
    case backgroundColor

    // Typed non-inherited spacing sub-record
    case marginTop
    case marginRight
    case marginBottom
    case marginLeft
    case paddingTop
    case paddingRight
    case paddingBottom
    case paddingLeft
    case rowGap
    case columnGap

    // Typed non-inherited sizing sub-record
    case width
    case height
    case minWidth
    case minHeight
    case maxWidth
    case maxHeight
    case top
    case right
    case bottom
    case left
    case flexGrow
    case flexShrink
    case flexBasis

    // Typed non-inherited border sub-record
    case borderTopStyle
    case borderRightStyle
    case borderBottomStyle
    case borderLeftStyle
    case borderTopWidth
    case borderRightWidth
    case borderBottomWidth
    case borderLeftWidth
    case borderTopColor
    case borderRightColor
    case borderBottomColor
    case borderLeftColor

    // Sparse fallbacks
    case otherInherited
    case otherNonInherited

    var isInherited: Bool {
        rawValue >= Self.color.rawValue && rawValue <= Self.fillRule.rawValue
            || self == .otherInherited || self == .custom
    }

    var inheritedFallbackBit: UInt64 {
        guard rawValue >= Self.color.rawValue, rawValue <= Self.fillRule.rawValue else { return 0 }
        return UInt64(1) << UInt64(rawValue - Self.color.rawValue)
    }

    var nonInheritedFallbackBit: UInt64 {
        guard rawValue >= Self.display.rawValue, rawValue <= Self.backgroundColor.rawValue else { return 0 }
        return UInt64(1) << UInt64(rawValue - Self.display.rawValue)
    }

    /// O(1) lookup table for all typed slots plus all untyped inherited properties.
    /// Any property absent from this table (and not starting with `--`) is `.otherNonInherited`.
    private static let knownSlots: [String: StylePropertySlot] = {
        var map: [String: StylePropertySlot] = [
            // Inherited typed
            "color": .color,
            "font-family": .fontFamily,
            "font-size": .fontSize,
            "font-weight": .fontWeight,
            "font-width": .fontWidth,
            "font-style": .fontStyle,
            "line-height": .lineHeight,
            "letter-spacing": .letterSpacing,
            "word-spacing": .wordSpacing,
            "visibility": .visibility,
            "direction": .direction,
            "writing-mode": .writingMode,
            "text-align": .textAlign,
            "text-align-last": .textAlignLast,
            "white-space-collapse": .whiteSpaceCollapse,
            "text-wrap-mode": .textWrapMode,
            "text-wrap-style": .textWrapStyle,
            "text-transform": .textTransform,
            "word-break": .wordBreak,
            "overflow-wrap": .overflowWrap,
            "line-break": .lineBreak,
            "hyphens": .hyphens,
            "pointer-events": .pointerEvents,
            "caption-side": .captionSide,
            "empty-cells": .emptyCells,
            "list-style-position": .listStylePosition,
            "ruby-align": .rubyAlign,
            "ruby-position": .rubyPosition,
            "image-rendering": .imageRendering,
            "image-orientation": .imageOrientation,
            "fill-rule": .fillRule,

            // Non-inherited core
            "display": .display,
            "position": .position,
            "overflow-x": .overflowX,
            "overflow-y": .overflowY,
            "float": .floatSide,
            "clear": .clearSide,
            "box-sizing": .boxSizing,
            "unicode-bidi": .unicodeBidi,
            "flex-direction": .flexDirection,
            "flex-wrap": .flexWrap,
            "text-overflow": .textOverflow,
            "vertical-align": .verticalAlign,
            "border-collapse": .borderCollapse,
            "table-layout": .tableLayout,
            "object-fit": .objectFit,
            "isolation": .isolation,
            "mix-blend-mode": .mixBlendMode,
            "transform-style": .transformStyle,
            "backface-visibility": .backfaceVisibility,
            "box-decoration-break": .boxDecorationBreak,
            "mask-mode": .maskMode,
            "background-attachment": .backgroundAttachment,
            "background-clip": .backgroundClip,
            "background-origin": .backgroundOrigin,
            "outline-style": .outlineStyle,
            "vector-effect": .vectorEffect,
            "appearance": .appearance,
            "-webkit-appearance": .webkitAppearance,
            "resize": .resize,
            "scroll-behavior": .scrollBehavior,
            "container-type": .containerType,
            "content-visibility": .contentVisibility,
            "user-select": .userSelect,
            "margin-trim": .marginTrim,
            "opacity": .opacity,
            "z-index": .zIndex,
            "order": .order,
            "background-color": .backgroundColor,

            // Spacing
            "margin-top": .marginTop,
            "margin-right": .marginRight,
            "margin-bottom": .marginBottom,
            "margin-left": .marginLeft,
            "padding-top": .paddingTop,
            "padding-right": .paddingRight,
            "padding-bottom": .paddingBottom,
            "padding-left": .paddingLeft,
            "row-gap": .rowGap,
            "column-gap": .columnGap,

            // Sizing
            "width": .width,
            "height": .height,
            "min-width": .minWidth,
            "min-height": .minHeight,
            "max-width": .maxWidth,
            "max-height": .maxHeight,
            "top": .top,
            "right": .right,
            "bottom": .bottom,
            "left": .left,
            "flex-grow": .flexGrow,
            "flex-shrink": .flexShrink,
            "flex-basis": .flexBasis,

            // Border
            "border-top-style": .borderTopStyle,
            "border-right-style": .borderRightStyle,
            "border-bottom-style": .borderBottomStyle,
            "border-left-style": .borderLeftStyle,
            "border-top-width": .borderTopWidth,
            "border-right-width": .borderRightWidth,
            "border-bottom-width": .borderBottomWidth,
            "border-left-width": .borderLeftWidth,
            "border-top-color": .borderTopColor,
            "border-right-color": .borderRightColor,
            "border-bottom-color": .borderBottomColor,
            "border-left-color": .borderLeftColor,
        ]
        for name in inheritedProperties where map[name] == nil {
            map[name] = .otherInherited
        }
        return map
    }()

    @inline(__always)
    static func classify(_ name: String) -> StylePropertySlot {
        if name.isCustomPropertyName { return .custom }
        return knownSlots[name] ?? .otherNonInherited
    }
}

/// Pre-parsed typed value cached on immutable `Declaration` objects during stylesheet parsing
/// so cascade writes avoid re-parsing the same CSS value string on every matching element.
enum ParsedStyleValue: Sendable {
    case dimension(CSSDimension)
    case color(CSSColorValue)
    case double(Double)
    case int32(Int32)
    case zIndex(CSSZIndex)
    case rawByte(UInt8)

    static func parse(slot: StylePropertySlot, value: String) -> ParsedStyleValue? {
        switch slot {
        case .custom, .fontFamily, .otherInherited, .otherNonInherited:
            return nil
        case .color, .backgroundColor, .borderTopColor, .borderRightColor, .borderBottomColor,
            .borderLeftColor:
            return CSSColorValue(exact: value).map(ParsedStyleValue.color)
        case .fontSize, .lineHeight, .letterSpacing, .wordSpacing,
            .marginTop, .marginRight, .marginBottom, .marginLeft,
            .paddingTop, .paddingRight, .paddingBottom, .paddingLeft,
            .rowGap, .columnGap,
            .width, .height, .minWidth, .minHeight, .maxWidth, .maxHeight,
            .top, .right, .bottom, .left,
            .flexGrow, .flexShrink, .flexBasis,
            .borderTopWidth, .borderRightWidth, .borderBottomWidth, .borderLeftWidth:
            return CSSDimension(exact: value).map(ParsedStyleValue.dimension)
        case .fontWeight, .opacity:
            return CSSDimension.parseCanonicalDouble(value).map(ParsedStyleValue.double)
        case .fontWidth:
            return CSSDimension.parseCanonicalPercent(value).map(ParsedStyleValue.double)
        case .zIndex:
            return CSSZIndex(exact: value).map(ParsedStyleValue.zIndex)
        case .order:
            return CSSDimension.parseCanonicalInt32(value).map(ParsedStyleValue.int32)
        case .fontStyle:
            return CSSFontStyleKeyword(exact: value).map { .rawByte($0.rawValue) }
        case .visibility:
            return CSSVisibility(exact: value).map { .rawByte($0.rawValue) }
        case .direction:
            return CSSTextDirection(exact: value).map { .rawByte($0.rawValue) }
        case .writingMode:
            return CSSWritingMode(exact: value).map { .rawByte($0.rawValue) }
        case .textAlign, .textAlignLast:
            return CSSTextAlign(exact: value).map { .rawByte($0.rawValue) }
        case .whiteSpaceCollapse:
            return CSSWhiteSpaceCollapse(exact: value).map { .rawByte($0.rawValue) }
        case .textWrapMode:
            return CSSTextWrapMode(exact: value).map { .rawByte($0.rawValue) }
        case .textWrapStyle:
            return CSSTextWrapStyle(exact: value).map { .rawByte($0.rawValue) }
        case .textTransform:
            return CSSTextTransform(exact: value).map { .rawByte($0.rawValue) }
        case .wordBreak:
            return CSSWordBreak(exact: value).map { .rawByte($0.rawValue) }
        case .overflowWrap:
            return CSSOverflowWrap(exact: value).map { .rawByte($0.rawValue) }
        case .lineBreak:
            return CSSLineBreak(exact: value).map { .rawByte($0.rawValue) }
        case .hyphens:
            return CSSHyphens(exact: value).map { .rawByte($0.rawValue) }
        case .pointerEvents:
            return CSSPointerEvents(exact: value).map { .rawByte($0.rawValue) }
        case .captionSide:
            return CSSCaptionSide(exact: value).map { .rawByte($0.rawValue) }
        case .emptyCells:
            return CSSEmptyCells(exact: value).map { .rawByte($0.rawValue) }
        case .listStylePosition:
            return CSSListStylePosition(exact: value).map { .rawByte($0.rawValue) }
        case .rubyAlign:
            return CSSRubyAlign(exact: value).map { .rawByte($0.rawValue) }
        case .rubyPosition:
            return CSSRubyPosition(exact: value).map { .rawByte($0.rawValue) }
        case .imageRendering:
            return CSSImageRendering(exact: value).map { .rawByte($0.rawValue) }
        case .imageOrientation:
            return CSSImageOrientation(exact: value).map { .rawByte($0.rawValue) }
        case .fillRule:
            return CSSFillRule(exact: value).map { .rawByte($0.rawValue) }
        case .display:
            return CSSDisplay(exact: value).map { .rawByte($0.rawValue) }
        case .position:
            return CSSPositionKind(exact: value).map { .rawByte($0.rawValue) }
        case .overflowX, .overflowY:
            return CSSOverflowMode(exact: value).map { .rawByte($0.rawValue) }
        case .floatSide:
            return CSSFloatSide(exact: value).map { .rawByte($0.rawValue) }
        case .clearSide:
            return CSSClearSide(exact: value).map { .rawByte($0.rawValue) }
        case .boxSizing:
            return CSSBoxSizing(exact: value).map { .rawByte($0.rawValue) }
        case .unicodeBidi:
            return CSSUnicodeBidi(exact: value).map { .rawByte($0.rawValue) }
        case .flexDirection:
            return CSSFlexDirection(exact: value).map { .rawByte($0.rawValue) }
        case .flexWrap:
            return CSSFlexWrap(exact: value).map { .rawByte($0.rawValue) }
        case .textOverflow:
            return CSSTextOverflow(exact: value).map { .rawByte($0.rawValue) }
        case .verticalAlign:
            return CSSVerticalAlignKeyword(exact: value).map { .rawByte($0.rawValue) }
        case .borderCollapse:
            return CSSBorderCollapse(exact: value).map { .rawByte($0.rawValue) }
        case .tableLayout:
            return CSSTableLayout(exact: value).map { .rawByte($0.rawValue) }
        case .objectFit:
            return CSSObjectFit(exact: value).map { .rawByte($0.rawValue) }
        case .isolation:
            return CSSIsolation(exact: value).map { .rawByte($0.rawValue) }
        case .mixBlendMode:
            return CSSMixBlendMode(exact: value).map { .rawByte($0.rawValue) }
        case .transformStyle:
            return CSSTransformStyle(exact: value).map { .rawByte($0.rawValue) }
        case .backfaceVisibility:
            return CSSBackfaceVisibility(exact: value).map { .rawByte($0.rawValue) }
        case .boxDecorationBreak:
            return CSSBoxDecorationBreak(exact: value).map { .rawByte($0.rawValue) }
        case .maskMode:
            return CSSMaskMode(exact: value).map { .rawByte($0.rawValue) }
        case .backgroundAttachment:
            return CSSBackgroundAttachment(exact: value).map { .rawByte($0.rawValue) }
        case .backgroundClip, .backgroundOrigin:
            return CSSBackgroundBox(exact: value).map { .rawByte($0.rawValue) }
        case .outlineStyle, .borderTopStyle, .borderRightStyle, .borderBottomStyle, .borderLeftStyle:
            return CSSBorderLineStyle(exact: value).map { .rawByte($0.rawValue) }
        case .vectorEffect:
            return CSSVectorEffect(exact: value).map { .rawByte($0.rawValue) }
        case .appearance, .webkitAppearance:
            return CSSAppearance(exact: value).map { .rawByte($0.rawValue) }
        case .resize:
            return CSSResizeMode(exact: value).map { .rawByte($0.rawValue) }
        case .scrollBehavior:
            return CSSScrollBehavior(exact: value).map { .rawByte($0.rawValue) }
        case .containerType:
            return CSSContainerType(exact: value).map { .rawByte($0.rawValue) }
        case .contentVisibility:
            return CSSContentVisibility(exact: value).map { .rawByte($0.rawValue) }
        case .userSelect:
            return CSSUserSelect(exact: value).map { .rawByte($0.rawValue) }
        case .marginTrim:
            guard let parsed = CSSMarginTrim(cssValue: value), parsed.cssText == value else { return nil }
            return .rawByte(parsed.rawValue)
        }
    }
}

// MARK: - Helper sets for fast summary flags

private let fontDetailsSet = Set(CSSFontProperties.details)

private let textInheritedExtrasSet: Set<String> = Set([
    "font-family", "font-size", "font-weight", "font-width", "font-style", "color",
    "letter-spacing", "word-spacing", "line-height",
    "white-space-collapse", "text-wrap-mode", "text-wrap-style", "text-transform",
    "text-shadow", "text-emphasis-style", "text-emphasis-color", "text-emphasis-position",
    "text-emphasis-skip", "-webkit-text-fill-color", "-webkit-text-stroke-width",
    "-webkit-text-stroke-color", "paint-order",
    "overflow-wrap", "word-break", "line-break", "hyphens",
    "hyphenate-character", "hyphenate-limit-chars",
    "cursor", "pointer-events", "visibility", "tab-size",
]).union(CSSFontProperties.details)

private let blockInheritedExtrasSet: Set<String> = [
    "text-align", "text-align-last", "text-justify", "text-indent", "direction",
]

private let stackingPropertyNames: Set<String> = [
    "z-index", "opacity", "filter", "backdrop-filter", "transform", "translate", "rotate", "scale",
    "perspective", "transform-style", "clip-path", "mask-image", "mix-blend-mode", "isolation",
    "contain", "content-visibility", "will-change", "view-transition-name", "offset-path",
]

private let borderRadiusNames: Set<String> = [
    "border-top-left-radius", "border-top-right-radius",
    "border-bottom-right-radius", "border-bottom-left-radius",
]

// MARK: - Copy-on-Write Inherited Storage

/// Copy-on-write storage for all inherited CSS properties and `fontSizeBasis`.
/// Shared by pointer across parent and children whenever a child declares no differing inherited values.
final class InheritedStorage: @unchecked Sendable, Equatable, Hashable {
    static let empty = InheritedStorage()

    var color: CSSColorValue?
    var fontFamily: String?
    var fontSize: CSSDimension?
    var fontWeight: Double?
    var fontWidth: Double?
    var fontStyle: CSSFontStyleKeyword?
    var lineHeight: CSSDimension?
    var letterSpacing: CSSDimension?
    var wordSpacing: CSSDimension?

    var visibility: CSSVisibility?
    var direction: CSSTextDirection?
    var writingMode: CSSWritingMode?
    var textAlign: CSSTextAlign?
    var textAlignLast: CSSTextAlign?
    var whiteSpaceCollapse: CSSWhiteSpaceCollapse?
    var textWrapMode: CSSTextWrapMode?
    var textWrapStyle: CSSTextWrapStyle?
    var textTransform: CSSTextTransform?
    var wordBreak: CSSWordBreak?
    var overflowWrap: CSSOverflowWrap?
    var lineBreak: CSSLineBreak?
    var hyphens: CSSHyphens?
    var pointerEvents: CSSPointerEvents?
    var captionSide: CSSCaptionSide?
    var emptyCells: CSSEmptyCells?
    var listStylePosition: CSSListStylePosition?
    var rubyAlign: CSSRubyAlign?
    var rubyPosition: CSSRubyPosition?
    var imageRendering: CSSImageRendering?
    var imageOrientation: CSSImageOrientation?
    var fillRule: CSSFillRule?

    var fontSizeBasis: CSSFontSizeBasis = .keyword(CSSFontSize.mediumIndex)

    var typedCount: UInt8 = 0
    var fontDetailsCount: UInt8 = 0
    var blockExtrasCount: UInt8 = 0
    var nonTextExtrasCount: UInt16 = 0
    var containerRelativeCount: UInt16 = 0
    /// Bitmask of typed inherited core slots currently backed by a raw string in `extras`.
    var fallbackMask: UInt64 = 0
    /// Presence bitmask for hot untyped inherited properties in `extras`.
    var extraFlags: UInt16 = 0

    static let flagCursor: UInt16 = 1 << 0
    static let flagTextFill: UInt16 = 1 << 1
    static let flagTextStroke: UInt16 = 1 << 2
    static let flagTextIndent: UInt16 = 1 << 3

    private static func extraFlag(for name: String) -> UInt16 {
        switch name {
        case "cursor": return flagCursor
        case "-webkit-text-fill-color": return flagTextFill
        case "-webkit-text-stroke-width": return flagTextStroke
        case "text-indent": return flagTextIndent
        default: return 0
        }
    }

    /// Rare inherited properties and non-canonical raw fallbacks for typed inherited slots.
    var extras: [String: String] = [:]

    @inline(__always)
    func hasFallback(_ slot: StylePropertySlot) -> Bool {
        (fallbackMask & slot.inheritedFallbackBit) != 0
    }

    @inline(__always)
    func hasExtraFlag(_ flag: UInt16) -> Bool {
        (extraFlags & flag) != 0
    }

    var isEmpty: Bool { typedCount == 0 && extras.isEmpty }

    var hasNonTextTyped: Bool {
        writingMode != nil || captionSide != nil || emptyCells != nil || listStylePosition != nil
            || rubyAlign != nil || rubyPosition != nil || imageRendering != nil
            || imageOrientation != nil || fillRule != nil
    }

    var hasBlockTyped: Bool {
        textAlign != nil || textAlignLast != nil || direction != nil
    }

    func copy() -> InheritedStorage {
        let clone = InheritedStorage()
        clone.color = color
        clone.fontFamily = fontFamily
        clone.fontSize = fontSize
        clone.fontWeight = fontWeight
        clone.fontWidth = fontWidth
        clone.fontStyle = fontStyle
        clone.lineHeight = lineHeight
        clone.letterSpacing = letterSpacing
        clone.wordSpacing = wordSpacing
        clone.visibility = visibility
        clone.direction = direction
        clone.writingMode = writingMode
        clone.textAlign = textAlign
        clone.textAlignLast = textAlignLast
        clone.whiteSpaceCollapse = whiteSpaceCollapse
        clone.textWrapMode = textWrapMode
        clone.textWrapStyle = textWrapStyle
        clone.textTransform = textTransform
        clone.wordBreak = wordBreak
        clone.overflowWrap = overflowWrap
        clone.lineBreak = lineBreak
        clone.hyphens = hyphens
        clone.pointerEvents = pointerEvents
        clone.captionSide = captionSide
        clone.emptyCells = emptyCells
        clone.listStylePosition = listStylePosition
        clone.rubyAlign = rubyAlign
        clone.rubyPosition = rubyPosition
        clone.imageRendering = imageRendering
        clone.imageOrientation = imageOrientation
        clone.fillRule = fillRule
        clone.fontSizeBasis = fontSizeBasis
        clone.typedCount = typedCount
        clone.fontDetailsCount = fontDetailsCount
        clone.blockExtrasCount = blockExtrasCount
        clone.nonTextExtrasCount = nonTextExtrasCount
        clone.containerRelativeCount = containerRelativeCount
        clone.fallbackMask = fallbackMask
        clone.extraFlags = extraFlags
        clone.extras = extras
        return clone
    }

    func copyForText(includeBlock: Bool) -> InheritedStorage {
        let clone = InheritedStorage()
        clone.color = color
        clone.fontFamily = fontFamily
        clone.fontSize = fontSize
        clone.fontWeight = fontWeight
        clone.fontWidth = fontWidth
        clone.fontStyle = fontStyle
        clone.lineHeight = lineHeight
        clone.letterSpacing = letterSpacing
        clone.wordSpacing = wordSpacing
        clone.visibility = visibility
        clone.whiteSpaceCollapse = whiteSpaceCollapse
        clone.textWrapMode = textWrapMode
        clone.textWrapStyle = textWrapStyle
        clone.textTransform = textTransform
        clone.wordBreak = wordBreak
        clone.overflowWrap = overflowWrap
        clone.lineBreak = lineBreak
        clone.hyphens = hyphens
        clone.pointerEvents = pointerEvents

        var count: UInt8 = 0
        if clone.color != nil { count &+= 1 }
        if clone.fontFamily != nil { count &+= 1 }
        if clone.fontSize != nil { count &+= 1 }
        if clone.fontWeight != nil { count &+= 1 }
        if clone.fontWidth != nil { count &+= 1 }
        if clone.fontStyle != nil { count &+= 1 }
        if clone.lineHeight != nil { count &+= 1 }
        if clone.letterSpacing != nil { count &+= 1 }
        if clone.wordSpacing != nil { count &+= 1 }
        if clone.visibility != nil { count &+= 1 }
        if clone.whiteSpaceCollapse != nil { count &+= 1 }
        if clone.textWrapMode != nil { count &+= 1 }
        if clone.textWrapStyle != nil { count &+= 1 }
        if clone.textTransform != nil { count &+= 1 }
        if clone.wordBreak != nil { count &+= 1 }
        if clone.overflowWrap != nil { count &+= 1 }
        if clone.lineBreak != nil { count &+= 1 }
        if clone.hyphens != nil { count &+= 1 }
        if clone.pointerEvents != nil { count &+= 1 }

        if includeBlock {
            clone.direction = direction
            clone.textAlign = textAlign
            clone.textAlignLast = textAlignLast
            if clone.direction != nil { count &+= 1 }
            if clone.textAlign != nil { count &+= 1 }
            if clone.textAlignLast != nil { count &+= 1 }
        }
        clone.typedCount = count

        if !extras.isEmpty {
            for (k, v) in extras {
                if textInheritedExtrasSet.contains(k) || (includeBlock && blockInheritedExtrasSet.contains(k))
                {
                    clone.setExtra(k, v)
                }
            }
        }
        return clone
    }

    @inline(__always)
    func assign<T>(_ slot: inout T?, _ value: T?) {
        if slot == nil, value != nil {
            typedCount &+= 1
        } else if slot != nil, value == nil {
            typedCount &-= 1
        }
        slot = value
    }

    func setExtra(_ name: String, _ newValue: String?) {
        let oldValue = extras[name]
        guard oldValue != newValue else { return }
        if let oldValue {
            if fontDetailsSet.contains(name) { fontDetailsCount &-= 1 }
            if blockInheritedExtrasSet.contains(name) {
                blockExtrasCount &-= 1
            } else if !textInheritedExtrasSet.contains(name) {
                nonTextExtrasCount &-= 1
            }
            if isContainerRelative(oldValue) { containerRelativeCount &-= 1 }
        }
        if let newValue {
            if fontDetailsSet.contains(name) { fontDetailsCount &+= 1 }
            if blockInheritedExtrasSet.contains(name) {
                blockExtrasCount &+= 1
            } else if !textInheritedExtrasSet.contains(name) {
                nonTextExtrasCount &+= 1
            }
            if isContainerRelative(newValue) { containerRelativeCount &+= 1 }
        }
        extras[name] = newValue
        let bit = StylePropertySlot.classify(name).inheritedFallbackBit
        if bit != 0 {
            if newValue != nil {
                fallbackMask |= bit
            } else {
                fallbackMask &= ~bit
            }
        }
        let flag = Self.extraFlag(for: name)
        if flag != 0 {
            if newValue != nil {
                extraFlags |= flag
            } else {
                extraFlags &= ~flag
            }
        }
    }

    static func == (lhs: InheritedStorage, rhs: InheritedStorage) -> Bool {
        if lhs === rhs { return true }
        return lhs.typedCount == rhs.typedCount
            && lhs.fontSizeBasis == rhs.fontSizeBasis
            && lhs.color == rhs.color
            && lhs.fontFamily == rhs.fontFamily
            && lhs.fontSize == rhs.fontSize
            && lhs.fontWeight == rhs.fontWeight
            && lhs.fontWidth == rhs.fontWidth
            && lhs.fontStyle == rhs.fontStyle
            && lhs.lineHeight == rhs.lineHeight
            && lhs.letterSpacing == rhs.letterSpacing
            && lhs.wordSpacing == rhs.wordSpacing
            && lhs.visibility == rhs.visibility
            && lhs.direction == rhs.direction
            && lhs.writingMode == rhs.writingMode
            && lhs.textAlign == rhs.textAlign
            && lhs.textAlignLast == rhs.textAlignLast
            && lhs.whiteSpaceCollapse == rhs.whiteSpaceCollapse
            && lhs.textWrapMode == rhs.textWrapMode
            && lhs.textWrapStyle == rhs.textWrapStyle
            && lhs.textTransform == rhs.textTransform
            && lhs.wordBreak == rhs.wordBreak
            && lhs.overflowWrap == rhs.overflowWrap
            && lhs.lineBreak == rhs.lineBreak
            && lhs.hyphens == rhs.hyphens
            && lhs.pointerEvents == rhs.pointerEvents
            && lhs.captionSide == rhs.captionSide
            && lhs.emptyCells == rhs.emptyCells
            && lhs.listStylePosition == rhs.listStylePosition
            && lhs.rubyAlign == rhs.rubyAlign
            && lhs.rubyPosition == rhs.rubyPosition
            && lhs.imageRendering == rhs.imageRendering
            && lhs.imageOrientation == rhs.imageOrientation
            && lhs.fillRule == rhs.fillRule
            && lhs.extras == rhs.extras
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typedCount)
        hasher.combine(fontSizeBasis)
        hasher.combine(color)
        hasher.combine(fontFamily)
        hasher.combine(fontSize)
        hasher.combine(fontWeight)
        hasher.combine(fontWidth)
        hasher.combine(fontStyle)
        hasher.combine(lineHeight)
        hasher.combine(letterSpacing)
        hasher.combine(wordSpacing)
        hasher.combine(visibility)
        hasher.combine(direction)
        hasher.combine(writingMode)
        hasher.combine(textAlign)
        hasher.combine(textAlignLast)
        hasher.combine(whiteSpaceCollapse)
        hasher.combine(textWrapMode)
        hasher.combine(textWrapStyle)
        hasher.combine(textTransform)
        hasher.combine(wordBreak)
        hasher.combine(overflowWrap)
        hasher.combine(lineBreak)
        hasher.combine(hyphens)
        hasher.combine(pointerEvents)
        hasher.combine(captionSide)
        hasher.combine(emptyCells)
        hasher.combine(listStylePosition)
        hasher.combine(rubyAlign)
        hasher.combine(rubyPosition)
        hasher.combine(imageRendering)
        hasher.combine(imageOrientation)
        hasher.combine(fillRule)
        hasher.combine(extras)
    }
}

// MARK: - Optional Non-Inherited Sub-Records

/// Margins, paddings, and flex/grid gaps. `nil` on elements declaring none of them.
final class SpacingStorage: @unchecked Sendable, Equatable, Hashable {
    var marginTop: CSSDimension?
    var marginRight: CSSDimension?
    var marginBottom: CSSDimension?
    var marginLeft: CSSDimension?
    var paddingTop: CSSDimension?
    var paddingRight: CSSDimension?
    var paddingBottom: CSSDimension?
    var paddingLeft: CSSDimension?
    var rowGap: CSSDimension?
    var columnGap: CSSDimension?
    var typedCount: UInt8 = 0

    var isEmpty: Bool { typedCount == 0 }

    func copy() -> SpacingStorage {
        let clone = SpacingStorage()
        clone.marginTop = marginTop
        clone.marginRight = marginRight
        clone.marginBottom = marginBottom
        clone.marginLeft = marginLeft
        clone.paddingTop = paddingTop
        clone.paddingRight = paddingRight
        clone.paddingBottom = paddingBottom
        clone.paddingLeft = paddingLeft
        clone.rowGap = rowGap
        clone.columnGap = columnGap
        clone.typedCount = typedCount
        return clone
    }

    @inline(__always)
    func assign(_ slot: inout CSSDimension?, _ value: CSSDimension?) {
        if slot == nil, value != nil {
            typedCount &+= 1
        } else if slot != nil, value == nil {
            typedCount &-= 1
        }
        slot = value
    }

    static func == (lhs: SpacingStorage, rhs: SpacingStorage) -> Bool {
        if lhs === rhs { return true }
        return lhs.typedCount == rhs.typedCount
            && lhs.marginTop == rhs.marginTop
            && lhs.marginRight == rhs.marginRight
            && lhs.marginBottom == rhs.marginBottom
            && lhs.marginLeft == rhs.marginLeft
            && lhs.paddingTop == rhs.paddingTop
            && lhs.paddingRight == rhs.paddingRight
            && lhs.paddingBottom == rhs.paddingBottom
            && lhs.paddingLeft == rhs.paddingLeft
            && lhs.rowGap == rhs.rowGap
            && lhs.columnGap == rhs.columnGap
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typedCount)
        hasher.combine(marginTop)
        hasher.combine(marginRight)
        hasher.combine(marginBottom)
        hasher.combine(marginLeft)
        hasher.combine(paddingTop)
        hasher.combine(paddingRight)
        hasher.combine(paddingBottom)
        hasher.combine(paddingLeft)
        hasher.combine(rowGap)
        hasher.combine(columnGap)
    }
}

/// Box dimensions, insets, and flex item properties. `nil` on elements declaring none of them.
final class SizingStorage: @unchecked Sendable, Equatable, Hashable {
    var width: CSSDimension?
    var height: CSSDimension?
    var minWidth: CSSDimension?
    var minHeight: CSSDimension?
    var maxWidth: CSSDimension?
    var maxHeight: CSSDimension?
    var top: CSSDimension?
    var right: CSSDimension?
    var bottom: CSSDimension?
    var left: CSSDimension?
    var flexGrow: CSSDimension?
    var flexShrink: CSSDimension?
    var flexBasis: CSSDimension?
    var typedCount: UInt8 = 0

    var isEmpty: Bool { typedCount == 0 }

    func copy() -> SizingStorage {
        let clone = SizingStorage()
        clone.width = width
        clone.height = height
        clone.minWidth = minWidth
        clone.minHeight = minHeight
        clone.maxWidth = maxWidth
        clone.maxHeight = maxHeight
        clone.top = top
        clone.right = right
        clone.bottom = bottom
        clone.left = left
        clone.flexGrow = flexGrow
        clone.flexShrink = flexShrink
        clone.flexBasis = flexBasis
        clone.typedCount = typedCount
        return clone
    }

    @inline(__always)
    func assign(_ slot: inout CSSDimension?, _ value: CSSDimension?) {
        if slot == nil, value != nil {
            typedCount &+= 1
        } else if slot != nil, value == nil {
            typedCount &-= 1
        }
        slot = value
    }

    static func == (lhs: SizingStorage, rhs: SizingStorage) -> Bool {
        if lhs === rhs { return true }
        return lhs.typedCount == rhs.typedCount
            && lhs.width == rhs.width
            && lhs.height == rhs.height
            && lhs.minWidth == rhs.minWidth
            && lhs.minHeight == rhs.minHeight
            && lhs.maxWidth == rhs.maxWidth
            && lhs.maxHeight == rhs.maxHeight
            && lhs.top == rhs.top
            && lhs.right == rhs.right
            && lhs.bottom == rhs.bottom
            && lhs.left == rhs.left
            && lhs.flexGrow == rhs.flexGrow
            && lhs.flexShrink == rhs.flexShrink
            && lhs.flexBasis == rhs.flexBasis
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typedCount)
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(minWidth)
        hasher.combine(minHeight)
        hasher.combine(maxWidth)
        hasher.combine(maxHeight)
        hasher.combine(top)
        hasher.combine(right)
        hasher.combine(bottom)
        hasher.combine(left)
        hasher.combine(flexGrow)
        hasher.combine(flexShrink)
        hasher.combine(flexBasis)
    }
}

/// Physical border styles, widths, and colors. `nil` on elements declaring no borders.
final class BorderStorage: @unchecked Sendable, Equatable, Hashable {
    var topStyle: CSSBorderLineStyle?
    var rightStyle: CSSBorderLineStyle?
    var bottomStyle: CSSBorderLineStyle?
    var leftStyle: CSSBorderLineStyle?
    var topWidth: CSSDimension?
    var rightWidth: CSSDimension?
    var bottomWidth: CSSDimension?
    var leftWidth: CSSDimension?
    var topColor: CSSColorValue?
    var rightColor: CSSColorValue?
    var bottomColor: CSSColorValue?
    var leftColor: CSSColorValue?
    var typedCount: UInt8 = 0

    var isEmpty: Bool { typedCount == 0 }

    func copy() -> BorderStorage {
        let clone = BorderStorage()
        clone.topStyle = topStyle
        clone.rightStyle = rightStyle
        clone.bottomStyle = bottomStyle
        clone.leftStyle = leftStyle
        clone.topWidth = topWidth
        clone.rightWidth = rightWidth
        clone.bottomWidth = bottomWidth
        clone.leftWidth = leftWidth
        clone.topColor = topColor
        clone.rightColor = rightColor
        clone.bottomColor = bottomColor
        clone.leftColor = leftColor
        clone.typedCount = typedCount
        return clone
    }

    @inline(__always)
    func assign<T>(_ slot: inout T?, _ value: T?) {
        if slot == nil, value != nil {
            typedCount &+= 1
        } else if slot != nil, value == nil {
            typedCount &-= 1
        }
        slot = value
    }

    static func == (lhs: BorderStorage, rhs: BorderStorage) -> Bool {
        if lhs === rhs { return true }
        return lhs.typedCount == rhs.typedCount
            && lhs.topStyle == rhs.topStyle
            && lhs.rightStyle == rhs.rightStyle
            && lhs.bottomStyle == rhs.bottomStyle
            && lhs.leftStyle == rhs.leftStyle
            && lhs.topWidth == rhs.topWidth
            && lhs.rightWidth == rhs.rightWidth
            && lhs.bottomWidth == rhs.bottomWidth
            && lhs.leftWidth == rhs.leftWidth
            && lhs.topColor == rhs.topColor
            && lhs.rightColor == rhs.rightColor
            && lhs.bottomColor == rhs.bottomColor
            && lhs.leftColor == rhs.leftColor
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typedCount)
        hasher.combine(topStyle)
        hasher.combine(rightStyle)
        hasher.combine(bottomStyle)
        hasher.combine(leftStyle)
        hasher.combine(topWidth)
        hasher.combine(rightWidth)
        hasher.combine(bottomWidth)
        hasher.combine(leftWidth)
        hasher.combine(topColor)
        hasher.combine(rightColor)
        hasher.combine(bottomColor)
        hasher.combine(leftColor)
    }
}

// MARK: - Copy-on-Write Non-Inherited Storage

final class NonInheritedStorage: @unchecked Sendable, Equatable, Hashable {
    static let empty = NonInheritedStorage()
    static let displayBlock = NonInheritedStorage.onlyDisplay(.block)
    static let displayInline = NonInheritedStorage.onlyDisplay(.inline)
    static let displayNone = NonInheritedStorage.onlyDisplay(.none)
    static let displayListItem = NonInheritedStorage.onlyDisplay(.listItem)
    static let displayFlex = NonInheritedStorage.onlyDisplay(.flex)
    static let displayInlineBlock = NonInheritedStorage.onlyDisplay(.inlineBlock)
    static let displayTableRow = NonInheritedStorage.onlyDisplay(.tableRow)
    static let displayTableCell = NonInheritedStorage.onlyDisplay(.tableCell)

    private static func onlyDisplay(_ value: CSSDisplay) -> NonInheritedStorage {
        let storage = NonInheritedStorage()
        storage.display = value
        storage.typedCount = 1
        return storage
    }

    static func singleton(forDisplay value: CSSDisplay) -> NonInheritedStorage? {
        switch value {
        case .block: displayBlock
        case .inline: displayInline
        case .none: displayNone
        case .listItem: displayListItem
        case .flex: displayFlex
        case .inlineBlock: displayInlineBlock
        case .tableRow: displayTableRow
        case .tableCell: displayTableCell
        default: nil
        }
    }

    var display: CSSDisplay?
    var position: CSSPositionKind?
    var overflowX: CSSOverflowMode?
    var overflowY: CSSOverflowMode?
    var floatSide: CSSFloatSide?
    var clearSide: CSSClearSide?
    var boxSizing: CSSBoxSizing?
    var unicodeBidi: CSSUnicodeBidi?
    var flexDirection: CSSFlexDirection?
    var flexWrap: CSSFlexWrap?
    var textOverflow: CSSTextOverflow?
    var verticalAlignKeyword: CSSVerticalAlignKeyword?
    var borderCollapse: CSSBorderCollapse?
    var tableLayout: CSSTableLayout?
    var objectFit: CSSObjectFit?
    var isolation: CSSIsolation?
    var mixBlendMode: CSSMixBlendMode?
    var transformStyle: CSSTransformStyle?
    var backfaceVisibility: CSSBackfaceVisibility?
    var boxDecorationBreak: CSSBoxDecorationBreak?
    var maskMode: CSSMaskMode?
    var backgroundAttachment: CSSBackgroundAttachment?
    var backgroundClip: CSSBackgroundBox?
    var backgroundOrigin: CSSBackgroundBox?
    var outlineStyle: CSSBorderLineStyle?
    var vectorEffect: CSSVectorEffect?
    var appearance: CSSAppearance?
    var webkitAppearance: CSSAppearance?
    var resize: CSSResizeMode?
    var scrollBehavior: CSSScrollBehavior?
    var containerType: CSSContainerType?
    var contentVisibility: CSSContentVisibility?
    var userSelect: CSSUserSelect?
    var marginTrim: CSSMarginTrim?

    var opacity: Double?
    var zIndex: CSSZIndex?
    var order: Int32?
    var backgroundColor: CSSColorValue?

    // Per-element cascade metadata (non-inherited)
    var dependentColor: String?
    var declaredFontSize: String?
    var hasViewportNumbers = false

    // Optional sub-records (`nil` when empty)
    var spacing: SpacingStorage?
    var sizing: SizingStorage?
    var border: BorderStorage?

    var typedCount: UInt8 = 0
    var stackingExtrasCount: UInt8 = 0
    var borderRadiusCount: UInt8 = 0
    var containerRelativeCount: UInt16 = 0
    /// Bitmask of typed non-inherited core slots currently backed by a raw string in `extras`.
    var fallbackMask: UInt64 = 0
    /// Presence bitmask for hot untyped non-inherited property groups in `extras`.
    var extraFlags: UInt16 = 0

    static let flagCounter: UInt16 = 1 << 0
    static let flagTransform: UInt16 = 1 << 1
    static let flagFilter: UInt16 = 1 << 2
    static let flagBackdropFilter: UInt16 = 1 << 3
    static let flagTextDecoration: UInt16 = 1 << 4
    static let flagContainIntrinsic: UInt16 = 1 << 5

    private static func extraFlag(for name: String) -> UInt16 {
        switch name {
        case "counter-reset", "counter-increment", "counter-set": return flagCounter
        case "transform", "translate", "rotate", "scale", "perspective", "offset-path":
            return flagTransform
        case "filter": return flagFilter
        case "backdrop-filter": return flagBackdropFilter
        case "text-decoration-line": return flagTextDecoration
        case "contain-intrinsic-width", "contain-intrinsic-inline-size",
            "contain-intrinsic-height", "contain-intrinsic-block-size",
            "contain-intrinsic-size":
            return flagContainIntrinsic
        default: return 0
        }
    }

    var extras: [String: String] = [:]

    @inline(__always)
    func hasFallback(_ slot: StylePropertySlot) -> Bool {
        (fallbackMask & slot.nonInheritedFallbackBit) != 0
    }

    @inline(__always)
    func hasExtraFlag(_ flag: UInt16) -> Bool {
        (extraFlags & flag) != 0
    }

    private func recomputeExtraFlags() {
        var flags: UInt16 = 0
        for key in extras.keys {
            flags |= Self.extraFlag(for: key)
        }
        extraFlags = flags
    }

    var isEmpty: Bool {
        typedCount == 0 && spacing == nil && sizing == nil && border == nil && extras.isEmpty
    }

    var hasStackingProperty: Bool {
        zIndex != nil || opacity != nil || transformStyle != nil || mixBlendMode != nil
            || isolation != nil || contentVisibility != nil || stackingExtrasCount > 0
    }

    var hasBorderRadius: Bool { borderRadiusCount > 0 }

    func copy() -> NonInheritedStorage {
        let clone = NonInheritedStorage()
        clone.display = display
        clone.position = position
        clone.overflowX = overflowX
        clone.overflowY = overflowY
        clone.floatSide = floatSide
        clone.clearSide = clearSide
        clone.boxSizing = boxSizing
        clone.unicodeBidi = unicodeBidi
        clone.flexDirection = flexDirection
        clone.flexWrap = flexWrap
        clone.textOverflow = textOverflow
        clone.verticalAlignKeyword = verticalAlignKeyword
        clone.borderCollapse = borderCollapse
        clone.tableLayout = tableLayout
        clone.objectFit = objectFit
        clone.isolation = isolation
        clone.mixBlendMode = mixBlendMode
        clone.transformStyle = transformStyle
        clone.backfaceVisibility = backfaceVisibility
        clone.boxDecorationBreak = boxDecorationBreak
        clone.maskMode = maskMode
        clone.backgroundAttachment = backgroundAttachment
        clone.backgroundClip = backgroundClip
        clone.backgroundOrigin = backgroundOrigin
        clone.outlineStyle = outlineStyle
        clone.vectorEffect = vectorEffect
        clone.appearance = appearance
        clone.webkitAppearance = webkitAppearance
        clone.resize = resize
        clone.scrollBehavior = scrollBehavior
        clone.containerType = containerType
        clone.contentVisibility = contentVisibility
        clone.userSelect = userSelect
        clone.marginTrim = marginTrim
        clone.opacity = opacity
        clone.zIndex = zIndex
        clone.order = order
        clone.backgroundColor = backgroundColor
        clone.dependentColor = dependentColor
        clone.declaredFontSize = declaredFontSize
        clone.hasViewportNumbers = hasViewportNumbers
        clone.spacing = spacing
        clone.sizing = sizing
        clone.border = border
        clone.typedCount = typedCount
        clone.stackingExtrasCount = stackingExtrasCount
        clone.borderRadiusCount = borderRadiusCount
        clone.containerRelativeCount = containerRelativeCount
        clone.fallbackMask = fallbackMask
        clone.extraFlags = extraFlags
        clone.extras = extras
        return clone
    }

    @inline(__always)
    func assign<T>(_ slot: inout T?, _ value: T?) {
        if slot == nil, value != nil {
            typedCount &+= 1
        } else if slot != nil, value == nil {
            typedCount &-= 1
        }
        slot = value
    }

    func ensureUniqueSpacing() -> SpacingStorage {
        if isKnownUniquelyReferenced(&spacing), let existing = spacing {
            return existing
        }
        if let existing = spacing {
            let clone = existing.copy()
            spacing = clone
            return clone
        }
        let fresh = SpacingStorage()
        spacing = fresh
        return fresh
    }

    func ensureUniqueSizing() -> SizingStorage {
        if isKnownUniquelyReferenced(&sizing), let existing = sizing {
            return existing
        }
        if let existing = sizing {
            let clone = existing.copy()
            sizing = clone
            return clone
        }
        let fresh = SizingStorage()
        sizing = fresh
        return fresh
    }

    func ensureUniqueBorder() -> BorderStorage {
        if isKnownUniquelyReferenced(&border), let existing = border {
            return existing
        }
        if let existing = border {
            let clone = existing.copy()
            border = clone
            return clone
        }
        let fresh = BorderStorage()
        border = fresh
        return fresh
    }

    func setExtra(_ name: String, _ newValue: String?) {
        let oldValue = extras[name]
        guard oldValue != newValue else { return }
        if let oldValue {
            if stackingPropertyNames.contains(name) { stackingExtrasCount &-= 1 }
            if borderRadiusNames.contains(name) { borderRadiusCount &-= 1 }
            if isContainerRelative(oldValue) { containerRelativeCount &-= 1 }
        }
        if let newValue {
            if stackingPropertyNames.contains(name) { stackingExtrasCount &+= 1 }
            if borderRadiusNames.contains(name) { borderRadiusCount &+= 1 }
            if isContainerRelative(newValue) { containerRelativeCount &+= 1 }
        }
        extras[name] = newValue
        let bit = StylePropertySlot.classify(name).nonInheritedFallbackBit
        if bit != 0 {
            if newValue != nil {
                fallbackMask |= bit
            } else {
                fallbackMask &= ~bit
            }
        }
        let flag = Self.extraFlag(for: name)
        if flag != 0 {
            if newValue != nil {
                extraFlags |= flag
            } else {
                recomputeExtraFlags()
            }
        }
    }

    static func == (lhs: NonInheritedStorage, rhs: NonInheritedStorage) -> Bool {
        if lhs === rhs { return true }
        return lhs.typedCount == rhs.typedCount
            && lhs.hasViewportNumbers == rhs.hasViewportNumbers
            && lhs.display == rhs.display
            && lhs.position == rhs.position
            && lhs.overflowX == rhs.overflowX
            && lhs.overflowY == rhs.overflowY
            && lhs.floatSide == rhs.floatSide
            && lhs.clearSide == rhs.clearSide
            && lhs.boxSizing == rhs.boxSizing
            && lhs.unicodeBidi == rhs.unicodeBidi
            && lhs.flexDirection == rhs.flexDirection
            && lhs.flexWrap == rhs.flexWrap
            && lhs.textOverflow == rhs.textOverflow
            && lhs.verticalAlignKeyword == rhs.verticalAlignKeyword
            && lhs.borderCollapse == rhs.borderCollapse
            && lhs.tableLayout == rhs.tableLayout
            && lhs.objectFit == rhs.objectFit
            && lhs.isolation == rhs.isolation
            && lhs.mixBlendMode == rhs.mixBlendMode
            && lhs.transformStyle == rhs.transformStyle
            && lhs.backfaceVisibility == rhs.backfaceVisibility
            && lhs.boxDecorationBreak == rhs.boxDecorationBreak
            && lhs.maskMode == rhs.maskMode
            && lhs.backgroundAttachment == rhs.backgroundAttachment
            && lhs.backgroundClip == rhs.backgroundClip
            && lhs.backgroundOrigin == rhs.backgroundOrigin
            && lhs.outlineStyle == rhs.outlineStyle
            && lhs.vectorEffect == rhs.vectorEffect
            && lhs.appearance == rhs.appearance
            && lhs.webkitAppearance == rhs.webkitAppearance
            && lhs.resize == rhs.resize
            && lhs.scrollBehavior == rhs.scrollBehavior
            && lhs.containerType == rhs.containerType
            && lhs.contentVisibility == rhs.contentVisibility
            && lhs.userSelect == rhs.userSelect
            && lhs.marginTrim == rhs.marginTrim
            && lhs.opacity == rhs.opacity
            && lhs.zIndex == rhs.zIndex
            && lhs.order == rhs.order
            && lhs.backgroundColor == rhs.backgroundColor
            && lhs.dependentColor == rhs.dependentColor
            && lhs.declaredFontSize == rhs.declaredFontSize
            && lhs.spacing == rhs.spacing
            && lhs.sizing == rhs.sizing
            && lhs.border == rhs.border
            && lhs.extras == rhs.extras
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typedCount)
        hasher.combine(hasViewportNumbers)
        hasher.combine(display)
        hasher.combine(position)
        hasher.combine(overflowX)
        hasher.combine(overflowY)
        hasher.combine(floatSide)
        hasher.combine(clearSide)
        hasher.combine(boxSizing)
        hasher.combine(unicodeBidi)
        hasher.combine(flexDirection)
        hasher.combine(flexWrap)
        hasher.combine(textOverflow)
        hasher.combine(verticalAlignKeyword)
        hasher.combine(borderCollapse)
        hasher.combine(tableLayout)
        hasher.combine(objectFit)
        hasher.combine(isolation)
        hasher.combine(mixBlendMode)
        hasher.combine(transformStyle)
        hasher.combine(backfaceVisibility)
        hasher.combine(boxDecorationBreak)
        hasher.combine(maskMode)
        hasher.combine(backgroundAttachment)
        hasher.combine(backgroundClip)
        hasher.combine(backgroundOrigin)
        hasher.combine(outlineStyle)
        hasher.combine(vectorEffect)
        hasher.combine(appearance)
        hasher.combine(webkitAppearance)
        hasher.combine(resize)
        hasher.combine(scrollBehavior)
        hasher.combine(containerType)
        hasher.combine(contentVisibility)
        hasher.combine(userSelect)
        hasher.combine(marginTrim)
        hasher.combine(opacity)
        hasher.combine(zIndex)
        hasher.combine(order)
        hasher.combine(backgroundColor)
        hasher.combine(dependentColor)
        hasher.combine(declaredFontSize)
        hasher.combine(spacing)
        hasher.combine(sizing)
        hasher.combine(border)
        hasher.combine(extras)
    }
}

// MARK: - Style Deduplication Pool

/// Deduplicates identical `InheritedStorage`, `NonInheritedStorage`, and nested box sub-records
/// across elements during a layout tree build or style resolution pass.
///
/// Single-threaded and short-lived (cleared at the end of a tree build), so it requires no locking
/// and holds no memory after the tree is built while leaving live boxes sharing identical sub-records.
package final class StylePool {
    private static let maxEntries = 4096

    private var inheritedPool = Set<InheritedStorage>()
    private var inheritedSeen = Set<ObjectIdentifier>()

    private var nonInheritedPool = Set<NonInheritedStorage>()
    private var nonInheritedSeen = Set<ObjectIdentifier>()

    private var spacingPool = Set<SpacingStorage>()
    private var spacingSeen = Set<ObjectIdentifier>()

    private var sizingPool = Set<SizingStorage>()
    private var sizingSeen = Set<ObjectIdentifier>()

    private var borderPool = Set<BorderStorage>()
    private var borderSeen = Set<ObjectIdentifier>()

    package init() {}

    package func clear() {
        inheritedPool.removeAll(keepingCapacity: false)
        inheritedSeen.removeAll(keepingCapacity: false)
        nonInheritedPool.removeAll(keepingCapacity: false)
        nonInheritedSeen.removeAll(keepingCapacity: false)
        spacingPool.removeAll(keepingCapacity: false)
        spacingSeen.removeAll(keepingCapacity: false)
        sizingPool.removeAll(keepingCapacity: false)
        sizingSeen.removeAll(keepingCapacity: false)
        borderPool.removeAll(keepingCapacity: false)
        borderSeen.removeAll(keepingCapacity: false)
    }

    func intern(_ storage: InheritedStorage) -> InheritedStorage {
        if storage === InheritedStorage.empty { return storage }
        let id = ObjectIdentifier(storage)
        if inheritedSeen.contains(id) { return storage }
        if let existing = inheritedPool.firstIndex(of: storage) {
            return inheritedPool[existing]
        }
        if inheritedPool.count < Self.maxEntries {
            inheritedPool.insert(storage)
            inheritedSeen.insert(id)
        }
        return storage
    }

    func intern(_ storage: inout NonInheritedStorage) {
        if storage === NonInheritedStorage.empty || storage === NonInheritedStorage.displayBlock
            || storage === NonInheritedStorage.displayInline || storage === NonInheritedStorage.displayNone
            || storage === NonInheritedStorage.displayListItem || storage === NonInheritedStorage.displayFlex
            || storage === NonInheritedStorage.displayInlineBlock
            || storage === NonInheritedStorage.displayTableRow
            || storage === NonInheritedStorage.displayTableCell
        {
            return
        }
        let id = ObjectIdentifier(storage)
        if nonInheritedSeen.contains(id) { return }
        if let existing = nonInheritedPool.firstIndex(of: storage) {
            storage = nonInheritedPool[existing]
            return
        }
        // Intern nested sub-records before inserting (only when uniquely referenced to uphold CoW).
        if isKnownUniquelyReferenced(&storage) {
            if let s = storage.spacing {
                let interned = internSpacing(s)
                if interned !== s { storage.spacing = interned }
            }
            if let s = storage.sizing {
                let interned = internSizing(s)
                if interned !== s { storage.sizing = interned }
            }
            if let b = storage.border {
                let interned = internBorder(b)
                if interned !== b { storage.border = interned }
            }
        }
        if nonInheritedPool.count < Self.maxEntries {
            nonInheritedPool.insert(storage)
            nonInheritedSeen.insert(id)
        }
    }

    private func internSpacing(_ storage: SpacingStorage) -> SpacingStorage {
        let id = ObjectIdentifier(storage)
        if spacingSeen.contains(id) { return storage }
        if let existing = spacingPool.firstIndex(of: storage) {
            return spacingPool[existing]
        }
        if spacingPool.count < Self.maxEntries {
            spacingPool.insert(storage)
            spacingSeen.insert(id)
        }
        return storage
    }

    private func internSizing(_ storage: SizingStorage) -> SizingStorage {
        let id = ObjectIdentifier(storage)
        if sizingSeen.contains(id) { return storage }
        if let existing = sizingPool.firstIndex(of: storage) {
            return sizingPool[existing]
        }
        if sizingPool.count < Self.maxEntries {
            sizingPool.insert(storage)
            sizingSeen.insert(id)
        }
        return storage
    }

    private func internBorder(_ storage: BorderStorage) -> BorderStorage {
        let id = ObjectIdentifier(storage)
        if borderSeen.contains(id) { return storage }
        if let existing = borderPool.firstIndex(of: storage) {
            return borderPool[existing]
        }
        if borderPool.count < Self.maxEntries {
            borderPool.insert(storage)
            borderSeen.insert(id)
        }
        return storage
    }
}
