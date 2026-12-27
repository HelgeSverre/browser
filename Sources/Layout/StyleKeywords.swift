import CSS
import CoreGraphics
import DOM
import Foundation

/// Normalizes a CSS keyword without allocating when it is already trimmed lowercase ASCII.
private func normalizeKeyword(_ raw: String) -> String {
    let utf8 = raw.utf8
    guard let first = utf8.first, let last = utf8.last else { return "" }
    let needsTrim = first <= 0x20 || last <= 0x20 || first >= 0x80 || last >= 0x80
    let needsCase = utf8.contains { ($0 >= 0x41 && $0 <= 0x5A) || $0 >= 0x80 }
    if !needsTrim && !needsCase {
        return raw
    }
    let trimmed = needsTrim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
    if trimmed.utf8.contains(where: { $0 >= 0x80 }) {
        return trimmed.lowercased()
    }
    return trimmed.asciiLowercased
}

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

/// CSS Display 3 keyword representation for layout and formatting checks.
enum Display: Sendable, Equatable {
    case none
    case contents
    case block
    case flowRoot
    case inline
    case inlineBlock
    case flex
    case inlineFlex
    case grid
    case inlineGrid
    case table
    case inlineTable
    case tableRow
    case tableRowGroup
    case tableHeaderGroup
    case tableFooterGroup
    case tableColumn
    case tableColumnGroup
    case tableCell
    case tableCaption
    case listItem
    case ruby
    case rubyBase
    case rubyText
    case rubyBaseContainer
    case rubyTextContainer
    case webkitBox
    case webkitInlineBox
    case other

    init(_ raw: String?) {
        guard let raw else {
            self = .inline
            return
        }
        self.init(raw)
    }

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "none": self = .none
        case "contents": self = .contents
        case "block": self = .block
        case "flow-root": self = .flowRoot
        case "inline": self = .inline
        case "inline-block": self = .inlineBlock
        case "flex": self = .flex
        case "inline-flex": self = .inlineFlex
        case "grid": self = .grid
        case "inline-grid": self = .inlineGrid
        case "table": self = .table
        case "inline-table": self = .inlineTable
        case "table-row": self = .tableRow
        case "table-row-group": self = .tableRowGroup
        case "table-header-group": self = .tableHeaderGroup
        case "table-footer-group": self = .tableFooterGroup
        case "table-column": self = .tableColumn
        case "table-column-group": self = .tableColumnGroup
        case "table-cell": self = .tableCell
        case "table-caption": self = .tableCaption
        case "list-item": self = .listItem
        case "ruby": self = .ruby
        case "ruby-base": self = .rubyBase
        case "ruby-text": self = .rubyText
        case "ruby-base-container": self = .rubyBaseContainer
        case "ruby-text-container": self = .rubyTextContainer
        case "-webkit-box": self = .webkitBox
        case "-webkit-inline-box": self = .webkitInlineBox
        default: self = .other
        }
    }

    var rawKeyword: String {
        switch self {
        case .none: "none"
        case .contents: "contents"
        case .block: "block"
        case .flowRoot: "flow-root"
        case .inline: "inline"
        case .inlineBlock: "inline-block"
        case .flex: "flex"
        case .inlineFlex: "inline-flex"
        case .grid: "grid"
        case .inlineGrid: "inline-grid"
        case .table: "table"
        case .inlineTable: "inline-table"
        case .tableRow: "table-row"
        case .tableRowGroup: "table-row-group"
        case .tableHeaderGroup: "table-header-group"
        case .tableFooterGroup: "table-footer-group"
        case .tableColumn: "table-column"
        case .tableColumnGroup: "table-column-group"
        case .tableCell: "table-cell"
        case .tableCaption: "table-caption"
        case .listItem: "list-item"
        case .ruby: "ruby"
        case .rubyBase: "ruby-base"
        case .rubyText: "ruby-text"
        case .rubyBaseContainer: "ruby-base-container"
        case .rubyTextContainer: "ruby-text-container"
        case .webkitBox: "-webkit-box"
        case .webkitInlineBox: "-webkit-inline-box"
        case .other: "inline"
        }
    }

    var isNone: Bool { self == .none }
    var isContents: Bool { self == .contents }
    var isFlex: Bool { self == .flex || self == .inlineFlex }
    var isGrid: Bool { self == .grid || self == .inlineGrid }
    var isTable: Bool { self == .table || self == .inlineTable }

    var isTablePart: Bool {
        switch self {
        case .tableRow, .tableRowGroup, .tableHeaderGroup, .tableFooterGroup,
            .tableColumn, .tableColumnGroup, .tableCell, .tableCaption:
            true
        default:
            false
        }
    }

    var isInlineLevel: Bool {
        switch self {
        case .inline, .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable, .ruby, .webkitInlineBox:
            true
        default:
            false
        }
    }

    /// True for atomic `inline-*` outer display keywords (`inline-block`, `inline-flex`, `inline-grid`, `inline-table`).
    var isInlinePrefixed: Bool {
        switch self {
        case .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable:
            true
        default:
            false
        }
    }

    var isBlockAlignableContainer: Bool {
        switch self {
        case .block, .flowRoot, .inlineBlock, .listItem:
            true
        default:
            false
        }
    }

    var isRuby: Bool {
        switch self {
        case .ruby, .rubyBase, .rubyText, .rubyBaseContainer, .rubyTextContainer:
            true
        default:
            false
        }
    }

    /// Outer-display blockification used by floats (CSS 2.2 §9.7 / Display 3 §2.7).
    var blockified: Display {
        switch self {
        case .inline: .block
        case .inlineTable: .table
        case .inlineFlex: .flex
        case .inlineGrid: .grid
        default: self
        }
    }
}

