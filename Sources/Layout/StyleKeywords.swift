import CSS
import CoreGraphics
import DOM
import Foundation

/// Immutable per-attempt overrides used by CSS Anchor Positioning (`position-area`,
/// `anchor()`, `anchor-size()`, and `position-try-fallbacks`) so layout never
/// mutates `box.style`.
struct AnchorLayoutOverride: Sendable, Equatable {
    let area: CGRect?
    let properties: [String: String?]

    init(area: CGRect? = nil, properties: [String: String?] = [:]) {
        self.area = area
        self.properties = properties
    }

    /// Returns the overridden value when the key is present (an explicit `nil` entry
    /// suppresses `style[property]`), otherwise falls back to `style[property]`.
    func value(for property: String, in style: ComputedStyle) -> String? {
        if let entry = properties[property] {
            return entry
        }
        return style[property]
    }

    func string(for property: String, in style: ComputedStyle) -> String {
        value(for: property, in: style) ?? ""
    }
}

typealias Display = CSSDisplay
typealias TextDirection = CSSTextDirection
typealias WritingMode = CSSWritingMode
typealias Visibility = CSSVisibility
typealias OverflowMode = CSSOverflowMode
typealias FloatSide = CSSFloatSide
typealias ClearSide = CSSClearSide
typealias PointerEvents = CSSPointerEvents
typealias BoxSizing = CSSBoxSizing
typealias TextAlign = CSSTextAlign
typealias WhiteSpaceCollapse = CSSWhiteSpaceCollapse
typealias TextWrapMode = CSSTextWrapMode
typealias UnicodeBidi = CSSUnicodeBidi
typealias FlexDirection = CSSFlexDirection
typealias FlexWrap = CSSFlexWrap
typealias TextOverflowKind = CSSTextOverflow
typealias WordBreak = CSSWordBreak
typealias OverflowWrap = CSSOverflowWrap
typealias VerticalAlignKeyword = CSSVerticalAlignKeyword
typealias BorderCollapse = CSSBorderCollapse
typealias CaptionSide = CSSCaptionSide
typealias TableLayout = CSSTableLayout
typealias EmptyCells = CSSEmptyCells
typealias ListStylePosition = CSSListStylePosition
typealias RubyAlign = CSSRubyAlign
typealias RubyPosition = CSSRubyPosition
typealias ObjectFit = CSSObjectFit
typealias ImageRendering = CSSImageRendering
typealias ImageOrientation = CSSImageOrientation
typealias Isolation = CSSIsolation
typealias MixBlendMode = CSSMixBlendMode
typealias TransformStyle = CSSTransformStyle
typealias BackfaceVisibility = CSSBackfaceVisibility
typealias BoxDecorationBreak = CSSBoxDecorationBreak
typealias MaskMode = CSSMaskMode
typealias BackgroundAttachment = CSSBackgroundAttachment
typealias BackgroundBox = CSSBackgroundBox
typealias FillRule = CSSFillRule
typealias VectorEffect = CSSVectorEffect
typealias Appearance = CSSAppearance
typealias ResizeMode = CSSResizeMode
typealias ScrollBehavior = CSSScrollBehavior
typealias ContainerType = CSSContainerType

/// CSS Text 3 `text-transform`: `none | [capitalize | uppercase | lowercase] || full-width || full-size-kana`.
struct TextTransformKind: Sendable, Equatable {
    enum CaseTransform: Sendable, Equatable {
        case none
        case capitalize
        case uppercase
        case lowercase
    }

    let caseTransform: CaseTransform
    let fullWidth: Bool
    let fullSizeKana: Bool

    static let none = Self(caseTransform: .none, fullWidth: false, fullSizeKana: false)

    var isCapitalize: Bool { caseTransform == .capitalize }
    var isNone: Bool { caseTransform == .none && !fullWidth && !fullSizeKana }

    init(caseTransform: CaseTransform = .none, fullWidth: Bool = false, fullSizeKana: Bool = false) {
        self.caseTransform = caseTransform
        self.fullWidth = fullWidth
        self.fullSizeKana = fullSizeKana
    }

    init(_ token: CSSTextTransform) {
        switch token {
        case .none: self = .none
        case .capitalize: self = Self(caseTransform: .capitalize)
        case .uppercase: self = Self(caseTransform: .uppercase)
        case .lowercase: self = Self(caseTransform: .lowercase)
        case .fullWidth: self = Self(fullWidth: true)
        case .fullSizeKana: self = Self(fullSizeKana: true)
        }
    }

