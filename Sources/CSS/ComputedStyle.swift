import Foundation

/// The computed values of one element, stored in compact typed copy-on-write sub-records.
///
/// Inherited text/font properties and non-inherited box/layout properties live in separate
/// copy-on-write storage classes so children that declare no differing inherited values share
/// their parent's inherited record by pointer, and identical sub-records can be deduplicated
/// across elements. Custom properties remain in their own shared dictionary.
public struct ComputedStyle: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    private var inheritedStorage: InheritedStorage = .empty
    private var nonInheritedStorage: NonInheritedStorage = .empty
    package private(set) var customProperties: [String: String] = [:]

    // Document metadata supplies a used scheme for normal, without changing
    // the computed CSS property exposed by getComputedStyle.
    struct SchemePreferences: Equatable, Sendable {
        var document = false
        var user = false
    }
    var prefersDark = SchemePreferences()

    package var usesDarkColorScheme: Bool {
        guard let scheme = self["color-scheme"], scheme != "normal" else { return prefersDark.document }
        return CSSElementContext.usesDarkScheme(scheme, prefersDark: prefersDark.user)
    }

    public init() {}

    private init(
        inheritedStorage: InheritedStorage,
        nonInheritedStorage: NonInheritedStorage,
        customProperties: [String: String],
        prefersDark: SchemePreferences
    ) {
        self.inheritedStorage = inheritedStorage
        self.nonInheritedStorage = nonInheritedStorage
        self.customProperties = customProperties
        self.prefersDark = prefersDark
    }

    public init(dictionaryLiteral elements: (String, String)...) {
        for (name, value) in elements { self[name] = value }
    }

    // MARK: - Cascade Metadata

    /// The `color` declaration if the value depends on the color of the parent.
    var dependentColor: String? {
        get { nonInheritedStorage.dependentColor }
        set {
            guard nonInheritedStorage.dependentColor != newValue else { return }
            ensureUniqueNonInherited().dependentColor = newValue
        }
    }

    /// Whether a number comes from a calculation with a unit of the viewport.
    package internal(set) var hasViewportNumbers: Bool {
        get { nonInheritedStorage.hasViewportNumbers }
        set {
            guard nonInheritedStorage.hasViewportNumbers != newValue else { return }
            ensureUniqueNonInherited().hasViewportNumbers = newValue
        }
    }

    /// Decides whether the size of the font changes with its family.
    package var fontSizeBasis: CSSFontSizeBasis {
        get { inheritedStorage.fontSizeBasis }
        set {
            guard inheritedStorage.fontSizeBasis != newValue else { return }
            ensureUniqueInherited().fontSizeBasis = newValue
        }
    }

    /// The length that the element declares for `font-size`. Absent if it inherits the size.
    package internal(set) var declaredFontSize: String? {
        get { nonInheritedStorage.declaredFontSize }
        set {
            guard nonInheritedStorage.declaredFontSize != newValue else { return }
            ensureUniqueNonInherited().declaredFontSize = newValue
        }
    }

    package var hasDependentColor: Bool { nonInheritedStorage.dependentColor != nil }

    /// The value of `color` below a parent of another color, which an animation can give it.
    package func color(inheriting parent: String?) -> String? {
        nonInheritedStorage.dependentColor.map { CSSElementContext.color($0, inheriting: parent) } ?? parent
    }

    // MARK: - Structural Sharing & Deduplication

    /// The style of an anonymous box or cascade base, carrying only inherited values and custom properties.
    /// Runs in O(1) with zero heap allocations by sharing `inheritedStorage` and `customProperties`.
    package var inherited: ComputedStyle {
        ComputedStyle(
            inheritedStorage: inheritedStorage,
            nonInheritedStorage: .empty,
            customProperties: customProperties,
            prefersDark: prefersDark
        )
    }

    /// The inherited subset for a `#text` node (optionally including block-level text properties
    /// when laid out as a direct flex/grid/contents item). Shares storage with zero allocations
    /// when no excluded inherited properties are present.
    package func textInherited(includeBlock: Bool) -> ComputedStyle {
        let inh = inheritedStorage
        if inh.isEmpty { return ComputedStyle() }
        if !inh.hasNonTextTyped && inh.nonTextExtrasCount == 0
            && (includeBlock || (!inh.hasBlockTyped && inh.blockExtrasCount == 0))
            && inh.fontSizeBasis == .keyword(CSSFontSize.mediumIndex)
        {
            return ComputedStyle(
                inheritedStorage: inh,
                nonInheritedStorage: .empty,
                customProperties: [:],
                prefersDark: prefersDark
            )
        }
        let filtered = inh.copyForText(includeBlock: includeBlock)
        return ComputedStyle(
            inheritedStorage: filtered.isEmpty ? .empty : filtered,
            nonInheritedStorage: .empty,
            customProperties: [:],
            prefersDark: prefersDark
        )
    }

    /// Deduplicates this style's inherited and non-inherited sub-records against `pool`.
    package mutating func intern(in pool: StylePool) {
        inheritedStorage = pool.intern(inheritedStorage)
        pool.intern(&nonInheritedStorage)
    }

    /// Returns whether two styles share the same underlying inherited storage instance (for testing/diagnostics).
    package func sharesInheritedStorage(with other: ComputedStyle) -> Bool {
        inheritedStorage === other.inheritedStorage
    }

    /// Returns whether two styles share the same underlying non-inherited storage instance (for testing/diagnostics).
    package func sharesNonInheritedStorage(with other: ComputedStyle) -> Bool {
        nonInheritedStorage === other.nonInheritedStorage
    }

    // MARK: - Collection Inspection

    public var isEmpty: Bool {
        inheritedStorage.isEmpty && nonInheritedStorage.isEmpty && customProperties.isEmpty
    }

    /// Non-custom property names in no particular order.
    package var propertyNames: [String] {
        var result: [String] = []
        forEachProperty { name, _ in result.append(name) }
        return result
    }

    /// Names in no particular order.
    public var names: [String] {
        var result: [String] = []
        forEachProperty { name, _ in result.append(name) }
        result.append(contentsOf: customProperties.keys)
        return result
    }

    /// Visits every declared non-custom property as `(name, cssText)`.
    package func forEachProperty(_ body: (String, String) -> Void) {
        let inh = inheritedStorage
        if !inh.isEmpty {
            if let v = inh.color { body("color", v.cssText) }
            if let v = inh.fontFamily { body("font-family", v) }
            if let v = inh.fontSize { body("font-size", v.cssText) }
            if let v = inh.fontWeight { body("font-weight", CSSDimension.serializeDouble(v)) }
            if let v = inh.fontWidth { body("font-width", CSSDimension.serializeDouble(v) + "%") }
            if let v = inh.fontStyle { body("font-style", v.rawKeyword) }
            if let v = inh.lineHeight { body("line-height", v.cssText) }
            if let v = inh.letterSpacing { body("letter-spacing", v.cssText) }
            if let v = inh.wordSpacing { body("word-spacing", v.cssText) }
            if let v = inh.visibility { body("visibility", v.rawKeyword) }
            if let v = inh.direction { body("direction", v.rawKeyword) }
            if let v = inh.writingMode { body("writing-mode", v.rawKeyword) }
            if let v = inh.textAlign { body("text-align", v.rawKeyword) }
            if let v = inh.textAlignLast { body("text-align-last", v.rawKeyword) }
            if let v = inh.whiteSpaceCollapse { body("white-space-collapse", v.rawKeyword) }
            if let v = inh.textWrapMode { body("text-wrap-mode", v.rawKeyword) }
            if let v = inh.textWrapStyle { body("text-wrap-style", v.rawKeyword) }
            if let v = inh.textTransform { body("text-transform", v.rawKeyword) }
            if let v = inh.wordBreak { body("word-break", v.rawKeyword) }
            if let v = inh.overflowWrap { body("overflow-wrap", v.rawKeyword) }
            if let v = inh.lineBreak { body("line-break", v.rawKeyword) }
            if let v = inh.hyphens { body("hyphens", v.rawKeyword) }
            if let v = inh.pointerEvents { body("pointer-events", v.rawKeyword) }
            if let v = inh.captionSide { body("caption-side", v.rawKeyword) }
            if let v = inh.emptyCells { body("empty-cells", v.rawKeyword) }
            if let v = inh.listStylePosition { body("list-style-position", v.rawKeyword) }
            if let v = inh.rubyAlign { body("ruby-align", v.rawKeyword) }
            if let v = inh.rubyPosition { body("ruby-position", v.rawKeyword) }
            if let v = inh.imageRendering { body("image-rendering", v.rawKeyword) }
            if let v = inh.imageOrientation { body("image-orientation", v.rawKeyword) }
            if let v = inh.fillRule { body("fill-rule", v.rawKeyword) }
            for (k, v) in inh.extras { body(k, v) }
        }

        let non = nonInheritedStorage
        if !non.isEmpty {
            if let v = non.display { body("display", v.rawKeyword) }
            if let v = non.position { body("position", v.rawKeyword) }
            if let v = non.overflowX { body("overflow-x", v.rawKeyword) }
            if let v = non.overflowY { body("overflow-y", v.rawKeyword) }
            if let v = non.floatSide { body("float", v.rawKeyword) }
            if let v = non.clearSide { body("clear", v.rawKeyword) }
            if let v = non.boxSizing { body("box-sizing", v.rawKeyword) }
            if let v = non.unicodeBidi { body("unicode-bidi", v.rawKeyword) }
            if let v = non.flexDirection { body("flex-direction", v.rawKeyword) }
            if let v = non.flexWrap { body("flex-wrap", v.rawKeyword) }
            if let v = non.textOverflow { body("text-overflow", v.rawKeyword) }
            if let v = non.verticalAlignKeyword { body("vertical-align", v.rawKeyword) }
            if let v = non.borderCollapse { body("border-collapse", v.rawKeyword) }
            if let v = non.tableLayout { body("table-layout", v.rawKeyword) }
            if let v = non.objectFit { body("object-fit", v.rawKeyword) }
            if let v = non.isolation { body("isolation", v.rawKeyword) }
            if let v = non.mixBlendMode { body("mix-blend-mode", v.rawKeyword) }
            if let v = non.transformStyle { body("transform-style", v.rawKeyword) }
            if let v = non.backfaceVisibility { body("backface-visibility", v.rawKeyword) }
            if let v = non.boxDecorationBreak { body("box-decoration-break", v.rawKeyword) }
            if let v = non.maskMode { body("mask-mode", v.rawKeyword) }
            if let v = non.backgroundAttachment { body("background-attachment", v.rawKeyword) }
            if let v = non.backgroundClip { body("background-clip", v.rawKeyword) }
            if let v = non.backgroundOrigin { body("background-origin", v.rawKeyword) }
            if let v = non.outlineStyle { body("outline-style", v.rawKeyword) }
            if let v = non.vectorEffect { body("vector-effect", v.rawKeyword) }
            if let v = non.appearance { body("appearance", v.rawKeyword) }
            if let v = non.webkitAppearance { body("-webkit-appearance", v.rawKeyword) }
            if let v = non.resize { body("resize", v.rawKeyword) }
            if let v = non.scrollBehavior { body("scroll-behavior", v.rawKeyword) }
            if let v = non.containerType { body("container-type", v.rawKeyword) }
            if let v = non.contentVisibility { body("content-visibility", v.rawKeyword) }
            if let v = non.userSelect { body("user-select", v.rawKeyword) }
            if let v = non.marginTrim { body("margin-trim", v.cssText) }
            if let v = non.opacity { body("opacity", CSSDimension.serializeDouble(v)) }
            if let v = non.zIndex { body("z-index", v.cssText) }
            if let v = non.order { body("order", String(v)) }
            if let v = non.backgroundColor { body("background-color", v.cssText) }

            if let s = non.spacing {
                if let v = s.marginTop { body("margin-top", v.cssText) }
                if let v = s.marginRight { body("margin-right", v.cssText) }
                if let v = s.marginBottom { body("margin-bottom", v.cssText) }
                if let v = s.marginLeft { body("margin-left", v.cssText) }
                if let v = s.paddingTop { body("padding-top", v.cssText) }
                if let v = s.paddingRight { body("padding-right", v.cssText) }
                if let v = s.paddingBottom { body("padding-bottom", v.cssText) }
                if let v = s.paddingLeft { body("padding-left", v.cssText) }
                if let v = s.rowGap { body("row-gap", v.cssText) }
                if let v = s.columnGap { body("column-gap", v.cssText) }
            }

            if let s = non.sizing {
                if let v = s.width { body("width", v.cssText) }
                if let v = s.height { body("height", v.cssText) }
                if let v = s.minWidth { body("min-width", v.cssText) }
                if let v = s.minHeight { body("min-height", v.cssText) }
                if let v = s.maxWidth { body("max-width", v.cssText) }
                if let v = s.maxHeight { body("max-height", v.cssText) }
                if let v = s.top { body("top", v.cssText) }
                if let v = s.right { body("right", v.cssText) }
                if let v = s.bottom { body("bottom", v.cssText) }
                if let v = s.left { body("left", v.cssText) }
                if let v = s.flexGrow { body("flex-grow", v.cssText) }
                if let v = s.flexShrink { body("flex-shrink", v.cssText) }
                if let v = s.flexBasis { body("flex-basis", v.cssText) }
            }

            if let b = non.border {
                if let v = b.topStyle { body("border-top-style", v.rawKeyword) }
                if let v = b.rightStyle { body("border-right-style", v.rawKeyword) }
                if let v = b.bottomStyle { body("border-bottom-style", v.rawKeyword) }
                if let v = b.leftStyle { body("border-left-style", v.rawKeyword) }
                if let v = b.topWidth { body("border-top-width", v.cssText) }
                if let v = b.rightWidth { body("border-right-width", v.cssText) }
                if let v = b.bottomWidth { body("border-bottom-width", v.cssText) }
                if let v = b.leftWidth { body("border-left-width", v.cssText) }
                if let v = b.topColor { body("border-top-color", v.cssText) }
                if let v = b.rightColor { body("border-right-color", v.cssText) }
                if let v = b.bottomColor { body("border-bottom-color", v.cssText) }
                if let v = b.leftColor { body("border-left-color", v.cssText) }
            }

            for (k, v) in non.extras { body(k, v) }
        }
    }

    /// Case-insensitive lookup for non-custom properties (used by accessibility role helpers).
    package func valueCaseInsensitive(_ lowerKey: String) -> String? {
        if let exact = self[lowerKey] { return exact }
        for (k, v) in inheritedStorage.extras where k.asciiLowercased == lowerKey { return v }
        for (k, v) in nonInheritedStorage.extras where k.asciiLowercased == lowerKey { return v }
        return nil
    }

    // MARK: - O(1) Summary Flags

    /// Whether any property value contains a container-relative length unit (`cqw`/`cqh`/etc.).
    package var hasContainerRelativeValue: Bool {
        inheritedStorage.containerRelativeCount > 0 || nonInheritedStorage.containerRelativeCount > 0
    }

    /// Whether any property from `CSSFontProperties.details` is declared on this style.
    package var hasFontDetails: Bool { inheritedStorage.fontDetailsCount > 0 }

    /// Whether any stacking-context-inducing property is declared on this style.
    package var hasStackingProperty: Bool { nonInheritedStorage.hasStackingProperty }

    /// Whether any `border-*-radius` property is declared on this style.
    package var hasBorderRadius: Bool { nonInheritedStorage.hasBorderRadius }

    /// Whether any margin, padding, or gap property is declared (typed or in extras).
    package var hasSpacing: Bool {
        nonInheritedStorage.spacing != nil || !nonInheritedStorage.extras.isEmpty
    }

    /// Whether any physical border property is declared (typed or in extras).
    package var hasBorder: Bool {
        nonInheritedStorage.border != nil || !nonInheritedStorage.extras.isEmpty
    }

    /// Whether any typography length depends on the viewport (`vw`/`vh`/`cq*`/etc.).
    package var hasViewportTypography: Bool {
        if nonInheritedStorage.hasViewportNumbers { return true }
        let inh = inheritedStorage
        if inh.fontSize?.dependsOnViewport == true
            || inh.lineHeight?.dependsOnViewport == true
            || inh.letterSpacing?.dependsOnViewport == true
            || inh.wordSpacing?.dependsOnViewport == true
        {
            return true
        }
        guard !inh.extras.isEmpty else { return false }
        for key in [
            "font-size", "line-height", "letter-spacing", "word-spacing", "text-indent", "border-spacing",
        ] {
            if let v = inh.extras[key], CSSLength.dependsOnViewport(v) { return true }
        }
        return false
    }

    // MARK: - Direct Typed Accessors (Zero String Parsing)

    package var displayValue: CSSDisplay {
        if let v = nonInheritedStorage.display { return v }
        if nonInheritedStorage.hasFallback(.display), let raw = nonInheritedStorage.extras["display"] {
            return CSSDisplay(raw)
        }
        return .inline
    }

    package var positionValue: CSSPositionKind {
        if let v = nonInheritedStorage.position { return v }
        if nonInheritedStorage.hasFallback(.position), let raw = nonInheritedStorage.extras["position"] {
            return CSSPositionKind(exact: raw) ?? .static
        }
        return .static
    }

    package var directionValue: CSSTextDirection {
        if let v = inheritedStorage.direction { return v }
        if inheritedStorage.hasFallback(.direction), let raw = inheritedStorage.extras["direction"] {
            return CSSTextDirection(raw)
        }
        return .ltr
    }

    package var writingModeValue: CSSWritingMode {
        if let v = inheritedStorage.writingMode { return v }
        if inheritedStorage.hasFallback(.writingMode), let raw = inheritedStorage.extras["writing-mode"] {
            return CSSWritingMode(raw)
        }
        return .horizontalTB
    }

    package var visibilityValue: CSSVisibility {
        if let v = inheritedStorage.visibility { return v }
        if inheritedStorage.hasFallback(.visibility), let raw = inheritedStorage.extras["visibility"] {
            return CSSVisibility(raw)
        }
        return .visible
    }

    package var hasDeclaredVisibility: Bool {
        inheritedStorage.visibility != nil || inheritedStorage.hasFallback(.visibility)
    }

    package var overflowXValue: CSSOverflowMode {
        if let v = nonInheritedStorage.overflowX { return v }
        if nonInheritedStorage.hasFallback(.overflowX), let raw = nonInheritedStorage.extras["overflow-x"] {
            return CSSOverflowMode(raw)
        }
        return .visible
    }

    package var overflowYValue: CSSOverflowMode {
        if let v = nonInheritedStorage.overflowY { return v }
        if nonInheritedStorage.hasFallback(.overflowY), let raw = nonInheritedStorage.extras["overflow-y"] {
            return CSSOverflowMode(raw)
        }
        return .visible
    }

    var hasExplicitOverflow: Bool {
        nonInheritedStorage.overflowX != nil || nonInheritedStorage.overflowY != nil
            || nonInheritedStorage.hasFallback(.overflowX) || nonInheritedStorage.hasFallback(.overflowY)
    }

    package var floatSideValue: CSSFloatSide {
        if let v = nonInheritedStorage.floatSide { return v }
        if nonInheritedStorage.hasFallback(.floatSide), let raw = nonInheritedStorage.extras["float"] {
            return CSSFloatSide(raw)
        }
        return .none
    }

    var hasExplicitFloat: Bool {
        nonInheritedStorage.floatSide != nil || nonInheritedStorage.hasFallback(.floatSide)
    }

    package var clearSideValue: CSSClearSide {
        if let v = nonInheritedStorage.clearSide { return v }
        if nonInheritedStorage.hasFallback(.clearSide), let raw = nonInheritedStorage.extras["clear"] {
            return CSSClearSide(raw)
        }
        return .none
    }

    package var pointerEventsValue: CSSPointerEvents {
        if let v = inheritedStorage.pointerEvents { return v }
        if inheritedStorage.hasFallback(.pointerEvents), let raw = inheritedStorage.extras["pointer-events"] {
            return CSSPointerEvents(raw)
        }
        return .auto
    }

    package var boxSizingValue: CSSBoxSizing {
        if let v = nonInheritedStorage.boxSizing { return v }
        if nonInheritedStorage.hasFallback(.boxSizing), let raw = nonInheritedStorage.extras["box-sizing"] {
            return CSSBoxSizing(raw)
        }
        return .contentBox
    }

    package var textAlignValue: CSSTextAlign {
        if let v = inheritedStorage.textAlign { return v }
        if inheritedStorage.hasFallback(.textAlign), let raw = inheritedStorage.extras["text-align"] {
            return CSSTextAlign(raw)
        }
        return .start
    }

    package var whiteSpaceCollapseValue: CSSWhiteSpaceCollapse {
        if let v = inheritedStorage.whiteSpaceCollapse { return v }
        if inheritedStorage.hasFallback(.whiteSpaceCollapse),
            let raw = inheritedStorage.extras["white-space-collapse"]
        {
            return CSSWhiteSpaceCollapse(raw)
        }
        return .collapse
    }

    package var textWrapModeValue: CSSTextWrapMode {
        if let v = inheritedStorage.textWrapMode { return v }
        if inheritedStorage.hasFallback(.textWrapMode), let raw = inheritedStorage.extras["text-wrap-mode"] {
            return CSSTextWrapMode(raw)
        }
        return .wrap
    }

    package var unicodeBidiValue: CSSUnicodeBidi {
        if let v = nonInheritedStorage.unicodeBidi { return v }
        if nonInheritedStorage.hasFallback(.unicodeBidi), let raw = nonInheritedStorage.extras["unicode-bidi"]
        {
            return CSSUnicodeBidi(raw)
        }
        return .normal
    }

    package var flexDirectionValue: CSSFlexDirection {
        if let v = nonInheritedStorage.flexDirection { return v }
        if nonInheritedStorage.hasFallback(.flexDirection),
            let raw = nonInheritedStorage.extras["flex-direction"]
        {
            return CSSFlexDirection(raw)
        }
        return .row
    }

    package var flexWrapValue: CSSFlexWrap {
        if let v = nonInheritedStorage.flexWrap { return v }
        if nonInheritedStorage.hasFallback(.flexWrap), let raw = nonInheritedStorage.extras["flex-wrap"] {
            return CSSFlexWrap(raw)
        }
        return .nowrap
    }

    package var textTransformToken: CSSTextTransform? { inheritedStorage.textTransform }
    package var textTransformExtra: String? {
        inheritedStorage.hasFallback(.textTransform) ? inheritedStorage.extras["text-transform"] : nil
    }

    package var textOverflowValue: CSSTextOverflow {
        if let v = nonInheritedStorage.textOverflow { return v }
        if nonInheritedStorage.hasFallback(.textOverflow),
            let raw = nonInheritedStorage.extras["text-overflow"]
        {
            return CSSTextOverflow(raw)
        }
        return .clip
    }

    package var wordBreakValue: CSSWordBreak {
        if let v = inheritedStorage.wordBreak { return v }
        if inheritedStorage.hasFallback(.wordBreak), let raw = inheritedStorage.extras["word-break"] {
            return CSSWordBreak(raw)
        }
        return .normal
    }

    package var overflowWrapValue: CSSOverflowWrap {
        if let v = inheritedStorage.overflowWrap { return v }
        if inheritedStorage.hasFallback(.overflowWrap), let raw = inheritedStorage.extras["overflow-wrap"] {
            return CSSOverflowWrap(raw)
        }
        return .normal
    }

    package var verticalAlignKeywordValue: CSSVerticalAlignKeyword {
        if let v = nonInheritedStorage.verticalAlignKeyword { return v }
        if nonInheritedStorage.hasFallback(.verticalAlign),
            let raw = nonInheritedStorage.extras["vertical-align"]
        {
            return CSSVerticalAlignKeyword(raw)
        }
        return .baseline
    }

    package var borderCollapseValue: CSSBorderCollapse {
        if let v = nonInheritedStorage.borderCollapse { return v }
        if nonInheritedStorage.hasFallback(.borderCollapse),
            let raw = nonInheritedStorage.extras["border-collapse"]
        {
            return CSSBorderCollapse(raw)
        }
        return .separate
    }

    package var captionSideValue: CSSCaptionSide {
        if let v = inheritedStorage.captionSide { return v }
        if inheritedStorage.hasFallback(.captionSide), let raw = inheritedStorage.extras["caption-side"] {
            return CSSCaptionSide(raw)
        }
        return .top
    }

    package var tableLayoutValue: CSSTableLayout {
        if let v = nonInheritedStorage.tableLayout { return v }
        if nonInheritedStorage.hasFallback(.tableLayout), let raw = nonInheritedStorage.extras["table-layout"]
        {
            return CSSTableLayout(raw)
        }
        return .auto
    }

    package var emptyCellsValue: CSSEmptyCells {
        if let v = inheritedStorage.emptyCells { return v }
        if inheritedStorage.hasFallback(.emptyCells), let raw = inheritedStorage.extras["empty-cells"] {
            return CSSEmptyCells(raw)
        }
        return .show
    }

    package var listStylePositionValue: CSSListStylePosition {
        if let v = inheritedStorage.listStylePosition { return v }
        if inheritedStorage.hasFallback(.listStylePosition),
            let raw = inheritedStorage.extras["list-style-position"]
        {
            return CSSListStylePosition(raw)
        }
        return .outside
    }

    package var rubyAlignValue: CSSRubyAlign {
        if let v = inheritedStorage.rubyAlign { return v }
        if inheritedStorage.hasFallback(.rubyAlign), let raw = inheritedStorage.extras["ruby-align"] {
            return CSSRubyAlign(raw)
        }
        return .spaceAround
    }

    package var rubyPositionValue: CSSRubyPosition {
        if let v = inheritedStorage.rubyPosition { return v }
        if inheritedStorage.hasFallback(.rubyPosition), let raw = inheritedStorage.extras["ruby-position"] {
            return CSSRubyPosition(raw)
        }
        return .over
    }

    package var objectFitValue: CSSObjectFit {
        if let v = nonInheritedStorage.objectFit { return v }
        if nonInheritedStorage.hasFallback(.objectFit), let raw = nonInheritedStorage.extras["object-fit"] {
            return CSSObjectFit(raw)
        }
        return .fill
    }

    package var imageRenderingValue: CSSImageRendering {
        if let v = inheritedStorage.imageRendering { return v }
        if inheritedStorage.hasFallback(.imageRendering), let raw = inheritedStorage.extras["image-rendering"]
        {
            return CSSImageRendering(raw)
        }
        return .auto
    }

    package var imageOrientationValue: CSSImageOrientation {
        if let v = inheritedStorage.imageOrientation { return v }
        if inheritedStorage.hasFallback(.imageOrientation),
            let raw = inheritedStorage.extras["image-orientation"]
        {
            return CSSImageOrientation(raw)
        }
        return .fromImage
    }

    package var isolationValue: CSSIsolation {
        if let v = nonInheritedStorage.isolation { return v }
        if nonInheritedStorage.hasFallback(.isolation), let raw = nonInheritedStorage.extras["isolation"] {
            return CSSIsolation(raw)
        }
        return .auto
    }

    package var mixBlendModeValue: CSSMixBlendMode {
        if let v = nonInheritedStorage.mixBlendMode { return v }
        if nonInheritedStorage.hasFallback(.mixBlendMode),
            let raw = nonInheritedStorage.extras["mix-blend-mode"]
        {
            return CSSMixBlendMode(raw)
        }
        return .normal
    }

    package var transformStyleValue: CSSTransformStyle {
        if let v = nonInheritedStorage.transformStyle { return v }
        if nonInheritedStorage.hasFallback(.transformStyle),
            let raw = nonInheritedStorage.extras["transform-style"]
        {
            return CSSTransformStyle(raw)
        }
        return .flat
    }

    package var backfaceVisibilityValue: CSSBackfaceVisibility {
        if let v = nonInheritedStorage.backfaceVisibility { return v }
        if nonInheritedStorage.hasFallback(.backfaceVisibility),
            let raw = nonInheritedStorage.extras["backface-visibility"]
        {
            return CSSBackfaceVisibility(raw)
        }
        return .visible
    }

    package var boxDecorationBreakValue: CSSBoxDecorationBreak {
        if let v = nonInheritedStorage.boxDecorationBreak { return v }
        if nonInheritedStorage.hasFallback(.boxDecorationBreak),
            let raw = nonInheritedStorage.extras["box-decoration-break"]
        {
            return CSSBoxDecorationBreak(raw)
        }
        return .slice
    }

    package var maskModeValue: CSSMaskMode {
        if let v = nonInheritedStorage.maskMode { return v }
        if nonInheritedStorage.hasFallback(.maskMode), let raw = nonInheritedStorage.extras["mask-mode"] {
            return CSSMaskMode(raw)
        }
        return .matchSource
    }

    package var backgroundAttachmentValue: CSSBackgroundAttachment {
        if let v = nonInheritedStorage.backgroundAttachment { return v }
        if nonInheritedStorage.hasFallback(.backgroundAttachment),
            let raw = nonInheritedStorage.extras["background-attachment"]
        {
            return CSSBackgroundAttachment(raw)
        }
        return .scroll
    }

    package var backgroundClipValue: CSSBackgroundBox {
        if let v = nonInheritedStorage.backgroundClip { return v }
        if nonInheritedStorage.hasFallback(.backgroundClip),
            let raw = nonInheritedStorage.extras["background-clip"]
        {
            return CSSBackgroundBox(raw, default: .borderBox)
        }
        return .borderBox
    }

    package var backgroundOriginValue: CSSBackgroundBox {
        if let v = nonInheritedStorage.backgroundOrigin { return v }
        if nonInheritedStorage.hasFallback(.backgroundOrigin),
            let raw = nonInheritedStorage.extras["background-origin"]
        {
            return CSSBackgroundBox(raw, default: .paddingBox)
        }
        return .paddingBox
    }

    package var fillRuleValue: CSSFillRule {
        if let v = inheritedStorage.fillRule { return v }
        if inheritedStorage.hasFallback(.fillRule), let raw = inheritedStorage.extras["fill-rule"] {
            return CSSFillRule(raw)
        }
        return .nonzero
    }

    package var vectorEffectValue: CSSVectorEffect {
        if let v = nonInheritedStorage.vectorEffect { return v }
        if nonInheritedStorage.hasFallback(.vectorEffect),
            let raw = nonInheritedStorage.extras["vector-effect"]
        {
            return CSSVectorEffect(raw)
        }
        return .none
    }

    package var appearanceValue: CSSAppearance {
        if let v = nonInheritedStorage.appearance { return v }
        if nonInheritedStorage.hasFallback(.appearance), let raw = nonInheritedStorage.extras["appearance"] {
            return CSSAppearance(raw)
        }
        return .auto
    }

    package var webkitAppearanceValue: CSSAppearance {
        if let v = nonInheritedStorage.webkitAppearance { return v }
        if nonInheritedStorage.hasFallback(.webkitAppearance),
            let raw = nonInheritedStorage.extras["-webkit-appearance"]
        {
            return CSSAppearance(raw)
        }
        return .auto
    }

    package var resizeModeValue: CSSResizeMode {
        if let v = nonInheritedStorage.resize { return v }
        if nonInheritedStorage.hasFallback(.resize), let raw = nonInheritedStorage.extras["resize"] {
            return CSSResizeMode(raw)
        }
        return .none
    }

    package var scrollBehaviorValue: CSSScrollBehavior {
        if let v = nonInheritedStorage.scrollBehavior { return v }
        if nonInheritedStorage.hasFallback(.scrollBehavior),
            let raw = nonInheritedStorage.extras["scroll-behavior"]
        {
            return CSSScrollBehavior(raw)
        }
        return .auto
    }

    package var containerTypeValue: CSSContainerType {
        if let v = nonInheritedStorage.containerType { return v }
        if nonInheritedStorage.hasFallback(.containerType),
            let raw = nonInheritedStorage.extras["container-type"]
        {
            return CSSContainerType(raw)
        }
        return .normal
    }

    package var contentVisibilityValue: CSSContentVisibility {
        if let v = nonInheritedStorage.contentVisibility { return v }
        if nonInheritedStorage.hasFallback(.contentVisibility),
            let raw = nonInheritedStorage.extras["content-visibility"]
        {
            return CSSContentVisibility(raw)
        }
        return .visible
    }

    package var userSelectValue: CSSUserSelect? {
        if let v = nonInheritedStorage.userSelect { return v }
        if nonInheritedStorage.hasFallback(.userSelect), let raw = nonInheritedStorage.extras["user-select"] {
            return CSSUserSelect(exact: raw.asciiLowercased)
        }
        return nil
    }

    package var marginTrimValue: CSSMarginTrim {
        if let v = nonInheritedStorage.marginTrim { return v }
        if nonInheritedStorage.hasFallback(.marginTrim), let raw = nonInheritedStorage.extras["margin-trim"] {
            return CSSMarginTrim(cssValue: raw) ?? []
        }
        return []
    }

    // MARK: - Typed Numeric, Font, Color & Dimension Accessors

    package var opacityValue: Double {
        if let v = nonInheritedStorage.opacity { return min(max(v, 0), 1) }
        if nonInheritedStorage.hasFallback(.opacity), let raw = nonInheritedStorage.extras["opacity"] {
            return normalizedComponent(raw) ?? 1
        }
        return 1
    }

    package var zIndexIntValue: Int? {
        if let z = nonInheritedStorage.zIndex { return z.intValue }
        if nonInheritedStorage.hasFallback(.zIndex), let raw = nonInheritedStorage.extras["z-index"] {
            return Int(raw)
        }
        return nil
    }

    package var orderIntValue: Int {
        if let o = nonInheritedStorage.order { return Int(o) }
        if nonInheritedStorage.hasFallback(.order), let raw = nonInheritedStorage.extras["order"] {
            return Int(raw) ?? 0
        }
        return 0
    }

    package var fontFamilyValue: String? {
        inheritedStorage.fontFamily
    }

    package var fontWeightValue: Double {
        if let w = inheritedStorage.fontWeight { return w }
        if inheritedStorage.hasFallback(.fontWeight), let raw = inheritedStorage.extras["font-weight"] {
            return Double(raw) ?? CSSFontWeight.normal
        }
        return CSSFontWeight.normal
    }

    package var fontWidthValue: Double {
        if let w = inheritedStorage.fontWidth { return w }
        if inheritedStorage.hasFallback(.fontWidth), let raw = inheritedStorage.extras["font-width"] {
            return Double(raw.dropLast()) ?? CSSFontWidth.normal
        }
        return CSSFontWidth.normal
    }

    package var fontStyleValue: CSSFontStyle {
        if let s = inheritedStorage.fontStyle { return s.fontStyle }
        if inheritedStorage.hasFallback(.fontStyle), let raw = inheritedStorage.extras["font-style"] {
            return CSSFontStyle(raw) ?? .normal
        }
        return .normal
    }

    var hasUnnormalizedFontWeight: Bool {
        inheritedStorage.hasFallback(.fontWeight)
    }

    var hasUnnormalizedFontWidth: Bool {
        inheritedStorage.hasFallback(.fontWidth)
    }

    package var colorRGBA: SIMD4<Float>? {
        if let c = inheritedStorage.color { return c.rgba }
        if inheritedStorage.hasFallback(.color), let raw = inheritedStorage.extras["color"] {
            return parseColor(raw)
        }
        return nil
    }

    private func resolveColor(_ raw: String, currentColor: SIMD4<Float>) -> SIMD4<Float>? {
        let input = raw.trimmingCSSWhitespace().asciiLowercased
        let parser =
            input.contains("currentcolor")
            ? ColorParser(elementColor: self["color"], fallback: currentColor)
            : ColorParser.standalone
        return parser.color(input)
    }

    package func resolvedBackgroundColor(currentColor: SIMD4<Float>) -> SIMD4<Float>? {
        if let c = nonInheritedStorage.backgroundColor { return c.resolved(currentColor: currentColor) }
        if nonInheritedStorage.hasFallback(.backgroundColor),
            let raw = nonInheritedStorage.extras["background-color"]
        {
            return resolveColor(raw, currentColor: currentColor)
        }
        return nil
    }

    package func resolvedColorProperty(_ property: String, currentColor: SIMD4<Float>) -> SIMD4<Float>? {
        switch property {
        case "color":
            if let c = inheritedStorage.color { return c.resolved(currentColor: currentColor) }
            if inheritedStorage.hasFallback(.color), let raw = inheritedStorage.extras["color"] {
                return parseColor(raw, currentColor: currentColor)
            }
            return nil
        case "background-color":
            return resolvedBackgroundColor(currentColor: currentColor)
        case "border-top-color":
            if let c = nonInheritedStorage.border?.topColor { return c.resolved(currentColor: currentColor) }
        case "border-right-color":
            if let c = nonInheritedStorage.border?.rightColor {
                return c.resolved(currentColor: currentColor)
            }
        case "border-bottom-color":
            if let c = nonInheritedStorage.border?.bottomColor {
                return c.resolved(currentColor: currentColor)
            }
        case "border-left-color":
            if let c = nonInheritedStorage.border?.leftColor {
                return c.resolved(currentColor: currentColor)
            }
        default:
            break
        }
        guard let raw = self[property], !raw.isEmpty else { return nil }
        return resolveColor(raw, currentColor: currentColor)
    }

    package var fontSizeDimension: CSSDimension? { inheritedStorage.fontSize }
    package var lineHeightDimension: CSSDimension? { inheritedStorage.lineHeight }
    package var letterSpacingDimension: CSSDimension? { inheritedStorage.letterSpacing }
    package var wordSpacingDimension: CSSDimension? { inheritedStorage.wordSpacing }

    /// Resolves `font-size`, avoiding string formatting and re-parsing for typed dimensions.
    package func resolveFontSize(using lengths: CSSLength, basis: Double) -> Double? {
        if let dim = inheritedStorage.fontSize {
            return lengths.resolve(dim, basis: basis)
        }
        if !inheritedStorage.extras.isEmpty, let raw = inheritedStorage.extras["font-size"] {
            return lengths.resolve(raw, basis: basis)
        }
        return nil
    }

    /// Evaluates `line-height` directly from typed storage without string scanning.
    package func evaluateLineHeight(using lengths: CSSLength, basis: Double) -> CSSLength.Value? {
        if let dim = inheritedStorage.lineHeight {
            return lengths.evaluate(dim, basis: basis)
        }
        if !inheritedStorage.extras.isEmpty, let raw = inheritedStorage.extras["line-height"] {
            return lengths.evaluate(raw, basis: basis)
        }
        return nil
    }

    @inline(__always)
    private static func isCanonicalPixelDouble(_ pixels: Double) -> Bool {
        pixels.isFinite && (pixels == 0 || (abs(pixels) >= 1e-3 && abs(pixels) < 1e14))
    }

    /// Sets `font-size` directly to a pixel value without allocating a string or breaking sharing when unchanged.
    package mutating func setFontSizePixels(_ pixels: Double) {
        let normalized = pixels == 0 ? 0.0 : pixels
        guard Self.isCanonicalPixelDouble(normalized) else {
            self["font-size"] = CSSPropertyValue.serialize(normalized) + "px"
            return
        }
        let dim = CSSDimension.px(normalized)
        if inheritedStorage.fontSize == dim
            && (inheritedStorage.extras.isEmpty || inheritedStorage.extras["font-size"] == nil)
        {
            return
        }
        let inh = ensureUniqueInherited()
        inh.assign(&inh.fontSize, dim)
        if !inh.extras.isEmpty { inh.setExtra("font-size", nil) }
    }

    /// Sets `line-height` directly to a pixel value without allocating a string or breaking sharing when unchanged.
    package mutating func setLineHeightPixels(_ pixels: Double) {
        let normalized = pixels == 0 ? 0.0 : pixels
        guard Self.isCanonicalPixelDouble(normalized) else {
            self["line-height"] = CSSPropertyValue.serialize(normalized) + "px"
            return
        }
        let dim = CSSDimension.px(normalized)
        if inheritedStorage.lineHeight == dim
            && (inheritedStorage.extras.isEmpty || inheritedStorage.extras["line-height"] == nil)
        {
            return
        }
        let inh = ensureUniqueInherited()
        inh.assign(&inh.lineHeight, dim)
        if !inh.extras.isEmpty { inh.setExtra("line-height", nil) }
    }

    /// Sets `letter-spacing` directly to a pixel value without allocating a string or breaking sharing when unchanged.
    package mutating func setLetterSpacingPixels(_ pixels: Double) {
        let normalized = pixels == 0 ? 0.0 : pixels
        guard Self.isCanonicalPixelDouble(normalized) else {
            self["letter-spacing"] = CSSPropertyValue.serialize(normalized) + "px"
            return
        }
        let dim = CSSDimension.px(normalized)
        if inheritedStorage.letterSpacing == dim
            && (inheritedStorage.extras.isEmpty || inheritedStorage.extras["letter-spacing"] == nil)
        {
            return
        }
        let inh = ensureUniqueInherited()
        inh.assign(&inh.letterSpacing, dim)
        if !inh.extras.isEmpty { inh.setExtra("letter-spacing", nil) }
    }

    /// Sets `word-spacing` directly to a pixel value without allocating a string or breaking sharing when unchanged.
    package mutating func setWordSpacingPixels(_ pixels: Double) {
        let normalized = pixels == 0 ? 0.0 : pixels
        guard Self.isCanonicalPixelDouble(normalized) else {
            self["word-spacing"] = CSSPropertyValue.serialize(normalized) + "px"
            return
        }
        let dim = CSSDimension.px(normalized)
        if inheritedStorage.wordSpacing == dim
            && (inheritedStorage.extras.isEmpty || inheritedStorage.extras["word-spacing"] == nil)
        {
            return
        }
        let inh = ensureUniqueInherited()
        inh.assign(&inh.wordSpacing, dim)
        if !inh.extras.isEmpty { inh.setExtra("word-spacing", nil) }
    }

    /// Typed lookup for a box length/dimension property using a 1-byte `CSSBoxLength` tag (zero string hashing).
    @inline(__always)
    package func boxDimension(_ prop: CSSBoxLength) -> CSSDimension? {
        let non = nonInheritedStorage
        switch prop {
        case .width: return non.sizing?.width
        case .height: return non.sizing?.height
        case .minWidth: return non.sizing?.minWidth
        case .minHeight: return non.sizing?.minHeight
        case .maxWidth: return non.sizing?.maxWidth
        case .maxHeight: return non.sizing?.maxHeight
        case .top: return non.sizing?.top
        case .right: return non.sizing?.right
        case .bottom: return non.sizing?.bottom
        case .left: return non.sizing?.left
        case .flexBasis: return non.sizing?.flexBasis
        case .marginTop: return non.spacing?.marginTop
        case .marginRight: return non.spacing?.marginRight
        case .marginBottom: return non.spacing?.marginBottom
        case .marginLeft: return non.spacing?.marginLeft
        case .paddingTop: return non.spacing?.paddingTop
        case .paddingRight: return non.spacing?.paddingRight
        case .paddingBottom: return non.spacing?.paddingBottom
        case .paddingLeft: return non.spacing?.paddingLeft
        case .rowGap: return non.spacing?.rowGap
        case .columnGap: return non.spacing?.columnGap
        }
    }

    /// Resolves a `CSSBoxLength` directly, avoiding `CSSLength` construction for `px`/`0`/`%` and
    /// returning `nil` immediately when neither typed storage nor `extras` contains the property.
    @inline(__always)
    package func resolve(_ prop: CSSBoxLength, basis: Double, lengths: () -> CSSLength) -> Double? {
        if let dim = boxDimension(prop) {
            if let fast = dim.resolveFast(basis: basis) { return fast }
            if dim.isKeywordOnly { return nil }
            return lengths().resolve(dim, basis: basis)
        }
        guard !nonInheritedStorage.extras.isEmpty,
            let raw = nonInheritedStorage.extras[prop.cssName], !raw.isEmpty
        else { return nil }
        return lengths().resolve(raw, basis: basis)
    }

    /// Returns the raw extra string for a `CSSBoxLength` only if present in `extras` (non-canonical/calc).
    @inline(__always)
    package func boxLengthExtra(_ prop: CSSBoxLength) -> String? {
        nonInheritedStorage.extras.isEmpty ? nil : nonInheritedStorage.extras[prop.cssName]
    }

    package var hasNonInheritedExtras: Bool { !nonInheritedStorage.extras.isEmpty }

    package var hasCursorProperty: Bool {
        inheritedStorage.hasExtraFlag(InheritedStorage.flagCursor)
    }

    package var hasTextFillColor: Bool {
        inheritedStorage.hasExtraFlag(InheritedStorage.flagTextFill)
    }

    package var hasTextStrokeWidth: Bool {
        inheritedStorage.hasExtraFlag(InheritedStorage.flagTextStroke)
    }

    package var hasTextIndentProperty: Bool {
        inheritedStorage.hasExtraFlag(InheritedStorage.flagTextIndent)
    }

    package var hasDeclaredPointerEvents: Bool {
        inheritedStorage.pointerEvents != nil || inheritedStorage.hasFallback(.pointerEvents)
    }

    package var hasCounterProperties: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagCounter)
    }

    package var hasTransformProperties: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagTransform)
    }

    package var hasFilterProperty: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagFilter)
    }

    package var hasBackdropFilterProperty: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagBackdropFilter)
    }

    package var hasTextDecorationLine: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagTextDecoration)
    }

    package var hasContainIntrinsicSize: Bool {
        nonInheritedStorage.hasExtraFlag(NonInheritedStorage.flagContainIntrinsic)
    }

    package var hasPercentagePadding: Bool {
        if let spacing = nonInheritedStorage.spacing {
            if case .percent = spacing.paddingLeft { return true }
            if case .percent = spacing.paddingRight { return true }
        }
        if !nonInheritedStorage.extras.isEmpty {
            if nonInheritedStorage.extras["padding-left"]?.contains("%") == true { return true }
            if nonInheritedStorage.extras["padding-right"]?.contains("%") == true { return true }
        }
        return false
    }

    package func hasSameColor(as other: ComputedStyle) -> Bool {
        if inheritedStorage === other.inheritedStorage { return true }
        if inheritedStorage.color != other.inheritedStorage.color { return false }
        let lhsFallback = inheritedStorage.hasFallback(.color)
        let rhsFallback = other.inheritedStorage.hasFallback(.color)
        if !lhsFallback && !rhsFallback { return true }
        guard lhsFallback && rhsFallback else { return false }
        return inheritedStorage.extras["color"] == other.inheritedStorage.extras["color"]
    }

    package var isAutoMarginLeft: Bool {
        if let d = nonInheritedStorage.spacing?.marginLeft { return d == .auto }
        return !nonInheritedStorage.extras.isEmpty && nonInheritedStorage.extras["margin-left"] == "auto"
    }

    package var isAutoMarginRight: Bool {
        if let d = nonInheritedStorage.spacing?.marginRight { return d == .auto }
        return !nonInheritedStorage.extras.isEmpty && nonInheritedStorage.extras["margin-right"] == "auto"
    }

    /// Resolves a typed dimension property directly, falling back to `extras` only when non-empty.
    package func resolveDimension(_ key: String, using lengths: CSSLength, basis: Double) -> Double? {
        let non = nonInheritedStorage
        let slot = StylePropertySlot.classify(key)
        switch slot {
        case .marginTop:
            if let d = non.spacing?.marginTop { return lengths.resolve(d, basis: basis) }
        case .marginRight:
            if let d = non.spacing?.marginRight { return lengths.resolve(d, basis: basis) }
        case .marginBottom:
            if let d = non.spacing?.marginBottom { return lengths.resolve(d, basis: basis) }
        case .marginLeft:
            if let d = non.spacing?.marginLeft { return lengths.resolve(d, basis: basis) }
        case .paddingTop:
            if let d = non.spacing?.paddingTop { return lengths.resolve(d, basis: basis) }
        case .paddingRight:
            if let d = non.spacing?.paddingRight { return lengths.resolve(d, basis: basis) }
        case .paddingBottom:
            if let d = non.spacing?.paddingBottom { return lengths.resolve(d, basis: basis) }
        case .paddingLeft:
            if let d = non.spacing?.paddingLeft { return lengths.resolve(d, basis: basis) }
        case .rowGap:
            if let d = non.spacing?.rowGap { return lengths.resolve(d, basis: basis) }
        case .columnGap:
            if let d = non.spacing?.columnGap { return lengths.resolve(d, basis: basis) }
        case .width:
            if let d = non.sizing?.width { return lengths.resolve(d, basis: basis) }
        case .height:
            if let d = non.sizing?.height { return lengths.resolve(d, basis: basis) }
        case .minWidth:
            if let d = non.sizing?.minWidth { return lengths.resolve(d, basis: basis) }
        case .minHeight:
            if let d = non.sizing?.minHeight { return lengths.resolve(d, basis: basis) }
        case .maxWidth:
            if let d = non.sizing?.maxWidth { return lengths.resolve(d, basis: basis) }
        case .maxHeight:
            if let d = non.sizing?.maxHeight { return lengths.resolve(d, basis: basis) }
        case .top:
            if let d = non.sizing?.top { return lengths.resolve(d, basis: basis) }
        case .right:
            if let d = non.sizing?.right { return lengths.resolve(d, basis: basis) }
        case .bottom:
            if let d = non.sizing?.bottom { return lengths.resolve(d, basis: basis) }
        case .left:
            if let d = non.sizing?.left { return lengths.resolve(d, basis: basis) }
        case .flexBasis:
            if let d = non.sizing?.flexBasis { return lengths.resolve(d, basis: basis) }
        case .letterSpacing:
            if let d = inheritedStorage.letterSpacing { return lengths.resolve(d, basis: basis) }
            if !inheritedStorage.extras.isEmpty, let raw = inheritedStorage.extras[key] {
                return lengths.resolve(raw, basis: basis)
            }
            return nil
        case .wordSpacing:
            if let d = inheritedStorage.wordSpacing { return lengths.resolve(d, basis: basis) }
            if !inheritedStorage.extras.isEmpty, let raw = inheritedStorage.extras[key] {
                return lengths.resolve(raw, basis: basis)
            }
            return nil
        default:
            guard let raw = get(key, slot: slot), !raw.isEmpty else { return nil }
            return lengths.resolve(raw, basis: basis)
        }
        guard !non.extras.isEmpty, let raw = non.extras[key], !raw.isEmpty else { return nil }
        return lengths.resolve(raw, basis: basis)
    }

    /// Typed lookup for sizing dimensions (`width`, `height`, `min-*`, `max-*`, `top`, `right`, `bottom`, `left`).
    package func sizingDimension(_ key: String) -> CSSDimension? {
        guard let s = nonInheritedStorage.sizing else { return nil }
        switch key {
        case "width": return s.width
        case "height": return s.height
        case "min-width": return s.minWidth
        case "min-height": return s.minHeight
        case "max-width": return s.maxWidth
        case "max-height": return s.maxHeight
        case "top": return s.top
        case "right": return s.right
        case "bottom": return s.bottom
        case "left": return s.left
        case "flex-grow": return s.flexGrow
        case "flex-shrink": return s.flexShrink
        case "flex-basis": return s.flexBasis
        default: return nil
        }
    }

    /// Typed lookup for spacing dimensions (`margin-*`, `padding-*`, `row-gap`, `column-gap`).
    package func spacingDimension(_ key: String) -> CSSDimension? {
        guard let s = nonInheritedStorage.spacing else { return nil }
        switch key {
        case "margin-top": return s.marginTop
        case "margin-right": return s.marginRight
        case "margin-bottom": return s.marginBottom
        case "margin-left": return s.marginLeft
        case "padding-top": return s.paddingTop
        case "padding-right": return s.paddingRight
        case "padding-bottom": return s.paddingBottom
        case "padding-left": return s.paddingLeft
        case "row-gap": return s.rowGap
        case "column-gap": return s.columnGap
        default: return nil
        }
    }

    /// Typed lookup for physical border side style & width (`0=top, 1=right, 2=bottom, 3=left`).
    package func borderStyleAndWidth(side: Int) -> (style: CSSBorderLineStyle?, width: CSSDimension?) {
        guard let b = nonInheritedStorage.border else { return (nil, nil) }
        switch side {
        case 0: return (b.topStyle, b.topWidth)
        case 1: return (b.rightStyle, b.rightWidth)
        case 2: return (b.bottomStyle, b.bottomWidth)
        case 3: return (b.leftStyle, b.leftWidth)
        default: return (nil, nil)
        }
    }

    package var outlineStyleValue: CSSBorderLineStyle? { nonInheritedStorage.outlineStyle }

    /// Fast-path border width resolution avoiding dictionary lookups when no borders are set.
    package var hasPhysicalBorder: Bool {
        if let b = nonInheritedStorage.border {
            if b.topStyle?.drawsBorder == true || b.rightStyle?.drawsBorder == true
                || b.bottomStyle?.drawsBorder == true || b.leftStyle?.drawsBorder == true
            {
                return true
            }
        }
        guard !nonInheritedStorage.extras.isEmpty else { return false }
        return nonInheritedStorage.extras["border-top-style"] != nil
            || nonInheritedStorage.extras["border-right-style"] != nil
            || nonInheritedStorage.extras["border-bottom-style"] != nil
            || nonInheritedStorage.extras["border-left-style"] != nil
    }

    /// Fast-path margin check: returns false when neither typed spacing nor extra margins exist.
    package var hasDeclaredMargin: Bool {
        if let s = nonInheritedStorage.spacing,
            s.marginTop != nil || s.marginRight != nil || s.marginBottom != nil || s.marginLeft != nil
        {
            return true
        }
        guard !nonInheritedStorage.extras.isEmpty else { return false }
        return nonInheritedStorage.extras["margin"] != nil
            || nonInheritedStorage.extras["margin-top"] != nil
            || nonInheritedStorage.extras["margin-right"] != nil
            || nonInheritedStorage.extras["margin-bottom"] != nil
            || nonInheritedStorage.extras["margin-left"] != nil
    }

    /// Fast-path padding check: returns false when neither typed spacing nor extra paddings exist.
    package var hasDeclaredPadding: Bool {
        if let s = nonInheritedStorage.spacing,
            s.paddingTop != nil || s.paddingRight != nil || s.paddingBottom != nil || s.paddingLeft != nil
        {
            return true
        }
        guard !nonInheritedStorage.extras.isEmpty else { return false }
        return nonInheritedStorage.extras["padding"] != nil
            || nonInheritedStorage.extras["padding-top"] != nil
            || nonInheritedStorage.extras["padding-right"] != nil
            || nonInheritedStorage.extras["padding-bottom"] != nil
            || nonInheritedStorage.extras["padding-left"] != nil
    }

    // MARK: - String Subscript (Exact CSS Text Round-Trip)

    public subscript(name: String) -> String? {
        get {
            if name.isCustomPropertyName {
                return customProperties.isEmpty ? nil : customProperties[name]
            }
            if inheritedStorage === InheritedStorage.empty
                && nonInheritedStorage === NonInheritedStorage.empty
            {
                return nil
            }
            return get(name, slot: StylePropertySlot.classify(name))
        }
        set {
            set(name, slot: StylePropertySlot.classify(name), to: newValue)
        }
    }

    /// Writes a declaration whose typed value was pre-parsed when the stylesheet was parsed,
    /// avoiding repeated string parsing on every matching element during cascade.
    mutating func setParsed(
        _ name: String,
        slot: StylePropertySlot,
        value: String,
        parsed: ParsedStyleValue?
    ) {
        guard let parsed else {
            set(name, slot: slot, to: value)
            return
        }
        switch (slot, parsed) {
        case (.color, .color(let v)): setInheritedDirect(name, v, \.color)
        case (.fontSize, .dimension(let v)): setInheritedDirect(name, v, \.fontSize)
        case (.fontWeight, .double(let v)): setInheritedDirect(name, v, \.fontWeight)
        case (.fontWidth, .double(let v)): setInheritedDirect(name, v, \.fontWidth)
        case (.fontStyle, .rawByte(let b)):
            setInheritedDirect(name, CSSFontStyleKeyword(rawValue: b)!, \.fontStyle)
        case (.lineHeight, .dimension(let v)): setInheritedDirect(name, v, \.lineHeight)
        case (.letterSpacing, .dimension(let v)): setInheritedDirect(name, v, \.letterSpacing)
        case (.wordSpacing, .dimension(let v)): setInheritedDirect(name, v, \.wordSpacing)
        case (.visibility, .rawByte(let b)):
            setInheritedDirect(name, CSSVisibility(rawValue: b)!, \.visibility)
        case (.direction, .rawByte(let b)):
            setInheritedDirect(name, CSSTextDirection(rawValue: b)!, \.direction)
        case (.writingMode, .rawByte(let b)):
            setInheritedDirect(name, CSSWritingMode(rawValue: b)!, \.writingMode)
        case (.textAlign, .rawByte(let b)):
            setInheritedDirect(name, CSSTextAlign(rawValue: b)!, \.textAlign)
        case (.textAlignLast, .rawByte(let b)):
            setInheritedDirect(name, CSSTextAlign(rawValue: b)!, \.textAlignLast)
        case (.whiteSpaceCollapse, .rawByte(let b)):
            setInheritedDirect(name, CSSWhiteSpaceCollapse(rawValue: b)!, \.whiteSpaceCollapse)
        case (.textWrapMode, .rawByte(let b)):
            setInheritedDirect(name, CSSTextWrapMode(rawValue: b)!, \.textWrapMode)
        case (.textWrapStyle, .rawByte(let b)):
            setInheritedDirect(name, CSSTextWrapStyle(rawValue: b)!, \.textWrapStyle)
        case (.textTransform, .rawByte(let b)):
            setInheritedDirect(name, CSSTextTransform(rawValue: b)!, \.textTransform)
        case (.wordBreak, .rawByte(let b)):
            setInheritedDirect(name, CSSWordBreak(rawValue: b)!, \.wordBreak)
        case (.overflowWrap, .rawByte(let b)):
            setInheritedDirect(name, CSSOverflowWrap(rawValue: b)!, \.overflowWrap)
        case (.lineBreak, .rawByte(let b)):
            setInheritedDirect(name, CSSLineBreak(rawValue: b)!, \.lineBreak)
        case (.hyphens, .rawByte(let b)):
            setInheritedDirect(name, CSSHyphens(rawValue: b)!, \.hyphens)
        case (.pointerEvents, .rawByte(let b)):
            setInheritedDirect(name, CSSPointerEvents(rawValue: b)!, \.pointerEvents)
        case (.captionSide, .rawByte(let b)):
            setInheritedDirect(name, CSSCaptionSide(rawValue: b)!, \.captionSide)
        case (.emptyCells, .rawByte(let b)):
            setInheritedDirect(name, CSSEmptyCells(rawValue: b)!, \.emptyCells)
        case (.listStylePosition, .rawByte(let b)):
            setInheritedDirect(name, CSSListStylePosition(rawValue: b)!, \.listStylePosition)
        case (.rubyAlign, .rawByte(let b)):
            setInheritedDirect(name, CSSRubyAlign(rawValue: b)!, \.rubyAlign)
        case (.rubyPosition, .rawByte(let b)):
            setInheritedDirect(name, CSSRubyPosition(rawValue: b)!, \.rubyPosition)
        case (.imageRendering, .rawByte(let b)):
            setInheritedDirect(name, CSSImageRendering(rawValue: b)!, \.imageRendering)
        case (.imageOrientation, .rawByte(let b)):
            setInheritedDirect(name, CSSImageOrientation(rawValue: b)!, \.imageOrientation)
        case (.fillRule, .rawByte(let b)):
            setInheritedDirect(name, CSSFillRule(rawValue: b)!, \.fillRule)

        case (.display, .rawByte(let b)):
            let v = CSSDisplay(rawValue: b)!
            if nonInheritedStorage === NonInheritedStorage.empty,
                let singleton = NonInheritedStorage.singleton(forDisplay: v)
            {
                nonInheritedStorage = singleton
                return
            }
            setNonInheritedDirect(name, v, \.display)
        case (.position, .rawByte(let b)):
            setNonInheritedDirect(name, CSSPositionKind(rawValue: b)!, \.position)
        case (.overflowX, .rawByte(let b)):
            setNonInheritedDirect(name, CSSOverflowMode(rawValue: b)!, \.overflowX)
        case (.overflowY, .rawByte(let b)):
            setNonInheritedDirect(name, CSSOverflowMode(rawValue: b)!, \.overflowY)
        case (.floatSide, .rawByte(let b)):
            setNonInheritedDirect(name, CSSFloatSide(rawValue: b)!, \.floatSide)
        case (.clearSide, .rawByte(let b)):
            setNonInheritedDirect(name, CSSClearSide(rawValue: b)!, \.clearSide)
        case (.boxSizing, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBoxSizing(rawValue: b)!, \.boxSizing)
        case (.unicodeBidi, .rawByte(let b)):
            setNonInheritedDirect(name, CSSUnicodeBidi(rawValue: b)!, \.unicodeBidi)
        case (.flexDirection, .rawByte(let b)):
            setNonInheritedDirect(name, CSSFlexDirection(rawValue: b)!, \.flexDirection)
        case (.flexWrap, .rawByte(let b)):
            setNonInheritedDirect(name, CSSFlexWrap(rawValue: b)!, \.flexWrap)
        case (.textOverflow, .rawByte(let b)):
            setNonInheritedDirect(name, CSSTextOverflow(rawValue: b)!, \.textOverflow)
        case (.verticalAlign, .rawByte(let b)):
            setNonInheritedDirect(name, CSSVerticalAlignKeyword(rawValue: b)!, \.verticalAlignKeyword)
        case (.borderCollapse, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBorderCollapse(rawValue: b)!, \.borderCollapse)
        case (.tableLayout, .rawByte(let b)):
            setNonInheritedDirect(name, CSSTableLayout(rawValue: b)!, \.tableLayout)
        case (.objectFit, .rawByte(let b)):
            setNonInheritedDirect(name, CSSObjectFit(rawValue: b)!, \.objectFit)
        case (.isolation, .rawByte(let b)):
            setNonInheritedDirect(name, CSSIsolation(rawValue: b)!, \.isolation)
        case (.mixBlendMode, .rawByte(let b)):
            setNonInheritedDirect(name, CSSMixBlendMode(rawValue: b)!, \.mixBlendMode)
        case (.transformStyle, .rawByte(let b)):
            setNonInheritedDirect(name, CSSTransformStyle(rawValue: b)!, \.transformStyle)
        case (.backfaceVisibility, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBackfaceVisibility(rawValue: b)!, \.backfaceVisibility)
        case (.boxDecorationBreak, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBoxDecorationBreak(rawValue: b)!, \.boxDecorationBreak)
        case (.maskMode, .rawByte(let b)):
            setNonInheritedDirect(name, CSSMaskMode(rawValue: b)!, \.maskMode)
        case (.backgroundAttachment, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBackgroundAttachment(rawValue: b)!, \.backgroundAttachment)
        case (.backgroundClip, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBackgroundBox(rawValue: b)!, \.backgroundClip)
        case (.backgroundOrigin, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBackgroundBox(rawValue: b)!, \.backgroundOrigin)
        case (.outlineStyle, .rawByte(let b)):
            setNonInheritedDirect(name, CSSBorderLineStyle(rawValue: b)!, \.outlineStyle)
        case (.vectorEffect, .rawByte(let b)):
            setNonInheritedDirect(name, CSSVectorEffect(rawValue: b)!, \.vectorEffect)
        case (.appearance, .rawByte(let b)):
            setNonInheritedDirect(name, CSSAppearance(rawValue: b)!, \.appearance)
        case (.webkitAppearance, .rawByte(let b)):
            setNonInheritedDirect(name, CSSAppearance(rawValue: b)!, \.webkitAppearance)
        case (.resize, .rawByte(let b)):
            setNonInheritedDirect(name, CSSResizeMode(rawValue: b)!, \.resize)
        case (.scrollBehavior, .rawByte(let b)):
            setNonInheritedDirect(name, CSSScrollBehavior(rawValue: b)!, \.scrollBehavior)
        case (.containerType, .rawByte(let b)):
            setNonInheritedDirect(name, CSSContainerType(rawValue: b)!, \.containerType)
        case (.contentVisibility, .rawByte(let b)):
            setNonInheritedDirect(name, CSSContentVisibility(rawValue: b)!, \.contentVisibility)
        case (.userSelect, .rawByte(let b)):
            setNonInheritedDirect(name, CSSUserSelect(rawValue: b)!, \.userSelect)
        case (.marginTrim, .rawByte(let b)):
            setNonInheritedDirect(name, CSSMarginTrim(rawValue: b), \.marginTrim)
        case (.opacity, .double(let v)): setNonInheritedDirect(name, v, \.opacity)
        case (.zIndex, .zIndex(let v)): setNonInheritedDirect(name, v, \.zIndex)
        case (.order, .int32(let v)): setNonInheritedDirect(name, v, \.order)
        case (.backgroundColor, .color(let v)): setNonInheritedDirect(name, v, \.backgroundColor)

        case (.marginTop, .dimension(let v)): setSpacingDirect(name, v, \.marginTop)
        case (.marginRight, .dimension(let v)): setSpacingDirect(name, v, \.marginRight)
        case (.marginBottom, .dimension(let v)): setSpacingDirect(name, v, \.marginBottom)
        case (.marginLeft, .dimension(let v)): setSpacingDirect(name, v, \.marginLeft)
        case (.paddingTop, .dimension(let v)): setSpacingDirect(name, v, \.paddingTop)
        case (.paddingRight, .dimension(let v)): setSpacingDirect(name, v, \.paddingRight)
        case (.paddingBottom, .dimension(let v)): setSpacingDirect(name, v, \.paddingBottom)
        case (.paddingLeft, .dimension(let v)): setSpacingDirect(name, v, \.paddingLeft)
        case (.rowGap, .dimension(let v)): setSpacingDirect(name, v, \.rowGap)
        case (.columnGap, .dimension(let v)): setSpacingDirect(name, v, \.columnGap)

        case (.width, .dimension(let v)): setSizingDirect(name, v, \.width)
        case (.height, .dimension(let v)): setSizingDirect(name, v, \.height)
        case (.minWidth, .dimension(let v)): setSizingDirect(name, v, \.minWidth)
        case (.minHeight, .dimension(let v)): setSizingDirect(name, v, \.minHeight)
        case (.maxWidth, .dimension(let v)): setSizingDirect(name, v, \.maxWidth)
        case (.maxHeight, .dimension(let v)): setSizingDirect(name, v, \.maxHeight)
        case (.top, .dimension(let v)): setSizingDirect(name, v, \.top)
        case (.right, .dimension(let v)): setSizingDirect(name, v, \.right)
        case (.bottom, .dimension(let v)): setSizingDirect(name, v, \.bottom)
        case (.left, .dimension(let v)): setSizingDirect(name, v, \.left)
        case (.flexGrow, .dimension(let v)): setSizingDirect(name, v, \.flexGrow)
        case (.flexShrink, .dimension(let v)): setSizingDirect(name, v, \.flexShrink)
        case (.flexBasis, .dimension(let v)): setSizingDirect(name, v, \.flexBasis)

        case (.borderTopStyle, .rawByte(let b)):
            setBorderDirect(name, CSSBorderLineStyle(rawValue: b)!, \.topStyle)
        case (.borderRightStyle, .rawByte(let b)):
            setBorderDirect(name, CSSBorderLineStyle(rawValue: b)!, \.rightStyle)
        case (.borderBottomStyle, .rawByte(let b)):
            setBorderDirect(name, CSSBorderLineStyle(rawValue: b)!, \.bottomStyle)
        case (.borderLeftStyle, .rawByte(let b)):
            setBorderDirect(name, CSSBorderLineStyle(rawValue: b)!, \.leftStyle)
        case (.borderTopWidth, .dimension(let v)): setBorderDirect(name, v, \.topWidth)
        case (.borderRightWidth, .dimension(let v)): setBorderDirect(name, v, \.rightWidth)
        case (.borderBottomWidth, .dimension(let v)): setBorderDirect(name, v, \.bottomWidth)
        case (.borderLeftWidth, .dimension(let v)): setBorderDirect(name, v, \.leftWidth)
        case (.borderTopColor, .color(let v)): setBorderDirect(name, v, \.topColor)
        case (.borderRightColor, .color(let v)): setBorderDirect(name, v, \.rightColor)
        case (.borderBottomColor, .color(let v)): setBorderDirect(name, v, \.bottomColor)
        case (.borderLeftColor, .color(let v)): setBorderDirect(name, v, \.leftColor)

        default:
            set(name, slot: slot, to: value)
        }
    }

    @inline(__always)
    private mutating func setInheritedDirect<T: Equatable>(
        _ name: String,
        _ parsed: T,
        _ keyPath: ReferenceWritableKeyPath<InheritedStorage, T?>
    ) {
        if inheritedStorage[keyPath: keyPath] == parsed
            && (inheritedStorage.extras.isEmpty || inheritedStorage.extras[name] == nil)
        {
            return
        }
        let inh = ensureUniqueInherited()
        inh.assign(&inh[keyPath: keyPath], parsed)
        if !inh.extras.isEmpty { inh.setExtra(name, nil) }
    }

    @inline(__always)
    private mutating func setNonInheritedDirect<T: Equatable>(
        _ name: String,
        _ parsed: T,
        _ keyPath: ReferenceWritableKeyPath<NonInheritedStorage, T?>
    ) {
        if nonInheritedStorage[keyPath: keyPath] == parsed
            && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
        {
            return
        }
        let non = ensureUniqueNonInherited()
        non.assign(&non[keyPath: keyPath], parsed)
        if !non.extras.isEmpty { non.setExtra(name, nil) }
    }

    @inline(__always)
    private mutating func setSpacingDirect(
        _ name: String,
        _ parsed: CSSDimension,
        _ keyPath: ReferenceWritableKeyPath<SpacingStorage, CSSDimension?>
    ) {
        if nonInheritedStorage.spacing?[keyPath: keyPath] == parsed
            && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
        {
            return
        }
        let non = ensureUniqueNonInherited()
        let spacing = non.ensureUniqueSpacing()
        spacing.assign(&spacing[keyPath: keyPath], parsed)
        if !non.extras.isEmpty { non.setExtra(name, nil) }
    }

    @inline(__always)
    private mutating func setSizingDirect(
        _ name: String,
        _ parsed: CSSDimension,
        _ keyPath: ReferenceWritableKeyPath<SizingStorage, CSSDimension?>
    ) {
        if nonInheritedStorage.sizing?[keyPath: keyPath] == parsed
            && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
        {
            return
        }
        let non = ensureUniqueNonInherited()
        let sizing = non.ensureUniqueSizing()
        sizing.assign(&sizing[keyPath: keyPath], parsed)
        if !non.extras.isEmpty { non.setExtra(name, nil) }
    }

    @inline(__always)
    private mutating func setBorderDirect<T: Equatable>(
        _ name: String,
        _ parsed: T,
        _ keyPath: ReferenceWritableKeyPath<BorderStorage, T?>
    ) {
        if nonInheritedStorage.border?[keyPath: keyPath] == parsed
            && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
        {
            return
        }
        let non = ensureUniqueNonInherited()
        let border = non.ensureUniqueBorder()
        border.assign(&border[keyPath: keyPath], parsed)
        if !non.extras.isEmpty { non.setExtra(name, nil) }
    }

    func get(_ name: String, slot: StylePropertySlot) -> String? {
        let inh = inheritedStorage
        let non = nonInheritedStorage
        switch slot {
        case .custom:
            return customProperties[name]

        // Inherited
        case .color:
            return inh.color?.cssText ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .fontFamily:
            return inh.fontFamily
        case .fontSize:
            return inh.fontSize?.cssText ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .fontWeight:
            if let v = inh.fontWeight { return CSSDimension.serializeDouble(v) }
            return inh.extras.isEmpty ? nil : inh.extras[name]
        case .fontWidth:
            if let v = inh.fontWidth { return CSSDimension.serializeDouble(v) + "%" }
            return inh.extras.isEmpty ? nil : inh.extras[name]
        case .fontStyle:
            return inh.fontStyle?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .lineHeight:
            return inh.lineHeight?.cssText ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .letterSpacing:
            return inh.letterSpacing?.cssText ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .wordSpacing:
            return inh.wordSpacing?.cssText ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .visibility:
            return inh.visibility?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .direction:
            return inh.direction?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .writingMode:
            return inh.writingMode?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .textAlign:
            return inh.textAlign?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .textAlignLast:
            return inh.textAlignLast?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .whiteSpaceCollapse:
            return inh.whiteSpaceCollapse?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .textWrapMode:
            return inh.textWrapMode?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .textWrapStyle:
            return inh.textWrapStyle?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .textTransform:
            return inh.textTransform?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .wordBreak:
            return inh.wordBreak?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .overflowWrap:
            return inh.overflowWrap?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .lineBreak:
            return inh.lineBreak?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .hyphens:
            return inh.hyphens?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .pointerEvents:
            return inh.pointerEvents?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .captionSide:
            return inh.captionSide?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .emptyCells:
            return inh.emptyCells?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .listStylePosition:
            return inh.listStylePosition?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .rubyAlign:
            return inh.rubyAlign?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .rubyPosition:
            return inh.rubyPosition?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .imageRendering:
            return inh.imageRendering?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .imageOrientation:
            return inh.imageOrientation?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .fillRule:
            return inh.fillRule?.rawKeyword ?? (inh.extras.isEmpty ? nil : inh.extras[name])
        case .otherInherited:
            return inh.extras.isEmpty ? nil : inh.extras[name]

        // Non-inherited core
        case .display:
            return non.display?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .position:
            return non.position?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .overflowX:
            return non.overflowX?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .overflowY:
            return non.overflowY?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .floatSide:
            return non.floatSide?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .clearSide:
            return non.clearSide?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .boxSizing:
            return non.boxSizing?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .unicodeBidi:
            return non.unicodeBidi?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .flexDirection:
            return non.flexDirection?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .flexWrap:
            return non.flexWrap?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .textOverflow:
            return non.textOverflow?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .verticalAlign:
            return non.verticalAlignKeyword?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderCollapse:
            return non.borderCollapse?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .tableLayout:
            return non.tableLayout?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .objectFit:
            return non.objectFit?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .isolation:
            return non.isolation?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .mixBlendMode:
            return non.mixBlendMode?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .transformStyle:
            return non.transformStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .backfaceVisibility:
            return non.backfaceVisibility?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .boxDecorationBreak:
            return non.boxDecorationBreak?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .maskMode:
            return non.maskMode?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .backgroundAttachment:
            return non.backgroundAttachment?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .backgroundClip:
            return non.backgroundClip?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .backgroundOrigin:
            return non.backgroundOrigin?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .outlineStyle:
            return non.outlineStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .vectorEffect:
            return non.vectorEffect?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .appearance:
            return non.appearance?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .webkitAppearance:
            return non.webkitAppearance?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .resize:
            return non.resize?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .scrollBehavior:
            return non.scrollBehavior?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .containerType:
            return non.containerType?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .contentVisibility:
            return non.contentVisibility?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .userSelect:
            return non.userSelect?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .marginTrim:
            return non.marginTrim?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .opacity:
            if let v = non.opacity { return CSSDimension.serializeDouble(v) }
            return non.extras.isEmpty ? nil : non.extras[name]
        case .zIndex:
            return non.zIndex?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .order:
            if let v = non.order { return String(v) }
            return non.extras.isEmpty ? nil : non.extras[name]
        case .backgroundColor:
            return non.backgroundColor?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])

        // Spacing
        case .marginTop:
            return non.spacing?.marginTop?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .marginRight:
            return non.spacing?.marginRight?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .marginBottom:
            return non.spacing?.marginBottom?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .marginLeft:
            return non.spacing?.marginLeft?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .paddingTop:
            return non.spacing?.paddingTop?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .paddingRight:
            return non.spacing?.paddingRight?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .paddingBottom:
            return non.spacing?.paddingBottom?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .paddingLeft:
            return non.spacing?.paddingLeft?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .rowGap:
            return non.spacing?.rowGap?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .columnGap:
            return non.spacing?.columnGap?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])

        // Sizing
        case .width:
            return non.sizing?.width?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .height:
            return non.sizing?.height?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .minWidth:
            return non.sizing?.minWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .minHeight:
            return non.sizing?.minHeight?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .maxWidth:
            return non.sizing?.maxWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .maxHeight:
            return non.sizing?.maxHeight?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .top:
            return non.sizing?.top?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .right:
            return non.sizing?.right?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .bottom:
            return non.sizing?.bottom?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .left:
            return non.sizing?.left?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .flexGrow:
            return non.sizing?.flexGrow?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .flexShrink:
            return non.sizing?.flexShrink?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .flexBasis:
            return non.sizing?.flexBasis?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])

        // Border
        case .borderTopStyle:
            return non.border?.topStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderRightStyle:
            return non.border?.rightStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderBottomStyle:
            return non.border?.bottomStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderLeftStyle:
            return non.border?.leftStyle?.rawKeyword ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderTopWidth:
            return non.border?.topWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderRightWidth:
            return non.border?.rightWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderBottomWidth:
            return non.border?.bottomWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderLeftWidth:
            return non.border?.leftWidth?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderTopColor:
            return non.border?.topColor?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderRightColor:
            return non.border?.rightColor?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderBottomColor:
            return non.border?.bottomColor?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])
        case .borderLeftColor:
            return non.border?.leftColor?.cssText ?? (non.extras.isEmpty ? nil : non.extras[name])

        case .otherNonInherited:
            return non.extras.isEmpty ? nil : non.extras[name]
        }
    }

    mutating func set(_ name: String, slot: StylePropertySlot, to newValue: String?) {
        switch slot {
        case .custom:
            // Setting a value that is already there would end the sharing.
            if customProperties[name] != newValue { customProperties[name] = newValue }
            return

        // Inherited typed slots
        case .color:
            setInheritedTyped(name, newValue, \.color, parse: CSSColorValue.init(exact:))
        case .fontFamily:
            guard inheritedStorage.fontFamily != newValue else { return }
            let inh = ensureUniqueInherited()
            inh.assign(&inh.fontFamily, newValue)
        case .fontSize:
            setInheritedTyped(name, newValue, \.fontSize, parse: CSSDimension.init(exact:))
        case .fontWeight:
            setInheritedTyped(name, newValue, \.fontWeight, parse: CSSDimension.parseCanonicalDouble)
        case .fontWidth:
            setInheritedTyped(name, newValue, \.fontWidth, parse: CSSDimension.parseCanonicalPercent)
        case .fontStyle:
            setInheritedTyped(name, newValue, \.fontStyle, parse: CSSFontStyleKeyword.init(exact:))
        case .lineHeight:
            setInheritedTyped(name, newValue, \.lineHeight, parse: CSSDimension.init(exact:))
        case .letterSpacing:
            setInheritedTyped(name, newValue, \.letterSpacing, parse: CSSDimension.init(exact:))
        case .wordSpacing:
            setInheritedTyped(name, newValue, \.wordSpacing, parse: CSSDimension.init(exact:))
        case .visibility:
            setInheritedTyped(name, newValue, \.visibility, parse: CSSVisibility.init(exact:))
        case .direction:
            setInheritedTyped(name, newValue, \.direction, parse: CSSTextDirection.init(exact:))
        case .writingMode:
            setInheritedTyped(name, newValue, \.writingMode, parse: CSSWritingMode.init(exact:))
        case .textAlign:
            setInheritedTyped(name, newValue, \.textAlign, parse: CSSTextAlign.init(exact:))
        case .textAlignLast:
            setInheritedTyped(name, newValue, \.textAlignLast, parse: CSSTextAlign.init(exact:))
        case .whiteSpaceCollapse:
            setInheritedTyped(name, newValue, \.whiteSpaceCollapse, parse: CSSWhiteSpaceCollapse.init(exact:))
        case .textWrapMode:
            setInheritedTyped(name, newValue, \.textWrapMode, parse: CSSTextWrapMode.init(exact:))
        case .textWrapStyle:
            setInheritedTyped(name, newValue, \.textWrapStyle, parse: CSSTextWrapStyle.init(exact:))
        case .textTransform:
            setInheritedTyped(name, newValue, \.textTransform, parse: CSSTextTransform.init(exact:))
        case .wordBreak:
            setInheritedTyped(name, newValue, \.wordBreak, parse: CSSWordBreak.init(exact:))
        case .overflowWrap:
            setInheritedTyped(name, newValue, \.overflowWrap, parse: CSSOverflowWrap.init(exact:))
        case .lineBreak:
            setInheritedTyped(name, newValue, \.lineBreak, parse: CSSLineBreak.init(exact:))
        case .hyphens:
            setInheritedTyped(name, newValue, \.hyphens, parse: CSSHyphens.init(exact:))
        case .pointerEvents:
            setInheritedTyped(name, newValue, \.pointerEvents, parse: CSSPointerEvents.init(exact:))
        case .captionSide:
            setInheritedTyped(name, newValue, \.captionSide, parse: CSSCaptionSide.init(exact:))
        case .emptyCells:
            setInheritedTyped(name, newValue, \.emptyCells, parse: CSSEmptyCells.init(exact:))
        case .listStylePosition:
            setInheritedTyped(name, newValue, \.listStylePosition, parse: CSSListStylePosition.init(exact:))
        case .rubyAlign:
            setInheritedTyped(name, newValue, \.rubyAlign, parse: CSSRubyAlign.init(exact:))
        case .rubyPosition:
            setInheritedTyped(name, newValue, \.rubyPosition, parse: CSSRubyPosition.init(exact:))
        case .imageRendering:
            setInheritedTyped(name, newValue, \.imageRendering, parse: CSSImageRendering.init(exact:))
        case .imageOrientation:
            setInheritedTyped(name, newValue, \.imageOrientation, parse: CSSImageOrientation.init(exact:))
        case .fillRule:
            setInheritedTyped(name, newValue, \.fillRule, parse: CSSFillRule.init(exact:))
        case .otherInherited:
            if inheritedStorage.extras[name] != newValue {
                ensureUniqueInherited().setExtra(name, newValue)
            }

        // Non-inherited core slots
        case .display:
            if let raw = newValue, let parsed = CSSDisplay(exact: raw) {
                if nonInheritedStorage === NonInheritedStorage.empty,
                    let singleton = NonInheritedStorage.singleton(forDisplay: parsed)
                {
                    nonInheritedStorage = singleton
                    return
                }
                if nonInheritedStorage.display == parsed
                    && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
                {
                    return
                }
                let non = ensureUniqueNonInherited()
                non.assign(&non.display, parsed)
                if !non.extras.isEmpty { non.setExtra(name, nil) }
            } else {
                setNonInheritedFallback(name, newValue, \.display)
            }
        case .position:
            setNonInheritedTyped(name, newValue, \.position, parse: CSSPositionKind.init(exact:))
        case .overflowX:
            setNonInheritedTyped(name, newValue, \.overflowX, parse: CSSOverflowMode.init(exact:))
        case .overflowY:
            setNonInheritedTyped(name, newValue, \.overflowY, parse: CSSOverflowMode.init(exact:))
        case .floatSide:
            setNonInheritedTyped(name, newValue, \.floatSide, parse: CSSFloatSide.init(exact:))
        case .clearSide:
            setNonInheritedTyped(name, newValue, \.clearSide, parse: CSSClearSide.init(exact:))
        case .boxSizing:
            setNonInheritedTyped(name, newValue, \.boxSizing, parse: CSSBoxSizing.init(exact:))
        case .unicodeBidi:
            setNonInheritedTyped(name, newValue, \.unicodeBidi, parse: CSSUnicodeBidi.init(exact:))
        case .flexDirection:
            setNonInheritedTyped(name, newValue, \.flexDirection, parse: CSSFlexDirection.init(exact:))
        case .flexWrap:
            setNonInheritedTyped(name, newValue, \.flexWrap, parse: CSSFlexWrap.init(exact:))
        case .textOverflow:
            setNonInheritedTyped(name, newValue, \.textOverflow, parse: CSSTextOverflow.init(exact:))
        case .verticalAlign:
            setNonInheritedTyped(
                name,
                newValue,
                \.verticalAlignKeyword,
                parse: CSSVerticalAlignKeyword.init(exact:)
            )
        case .borderCollapse:
            setNonInheritedTyped(name, newValue, \.borderCollapse, parse: CSSBorderCollapse.init(exact:))
        case .tableLayout:
            setNonInheritedTyped(name, newValue, \.tableLayout, parse: CSSTableLayout.init(exact:))
        case .objectFit:
            setNonInheritedTyped(name, newValue, \.objectFit, parse: CSSObjectFit.init(exact:))
        case .isolation:
            setNonInheritedTyped(name, newValue, \.isolation, parse: CSSIsolation.init(exact:))
        case .mixBlendMode:
            setNonInheritedTyped(name, newValue, \.mixBlendMode, parse: CSSMixBlendMode.init(exact:))
        case .transformStyle:
            setNonInheritedTyped(name, newValue, \.transformStyle, parse: CSSTransformStyle.init(exact:))
        case .backfaceVisibility:
            setNonInheritedTyped(
                name,
                newValue,
                \.backfaceVisibility,
                parse: CSSBackfaceVisibility.init(exact:)
            )
        case .boxDecorationBreak:
            setNonInheritedTyped(
                name,
                newValue,
                \.boxDecorationBreak,
                parse: CSSBoxDecorationBreak.init(exact:)
            )
        case .maskMode:
            setNonInheritedTyped(name, newValue, \.maskMode, parse: CSSMaskMode.init(exact:))
        case .backgroundAttachment:
            setNonInheritedTyped(
                name,
                newValue,
                \.backgroundAttachment,
                parse: CSSBackgroundAttachment.init(exact:)
            )
        case .backgroundClip:
            setNonInheritedTyped(name, newValue, \.backgroundClip, parse: CSSBackgroundBox.init(exact:))
        case .backgroundOrigin:
            setNonInheritedTyped(name, newValue, \.backgroundOrigin, parse: CSSBackgroundBox.init(exact:))
        case .outlineStyle:
            setNonInheritedTyped(name, newValue, \.outlineStyle, parse: CSSBorderLineStyle.init(exact:))
        case .vectorEffect:
            setNonInheritedTyped(name, newValue, \.vectorEffect, parse: CSSVectorEffect.init(exact:))
        case .appearance:
            setNonInheritedTyped(name, newValue, \.appearance, parse: CSSAppearance.init(exact:))
        case .webkitAppearance:
            setNonInheritedTyped(name, newValue, \.webkitAppearance, parse: CSSAppearance.init(exact:))
        case .resize:
            setNonInheritedTyped(name, newValue, \.resize, parse: CSSResizeMode.init(exact:))
        case .scrollBehavior:
            setNonInheritedTyped(name, newValue, \.scrollBehavior, parse: CSSScrollBehavior.init(exact:))
        case .containerType:
            setNonInheritedTyped(name, newValue, \.containerType, parse: CSSContainerType.init(exact:))
        case .contentVisibility:
            setNonInheritedTyped(
                name,
                newValue,
                \.contentVisibility,
                parse: CSSContentVisibility.init(exact:)
            )
        case .userSelect:
            setNonInheritedTyped(name, newValue, \.userSelect, parse: CSSUserSelect.init(exact:))
        case .marginTrim:
            setNonInheritedTyped(name, newValue, \.marginTrim) { raw in
                guard let parsed = CSSMarginTrim(cssValue: raw), parsed.cssText == raw else { return nil }
                return parsed
            }
        case .opacity:
            setNonInheritedTyped(name, newValue, \.opacity, parse: CSSDimension.parseCanonicalDouble)
        case .zIndex:
            setNonInheritedTyped(name, newValue, \.zIndex, parse: CSSZIndex.init(exact:))
        case .order:
            setNonInheritedTyped(name, newValue, \.order, parse: CSSDimension.parseCanonicalInt32)
        case .backgroundColor:
            setNonInheritedTyped(name, newValue, \.backgroundColor, parse: CSSColorValue.init(exact:))

        // Spacing sub-record
        case .marginTop: setSpacing(name, newValue, \.marginTop)
        case .marginRight: setSpacing(name, newValue, \.marginRight)
        case .marginBottom: setSpacing(name, newValue, \.marginBottom)
        case .marginLeft: setSpacing(name, newValue, \.marginLeft)
        case .paddingTop: setSpacing(name, newValue, \.paddingTop)
        case .paddingRight: setSpacing(name, newValue, \.paddingRight)
        case .paddingBottom: setSpacing(name, newValue, \.paddingBottom)
        case .paddingLeft: setSpacing(name, newValue, \.paddingLeft)
        case .rowGap: setSpacing(name, newValue, \.rowGap)
        case .columnGap: setSpacing(name, newValue, \.columnGap)

        // Sizing sub-record
        case .width: setSizing(name, newValue, \.width)
        case .height: setSizing(name, newValue, \.height)
        case .minWidth: setSizing(name, newValue, \.minWidth)
        case .minHeight: setSizing(name, newValue, \.minHeight)
        case .maxWidth: setSizing(name, newValue, \.maxWidth)
        case .maxHeight: setSizing(name, newValue, \.maxHeight)
        case .top: setSizing(name, newValue, \.top)
        case .right: setSizing(name, newValue, \.right)
        case .bottom: setSizing(name, newValue, \.bottom)
        case .left: setSizing(name, newValue, \.left)
        case .flexGrow: setSizing(name, newValue, \.flexGrow)
        case .flexShrink: setSizing(name, newValue, \.flexShrink)
        case .flexBasis: setSizing(name, newValue, \.flexBasis)

        // Border sub-record
        case .borderTopStyle: setBorder(name, newValue, \.topStyle, parse: CSSBorderLineStyle.init(exact:))
        case .borderRightStyle:
            setBorder(name, newValue, \.rightStyle, parse: CSSBorderLineStyle.init(exact:))
        case .borderBottomStyle:
            setBorder(name, newValue, \.bottomStyle, parse: CSSBorderLineStyle.init(exact:))
        case .borderLeftStyle:
            setBorder(name, newValue, \.leftStyle, parse: CSSBorderLineStyle.init(exact:))
        case .borderTopWidth: setBorder(name, newValue, \.topWidth, parse: CSSDimension.init(exact:))
        case .borderRightWidth: setBorder(name, newValue, \.rightWidth, parse: CSSDimension.init(exact:))
        case .borderBottomWidth: setBorder(name, newValue, \.bottomWidth, parse: CSSDimension.init(exact:))
        case .borderLeftWidth: setBorder(name, newValue, \.leftWidth, parse: CSSDimension.init(exact:))
        case .borderTopColor: setBorder(name, newValue, \.topColor, parse: CSSColorValue.init(exact:))
        case .borderRightColor: setBorder(name, newValue, \.rightColor, parse: CSSColorValue.init(exact:))
        case .borderBottomColor: setBorder(name, newValue, \.bottomColor, parse: CSSColorValue.init(exact:))
        case .borderLeftColor: setBorder(name, newValue, \.leftColor, parse: CSSColorValue.init(exact:))

        case .otherNonInherited:
            if nonInheritedStorage.extras[name] != newValue {
                ensureUniqueNonInherited().setExtra(name, newValue)
            }
        }
    }

    // MARK: - Copy-on-Write Mutation Helpers

    @inline(__always)
    private mutating func ensureUniqueInherited() -> InheritedStorage {
        if !isKnownUniquelyReferenced(&inheritedStorage) {
            inheritedStorage = inheritedStorage.copy()
        }
        return inheritedStorage
    }

    @inline(__always)
    private mutating func ensureUniqueNonInherited() -> NonInheritedStorage {
        if !isKnownUniquelyReferenced(&nonInheritedStorage) {
            nonInheritedStorage = nonInheritedStorage.copy()
        }
        return nonInheritedStorage
    }

    @inline(__always)
    private mutating func setInheritedTyped<T: Equatable>(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<InheritedStorage, T?>,
        parse: (String) -> T?
    ) {
        if let raw = newValue, let parsed = parse(raw) {
            if inheritedStorage[keyPath: keyPath] == parsed
                && (inheritedStorage.extras.isEmpty || inheritedStorage.extras[name] == nil)
            {
                return
            }
            let inh = ensureUniqueInherited()
            inh.assign(&inh[keyPath: keyPath], parsed)
            if !inh.extras.isEmpty { inh.setExtra(name, nil) }
        } else {
            let existingTyped = inheritedStorage[keyPath: keyPath]
            let existingExtra = inheritedStorage.extras.isEmpty ? nil : inheritedStorage.extras[name]
            if existingTyped == nil && existingExtra == newValue { return }
            let inh = ensureUniqueInherited()
            if existingTyped != nil { inh.assign(&inh[keyPath: keyPath], nil) }
            inh.setExtra(name, newValue)
        }
    }

    @inline(__always)
    private mutating func setNonInheritedTyped<T: Equatable>(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<NonInheritedStorage, T?>,
        parse: (String) -> T?
    ) {
        if let raw = newValue, let parsed = parse(raw) {
            if nonInheritedStorage[keyPath: keyPath] == parsed
                && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
            {
                return
            }
            let non = ensureUniqueNonInherited()
            non.assign(&non[keyPath: keyPath], parsed)
            if !non.extras.isEmpty { non.setExtra(name, nil) }
        } else {
            setNonInheritedFallback(name, newValue, keyPath)
        }
    }

    @inline(__always)
    private mutating func setNonInheritedFallback<T: Equatable>(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<NonInheritedStorage, T?>
    ) {
        let existingTyped = nonInheritedStorage[keyPath: keyPath]
        let existingExtra = nonInheritedStorage.extras.isEmpty ? nil : nonInheritedStorage.extras[name]
        if existingTyped == nil && existingExtra == newValue { return }
        let non = ensureUniqueNonInherited()
        if existingTyped != nil { non.assign(&non[keyPath: keyPath], nil) }
        non.setExtra(name, newValue)
    }

    @inline(__always)
    private mutating func setSpacing(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<SpacingStorage, CSSDimension?>
    ) {
        if let raw = newValue, let parsed = CSSDimension(exact: raw) {
            if nonInheritedStorage.spacing?[keyPath: keyPath] == parsed
                && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
            {
                return
            }
            let non = ensureUniqueNonInherited()
            let spacing = non.ensureUniqueSpacing()
            spacing.assign(&spacing[keyPath: keyPath], parsed)
            if !non.extras.isEmpty { non.setExtra(name, nil) }
        } else {
            let existingTyped = nonInheritedStorage.spacing?[keyPath: keyPath]
            let existingExtra = nonInheritedStorage.extras.isEmpty ? nil : nonInheritedStorage.extras[name]
            if existingTyped == nil && existingExtra == newValue { return }
            let non = ensureUniqueNonInherited()
            if existingTyped != nil {
                let spacing = non.ensureUniqueSpacing()
                spacing.assign(&spacing[keyPath: keyPath], nil)
                if spacing.isEmpty { non.spacing = nil }
            }
            non.setExtra(name, newValue)
        }
    }

    @inline(__always)
    private mutating func setSizing(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<SizingStorage, CSSDimension?>
    ) {
        if let raw = newValue, let parsed = CSSDimension(exact: raw) {
            if nonInheritedStorage.sizing?[keyPath: keyPath] == parsed
                && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
            {
                return
            }
            let non = ensureUniqueNonInherited()
            let sizing = non.ensureUniqueSizing()
            sizing.assign(&sizing[keyPath: keyPath], parsed)
            if !non.extras.isEmpty { non.setExtra(name, nil) }
        } else {
            let existingTyped = nonInheritedStorage.sizing?[keyPath: keyPath]
            let existingExtra = nonInheritedStorage.extras.isEmpty ? nil : nonInheritedStorage.extras[name]
            if existingTyped == nil && existingExtra == newValue { return }
            let non = ensureUniqueNonInherited()
            if existingTyped != nil {
                let sizing = non.ensureUniqueSizing()
                sizing.assign(&sizing[keyPath: keyPath], nil)
                if sizing.isEmpty { non.sizing = nil }
            }
            non.setExtra(name, newValue)
        }
    }

    @inline(__always)
    private mutating func setBorder<T: Equatable>(
        _ name: String,
        _ newValue: String?,
        _ keyPath: ReferenceWritableKeyPath<BorderStorage, T?>,
        parse: (String) -> T?
    ) {
        if let raw = newValue, let parsed = parse(raw) {
            if nonInheritedStorage.border?[keyPath: keyPath] == parsed
                && (nonInheritedStorage.extras.isEmpty || nonInheritedStorage.extras[name] == nil)
            {
                return
            }
            let non = ensureUniqueNonInherited()
            let border = non.ensureUniqueBorder()
            border.assign(&border[keyPath: keyPath], parsed)
            if !non.extras.isEmpty { non.setExtra(name, nil) }
        } else {
            let existingTyped = nonInheritedStorage.border?[keyPath: keyPath]
            let existingExtra = nonInheritedStorage.extras.isEmpty ? nil : nonInheritedStorage.extras[name]
            if existingTyped == nil && existingExtra == newValue { return }
            let non = ensureUniqueNonInherited()
            if existingTyped != nil {
                let border = non.ensureUniqueBorder()
                border.assign(&border[keyPath: keyPath], nil)
                if border.isEmpty { non.border = nil }
            }
            non.setExtra(name, newValue)
        }
    }

    // MARK: - Diffing

    /// The names whose values differ, including those that only one style has.
    package func changedNames(from other: ComputedStyle) -> Set<String> {
        var changed = Set<String>()

        @inline(__always)
        func diff<T: Equatable>(_ name: String, _ a: T?, _ b: T?) {
            if a != b { changed.insert(name) }
        }

        func diffDict(_ a: [String: String], _ b: [String: String]) {
            guard a != b else { return }
            for (k, v) in a where b[k] != v { changed.insert(k) }
            for (k, v) in b where a[k] != v { changed.insert(k) }
        }

        if inheritedStorage !== other.inheritedStorage {
            let a = inheritedStorage
            let b = other.inheritedStorage
            diff("color", a.color, b.color)
            diff("font-family", a.fontFamily, b.fontFamily)
            diff("font-size", a.fontSize, b.fontSize)
            diff("font-weight", a.fontWeight, b.fontWeight)
            diff("font-width", a.fontWidth, b.fontWidth)
            diff("font-style", a.fontStyle, b.fontStyle)
            diff("line-height", a.lineHeight, b.lineHeight)
            diff("letter-spacing", a.letterSpacing, b.letterSpacing)
            diff("word-spacing", a.wordSpacing, b.wordSpacing)
            diff("visibility", a.visibility, b.visibility)
            diff("direction", a.direction, b.direction)
            diff("writing-mode", a.writingMode, b.writingMode)
            diff("text-align", a.textAlign, b.textAlign)
            diff("text-align-last", a.textAlignLast, b.textAlignLast)
            diff("white-space-collapse", a.whiteSpaceCollapse, b.whiteSpaceCollapse)
            diff("text-wrap-mode", a.textWrapMode, b.textWrapMode)
            diff("text-wrap-style", a.textWrapStyle, b.textWrapStyle)
            diff("text-transform", a.textTransform, b.textTransform)
            diff("word-break", a.wordBreak, b.wordBreak)
            diff("overflow-wrap", a.overflowWrap, b.overflowWrap)
            diff("line-break", a.lineBreak, b.lineBreak)
            diff("hyphens", a.hyphens, b.hyphens)
            diff("pointer-events", a.pointerEvents, b.pointerEvents)
            diff("caption-side", a.captionSide, b.captionSide)
            diff("empty-cells", a.emptyCells, b.emptyCells)
            diff("list-style-position", a.listStylePosition, b.listStylePosition)
            diff("ruby-align", a.rubyAlign, b.rubyAlign)
            diff("ruby-position", a.rubyPosition, b.rubyPosition)
            diff("image-rendering", a.imageRendering, b.imageRendering)
            diff("image-orientation", a.imageOrientation, b.imageOrientation)
            diff("fill-rule", a.fillRule, b.fillRule)
            diffDict(a.extras, b.extras)
        }

        if nonInheritedStorage !== other.nonInheritedStorage {
            let a = nonInheritedStorage
            let b = other.nonInheritedStorage
            diff("display", a.display, b.display)
            diff("position", a.position, b.position)
            diff("overflow-x", a.overflowX, b.overflowX)
            diff("overflow-y", a.overflowY, b.overflowY)
            diff("float", a.floatSide, b.floatSide)
            diff("clear", a.clearSide, b.clearSide)
            diff("box-sizing", a.boxSizing, b.boxSizing)
            diff("unicode-bidi", a.unicodeBidi, b.unicodeBidi)
            diff("flex-direction", a.flexDirection, b.flexDirection)
            diff("flex-wrap", a.flexWrap, b.flexWrap)
            diff("text-overflow", a.textOverflow, b.textOverflow)
            diff("vertical-align", a.verticalAlignKeyword, b.verticalAlignKeyword)
            diff("border-collapse", a.borderCollapse, b.borderCollapse)
            diff("table-layout", a.tableLayout, b.tableLayout)
            diff("object-fit", a.objectFit, b.objectFit)
            diff("isolation", a.isolation, b.isolation)
            diff("mix-blend-mode", a.mixBlendMode, b.mixBlendMode)
            diff("transform-style", a.transformStyle, b.transformStyle)
            diff("backface-visibility", a.backfaceVisibility, b.backfaceVisibility)
            diff("box-decoration-break", a.boxDecorationBreak, b.boxDecorationBreak)
            diff("mask-mode", a.maskMode, b.maskMode)
            diff("background-attachment", a.backgroundAttachment, b.backgroundAttachment)
            diff("background-clip", a.backgroundClip, b.backgroundClip)
            diff("background-origin", a.backgroundOrigin, b.backgroundOrigin)
            diff("outline-style", a.outlineStyle, b.outlineStyle)
            diff("vector-effect", a.vectorEffect, b.vectorEffect)
            diff("appearance", a.appearance, b.appearance)
            diff("-webkit-appearance", a.webkitAppearance, b.webkitAppearance)
            diff("resize", a.resize, b.resize)
            diff("scroll-behavior", a.scrollBehavior, b.scrollBehavior)
            diff("container-type", a.containerType, b.containerType)
            diff("content-visibility", a.contentVisibility, b.contentVisibility)
            diff("user-select", a.userSelect, b.userSelect)
            diff("margin-trim", a.marginTrim, b.marginTrim)
            diff("opacity", a.opacity, b.opacity)
            diff("z-index", a.zIndex, b.zIndex)
            diff("order", a.order, b.order)
            diff("background-color", a.backgroundColor, b.backgroundColor)

            if a.spacing !== b.spacing {
                let sa = a.spacing
                let sb = b.spacing
                diff("margin-top", sa?.marginTop, sb?.marginTop)
                diff("margin-right", sa?.marginRight, sb?.marginRight)
                diff("margin-bottom", sa?.marginBottom, sb?.marginBottom)
                diff("margin-left", sa?.marginLeft, sb?.marginLeft)
                diff("padding-top", sa?.paddingTop, sb?.paddingTop)
                diff("padding-right", sa?.paddingRight, sb?.paddingRight)
                diff("padding-bottom", sa?.paddingBottom, sb?.paddingBottom)
                diff("padding-left", sa?.paddingLeft, sb?.paddingLeft)
                diff("row-gap", sa?.rowGap, sb?.rowGap)
                diff("column-gap", sa?.columnGap, sb?.columnGap)
            }

            if a.sizing !== b.sizing {
                let sa = a.sizing
                let sb = b.sizing
                diff("width", sa?.width, sb?.width)
                diff("height", sa?.height, sb?.height)
                diff("min-width", sa?.minWidth, sb?.minWidth)
                diff("min-height", sa?.minHeight, sb?.minHeight)
                diff("max-width", sa?.maxWidth, sb?.maxWidth)
                diff("max-height", sa?.maxHeight, sb?.maxHeight)
                diff("top", sa?.top, sb?.top)
                diff("right", sa?.right, sb?.right)
                diff("bottom", sa?.bottom, sb?.bottom)
                diff("left", sa?.left, sb?.left)
                diff("flex-grow", sa?.flexGrow, sb?.flexGrow)
                diff("flex-shrink", sa?.flexShrink, sb?.flexShrink)
                diff("flex-basis", sa?.flexBasis, sb?.flexBasis)
            }

            if a.border !== b.border {
                let ba = a.border
                let bb = b.border
                diff("border-top-style", ba?.topStyle, bb?.topStyle)
                diff("border-right-style", ba?.rightStyle, bb?.rightStyle)
                diff("border-bottom-style", ba?.bottomStyle, bb?.bottomStyle)
                diff("border-left-style", ba?.leftStyle, bb?.leftStyle)
                diff("border-top-width", ba?.topWidth, bb?.topWidth)
                diff("border-right-width", ba?.rightWidth, bb?.rightWidth)
                diff("border-bottom-width", ba?.bottomWidth, bb?.bottomWidth)
                diff("border-left-width", ba?.leftWidth, bb?.leftWidth)
                diff("border-top-color", ba?.topColor, bb?.topColor)
                diff("border-right-color", ba?.rightColor, bb?.rightColor)
                diff("border-bottom-color", ba?.bottomColor, bb?.bottomColor)
                diff("border-left-color", ba?.leftColor, bb?.leftColor)
            }

            diffDict(a.extras, b.extras)
        }

        diffDict(customProperties, other.customProperties)
        return changed
    }
}

extension String {
    var isCustomPropertyName: Bool {
        var bytes = utf8.makeIterator()
        return bytes.next() == UInt8(ascii: "-") && bytes.next() == UInt8(ascii: "-")
    }
}