/// CSS Writing Modes 3 `direction`.
enum TextDirection: Sendable, Equatable {
    case ltr
    case rtl

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "rtl" ? .rtl : .ltr
    }

    var isRTL: Bool { self == .rtl }
}

/// CSS Writing Modes 3/4 `writing-mode`.
enum WritingMode: Sendable, Equatable {
    case horizontalTB
    case verticalRL
    case verticalLR
    case sidewaysRL
    case sidewaysLR

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "vertical-rl": self = .verticalRL
        case "vertical-lr": self = .verticalLR
        case "sideways-rl": self = .sidewaysRL
        case "sideways-lr": self = .sidewaysLR
        default: self = .horizontalTB
        }
    }

    var isVertical: Bool { self != .horizontalTB }
    var isBlockRightToLeft: Bool { self == .verticalRL || self == .sidewaysRL }
    var isSidewaysLR: Bool { self == .sidewaysLR }
}

/// CSS 2.2 `visibility`.
enum Visibility: Sendable, Equatable {
    case visible
    case hidden
    case collapse

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "hidden": self = .hidden
        case "collapse": self = .collapse
        default: self = .visible
        }
    }

    var isHidden: Bool { self == .hidden || self == .collapse }
}

/// CSS Overflow 3 `overflow-x` / `overflow-y`.
enum OverflowMode: Sendable, Equatable {
    case visible
    case hidden
    case clip
    case scroll
    case auto

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "hidden": self = .hidden
        case "clip": self = .clip
        case "scroll": self = .scroll
        case "auto": self = .auto
        default: self = .visible
        }
    }

    var clips: Bool { self != .visible }
    var scrolls: Bool { self == .auto || self == .scroll }
    var isScrollContainerAxis: Bool { self == .auto || self == .scroll || self == .hidden }
}

/// CSS Logical / 2.2 `float`.
enum FloatSide: Sendable, Equatable {
    case none
    case left
    case right
    case inlineStart
    case inlineEnd

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "left": self = .left
        case "right": self = .right
        case "inline-start": self = .inlineStart
        case "inline-end": self = .inlineEnd
        default: self = .none
        }
    }

    var isFloating: Bool { self != .none }
}

/// CSS Logical / 2.2 `clear`.
enum ClearSide: Sendable, Equatable {
    case none
    case left
    case right
    case both
    case inlineStart
    case inlineEnd

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "left": self = .left
        case "right": self = .right
        case "both": self = .both
        case "inline-start": self = .inlineStart
        case "inline-end": self = .inlineEnd
        default: self = .none
        }
    }
}