    init(_ raw: String) {
        var caseTransform: CaseTransform = .none
        var fullWidth = false
        var fullSizeKana = false
        for token in raw.split(whereSeparator: \.isWhitespace) {
            switch normalizeCSSKeyword(String(token)) {
            case "none":
                self = .none
                return
            case "capitalize": caseTransform = .capitalize
            case "uppercase": caseTransform = .uppercase
            case "lowercase": caseTransform = .lowercase
            case "full-width": fullWidth = true
            case "full-size-kana": fullSizeKana = true
            default: break
            }
        }
        self.caseTransform = caseTransform
        self.fullWidth = fullWidth
        self.fullSizeKana = fullSizeKana
    }
}

/// CSS Color Adjustment 1 `color-scheme` token.
enum ColorSchemeKeyword: Sendable, Equatable {
    case normal
    case light
    case dark
    case only

    init(_ raw: String) {
        switch normalizeCSSKeyword(raw) {
        case "light": self = .light
        case "dark": self = .dark
        case "only": self = .only
        default: self = .normal
        }
    }
}

/// The physical margin edges that a block container's `margin-trim` removes from a child.
struct TrimmedEdges: OptionSet, Sendable, Equatable {
    let rawValue: UInt8
    static let top = TrimmedEdges(rawValue: 1 << 0)
    static let right = TrimmedEdges(rawValue: 1 << 1)
    static let bottom = TrimmedEdges(rawValue: 1 << 2)
    static let left = TrimmedEdges(rawValue: 1 << 3)
}

extension ComputedStyle {
    var marginTrimKind: CSSMarginTrim { marginTrimValue }
    var displayKind: Display { displayValue }
    var directionKind: TextDirection { directionValue }
    var writingModeKind: WritingMode { writingModeValue }
    var visibilityKind: Visibility { visibilityValue }
    var overflowXMode: OverflowMode { overflowXValue }
    var overflowYMode: OverflowMode { overflowYValue }
    var floatSideKind: FloatSide { floatSideValue }
    var clearSideKind: ClearSide { clearSideValue }
    var pointerEventsKind: PointerEvents { pointerEventsValue }
    var boxSizingKind: BoxSizing { boxSizingValue }
    var textAlignKind: TextAlign { textAlignValue }
    var whiteSpaceCollapseKind: WhiteSpaceCollapse { whiteSpaceCollapseValue }
    var textWrapModeKind: TextWrapMode { textWrapModeValue }
    var unicodeBidiKind: UnicodeBidi { unicodeBidiValue }
    var flexDirectionKind: FlexDirection { flexDirectionValue }
    var flexWrapKind: FlexWrap { flexWrapValue }
    var textTransformKind: TextTransformKind {
        if let token = textTransformToken { return TextTransformKind(token) }
        if let raw = textTransformExtra { return TextTransformKind(raw) }
        return .none
    }
    var textOverflowKind: TextOverflowKind { textOverflowValue }
    var wordBreakKind: WordBreak { wordBreakValue }
    var overflowWrapKind: OverflowWrap { overflowWrapValue }
    var verticalAlignKind: VerticalAlignKeyword { verticalAlignKeywordValue }
    var borderCollapseKind: BorderCollapse { borderCollapseValue }
    var captionSideKind: CaptionSide { captionSideValue }
    var tableLayoutKind: TableLayout { tableLayoutValue }
    var emptyCellsKind: EmptyCells { emptyCellsValue }
    var listStylePositionKind: ListStylePosition { listStylePositionValue }
    var rubyAlignKind: RubyAlign { rubyAlignValue }
    var rubyPositionKind: RubyPosition { rubyPositionValue }
    var objectFitKind: ObjectFit { objectFitValue }
    var imageRenderingKind: ImageRendering { imageRenderingValue }
    var imageOrientationKind: ImageOrientation { imageOrientationValue }
    var isolationKind: Isolation { isolationValue }
    var mixBlendModeKind: MixBlendMode { mixBlendModeValue }
    var transformStyleKind: TransformStyle { transformStyleValue }
    var backfaceVisibilityKind: BackfaceVisibility { backfaceVisibilityValue }
    var boxDecorationBreakKind: BoxDecorationBreak { boxDecorationBreakValue }
    var maskModeKind: MaskMode { maskModeValue }
    var backgroundAttachmentKind: BackgroundAttachment { backgroundAttachmentValue }
    var backgroundClipKind: BackgroundBox { backgroundClipValue }
    var backgroundOriginKind: BackgroundBox { backgroundOriginValue }
    var fillRuleKind: FillRule { fillRuleValue }
    var vectorEffectKind: VectorEffect { vectorEffectValue }
    var appearanceKind: Appearance { appearanceValue }
    var webkitAppearanceKind: Appearance { webkitAppearanceValue }
    var resizeModeKind: ResizeMode { resizeModeValue }
    var scrollBehaviorKind: ScrollBehavior { scrollBehaviorValue }
    var containerTypeKind: ContainerType { containerTypeValue }
}