/// CSS UI / SVG `pointer-events`.
enum PointerEvents: Sendable, Equatable {
    case auto
    case none
    case visiblePainted
    case visibleFill
    case visibleStroke
    case visible
    case painted
    case fill
    case stroke
    case all
    case boundingBox

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "none": self = .none
        case "visiblepainted": self = .visiblePainted
        case "visiblefill": self = .visibleFill
        case "visiblestroke": self = .visibleStroke
        case "visible": self = .visible
        case "painted": self = .painted
        case "fill": self = .fill
        case "stroke": self = .stroke
        case "all": self = .all
        case "bounding-box": self = .boundingBox
        default: self = .auto
        }
    }

    var isNone: Bool { self == .none }
}

/// CSS Sizing 3 `box-sizing`.
enum BoxSizing: Sendable, Equatable {
    case contentBox
    case borderBox

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "border-box" ? .borderBox : .contentBox
    }

    var isBorderBox: Bool { self == .borderBox }
}

/// CSS Text 3 `text-align` / `text-align-last`.
enum TextAlign: Sendable, Equatable {
    case start
    case end
    case left
    case right
    case center
    case justify
    case matchParent
    case webkitLeft
    case webkitRight
    case webkitCenter

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "end": self = .end
        case "left": self = .left
        case "right": self = .right
        case "center": self = .center
        case "justify": self = .justify
        case "match-parent": self = .matchParent
        case "-webkit-left": self = .webkitLeft
        case "-webkit-right": self = .webkitRight
        case "-webkit-center": self = .webkitCenter
        default: self = .start
        }
    }
}

/// CSS Text 4 `white-space-collapse`.
enum WhiteSpaceCollapse: Sendable, Equatable {
    case collapse
    case preserve
    case preserveBreaks
    case preserveSpaces
    case breakSpaces

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "preserve": self = .preserve
        case "preserve-breaks": self = .preserveBreaks
        case "preserve-spaces": self = .preserveSpaces
        case "break-spaces": self = .breakSpaces
        default: self = .collapse
        }
    }
}

/// CSS Text 4 `text-wrap-mode`.
enum TextWrapMode: Sendable, Equatable {
    case wrap
    case nowrap

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "nowrap" ? .nowrap : .wrap
    }
}

/// CSS Writing Modes 3 `unicode-bidi`.
enum UnicodeBidi: Sendable, Equatable {
    case normal
    case embed
    case isolate
    case bidiOverride
    case isolateOverride
    case plaintext

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "embed": self = .embed
        case "isolate": self = .isolate
        case "bidi-override": self = .bidiOverride
        case "isolate-override": self = .isolateOverride
        case "plaintext": self = .plaintext
        default: self = .normal
        }
    }
}

/// CSS Flexbox 1 `flex-direction`.
enum FlexDirection: Sendable, Equatable {
    case row
    case rowReverse
    case column
    case columnReverse

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "row-reverse": self = .rowReverse
        case "column": self = .column
        case "column-reverse": self = .columnReverse
        default: self = .row
        }
    }

    var isColumn: Bool { self == .column || self == .columnReverse }
    var isReversed: Bool { self == .rowReverse || self == .columnReverse }
}

/// CSS Flexbox 1 `flex-wrap`.
enum FlexWrap: Sendable, Equatable {
    case nowrap
    case wrap
    case wrapReverse

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "wrap": self = .wrap
        case "wrap-reverse": self = .wrapReverse
        default: self = .nowrap
        }
    }

    var wraps: Bool { self != .nowrap }
    var isReversed: Bool { self == .wrapReverse }
}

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

    init(_ raw: String) {
        var caseTransform: CaseTransform = .none
        var fullWidth = false
        var fullSizeKana = false
        for token in raw.split(whereSeparator: \.isWhitespace) {
            switch normalizeKeyword(String(token)) {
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

/// CSS Overflow 3 `text-overflow`.
enum TextOverflowKind: Sendable, Equatable {
    case clip
    case ellipsis

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "ellipsis" ? .ellipsis : .clip
    }
}

/// CSS Text 3 `word-break`.
enum WordBreak: Sendable, Equatable {
    case normal
    case breakAll
    case keepAll
    case breakWord

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "break-all": self = .breakAll
        case "keep-all": self = .keepAll
        case "break-word": self = .breakWord
        default: self = .normal
        }
    }
}

/// CSS Text 3 `overflow-wrap`.
enum OverflowWrap: Sendable, Equatable {
    case normal
    case breakWord
    case anywhere

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "break-word": self = .breakWord
        case "anywhere": self = .anywhere
        default: self = .normal
        }
    }
}

/// CSS Inline 3 / 2.2 keyword forms of `vertical-align`.
enum VerticalAlignKeyword: Sendable, Equatable {
    case baseline
    case sub
    case `super`
    case top
    case textTop
    case middle
    case bottom
    case textBottom
    case other

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "", "baseline": self = .baseline
        case "sub": self = .sub
        case "super": self = .super
        case "top": self = .top
        case "text-top": self = .textTop
        case "middle": self = .middle
        case "bottom": self = .bottom
        case "text-bottom": self = .textBottom
        default: self = .other
        }
    }
}

/// CSS 2.2 `border-collapse`.
enum BorderCollapse: Sendable, Equatable {
    case separate
    case collapse

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "collapse" ? .collapse : .separate
    }
}

/// CSS 2.2 `caption-side`.
enum CaptionSide: Sendable, Equatable {
    case top
    case bottom

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "bottom" ? .bottom : .top
    }
}

/// CSS 2.2 `table-layout`.
enum TableLayout: Sendable, Equatable {
    case auto
    case fixed

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "fixed" ? .fixed : .auto
    }
}

/// CSS 2.2 `empty-cells`.
enum EmptyCells: Sendable, Equatable {
    case show
    case hide

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "hide" ? .hide : .show
    }
}

/// CSS Lists 3 `list-style-position`.
enum ListStylePosition: Sendable, Equatable {
    case outside
    case inside

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "inside" ? .inside : .outside
    }
}

/// CSS Ruby 1 `ruby-align`.
enum RubyAlign: Sendable, Equatable {
    case start
    case center
    case spaceBetween
    case spaceAround

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "start": self = .start
        case "center": self = .center
        case "space-between": self = .spaceBetween
        default: self = .spaceAround
        }
    }
}

/// CSS Ruby 1 `ruby-position`.
enum RubyPosition: Sendable, Equatable {
    case over
    case under

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "under" ? .under : .over
    }
}

/// CSS Images 3 `object-fit`.
enum ObjectFit: Sendable, Equatable {
    case fill
    case contain
    case cover
    case none
    case scaleDown

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "contain": self = .contain
        case "cover": self = .cover
        case "none": self = .none
        case "scale-down": self = .scaleDown
        default: self = .fill
        }
    }
}

/// CSS Images 3 `image-rendering`.
enum ImageRendering: Sendable, Equatable {
    case auto
    case smooth
    case highQuality
    case crispEdges
    case pixelated

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "smooth": self = .smooth
        case "high-quality": self = .highQuality
        case "crisp-edges", "optimizespeed": self = .crispEdges
        case "pixelated": self = .pixelated
        default: self = .auto
        }
    }
}

/// CSS Images 3 `image-orientation`.
enum ImageOrientation: Sendable, Equatable {
    case fromImage
    case none

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "none" ? .none : .fromImage
    }
}

/// CSS Compositing 1 `isolation`.
enum Isolation: Sendable, Equatable {
    case auto
    case isolate

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "isolate" ? .isolate : .auto
    }
}

/// CSS Compositing 1 `mix-blend-mode`.
enum MixBlendMode: Sendable, Equatable {
    case normal
    case multiply
    case screen
    case overlay
    case darken
    case lighten
    case colorDodge
    case colorBurn
    case hardLight
    case softLight
    case difference
    case exclusion
    case hue
    case saturation
    case color
    case luminosity
    case plusDarker
    case plusLighter

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "multiply": self = .multiply
        case "screen": self = .screen
        case "overlay": self = .overlay
        case "darken": self = .darken
        case "lighten": self = .lighten
        case "color-dodge": self = .colorDodge
        case "color-burn": self = .colorBurn
        case "hard-light": self = .hardLight
        case "soft-light": self = .softLight
        case "difference": self = .difference
        case "exclusion": self = .exclusion
        case "hue": self = .hue
        case "saturation": self = .saturation
        case "color": self = .color
        case "luminosity": self = .luminosity
        case "plus-darker": self = .plusDarker
        case "plus-lighter": self = .plusLighter
        default: self = .normal
        }
    }
}

/// CSS Transforms 2 `transform-style`.
enum TransformStyle: Sendable, Equatable {
    case flat
    case preserve3D

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "preserve-3d" ? .preserve3D : .flat
    }
}