extension Box {
    func blockifyDisplay() {
        let current = displayKind
        let blockified = current.blockified
        if blockified != current {
            displayKind = blockified
        }
    }

    var directionKind: TextDirection { style.directionKind }
    var writingModeKind: WritingMode { style.writingModeKind }
    var visibilityKind: Visibility { style.visibilityKind }
    var overflowXMode: OverflowMode { style.overflowXMode }
    var overflowYMode: OverflowMode { style.overflowYMode }
    var floatSideKind: FloatSide { style.floatSideKind }
    var clearSideKind: ClearSide { style.clearSideKind }
    var pointerEventsKind: PointerEvents { style.pointerEventsKind }
    var boxSizingKind: BoxSizing { style.boxSizingKind }
    var textAlignKind: TextAlign { style.textAlignKind }
    var whiteSpaceCollapseKind: WhiteSpaceCollapse { style.whiteSpaceCollapseKind }
    var textWrapModeKind: TextWrapMode { style.textWrapModeKind }
    var unicodeBidiKind: UnicodeBidi { style.unicodeBidiKind }
    var flexDirectionKind: FlexDirection { style.flexDirectionKind }
    var flexWrapKind: FlexWrap { style.flexWrapKind }
    var textTransformKind: TextTransformKind { style.textTransformKind }
    var textOverflowKind: TextOverflowKind { style.textOverflowKind }
    var wordBreakKind: WordBreak { style.wordBreakKind }
    var overflowWrapKind: OverflowWrap { style.overflowWrapKind }
    var verticalAlignKind: VerticalAlignKeyword { style.verticalAlignKind }
    var borderCollapseKind: BorderCollapse { style.borderCollapseKind }
    var captionSideKind: CaptionSide { style.captionSideKind }
    var tableLayoutKind: TableLayout { style.tableLayoutKind }
    var emptyCellsKind: EmptyCells { style.emptyCellsKind }
    var listStylePositionKind: ListStylePosition { style.listStylePositionKind }
    var rubyAlignKind: RubyAlign { style.rubyAlignKind }
    var rubyPositionKind: RubyPosition { style.rubyPositionKind }
    var objectFitKind: ObjectFit { style.objectFitKind }
    var imageRenderingKind: ImageRendering { style.imageRenderingKind }
    var imageOrientationKind: ImageOrientation { style.imageOrientationKind }
    var isolationKind: Isolation { style.isolationKind }
    var mixBlendModeKind: MixBlendMode { style.mixBlendModeKind }
    var transformStyleKind: TransformStyle { style.transformStyleKind }
    var backfaceVisibilityKind: BackfaceVisibility { style.backfaceVisibilityKind }
    var boxDecorationBreakKind: BoxDecorationBreak { style.boxDecorationBreakKind }
    var maskModeKind: MaskMode { style.maskModeKind }
    var backgroundAttachmentKind: BackgroundAttachment { style.backgroundAttachmentKind }
    var backgroundClipKind: BackgroundBox { style.backgroundClipKind }
    var backgroundOriginKind: BackgroundBox { style.backgroundOriginKind }
    var fillRuleKind: FillRule { style.fillRuleKind }
    var vectorEffectKind: VectorEffect { style.vectorEffectKind }
    var appearanceKind: Appearance { style.appearanceKind }
    var webkitAppearanceKind: Appearance { style.webkitAppearanceKind }
    var resizeModeKind: ResizeMode { style.resizeModeKind }
    var scrollBehaviorKind: ScrollBehavior { style.scrollBehaviorKind }
    var containerTypeKind: ContainerType { style.containerTypeKind }
}