/// CSS Transforms 2 `backface-visibility`.
enum BackfaceVisibility: Sendable, Equatable {
    case visible
    case hidden

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "hidden" ? .hidden : .visible
    }
}

/// CSS Fragmentation 3 `box-decoration-break`.
enum BoxDecorationBreak: Sendable, Equatable {
    case slice
    case clone

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "clone" ? .clone : .slice
    }
}

/// CSS Masking 1 `mask-mode`.
enum MaskMode: Sendable, Equatable {
    case matchSource
    case alpha
    case luminance

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "alpha": self = .alpha
        case "luminance": self = .luminance
        default: self = .matchSource
        }
    }
}

/// CSS Backgrounds 3 `background-attachment`.
enum BackgroundAttachment: Sendable, Equatable {
    case scroll
    case fixed
    case local

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "fixed": self = .fixed
        case "local": self = .local
        default: self = .scroll
        }
    }
}

/// CSS Backgrounds 3/4 `background-clip` / `background-origin`.
enum BackgroundBox: Sendable, Equatable {
    case borderBox
    case paddingBox
    case contentBox
    case text

    init(_ raw: String, default fallback: BackgroundBox = .borderBox) {
        switch normalizeKeyword(raw) {
        case "border-box": self = .borderBox
        case "padding-box": self = .paddingBox
        case "content-box": self = .contentBox
        case "text": self = .text
        default: self = fallback
        }
    }
}

/// SVG `fill-rule`.
enum FillRule: Sendable, Equatable {
    case nonzero
    case evenodd

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "evenodd" ? .evenodd : .nonzero
    }
}

/// SVG `vector-effect`.
enum VectorEffect: Sendable, Equatable {
    case none
    case nonScalingStroke

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "non-scaling-stroke" ? .nonScalingStroke : .none
    }
}

/// CSS UI 4 `appearance` / `-webkit-appearance`.
enum Appearance: Sendable, Equatable {
    case auto
    case none
    case other

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "", "auto": self = .auto
        case "none": self = .none
        default: self = .other
        }
    }
}

/// CSS Color Adjustment 1 `color-scheme` token.
enum ColorSchemeKeyword: Sendable, Equatable {
    case normal
    case light
    case dark
    case only

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "light": self = .light
        case "dark": self = .dark
        case "only": self = .only
        default: self = .normal
        }
    }
}

/// CSS UI 4 `resize`.
enum ResizeMode: Sendable, Equatable {
    case none
    case both
    case horizontal
    case vertical
    case block
    case inline

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "both": self = .both
        case "horizontal": self = .horizontal
        case "vertical": self = .vertical
        case "block": self = .block
        case "inline": self = .inline
        default: self = .none
        }
    }
}

/// CSSOM View `scroll-behavior`.
enum ScrollBehavior: Sendable, Equatable {
    case auto
    case smooth

    init(_ raw: String) {
        self = normalizeKeyword(raw) == "smooth" ? .smooth : .auto
    }
}

/// CSS Containment 3 `container-type`.
enum ContainerType: Sendable, Equatable {
    case normal
    case size
    case inlineSize

    init(_ raw: String) {
        switch normalizeKeyword(raw) {
        case "size": self = .size
        case "inline-size": self = .inlineSize
        default: self = .normal
        }
    }

    var isQueryContainer: Bool { self == .size || self == .inlineSize }
    var isSizeContainer: Bool { self == .size }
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
    var marginTrimKind: CSSMarginTrim { CSSMarginTrim(cssValue: self["margin-trim"] ?? "") ?? [] }
    var displayKind: Display { Display(self["display"]) }
    var directionKind: TextDirection { TextDirection(self["direction"] ?? "") }
    var writingModeKind: WritingMode { WritingMode(self["writing-mode"] ?? "") }
    var visibilityKind: Visibility { Visibility(self["visibility"] ?? "") }
    var overflowXMode: OverflowMode { OverflowMode(self["overflow-x"] ?? "") }
    var overflowYMode: OverflowMode { OverflowMode(self["overflow-y"] ?? "") }
    var floatSideKind: FloatSide { FloatSide(self["float"] ?? "") }
    var clearSideKind: ClearSide { ClearSide(self["clear"] ?? "") }
    var pointerEventsKind: PointerEvents { PointerEvents(self["pointer-events"] ?? "") }
    var boxSizingKind: BoxSizing { BoxSizing(self["box-sizing"] ?? "") }
    var textAlignKind: TextAlign { TextAlign(self["text-align"] ?? "") }
    var whiteSpaceCollapseKind: WhiteSpaceCollapse { WhiteSpaceCollapse(self["white-space-collapse"] ?? "") }
    var textWrapModeKind: TextWrapMode { TextWrapMode(self["text-wrap-mode"] ?? "") }
    var unicodeBidiKind: UnicodeBidi { UnicodeBidi(self["unicode-bidi"] ?? "") }
    var flexDirectionKind: FlexDirection { FlexDirection(self["flex-direction"] ?? "") }
    var flexWrapKind: FlexWrap { FlexWrap(self["flex-wrap"] ?? "") }
    var textTransformKind: TextTransformKind { TextTransformKind(self["text-transform"] ?? "") }
    var textOverflowKind: TextOverflowKind { TextOverflowKind(self["text-overflow"] ?? "") }
    var wordBreakKind: WordBreak { WordBreak(self["word-break"] ?? "") }
    var overflowWrapKind: OverflowWrap { OverflowWrap(self["overflow-wrap"] ?? "") }
    var verticalAlignKind: VerticalAlignKeyword { VerticalAlignKeyword(self["vertical-align"] ?? "") }
    var borderCollapseKind: BorderCollapse { BorderCollapse(self["border-collapse"] ?? "") }
    var captionSideKind: CaptionSide { CaptionSide(self["caption-side"] ?? "") }
    var tableLayoutKind: TableLayout { TableLayout(self["table-layout"] ?? "") }
    var emptyCellsKind: EmptyCells { EmptyCells(self["empty-cells"] ?? "") }
    var listStylePositionKind: ListStylePosition { ListStylePosition(self["list-style-position"] ?? "") }
    var rubyAlignKind: RubyAlign { RubyAlign(self["ruby-align"] ?? "") }
    var rubyPositionKind: RubyPosition { RubyPosition(self["ruby-position"] ?? "") }
    var objectFitKind: ObjectFit { ObjectFit(self["object-fit"] ?? "") }
    var imageRenderingKind: ImageRendering { ImageRendering(self["image-rendering"] ?? "") }
    var imageOrientationKind: ImageOrientation { ImageOrientation(self["image-orientation"] ?? "") }
    var isolationKind: Isolation { Isolation(self["isolation"] ?? "") }
    var mixBlendModeKind: MixBlendMode { MixBlendMode(self["mix-blend-mode"] ?? "") }
    var transformStyleKind: TransformStyle { TransformStyle(self["transform-style"] ?? "") }
    var backfaceVisibilityKind: BackfaceVisibility { BackfaceVisibility(self["backface-visibility"] ?? "") }
    var boxDecorationBreakKind: BoxDecorationBreak { BoxDecorationBreak(self["box-decoration-break"] ?? "") }
    var maskModeKind: MaskMode { MaskMode(self["mask-mode"] ?? "") }
    var backgroundAttachmentKind: BackgroundAttachment {
        BackgroundAttachment(self["background-attachment"] ?? "")
    }
    var backgroundClipKind: BackgroundBox {
        BackgroundBox(self["background-clip"] ?? "", default: .borderBox)
    }
    var backgroundOriginKind: BackgroundBox {
        BackgroundBox(self["background-origin"] ?? "", default: .paddingBox)
    }
    var fillRuleKind: FillRule { FillRule(self["fill-rule"] ?? "") }
    var vectorEffectKind: VectorEffect { VectorEffect(self["vector-effect"] ?? "") }
    var appearanceKind: Appearance { Appearance(self["appearance"] ?? "") }
    var webkitAppearanceKind: Appearance { Appearance(self["-webkit-appearance"] ?? "") }
    var resizeModeKind: ResizeMode { ResizeMode(self["resize"] ?? "") }
    var scrollBehaviorKind: ScrollBehavior { ScrollBehavior(self["scroll-behavior"] ?? "") }
    var containerTypeKind: ContainerType { ContainerType(self["container-type"] ?? "") }
}

extension Box {
    /// Typed view over `Box.display` backing storage.
    var displayKind: Display {
        get { Display(display) }
        set { display = newValue.rawKeyword }
    }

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
