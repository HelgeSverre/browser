import CSS
import CoreText
import DOM
import Foundation
import Graphics
import Platform

extension Node {
    /// HTML requires the literal prefix on the img itself, even when a
    /// preceding picture source supplies the selected sizes list.
    package var allowsAutoSizes: Bool {
        guard tag == "img", namespace == .html, self["loading"]?.asciiLowercased == "lazy",
            let sizes = self["sizes"]
        else { return false }
        let prefix = String(sizes.prefix(5)).asciiLowercased
        return prefix == "auto" || prefix == "auto,"
    }
}

// Preserve fractional values until a CSS length becomes a layout distance.
extension Double {
    func layoutUnit(
        _ rounding: FloatingPointRoundingRule = .towardZero,
        scale: Double = 1,
        from start: Double = 0
    ) -> Double {
        let units = 64 * scale
        func position(_ value: Double) -> Double {
            let scaled = value * units
            // At fractional scales a grid position converted to CSS pixels can
            // multiply back to just above the same unit. Keep that position.
            if rounding == .up {
                let lower = scaled.rounded(.down)
                if lower / units == value { return lower }
            }
            return scaled.rounded(rounding)
        }
        // Subtract whole units before converting the distance to CSS pixels.
        let distance = position(self) - position(start)
        return distance.isFinite ? distance / units : self - start
    }
}

public struct LayoutResult {
    public var displayList: DisplayList
    public var frames: [ObjectIdentifier: CGRect]
    /// Content rectangles available to embedded documents after replacement sizing.
    public var embeddedViewports: [ObjectIdentifier: CGRect]
    /// Embedded document paint order, used when their visible areas overlap.
    public internal(set) var embeddedViewportOrder: [ObjectIdentifier] = []
    public var contentHeight: Double
    public var links: [LinkRegion]
    public internal(set) var focusTargets: [FocusTarget] = []
    package var overridesNativeFocus = Set<ObjectIdentifier>()
    var scrollPorts: [ObjectIdentifier: ScrollPort] = [:]
    package var hitRegions: [HitRegion] = []
    package var listBoxes: [ListBoxSnapshot] = []
    package var ancestorClips = ObservationClips()
    package var programmaticFocusTargets: [FocusTarget] = []
    /// The painted embedded documents. Their content is also part of `displayList`.
    package var embeddedDisplayLists: [DisplayList] = []
    /// Set when painting stopped early because the executing thread's stack was nearly full.
    package internal(set) var stoppedForLowStack = false
}

/// Native popup controls reserve different space for overlay and classic scrollbars.
public enum ScrollbarStyle: Sendable, Equatable {
    case overlay, classic
}

public final class LayoutEngine {
    package typealias CanvasProvider = (Node) -> (size: CGSize, bitmap: CGImage?)
    package typealias ImageDimensions = (width: String?, height: String?)
    package typealias ImageProvider = (Node, CGSize) -> (image: DecodedImage?, dimensions: ImageDimensions?)
    package typealias VideoControlsProvider = (Node) -> VideoControlsViewState?
    package typealias EmbeddedContentProvider = (ObjectIdentifier, CGSize, Double, ScrollbarStyle) ->
        DisplayList?

    private(set) var engine: Engine
    private(set) var root: Box
    private var textIndex: RenderedText?
    /// The scroll position of the page for the sticky boxes in the index.
    private var textIndexScroll = 0.0
    private var scrollPorts: [ObjectIdentifier: ScrollPort] = [:]
    private let interactionCandidates: [Node]
    private var userActionMatcher: UserActionMatcher?
    private let embeddedContentProvider: EmbeddedContentProvider?
    package typealias PaintObserver = (CGSize, LayoutResult) -> Void
    /// Look up the observer at paint time so registration never invalidates layout.
    package var paintObserver: (() -> PaintObserver?)?
    /// Look up live custom highlights at paint time without invalidating layout.
    package var customHighlightsProvider: (() -> [HighlightLayer])?
    package var didPresent: ((LayoutEngine, LayoutViewport, LayoutResult) -> Void)?

    package func clientBoxes(scroll: Double) -> [ObjectIdentifier: ClientBox] {
        engine.sticky?.update(scroll: scroll)
        return root.clientBoxes(
            scroll: scroll,
            scale: engine.scale,
            viewport: engine.viewport,
            transforms: engine.positionedOrder != nil,
            sticky: engine.sticky,
            at: engine.timeline?.currentInstant ?? .now
        )
    }

    package func resizeBoxes(for targets: Set<ObjectIdentifier>) -> [ObjectIdentifier: ResizeBox] {
        root.resizeBoxes(for: targets, scale: engine.scale)
    }

    /// Returns the query container snapshots that apply to `node` (or to its
    /// generated pseudo-element when `pseudoElement` is non-nil).
    package func containerSnapshots(for node: Node, pseudoElement: String? = nil) -> [ContainerSnapshot] {
        let chain = node.flatTreeElementAncestors
        let depth: [ObjectIdentifier: Int] = Dictionary(
            uniqueKeysWithValues: chain.enumerated().map { (ObjectIdentifier($0.element), $0.offset) }
        )
        var bestDepth = Int.max
        var best: Box?
        var pending = [root]
        while let box = pending.popLast() {
            guard !box.isGenerated else { continue }
            if let d = depth[ObjectIdentifier(box.node)], d < bestDepth {
                bestDepth = d
                best = box
                if d == 0 { break }
            }
            pending.append(contentsOf: box.children)
        }
        guard let best else { return [] }
        if bestDepth == 0 {
            return pseudoElement != nil ? best.childContainers : best.ancestorContainers
        }
        return best.childContainers
    }

    /// CSSOM resolves a generated box's physical dimensions before transforms.
    /// Its parent in the box tree can differ from its originating element.
    package func generatedBox(for node: Node, pseudoElement: String) -> CSSUsedBox? {
        var pending = [root]
        while let box = pending.popLast() {
            if box.pseudoElement == pseudoElement, box.node.parent === node {
                guard !box.isInlineContainer, box.displayKind != .contents else { return nil }
                return box.used
            }
            if !box.isGenerated { pending.append(contentsOf: box.children) }
        }
        return nil
    }

    /// Report the initial layout and subsequent reflows even for clipped
    /// frames, which never request an embedded display list.
    package var didLayoutEmbeddedViewports: (([ObjectIdentifier: LayoutViewport]) -> Void)? {
        didSet { didLayoutEmbeddedViewports?(embeddedViewports()) }
    }

    /// Read all embedded content boxes before navigation without painting or
    /// entering any child document. Clipping and transforms don't affect size.
    package func embeddedViewports() -> [ObjectIdentifier: LayoutViewport] {
        var viewports: [ObjectIdentifier: LayoutViewport] = [:]
        var pending = [root]
        while let box = pending.popLast() {
            if box.embedsDocument, !box.isGenerated {
                viewports[ObjectIdentifier(box.node)] = LayoutViewport(
                    size: box.contentBox(in: box.frame).size,
                    scale: engine.scale,
                    scrollbarStyle: engine.scrollbarStyle
                )
            }
            pending.append(contentsOf: box.children)
        }
        return viewports
    }

    public var contentHeight: Double { root.frame.height + root.overflowExtent.height }
    public convenience init(
        _ document: Node,
        css: String,
        viewport: CGSize,
        images: [String: CGImage],
        fonts: [String: [Data]],
        scriptingEnabled: Bool = true,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) {
        let sheet = Self.styleSheet(
            css: css,
            scriptingEnabled: scriptingEnabled,
            viewport: viewport
        )
        self.init(
            document,
            sheet: sheet,
            viewport: viewport,
            images: images.mapValues(DecodedImage.init),
            fontSources: FontSource.sources(fonts, rules: sheet.fontFaces),
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
    }

    package static func styleSheet(css: String, scriptingEnabled: Bool, viewport: CGSize) -> StyleSheet {
        let defaults = scriptingEnabled ? scriptingUserAgentCSS : userAgentCSS
        return StyleSheet(author: css, userAgent: defaults, viewport: viewport)
    }

    package static func styleSheet(css: String, scriptingEnabled: Bool, viewportWidth: Double) -> StyleSheet {
        let defaults = scriptingEnabled ? scriptingUserAgentCSS : userAgentCSS
        return StyleSheet(author: css, userAgent: defaults, viewportWidth: viewportWidth)
    }

    package static func styleSheet(
        authorSheets: [ParsedAuthorStyleSheet],
        user: UserStyles? = nil,
        scriptingEnabled: Bool,
        viewportWidth: Double,
        viewportHeight: Double? = nil
    ) -> StyleSheet {
        let defaults = scriptingEnabled ? scriptingUserAgentCSS : userAgentCSS
        return StyleSheet(
            authorSheets: authorSheets,
            userAgent: defaults,
            user: user,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight
        )
    }

    package convenience init(
        _ document: Node,
        sheet: StyleSheet,
        viewport: CGSize,
        images: [String: DecodedImage],
        fontSources: [FontSource],
        scale: Double,
        scrollbarStyle: ScrollbarStyle,
        scrollOffsets: ElementScrollOffsets = ElementScrollOffsets(),
        imageProvider: ImageProvider? = nil,
        canvasProvider: CanvasProvider? = nil,
        videoControlsProvider: VideoControlsProvider? = nil,
        embeddedContentProvider: EmbeddedContentProvider? = nil
    ) {
        let tree = PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport,
            images: images,
            fontSources: fontSources,
            scale: scale,
            scrollbarStyle: scrollbarStyle,
            scrollOffsets: scrollOffsets,
            imageProvider: imageProvider,
            canvasProvider: canvasProvider,
            videoControlsProvider: videoControlsProvider
        )
        self.init(tree, embeddedContentProvider: embeddedContentProvider)
    }

    package init(
        _ tree: PreparedLayout,
        timeline: DocumentTimeline = DocumentTimeline(),
        requestFonts: ((Set<String>) -> Void)? = nil,
        embeddedContentProvider: EmbeddedContentProvider? = nil
    ) {
        engine = tree.engine
        engine.timeline = timeline
        root = tree.root
        engine.requestFonts = requestFonts
        self.embeddedContentProvider = embeddedContentProvider
        // Tree order survives reflow, scrolling and changes to paint order.
        interactionCandidates = tree.root.node.flatTreeDescendants.filter(\.canReceiveInteraction)
        engine.layoutDocument(root)
        userActionMatcher = engine.sheet.userActionMatcher(in: tree.root.node)
    }

    /// Rebuild the edited element's boxes to bind the new text nodes. Other
    /// elements keep their cascade, but line breaks can affect the whole flow.
    package func reflowText(in element: Node) { reflowText(in: [ObjectIdentifier(element)]) }

    private func reflowText(in elements: Set<ObjectIdentifier>) {
        textIndex = nil
        engine.clearTextMeasurements()
        root = engine.reflow(root, rebuilding: elements)
        engine.layoutDocument(root)
    }

    /// Shape fields again after an edit or a caret move. Selectors that depend on a value go
    /// through `updateUserActions`, so typing never restyles the document.
    package func reflowTextControls(_ controls: Set<ObjectIdentifier>) {
        reflowText(in: controls)
        didLayoutEmbeddedViewports?(embeddedViewports())
    }

    /// Image arrivals don't change selector matches. Keep the cascade even
    /// when a newly replaced inline or an intrinsic size requires reflow.
    package func refreshImages(_ images: [String: DecodedImage], provider: @escaping ImageProvider)
        -> Bool
    {
        engine.scrollGeometry = nil
        switch engine.updateImages(in: root, images: images, provider: provider) {
        case .paint: return false
        case .reflow: root = engine.reflow(root)
        case .rebuild: root = engine.build(root.node)
        }
        textIndex = nil
        engine.layoutDocument(root)
        didLayoutEmbeddedViewports?(embeddedViewports())
        return true
    }

    public func resize(to size: CGSize, scale: Double? = nil, scrollbarStyle: ScrollbarStyle? = nil) {
        let newScale = scale.map(Engine.validScale) ?? engine.scale
        let newStyle = scrollbarStyle ?? engine.scrollbarStyle
        let controlsChanged = newStyle != engine.scrollbarStyle
        guard size != engine.viewport || newScale != engine.scale || controlsChanged else { return }
        textIndex = nil
        let fontsChanged = engine.fonts.resize(to: size)
        let mediaChanged = fontsChanged || engine.sheet.mediaChanges(at: size)
        let recascade =
            controlsChanged || newScale != engine.scale || mediaChanged || engine.hasQueryContainers
        // A selector that was outside its media range may have changed while
        // the interaction matcher was ignoring it.
        if mediaChanged && !engine.sheet.userActions.isEmpty { engine.clearMatches() }
        engine.scrollbarStyle = newStyle
        engine.scale = newScale
        engine.viewport = size
        engine.sheet = engine.sheet.resized(to: size)
        root = recascade ? engine.build(root.node) : engine.reflow(root)
        engine.layoutDocument(root)
        if recascade { userActionMatcher = engine.sheet.userActionMatcher(in: root.node) }
        didLayoutEmbeddedViewports?(embeddedViewports())
    }
    /// A canvas height extends painting below the viewport, as in a capture of the whole
    /// document. Layout, viewport units and fixed positioning keep using the viewport.
    public func paint(scroll: Double, canvasHeight: Double? = nil) -> LayoutResult {
        paintFrame(scroll: scroll, canvasHeight: canvasHeight)
    }

    /// This is not a new document presentation. Avoid publishing a fictitious
    /// scroll to scripts, observers, child documents or input dispatch.
    package func scrollSnapshot(near scroll: Double = 0, palette: SelectionPalette) -> (
        ScrollSnapshot, LayoutResult
    )? {
        guard contentHeight > engine.viewport.height, contentHeight.isFinite,
            engine.sticky?.followsPage != true
        else { return nil }
        expireEffects()
        let recording = ScrollSnapshot.Recording(
            size: CGSize(width: engine.viewport.width, height: contentHeight),
            viewport: engine.viewport,
            scroll: scroll
        )
        let result = engine.paint(
            root,
            scroll: 0,
            canvasHeight: contentHeight,
            scale: engine.scale,
            candidates: interactionCandidates,
            embeddedContentProvider: nil,
            controlSelectionPalette: palette,
            recording: recording
        )
        guard recording.supported, result.embeddedViewports.values.allSatisfy(\.isEmpty) else { return nil }
        let snapshot = ScrollSnapshot(result.displayList, recording: recording, scale: engine.scale)
        return (snapshot, result)
    }

    package func paint(
        scroll: Double,
        selection: TextSelection?,
        customHighlights: [HighlightLayer]? = nil,
        palette: SelectionPalette
    ) -> LayoutResult {
        let selectedFragments =
            if let selection, !selection.isCollapsed {
                selectionFragments(for: selection, scroll: scroll)
            } else {
                [TextSelectionFragment]()
            }
        let layers = customHighlights ?? customHighlightsProvider?() ?? []
        let highlights = makeSelectionPaint(
            selectedFragments: selectedFragments,
            customHighlights: layers,
            scroll: scroll,
            palette: palette
        )
        return paintFrame(
            scroll: scroll,
            selection: highlights,
            palette: palette,
            resolvesCustomHighlights: false
        )
    }

    private func makeSelectionPaint(
        selectedFragments: [TextSelectionFragment],
        customHighlights: [HighlightLayer],
        scroll: Double,
        palette: SelectionPalette
    ) -> SelectionPaint? {
        var customLayers: [SelectionPaint.CustomLayer] = []
        if !customHighlights.isEmpty {
            let ordered = customHighlights.enumerated().sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority < rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }
            for (_, layer) in ordered {
                guard engine.sheet.hasHighlightStyle(named: layer.name) else { continue }
                var fragments: [TextSelectionFragment] = []
                for range in layer.ranges where !range.isCollapsed {
                    fragments.append(contentsOf: selectionFragments(for: range, scroll: scroll))
                }
                guard !fragments.isEmpty else { continue }
                customLayers.append(
                    SelectionPaint.CustomLayer(
                        name: layer.name,
                        rectsByContainer: SelectionPaint.index(fragments)
                    )
                )
            }
        }
        guard !selectedFragments.isEmpty || !customLayers.isEmpty else { return nil }
        return SelectionPaint(
            selectedFragments,
            customHighlights: customLayers,
            palette: palette,
            engine: engine
        )
    }

    package func hasHighlightStyle(named name: String) -> Bool {
        engine.sheet.hasHighlightStyle(named: name)
    }

    package func textSelection(
        startContainer: Node,
        startOffset: Int,
        endContainer: Node,
        endOffset: Int,
        scroll: Double = 0
    ) -> TextSelection? {
        renderedText(scroll: scroll).selection(
            startContainer: startContainer,
            startOffset: startOffset,
            endContainer: endContainer,
            endOffset: endOffset
        )
    }

    package func paintEmbedded(scroll: Double) -> LayoutResult {
        paintFrame(scroll: scroll, transparent: true)
    }

    func paint(
        scroll: Double,
        hasStackSpace: (() -> Bool)?,
        reportLowStack: ((String) -> Void)?
    ) -> LayoutResult {
        paintFrame(scroll: scroll, hasStackSpace: hasStackSpace, reportLowStack: reportLowStack)
    }

    private func paintFrame(
        scroll: Double,
        stickyScroll: Double? = nil,
        canvasHeight: Double? = nil,
        selection: SelectionPaint? = nil,
        palette: SelectionPalette = .fallback,
        transparent: Bool = false,
        publishesGeometry: Bool = true,
        resolvesCustomHighlights: Bool = true,
        hasStackSpace: (() -> Bool)? = nil,
        reportLowStack: ((String) -> Void)? = nil
    ) -> LayoutResult {
        expireEffects()
        var activeSelection = selection
        if activeSelection == nil, publishesGeometry, resolvesCustomHighlights,
            let customHighlightsProvider
        {
            let layers = customHighlightsProvider()
            if !layers.isEmpty {
                activeSelection = makeSelectionPaint(
                    selectedFragments: [],
                    customHighlights: layers,
                    scroll: scroll,
                    palette: palette
                )
            }
        }
        let observer = publishesGeometry ? paintObserver?() : nil
        let result = engine.paint(
            root,
            scroll: scroll,
            stickyScroll: stickyScroll,
            canvasHeight: canvasHeight,
            scale: engine.scale,
            candidates: interactionCandidates,
            embeddedContentProvider: publishesGeometry ? embeddedContentProvider : nil,
            selection: activeSelection,
            controlSelectionPalette: palette,
            transparent: transparent,
            observesGeometry: observer != nil,
            hasStackSpace: hasStackSpace,
            reportLowStack: reportLowStack
        )
        if publishesGeometry {
            scrollPorts = result.scrollPorts
            engine.timeline?.didPaint(result.displayList)
        }
        if publishesGeometry, let didPresent {
            didPresent(
                self,
                LayoutViewport(
                    size: engine.viewport,
                    scroll: scroll,
                    scale: engine.scale,
                    scrollbarStyle: engine.scrollbarStyle
                ),
                result
            )
        }
        observer?(engine.viewport, result)
        return result
    }

    /// Interaction changes can affect siblings and ancestors, generated content,
    /// or previously hidden elements. Keep the parsed sheet and loaded assets.
    package func updateUserActions(_ changes: UserActionState) -> Bool {
        let repaintsCaret =
            changes.contains(.focus) && interactionCandidates.contains(where: \.isTextEntryControl)
        guard !engine.sheet.userActions.isDisjoint(with: changes) else { return repaintsCaret }
        var update: Engine.PaintStyleUpdate
        if let changed = userActionMatcher?.changedElements(for: changes) {
            guard !changed.isEmpty else { return repaintsCaret }
            var changedIDs = Set<ObjectIdentifier>()
            var ancestorIDs = Set<ObjectIdentifier>()
            var invalidatedSVG = Set<ObjectIdentifier>()
            func addAncestors(of node: Node) {
                var current = node.flatTreeParent
                while let ancestor = current {
                    let ancestorID = ObjectIdentifier(ancestor)
                    if !ancestorIDs.insert(ancestorID).inserted { break }
                    current = ancestor.flatTreeParent
                }
            }
            for node in changed {
                changedIDs.insert(ObjectIdentifier(node))
                addAncestors(of: node)
                // SVG descendants have no boxes of their own. Repaint the enclosing image.
                if node.namespace == .svg,
                    let svg = node.elementAncestors.last(where: { $0.tag == "svg" })
                {
                    invalidatedSVG.insert(ObjectIdentifier(svg))
                }
            }
            if !invalidatedSVG.isEmpty, engine.sharesSVGElements {
                root.visitStyleTree { box in
                    guard box.dependsOnOtherSVG else { return }
                    invalidatedSVG.insert(ObjectIdentifier(box.node))
                    addAncestors(of: box.node)
                }
            }
            update = Engine.PaintStyleUpdate(changedIDs: changedIDs, ancestorIDs: ancestorIDs)
            update.invalidatedSVG = invalidatedSVG
            engine.evictMatches(for: changedIDs)
        } else {
            // A retained attribute update can change the match baseline for this state.
            userActionMatcher = engine.sheet.userActionMatcher(in: root.node)
            update = Engine.PaintStyleUpdate()
            engine.clearMatches()
        }
        textIndex = nil
        if engine.updatePaintStyles(root, update: &update) {
            if update.invalidatesScrollGeometry || update.effectsChanged {
                engine.scrollGeometry = nil
            }
            return true
        }
        root = engine.build(root.node)
        engine.layoutDocument(root)
        didLayoutEmbeddedViewports?(embeddedViewports())
        return true
    }

    /// Each wheel axis chains independently until a scroll container moves.
    package func scroll(at id: ObjectIdentifier, by delta: CGVector) -> CGVector {
        var remaining = delta
        var port = scrollPorts[id]
        while let current = port, remaining != .zero {
            let overflow = current.box.overflow
            let movement = scroll(
                current,
                by: CGVector(
                    dx: overflow.allowsWheelX ? remaining.dx : 0,
                    dy: overflow.allowsWheelY ? remaining.dy : 0
                ),
                wheel: true
            )
            if movement.dx != 0 { remaining.dx = 0 }
            if movement.dy != 0 { remaining.dy = 0 }
            if current.containsOverscroll.x { remaining.dx = 0 }
            if current.containsOverscroll.y { remaining.dy = 0 }
            port = current.parent
        }
        return remaining
    }

    /// Reveal from the inside out. Each scroll changes the target for the next ancestor.
    package func reveal(_ id: ObjectIdentifier, rect: CGRect) -> CGRect {
        var port = scrollPorts[id]?.ancestor(of: id)
        var target = rect
        while let current = port {
            let area = current.bounds.inset(by: current.box.scrollPadding(in: current.bounds.size))
            let movement = scroll(current, by: target.revealOffset(in: area))
            target = target.offsetBy(dx: -movement.dx, dy: -movement.dy)
            port = current.parent
        }
        return target
    }

    private func scroll(_ port: ScrollPort, by delta: CGVector, wheel: Bool = false) -> CGVector {
        guard delta.dx.isFinite, delta.dy.isFinite, delta != .zero else { return .zero }
        let previous = wheel ? port.box.wheelOffset : port.box.scrollOffset
        let point = CGPoint(x: previous.x + delta.dx, y: previous.y + delta.dy)
        let movement = scroll(port.box, to: point, wheel: wheel)
        guard wheel else { return movement }
        // A fractional wheel movement belongs to this port even before its
        // visible offset changes. Only chain axes that reached their limit.
        let next = port.box.wheelOffset
        return CGVector(dx: next.x - previous.x, dy: next.y - previous.y)
    }

    package func clampedScrollOffset(for client: ClientBox, to point: CGPoint) -> CGPoint {
        guard let box = client.scrollContainer else { return client.scrollOffset }
        return box.clampedScrollOffset(for: point)
    }

    package func scroll(_ client: ClientBox, to point: CGPoint) -> Bool {
        guard let box = client.scrollContainer else { return false }
        return scroll(box, to: point) != .zero
    }

    private func scroll(_ box: Box, to point: CGPoint, wheel: Bool = false) -> CGVector {
        let previous = box.scrollOffset
        box.setScrollOffset(point, wheel: wheel)
        let next = box.scrollOffset
        guard next != previous else { return .zero }
        engine.scrollGeometry = nil
        engine.scrollOffsets[box.node] = next
        textIndex = nil
        return CGVector(dx: next.x - previous.x, dy: next.y - previous.y)
    }

    package enum AttributeStyleUpdate { case unchanged, paint, rebuild }

    private lazy var attributeSelectors = engine.sheet.attributeSelectorNames

    /// For attributes without native semantics, only a selector or a generated
    /// value can change an existing layout.
    package func usesStyleAttribute(_ name: String) -> Bool {
        attributeSelectors.contains(name) || engine.generatedAttributes.contains(name)
    }

    /// An attribute may affect other elements through selectors.
    package func updateAttributeStyles() -> AttributeStyleUpdate {
        engine.clearMatches()
        userActionMatcher = nil
        var update = Engine.PaintStyleUpdate(attributesChanged: true)
        guard engine.updatePaintStyles(root, update: &update) else {
            update.restore()
            engine.clearMatches()
            return .rebuild
        }
        // Selection colors are resolved when painting the highlighted range,
        // independently of the normal box styles compared above.
        guard !update.previous.isEmpty || update.effectsChanged else {
            return engine.sheet.hasSelectionRules ? .paint : .unchanged
        }
        textIndex = nil
        return .paint
    }

    /// Reuse the shaped text across edits and scrolls, until layout changes.
    package func matches(for query: String, scroll: Double = 0) -> [TextMatch] {
        guard !query.isEmpty else { return [] }
        return renderedText(scroll: scroll).matches(for: query)
    }

    package func textPosition(at point: CGPoint, scroll: Double) -> Int? {
        renderedText(scroll: scroll).position(at: point, scroll: scroll)
    }

    package func caretPosition(at point: CGPoint, scroll: Double) -> (node: Node, offset: Int, rect: CGRect)?
    {
        renderedText(scroll: scroll).caretPosition(at: point, scroll: scroll)
    }

    package func textPosition(at point: CGPoint, scroll: Double, extendingFrom anchor: Int) -> Int? {
        renderedText(scroll: scroll).position(at: point, scroll: scroll, extendingFrom: anchor)
    }

    package func textSelection(
        at point: CGPoint,
        scroll: Double,
        granularity: TextGranularity = .character,
        extendingFrom anchor: Int? = nil
    ) -> TextSelection? {
        renderedText(scroll: scroll).selection(
            at: point,
            scroll: scroll,
            granularity: granularity,
            extendingFrom: anchor
        )
    }

    package func textControlPosition(in control: Node, at point: CGPoint, scroll: Double) -> Int? {
        guard point.x.isFinite, point.y.isFinite,
            let (client, field, origin) = textControlGeometry(in: control, scroll: scroll)
        else { return nil }
        return field.position(at: client.layoutPoint(point), origin: origin)
    }

    package func textControlPosition(
        in control: Node,
        from offset: Int,
        movingByLines lines: Int,
        preferredX: Double? = nil,
        scroll: Double
    ) -> TextControlCaret? {
        guard let (_, field, origin) = textControlGeometry(in: control, scroll: scroll) else { return nil }
        return field.caret(from: offset, movingByLines: lines, preferredX: preferredX, origin: origin)
    }

    private func textControlGeometry(
        in control: Node,
        scroll: Double
    ) -> (client: ClientBox, field: TextControlGeometry, origin: CGPoint)? {
        guard let client = clientBoxes(scroll: scroll)[ObjectIdentifier(control)],
            let box = client.control, let field = box.textGeometry, let frame = client.layoutRects.first
        else { return nil }
        return (client, field, box.scrolledContent(in: frame).origin)
    }

    package func preventsTextSelection(at point: CGPoint, scroll: Double) -> Bool {
        renderedText(scroll: scroll).preventsSelection(at: point, scroll: scroll)
    }

    package func selectAllText() -> TextSelection? {
        renderedText().selectAll()
    }

    package func selectedText(in selection: TextSelection) -> String {
        renderedText().selectedText(in: selection)
    }

    package func selectionRects(for selection: TextSelection, scroll: Double) -> [CGRect] {
        selectionFragments(for: selection, scroll: scroll).map(\.rect)
    }

    package func selectionFragments(for selection: TextSelection, scroll: Double) -> [TextSelectionFragment] {
        renderedText(scroll: scroll).fragments(for: selection, scroll: scroll)
    }

    private func expireEffects() {
        if engine.expireEffects(in: root) { textIndex = nil }
    }

    package func refreshAnimatedStyles() -> AttributeStyleUpdate {
        guard let timeline = engine.timeline else { return .unchanged }
        let (update, structureChanged) = timeline.refreshAnimatedStyles(
            in: root,
            fonts: engine.fonts,
            sheet: engine.sheet
        )
        switch update {
        case .unchanged:
            return .unchanged
        case .paint:
            textIndex = nil
            engine.scrollGeometry = nil
            if engine.hasStackingLevels { engine.positionedOrder = PositionedOrder(root: root) }
            return .paint
        case .rebuild:
            textIndex = nil
            if structureChanged {
                root = engine.build(root.node)
                engine.layoutDocument(root)
            } else {
                engine.relayoutForAnimation(root)
            }
            return .rebuild
        }
    }

    /// Sticky boxes that follow the page have another place in it at every scroll position.
    private func renderedText(scroll: Double? = nil) -> RenderedText {
        expireEffects()
        let moves = engine.sticky?.followsPage == true && scroll != nil && scroll != textIndexScroll
        if let textIndex, !moves { return textIndex }
        let scroll = scroll ?? 0
        let index = RenderedText(
            root: root,
            frames: paintFrame(scroll: 0, stickyScroll: scroll, publishesGeometry: false).frames,
            viewport: engine.viewport,
            sticky: engine.sticky
        )
        textIndex = index
        textIndexScroll = scroll
        return index
    }

    public func scrollOffset(forFragment fragment: String) -> Double {
        let raw = fragment.hasPrefix("#") ? String(fragment.dropFirst()) : fragment
        return fragmentScrollOffset(raw, from: 0)
    }

    /// HTML selects the literal fragment before trying its UTF-8 percent-decoded form.
    /// A missing indicated part leaves the viewport in place.
    package func fragmentScrollOffset(_ raw: String, from current: Double) -> Double {
        guard !raw.isEmpty else { return 0 }
        guard let target = root.node.elementIndicated(by: raw) else {
            return (raw.removingPercentEncoding ?? raw).lowercased() == "top" ? 0 : current
        }

        // Use unclipped client rectangles so wrapped inlines and overflow descendants
        // can be reached without publishing a provisional paint to the document.
        let clients = clientBoxes(scroll: 0)
        guard let client = clients[ObjectIdentifier(target)],
            var element = revealedElement(target, client: client)
        else { return current }
        var fixed = client.isFixedToViewport
        var ancestor = target.flatTreeParent
        while !fixed, let node = ancestor {
            if let client = clients[ObjectIdentifier(node)] {
                if let box = client.scrollContainer, let port = client.scrollArea {
                    let delta = element.area(in: client).minY - port.minY
                    let next = CGPoint(x: box.scrollOffset.x, y: box.scrollOffset.y + delta)
                    element.scroll(by: scroll(box, to: next))
                }
                fixed = client.isFixedToViewport
            }
            ancestor = node.flatTreeParent
        }
        guard !fixed else { return current }
        let top = element.area(in: nil).minY - scrollArea(of: engine.viewport).minY
        return max(0, min(top, contentHeight - engine.viewport.height))
    }

    public static func render(
        _ document: Node,
        css: String,
        viewport: CGSize,
        images: [String: CGImage] = [:],
        fonts: [String: [Data]] = [:],
        scroll: Double = 0,
        scale: Double = 1
    ) -> LayoutResult {
        LayoutEngine(document, css: css, viewport: viewport, images: images, fonts: fonts, scale: scale)
            .paint(scroll: scroll)
    }
}

struct FieldsetLegendLayout {
    /// Distance the fieldset's painted border and background top edge shifts down
    /// so the rendered legend straddles the top border midline.
    let borderTopInset: Double
    /// Horizontal span of the rendered legend border box relative to the fieldset border box.
    let notchMinX: Double
    let notchMaxX: Double
    let borderTopWidth: Double
}

extension Box {
    var used: CSSUsedBox {
        var used = CSSUsedBox()
        used.size = boxSizingKind.isBorderBox ? frame.size : contentBox(in: frame).size
        used.borderSize = frame.size
        used.margin = (margin.top, margin.right, margin.bottom, margin.left)
        used.padding = (padding.top, padding.right, padding.bottom, padding.left)
        used.gridTemplateColumns = resolvedGridColumns
        used.gridTemplateRows = resolvedGridRows
        return used
    }
}

struct Edges: Equatable {
    var top = 0.0, right = 0.0, bottom = 0.0, left = 0.0
    var horizontal: Double { left + right }
    var vertical: Double { top + bottom }
}

/// The contents a query container had at the other sizes it was measured at.
///
/// One layout can measure a container at several sizes, and each has its own styles. Keeping them lets
/// the next layout of the same document reuse the boxes instead of running the cascade again.
private struct OtherContainerContents {
    struct Size: Hashable {
        let width: Double
        let height: Double?
    }

    struct Contents {
        let children: [Box]
        let childrenBeforeFlattening: [Box]?
        let hiddenChildren: [Node]
        /// The last layout that measured the container at this size.
        let layout: UInt64
    }

    private var contents: [Size: Contents] = [:]
    private var cascade: UInt64 = 0
    private var layout: UInt64 = 0

    /// Drop contents styled by an earlier cascade, or for a size that the previous layout did not use.
    mutating func begin(layout: UInt64, cascade: UInt64) {
        guard layout != self.layout || cascade != self.cascade else { return }
        if cascade != self.cascade {
            contents.removeAll()
        } else {
            contents = contents.filter { $0.value.layout == self.layout }
        }
        self.layout = layout
        self.cascade = cascade
    }

    mutating func exchange(_ current: Contents, at size: Size, for next: Size) -> Contents? {
        contents[size] = current
        return contents.removeValue(forKey: next)
    }
}

enum UsedUserSelect {
    case none, text, all
}

final class Box {
    let node: Node
    let isGenerated: Bool

    // A change to these properties requires rebuilding the box. Float blockification
    // can change the outer display type but preserves the inner layout mode.
    enum Positioning { case `static`, relative, absolute, fixed, sticky }
    let positioning: Positioning
    var isTopLayer: Bool {
        !isGenerated && (node.isModalDialog || node.isFullscreenElement || node.isPopoverOpen)
    }
    var backdrop: Box?
    var isFlex: Bool { displayKind.isFlex }
    var isGrid: Bool { displayKind.isGrid }
    var resolvedGridColumns: String?
    var resolvedGridRows: String?
    var gridGeometry: Engine.GridGeometry?
    private(set) lazy var hasLayoutContainment = style.hasLayoutContainment
    /// Whether a hint or containment makes this box a containing block for fixed descendants.
    private(set) lazy var fixedContainingBlockHint = style.fixedContainingBlockHint
    private(set) lazy var isLegacyFlexbox = isFlex && LegacyFlexbox(style) != nil
    var hasBorderRadius: Bool {
        style["border-top-left-radius"] != nil || style["border-top-right-radius"] != nil
            || style["border-bottom-right-radius"] != nil || style["border-bottom-left-radius"] != nil
    }

    let pseudoElement: String?
    /// The box whose text decorations also cross this one.
    private(set) unowned var decorationParent: Box?
    var opacityEffect: (sample: OpacityEffect, release: ContinuousClock.Instant?)?
    var transformEffect:
        (
            sample: @Sendable (ContinuousClock.Instant, CGSize) -> TransformFrame,
            release: ContinuousClock.Instant?
        )?
    var cascadedStyle: ComputedStyle
    var style: ComputedStyle
    /// Original `style` values displaced by active main-thread animations, so
    /// `cascadedStyle` stays unanimated and finished animations restore cleanly.
    var animatedBaseStyle: [String: String?] = [:]
    /// Original `style` values displaced by an ancestor's active inherited
    /// main-thread animation, kept separate from this box's own `animatedBaseStyle`.
    var inheritedAnimatedBaseStyle: [String: String?] = [:]
    var unanimatedStyle: ComputedStyle {
        guard !animatedBaseStyle.isEmpty || !inheritedAnimatedBaseStyle.isEmpty else { return style }
        var base = style
        for (key, value) in inheritedAnimatedBaseStyle {
            base[key] = value
        }
        for (key, value) in animatedBaseStyle {
            base[key] = value
        }
        return base
    }
    /// The font size that the cascade gives descendants while an animation changes this one.
    var unanimatedFontSize: Double {
        guard animatedBaseStyle["font-size"] != nil || inheritedAnimatedBaseStyle["font-size"] != nil
        else { return fontSize }
        return resolvedFontSize(cascadedStyle["font-size"] ?? "", parent: nil) ?? 16
    }
    let usedUserSelect: UsedUserSelect
    var children: [Box] = []
    // Keep the inheritance path through display:contents for paint-only
    // recascades. Formatting and painting use the flattened children.
    fileprivate var childrenBeforeFlattening: [Box]?
    var styleChildren: [Box] { childrenBeforeFlattening ?? children }
    fileprivate var hiddenChildren: [Node] = []
    var display: String
    var isListItem: Bool
    var generatedContent: [GeneratedContent.Item] = []
    var counterChanges: CounterChanges?
    /// The counters around a query container, for contents that change during layout.
    var outerCounters: CounterScopes?
    /// Set on the box of a `::marker`.
    var markerContent: MarkerContent?
    var markerImage: (image: CGImage, color: Color, shape: MarkerShape, pixels: Int, isRTL: Bool)?
    /// The box of a `::marker` or its text.
    var isMarkerPart = false
    var isOutsideMarker = false
    /// The baseline of the first line that this box lays out itself, below its content edge.
    var firstLineBaseline: Double?
    var font: CTFont { fontCascade.primary }
    private(set) var fontCascade: FontCascade
    let scale: Double
    var fontMetrics: FontMetrics { fontCascade.metrics(scale: scale) }
    let rootFontSize: Double
    fileprivate weak var rootBox: Box?
    var zeroAdvance: Double { fontCascade.zeroAdvance }
    var capHeight: Double { fontCascade.capHeight }
    var xHeight: Double { fontCascade.xHeight }
    var icAdvance: Double { fontCascade.icAdvance }
    private(set) var fontSize: Double
    private var specifiedLineHeight: Double?
    var lineHeight: Double { specifiedLineHeight ?? fontMetrics.normalHeight }
    var usesNormalLineHeight: Bool { specifiedLineHeight == nil }
    private(set) var spacing: TextSpacing
    var inlineTextCache: InlineTextCache?
    /// Whether the text before this one ends inside a word.
    var continuesWord = false
    var color: Color
    private(set) var visitedInk: Color?
    var image: DecodedImage?
    /// CSS gradient string when generated `content` replaces this box with a gradient.
    var generatedGradient: String?
    /// Whether the bitmap of an `svg` element shows other images, which can still arrive.
    var dependsOnSVGImages = false
    /// Whether the bitmap of an `svg` element has lengths in units of the viewport.
    var dependsOnViewport = false
    /// Whether that bitmap shows elements of another `svg` element.
    var dependsOnOtherSVG = false
    /// The border-box height that a flex container with a definite height stretches the item to.
    var stretchedHeight: Double?
    // A flex automatic minimum can depend on image content even when
    // both of the element's dimensions are definite.
    var measuredIntrinsicWidth = false
    var select: SelectControl?
    private(set) var canvasSize: CGSize?
    let autoSizes: Bool
    var isFrameset: Bool {
        node.namespace == .html && node.tag == "frameset"
    }
    var embedsDocument: Bool {
        node.tag == "iframe" || node.tag == "frame" || node.objectRepresentation == .document
    }
    var isReplaced: Bool {
        image != nil || generatedGradient != nil || canvasSize != nil || autoSizes || node.tag == "svg"
            || node.tag == "video" || embedsDocument || reservesImage
    }
    /// Whether an `img` element has a size to keep free for its image. Generated content takes the
    /// place of an image that is missing.
    var reservesImage: Bool { hasImageSize && children.isEmpty && image == nil }
    private let hasImageSize: Bool
    var embeddedViewportSize: CGSize? {
        embedsDocument ? CGSize(width: 300, height: 150) : nil
    }
    private let aspectRatio: CSSAspectRatio
    var naturalDimensions: (size: CGSize, ratio: Double?)? {
        // HTML's size containment breaks the cycle between selecting the
        // resource and measuring the replaced element before it arrives.
        if autoSizes { return (CGSize(width: 300, height: 150), nil) }
        // A video is replaced even before metadata and its first frame arrive.
        // Its fallback object size reserves a stable surface for the player.
        if node.tag == "video", image == nil { return (CGSize(width: 300, height: 150), nil) }
        if generatedGradient != nil { return (CGSize(width: 300, height: 150), nil) }
        if node.tag == "svg" {
            let natural = SVGNaturalSize(node, lengths: lengths)
            return (natural.size, natural.ratio)
        }
        guard let size = canvasSize ?? image?.naturalSize else { return reservesImage ? (.zero, nil) : nil }
        let hasRatio =
            size.width > 0 && size.height > 0 && (canvasSize != nil || image?.hasNaturalRatio == true)
        let ratio: Double? = hasRatio ? size.width / size.height : nil
        return (size, ratio)
    }

    /// Only a standalone author ratio can use the border box. Natural ratios
    /// and fallback ratios specified alongside auto use the content box.
    var preferredRatio: PreferredRatio? {
        switch aspectRatio {
        case .auto(let fallback):
            let natural = containment == .both ? nil : naturalDimensions?.ratio
            return (natural ?? fallback).map { PreferredRatio(value: $0, insets: extras) }
        case .ratio(let value):
            return PreferredRatio(value: value, insets: boxSizingKind.isBorderBox ? .zero : extras)
        }
    }

    struct PreferredRatio {
        let value: Double
        let insets: CGSize

        func width(forHeight height: Double) -> Double {
            min(Double.greatestFiniteMagnitude, max(0, height - insets.height) * value + insets.width)
        }
        func height(forWidth width: Double) -> Double {
            min(Double.greatestFiniteMagnitude, max(0, width - insets.width) / value + insets.height)
        }
    }
    var frame = CGRect.zero
    /// The place of an out-of-flow box in its parent's flow.
    var staticPosition = StaticPosition()
    /// CSS Position 3 §2.1. An ancestor can contain a fixed box in place of the viewport.
    var isCapturedFixed = false
    /// The scroll containers between this box and its containing block, which do not scroll it.
    var bypassedScrollers: [ScrollerReference] = []
    /// The border boxes of an inline box on its lines, without relative offsets. Only a containing
    /// block, a mask or a clip shape needs them.
    var inlineFragments: [CGRect]?
    /// The relative offset of a box that its container's lines flatten.
    var inlineOffset = CGPoint.zero
    /// The distance that a sticky box moved for the scroll positions of the last paint or measurement.
    var stickyOffset = CGPoint.zero
    /// The unshifted baselines of the first and last text, when relative offsets move any of it.
    var unshiftedBaselines: (first: Double, last: Double)?
    var tableBackgrounds: [TableBackground] = []
    var tableState: TableState?
    /// Set when every row or every column covered by a table cell has `visibility: collapse`.
    var isInCollapsedTrack = false
    /// Set when a visible spanning cell intersects a collapsed row or column and must clip.
    var clipsCollapsedSpan = false
    /// This table's or cell's share of the borders of a collapsed table.
    var collapsedBorder: Edges?
    /// Set while a table measures the row around a scroll container that fits its cell.
    var ignoresContentHeight = false
    var flowOffsetY = 0.0
    let overflow: Overflow
    let containment: SizeContainment
    var overflowExtent = CGSize.zero
    /// How far lines that start at the right edge continue past the left one.
    var startOverflow = 0.0
    var scrollOffset = CGPoint.zero
    var propagatesOverflowToViewport = false
    /// Retain subpixel wheel input between events without shifting painted content.
    var wheelOffset = CGPoint.zero
    var textGeometry: TextControlGeometry?
    /// First and last baselines exported by flex and grid formatting contexts.
    var firstFlexBaseline: Double?
    var lastFlexBaseline: Double?
    var firstGridBaseline: Double?
    var lastGridBaseline: Double?
    var margin = Edges(), padding = Edges(), border = Edges()
    var preparedState: (width: Double, scale: Double, generation: UInt64)?
    var lines: [DrawCommand] = []
    var columnRules: [ColumnRuleSegment] = []
    var framesetRules: [FramesetRuleSegment] = []
    var legendLayout: FieldsetLegendLayout?
    var columnFragments: [ColumnFragmentSlice]?
    var ellipsized: EllipsizedContent?
    /// Opaque underlines and strikethroughs, which `lines` holds among other fills.
    var textStrokes: [DrawCommand] = []
    /// Emphasis marks kept separate from `lines` so `.text` commands stay 1-to-1 with `textSources`.
    var emphasisMarks: [DrawCommand] = []
    var textSources: [TextSource] = []
    /// The visible shapes of a hidden `svg` element at a content size.
    var visibleShapes: (size: CGSize, shapes: [(node: Node, path: CGPath)])?
    var interactionFragments: [(CGRect, Node)] = []
    var decoratedInlines = Set<ObjectIdentifier>()
    /// The elements of the inline stacking contexts with a part in `lines`.
    var inlineLayers = Set<ObjectIdentifier>()
    /// Offset from the top border edge to the first baseline of this formatting context.
    var firstBaseline: Double? {
        if let firstFlexBaseline { return firstFlexBaseline }
        if let firstGridBaseline { return firstGridBaseline }
        if let textControlBaseline { return textControlBaseline }
        let top = border.top + padding.top + flowOffsetY
        if let baseline = textBaseline() { return top + baseline }
        for child in children where !child.outOfFlow {
            if let baseline = child.firstBaseline { return top + child.frame.minY + baseline }
        }
        return nil
    }
    /// Offset from the top border edge to the last baseline of this formatting context.
    var lastBaseline: Double? {
        if let lastFlexBaseline { return lastFlexBaseline }
        if let lastGridBaseline { return lastGridBaseline }
        if let textControlBaseline { return textControlBaseline }
        let top = border.top + padding.top + flowOffsetY
        if let baseline = textBaseline(last: true) { return top + baseline }
        for child in children.reversed() where !child.outOfFlow {
            if let baseline = child.lastBaseline { return top + child.frame.minY + baseline }
        }
        return nil
    }
    var viewport: CGSize
    var ancestorContainers: [ContainerSnapshot] = []
    var ancestorContainerWidth: Double?
    var ancestorContainerHeight: Double?
    var resolvedContainerSize: (width: Double, height: Double?)?
    fileprivate var otherContents = OtherContainerContents()
    var isQueryContainer: Bool {
        !isGenerated && displayKind != .none && displayKind != .contents
            && style.containerTypeKind.isQueryContainer
    }
    var isSizeContainer: Bool {
        !isGenerated && displayKind != .none && displayKind != .contents
            && style.containerTypeKind.isSizeContainer
    }
    var containerNames: [String] {
        guard let raw = style["container-name"], !raw.isEmpty, raw.asciiLowercased != "none" else {
            return []
        }
        return splitWhitespace(raw)
    }
    var childContainers: [ContainerSnapshot] {
        if isQueryContainer, let size = resolvedContainerSize {
            let snapshot = ContainerSnapshot(
                names: containerNames,
                width: size.width,
                height: size.height,
                fontSize: fontSize,
                customProperties: style.customProperties
            )
            return [snapshot] + ancestorContainers
        }
        guard !isGenerated, displayKind != .none else {
            return ancestorContainers
        }
        let names = displayKind == .contents ? [] : containerNames
        // Skip redundant unnamed snapshots when custom properties match the nearest ancestor snapshot.
        if names.isEmpty, let top = ancestorContainers.first,
            top.customProperties == style.customProperties
        {
            return ancestorContainers
        }
        let snapshot = ContainerSnapshot(
            names: names,
            width: nil,
            height: nil,
            fontSize: fontSize,
            customProperties: style.customProperties
        )
        return [snapshot] + ancestorContainers
    }
    var hasViewportTypography = false
    var outOfFlow: Bool { positioning == .absolute || positioning == .fixed || isOutsideMarker }
    var order: Int { Int(self["order"]) ?? 0 }
    var flow: [Box] {
        children.filter {
            !$0.outOfFlow && !$0.isCollapsibleWhitespace
        }
    }
    var extras: CGSize {
        CGSize(width: padding.horizontal + border.horizontal, height: padding.vertical + border.vertical)
    }

    subscript(_ key: String) -> String { style[key] ?? "" }

    static func isVisibilityHidden(_ visibility: String?) -> Bool {
        Visibility(visibility ?? "").isHidden
    }

    var isHidden: Bool { style.visibilityKind.isHidden }

    func resolvedColor(_ property: String, fallback: Color? = nil) -> Color? {
        let raw = self[property]
        guard !raw.isEmpty else { return fallback }
        return parseColor(raw, currentColor: color) ?? fallback
    }
    var lengths: CSSLength {
        let root = node.tag == "html" ? self : rootBox
        return CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance,
            capHeight: capHeight,
            xHeight: xHeight,
            icAdvance: icAdvance,
            lineHeight: lineHeight,
            rootZeroAdvance: root?.zeroAdvance,
            rootCapHeight: root?.capHeight,
            rootXHeight: root?.xHeight,
            rootIcAdvance: root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
    }

    func length(_ value: String, _ basis: Double) -> Double? {
        guard !value.isEmpty else { return nil }
        return lengths.resolve(value, basis: basis)?.layoutUnit()
    }
    func value(_ key: String, _ basis: Double, overrides: AnchorLayoutOverride? = nil) -> Double? {
        let raw: String? =
            if let overrides {
                overrides.value(for: key, in: style)
            } else {
                style[key]
            }
        guard let raw, !raw.isEmpty else { return nil }
        return length(raw, basis)
    }

    /// Border-box limits. An indefinite containing block gives a percentage
    /// maximum no upper bound, whereas a definite zero resolves it to zero.
    func heightLimits(in height: Double?, overrides: AnchorLayoutOverride? = nil) -> ClosedRange<Double> {
        let minRaw = overrides?.string(for: "min-height", in: style) ?? self["min-height"]
        let maxRaw = overrides?.string(for: "max-height", in: style) ?? self["max-height"]
        let minimum =
            dimension("min-height", height ?? 0, percentagesAreAuto: height == nil, overrides: overrides)
            ?? (IntrinsicSizeKeyword(minRaw) == .stretch
                ? height.map { max(extras.height, $0 - margin.vertical) } : nil)
            ?? extras.height
        let maximum =
            dimension("max-height", height ?? 0, percentagesAreAuto: height == nil, overrides: overrides)
            ?? (IntrinsicSizeKeyword(maxRaw) == .stretch
                ? height.map { max(extras.height, $0 - margin.vertical) } : nil)
            ?? .infinity
        return minimum...max(minimum, maximum)
    }

    /// Border-box width limits. `defaultMax` applies when `max-width` is unset
    /// or does not resolve to a definite length.
    func widthLimits(
        in width: Double,
        defaultMax: Double = .infinity,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> ClosedRange<Double> {
        let minimum = dimension("min-width", width, overrides: overrides) ?? 0
        let maximum =
            dimension("max-width", width, percentagesAreAuto: percentagesAreAuto, overrides: overrides)
            ?? defaultMax
        return minimum...max(minimum, maximum)
    }

    func clampWidth(
        _ value: Double,
        in width: Double,
        defaultMax: Double = .infinity,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double {
        let limits = widthLimits(in: width, defaultMax: defaultMax, overrides: overrides)
        return max(limits.lowerBound, min(value, limits.upperBound))
    }

    func gap(vertical: Bool, basis: Double) -> Double {
        let property = vertical ? "row-gap" : "column-gap"
        let raw = self[property].isEmpty ? self["gap"] : self[property]
        guard !raw.isEmpty, raw != "normal" else { return 0 }
        let parts = splitWhitespace(raw)
        let token = vertical ? (parts.first ?? raw) : (parts.dropFirst().first ?? parts.first ?? raw)
        return max(0, length(token, basis) ?? 0)
    }

    func borderBoxLength(_ size: Double, extra: Double) -> Double {
        max(extra, size + (boxSizingKind.isBorderBox ? 0 : extra))
    }

    func dimension(
        _ axis: String,
        _ basis: Double,
        percentagesAreAuto: Bool = false,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        let raw = overrides?.string(for: axis, in: style) ?? self[axis]
        if percentagesAreAuto && raw.contains("%") { return nil }
        let extra = axis.hasSuffix("width") ? extras.width : extras.height
        if let size = value(axis, basis, overrides: overrides) {
            return borderBoxLength(size, extra: extra)
        }
        guard raw.isEmpty, ["width", "height"].contains(axis),
            let hint = node[axis],
            ["img", "table", "td", "th", "iframe", "object", "video"].contains(node.tag)
        else { return nil }
        guard
            let size = DimensionHint(html: hint)?.resolved(
                against: basis,
                percentagesAreAuto: percentagesAreAuto
            )
        else { return nil }
        return node.tag == "video" ? size : borderBoxLength(size, extra: extra)
    }

    init(
        node: Node,
        style: ComputedStyle,
        parent: Box?,
        engine: Engine,
        isGenerated: Bool = false,
        pseudoElement: String? = nil
    ) {
        self.node = node
        self.isGenerated = isGenerated
        if isGenerated {
            usedUserSelect = .none
        } else {
            switch style["user-select"]?.lowercased() {
            case "none": usedUserSelect = .none
            case "all": usedUserSelect = .all
            case "text": usedUserSelect = .text
            default: usedUserSelect = parent?.usedUserSelect ?? .text
            }
        }
        self.pseudoElement = pseudoElement
        cascadedStyle = style
        viewport = engine.viewport
        let containers = parent?.childContainers ?? []
        ancestorContainers = containers
        ancestorContainerWidth = containers.first(where: { $0.width != nil })?.width
        ancestorContainerHeight = containers.first(where: { $0.height != nil })?.height
        (display, isListItem) = Self.usedDisplay(LegacyFlexbox.usedDisplay(style))
        let resolvedPositioning: Positioning
        switch style["position"] {
        case "relative": resolvedPositioning = .relative
        case "absolute":
            resolvedPositioning = .absolute
            engine.hasAbsoluteBoxes = true
        case "fixed":
            resolvedPositioning = .fixed
            engine.hasFixedBoxes = true
        case "sticky":
            resolvedPositioning = .sticky
            engine.hasStickyBoxes = true
        default: resolvedPositioning = .static
        }
        // CSS Position 4 §Top Layer: top-layer elements and their ::backdrop
        // pseudo-elements are out of flow against the initial containing block.
        if (!isGenerated && (node.isModalDialog || node.isPopoverOpen)) || pseudoElement == "backdrop" {
            if resolvedPositioning == .fixed || resolvedPositioning == .absolute {
                positioning = resolvedPositioning
            } else {
                positioning = .fixed
            }
            engine.hasFixedBoxes = true
            engine.hasPositionedBoxes = true
        } else {
            positioning = resolvedPositioning
            if !engine.hasPositionedBoxes, node.tag != "#text", positioning != .static || style.mayStack {
                engine.hasPositionedBoxes = true
            }
        }
        decorationParent = Self.decorationParent(
            parent,
            display: display,
            style: style,
            outOfFlow: positioning == .absolute || positioning == .fixed
        )
        if node.tag == "#text", style.textTransformKind == .capitalize { engine.capitalizesText = true }
        let parentSize = parent?.fontSize ?? 16
        let inheritedRoot = parent?.node.tag == "html" ? parent : parent?.rootBox
        let size =
            CSSLength(
                fontSize: parentSize,
                viewport: engine.viewport,
                rootFontSize: parent?.rootFontSize ?? 16,
                zeroAdvance: parent?.zeroAdvance,
                capHeight: parent?.capHeight,
                xHeight: parent?.xHeight,
                icAdvance: parent?.icAdvance,
                lineHeight: parent?.lineHeight,
                rootZeroAdvance: inheritedRoot?.zeroAdvance,
                rootCapHeight: inheritedRoot?.capHeight,
                rootXHeight: inheritedRoot?.xHeight,
                rootIcAdvance: inheritedRoot?.icAdvance,
                rootLineHeight: inheritedRoot?.lineHeight,
                containerWidth: ancestorContainerWidth,
                containerHeight: ancestorContainerHeight
            )
            .resolve(style["font-size"] ?? "", basis: parentSize) ?? parentSize
        fontSize = max(size, 0)
        rootFontSize = node.tag == "html" ? fontSize : parent?.rootFontSize ?? 16
        rootBox = node.tag == "html" ? nil : inheritedRoot
        scale = engine.scale
        fontCascade = Self.cascade(
            style: style,
            size: fontSize,
            fonts: engine.fonts,
            language: node.elementAncestors.first.flatMap(contentLanguage)
        )
        // CSS Values 4 §6.1.1: `lh` in `line-height` resolves against the parent's line-height,
        // and `rlh` on the root element uses the initial fallback rather than itself.
        let root = node.tag == "html" ? nil : rootBox
        let lineLengths = CSSLength(
            fontSize: fontSize,
            viewport: engine.viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        let line = style["line-height"] ?? ""
        var computed = style
        switch lineLengths.evaluate(line, basis: fontSize) {
        case .number(let factor) where factor >= 0 && (factor * fontSize).isFinite:
            // A unitless multiplier is inherited and applied to each element's own font.
            // The line box consumes the font size as a layout distance, independent of
            // CoreText's fractional point size used for shaping.
            let layoutFontSize = fontSize.layoutUnit(.toNearestOrAwayFromZero)
            specifiedLineHeight = (factor * layoutFontSize).layoutUnit(scale: engine.scale)
        case .length(let pixels) where pixels >= 0:
            let height = pixels.layoutUnit(.toNearestOrAwayFromZero, scale: engine.scale)
            specifiedLineHeight = height
            computed["line-height"] = "\(height)px"
        default:
            specifiedLineHeight = nil
        }
        let ownLineHeight = specifiedLineHeight ?? fontCascade.metrics(scale: scale).normalHeight
        let lengths = CSSLength(
            fontSize: fontSize,
            viewport: engine.viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: ownLineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: node.tag == "html" ? ownLineHeight : root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        // A descendant with a different font inherits the computed length.
        func resolvedSpacing(_ property: String) -> Double {
            guard let value = style[property], let pixels = lengths.resolve(value, basis: size) else {
                return 0
            }
            computed[property] = "\(pixels)px"
            return pixels
        }
        LegacyFlexbox(style)?.apply(to: &computed)
        if parent?.isLegacyFlexbox == true { LegacyFlexbox.applyItem(to: &computed) }
        if let indent = style["text-indent"] {
            // A descendant with a different font inherits the length it has here.
            computed["text-indent"] = lengths.computedTextIndent(indent)
        }
        if let spacing = style["border-spacing"], spacing != parent?.style["border-spacing"] {
            computed["border-spacing"] = lengths.computedLengths(spacing)
        }
        spacing = TextSpacing(
            letter: resolvedSpacing("letter-spacing"),
            word: resolvedSpacing("word-spacing")
        )
        let source =
            node.tag == "img" || node.tag == "video" || node.objectRepresentation == .image
            ? engine.imageProvider?(node, engine.viewport) : nil
        // A selected source with either dimension replaces both img hints.
        // Author declarations still win independently on each axis.
        if let dimensions = source?.dimensions {
            for (axis, value) in [("width", dimensions.width), ("height", dimensions.height)]
            where computed[axis] == nil {
                switch value.flatMap(DimensionHint.init(html:)) {
                case .length(let points): computed[axis] = "\(points)px"
                case .percentage(let percent): computed[axis] = "\(percent)%"
                case nil: computed[axis] = "auto"
                }
            }
        }
        let ratioHint = node.dimensionRatio(source: source?.dimensions).map { $0.width / $0.height }
        aspectRatio =
            style["aspect-ratio"].map { CSSAspectRatio($0) ?? .auto() } ?? .auto(fallback: ratioHint)
        hasImageSize = node.tag == "img" && (aspectRatio.value != nil || node.setsSize(in: computed))
        self.style = computed
        overflow = Overflow(style: computed, node: node)
        containment = SizeContainment(style: computed, display: display, isGenerated: isGenerated)
        color = parseColor(style["color"] ?? "") ?? parent?.color ?? Color(0, 0, 0, 1)
        let linkHref =
            node.namespace == .svg ? node.svgReference : (node.namespace == .html ? node["href"] : nil)
        if node.tag == "a", let href = linkHref, engine.visitedLink?(href) == true,
            let value = engine.sheet.visitedTextColor(
                for: node,
                inheriting: parent?.style ?? [:],
                containers: parent?.childContainers ?? []
            ),
            var ink = parseColor(value), ink.w > 0
        {
            // History cannot change alpha, visibility, or geometric properties.
            ink.w = color.w
            visitedInk = ink
        } else if let parent, let ink = parent.visitedInk, color == parent.color {
            visitedInk = ink
        }
        autoSizes = node.allowsAutoSizes
        image = (source?.image ?? node.imageSource.flatMap { engine.images[$0] })?
            .oriented(ignoringEXIF: imageOrientationKind == .none)
        if node.tag == "canvas", node.namespace == .html, let canvas = engine.canvasProvider?(node) {
            canvasSize = canvas.size
            image = canvas.bitmap.map(DecodedImage.init)
        }
    }

    static func cascade(
        style: ComputedStyle,
        size fontSize: Double,
        fonts: FontBook,
        language: String? = nil
    ) -> FontCascade {
        fonts.cascade(for: FontRequest(style: style, size: fontSize, language: language))
    }

    func refreshFonts(using fonts: FontBook) {
        fontCascade = Self.cascade(
            style: style,
            size: fontSize,
            fonts: fonts,
            language: node.elementAncestors.first.flatMap(contentLanguage)
        )
    }

    private static let typographyProperties = Set([
        "font-family", "font-size", "font-weight", "font-width", "font-style",
        "line-height", "letter-spacing", "word-spacing",
    ]).union(CSSFontProperties.details)

    static func isInheritedAnimatedProperty(_ key: String) -> Bool {
        key == "color" || key == "visibility" || key == "cursor" || key == "pointer-events"
            || typographyProperties.contains(key)
            || key.hasPrefix("text-") && !key.hasPrefix("text-decoration")
    }

    func inheritsAnimatedProperty(_ key: String, from parent: Box, sheet: StyleSheet?) -> Bool {
        if node.tag == "#text" || key == "color" && cascadedStyle.hasDependentColor { return true }
        if key == "font-size" { return cascadedStyle.followsParentFontSize }
        guard cascadedStyle[key] == parent.cascadedStyle[key] else { return false }
        guard let sheet, cascadedStyle[key] != nil else { return true }
        let source = (isGenerated || (isAnonymousBox && pseudoElement != nil)) ? (node.parent ?? node) : node
        let rules = sheet.match(source, pseudoElement: pseudoElement)
        let own = sheet.style(for: rules, inheriting: [:])
        if key == "font-weight" {
            let alt = sheet.style(for: rules, inheriting: ["font-weight": "700"])
            return own[key] != alt[key]
        }
        if key == "font-width" {
            let alt = sheet.style(for: rules, inheriting: ["font-width": "75%"])
            return own[key] != alt[key]
        }
        return own[key] == nil
    }

    /// The value of a property that `inheritsAnimatedProperty` allows.
    func inheritedValue(of key: String, from parent: Box) -> String? {
        switch key {
        case "color": return cascadedStyle.color(inheriting: parent.style[key])
        case "font-size":
            guard let size = cascadedStyle.declaredFontSize else { return parent.style[key] }
            return resolvedFontSize(size, parent: parent).map { "\(max(0, $0))px" }
                ?? cascadedStyle[key]
        default: return parent.style[key]
        }
    }

    /// Apply main-thread animated style overrides without mutating `cascadedStyle`.
    func applyAnimatedStyle(
        _ overrides: [String: String],
        parent: Box?,
        fonts: FontBook?,
        sheet: StyleSheet? = nil
    ) -> (changed: Bool, needsLayout: Bool, needsRebuild: Bool) {
        guard !overrides.isEmpty || !animatedBaseStyle.isEmpty else {
            return (false, false, false)
        }
        let wasFixedContainingBlock = establishesFixedContainingBlock
        var changedKeys = Set<String>()
        var propagateKeys = Set<String>()

        // Restore keys no longer animated by this box.
        for (key, original) in animatedBaseStyle where overrides[key] == nil {
            animatedBaseStyle.removeValue(forKey: key)
            if let parent, Self.isInheritedAnimatedProperty(key),
                parent.animatedBaseStyle[key] != nil || parent.inheritedAnimatedBaseStyle[key] != nil,
                inheritsAnimatedProperty(key, from: parent, sheet: sheet)
            {
                inheritedAnimatedBaseStyle.updateValue(original, forKey: key)
                let value = inheritedValue(of: key, from: parent)
                if style[key] != value {
                    style[key] = value
                    changedKeys.insert(key)
                }
                propagateKeys.insert(key)
            } else {
                if style[key] != original {
                    style[key] = original
                    changedKeys.insert(key)
                }
                if Self.isInheritedAnimatedProperty(key) {
                    propagateKeys.insert(key)
                }
            }
        }

        // Apply active overrides, capturing original values once.
        for (key, value) in overrides {
            let isNew = animatedBaseStyle[key] == nil
            if isNew {
                if let inheritedOriginal = inheritedAnimatedBaseStyle.removeValue(forKey: key) {
                    animatedBaseStyle.updateValue(inheritedOriginal, forKey: key)
                } else {
                    animatedBaseStyle.updateValue(style[key], forKey: key)
                }
            }
            if style[key] != value {
                style[key] = value
                changedKeys.insert(key)
            }
            if isNew || changedKeys.contains(key), Self.isInheritedAnimatedProperty(key) {
                propagateKeys.insert(key)
            }
        }

        if changedKeys.contains("display") || changedKeys.contains("position") {
            (display, isListItem) = Self.usedDisplay(LegacyFlexbox.usedDisplay(style))
            return (true, true, true)
        }

        let typographyChanged = !changedKeys.isDisjoint(with: Self.typographyProperties)
        if typographyChanged {
            refreshTypography(parent: parent, fonts: fonts)
        }
        if changedKeys.contains("color") {
            color = parseColor(style["color"] ?? "") ?? parent?.color ?? Color(0, 0, 0, 1)
        }

        let descendant = propagateInheritedAnimatedStyle(
            keys: propagateKeys,
            fonts: fonts,
            sheet: sheet
        )

        let changed = !changedKeys.isEmpty || descendant.changed
        guard changed else { return (false, false, false) }

        let fixedContainingBlockChanged =
            wasFixedContainingBlock != establishesFixedContainingBlock
            && (!children.isEmpty || !styleChildren.isEmpty)
        let needsLayout =
            isInlineContainer || typographyChanged || descendant.needsLayout || fixedContainingBlockChanged
            || changedKeys.contains { !DocumentTimeline.mainThreadPaintOnlyProperties.contains($0) }
        return (true, needsLayout, false)
    }

    /// Give contents that were built or reused during layout the values that ancestors animate.
    func propagateAnimatedStyleToContents(fonts: FontBook?, sheet: StyleSheet?) {
        var keys = Set(animatedBaseStyle.keys).union(inheritedAnimatedBaseStyle.keys)
            .filter(Self.isInheritedAnimatedProperty)
        for child in styleChildren { keys.formUnion(child.inheritedAnimatedBaseStyle.keys) }
        _ = propagateInheritedAnimatedStyle(keys: keys, fonts: fonts, sheet: sheet)
    }

    private func propagateInheritedAnimatedStyle(
        keys: Set<String>,
        fonts: FontBook?,
        sheet: StyleSheet?
    ) -> (changed: Bool, needsLayout: Bool) {
        guard !keys.isEmpty else { return (false, false) }
        var anyChanged = false
        var anyNeedsLayout = false
        for child in styleChildren {
            var childPropagate = Set<String>()
            var childChanged = Set<String>()
            for key in keys {
                guard child.animatedBaseStyle[key] == nil else { continue }
                let parentIsAnimating =
                    animatedBaseStyle[key] != nil || inheritedAnimatedBaseStyle[key] != nil
                if parentIsAnimating {
                    guard child.inheritsAnimatedProperty(key, from: self, sheet: sheet) else { continue }
                    let isNew = child.inheritedAnimatedBaseStyle[key] == nil
                    if isNew {
                        child.inheritedAnimatedBaseStyle.updateValue(child.style[key], forKey: key)
                    }
                    let value = child.inheritedValue(of: key, from: self)
                    if child.style[key] != value {
                        child.style[key] = value
                        childChanged.insert(key)
                    }
                    if isNew || childChanged.contains(key) {
                        childPropagate.insert(key)
                    }
                } else {
                    if let original = child.inheritedAnimatedBaseStyle.removeValue(forKey: key) {
                        if child.style[key] != original {
                            child.style[key] = original
                            childChanged.insert(key)
                        }
                        childPropagate.insert(key)
                    } else if child.node.tag == "#text", child.style[key] != style[key] {
                        child.style[key] = style[key]
                        childChanged.insert(key)
                    }
                }
            }
            if !childChanged.isEmpty {
                anyChanged = true
                let childTypography = !childChanged.isDisjoint(with: Self.typographyProperties)
                if childTypography {
                    child.refreshTypography(parent: self, fonts: fonts)
                    anyNeedsLayout = true
                }
                if childChanged.contains("color") {
                    child.color = parseColor(child.style["color"] ?? "") ?? color
                }
                if child.isInlineContainer || child.node.tag == "#text"
                    || childChanged.contains(where: {
                        !DocumentTimeline.mainThreadPaintOnlyProperties.contains($0)
                    })
                {
                    anyNeedsLayout = true
                }
            }
            if !childPropagate.isEmpty {
                let nested = child.propagateInheritedAnimatedStyle(
                    keys: childPropagate,
                    fonts: fonts,
                    sheet: sheet
                )
                if nested.changed { anyChanged = true }
                if nested.needsLayout { anyNeedsLayout = true }
            }
        }
        return (anyChanged, anyNeedsLayout)
    }

    private func resolvedFontSize(_ value: String, parent: Box?) -> Double? {
        let parentSize = parent?.fontSize ?? 16
        let root = parent?.node.tag == "html" ? parent : parent?.rootBox
        return CSSLength(
            fontSize: parentSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: parent?.zeroAdvance,
            capHeight: parent?.capHeight,
            xHeight: parent?.xHeight,
            icAdvance: parent?.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: root?.zeroAdvance,
            rootCapHeight: root?.capHeight,
            rootXHeight: root?.xHeight,
            rootIcAdvance: root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        .resolve(value, basis: parentSize)
    }

    private func refreshTypography(parent: Box?, fonts: FontBook?) {
        let parentSize = parent?.fontSize ?? 16
        fontSize = max(resolvedFontSize(style["font-size"] ?? "", parent: parent) ?? parentSize, 0)
        if let fonts {
            fontCascade = Self.cascade(
                style: style,
                size: fontSize,
                fonts: fonts,
                language: node.elementAncestors.first.flatMap(contentLanguage)
            )
        }
        let root = node.tag == "html" ? nil : rootBox
        let lineLengths = CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            capHeight: fontCascade.capHeight,
            xHeight: fontCascade.xHeight,
            icAdvance: fontCascade.icAdvance,
            lineHeight: parent?.lineHeight,
            rootZeroAdvance: node.tag == "html" ? fontCascade.zeroAdvance : root?.zeroAdvance,
            rootCapHeight: node.tag == "html" ? fontCascade.capHeight : root?.capHeight,
            rootXHeight: node.tag == "html" ? fontCascade.xHeight : root?.xHeight,
            rootIcAdvance: node.tag == "html" ? fontCascade.icAdvance : root?.icAdvance,
            rootLineHeight: root?.lineHeight,
            containerWidth: ancestorContainerWidth,
            containerHeight: ancestorContainerHeight
        )
        switch lineLengths.evaluate(style["line-height"] ?? "", basis: fontSize) {
        case .number(let factor) where factor >= 0 && (factor * fontSize).isFinite:
            let layoutFontSize = fontSize.layoutUnit(.toNearestOrAwayFromZero)
            specifiedLineHeight = (factor * layoutFontSize).layoutUnit(scale: scale)
        case .length(let pixels) where pixels >= 0:
            specifiedLineHeight = pixels.layoutUnit(.toNearestOrAwayFromZero, scale: scale)
        default:
            specifiedLineHeight = nil
        }
        let lengths = self.lengths
        let letter = style["letter-spacing"].flatMap { lengths.resolve($0, basis: fontSize) } ?? 0
        let word = style["word-spacing"].flatMap { lengths.resolve($0, basis: fontSize) } ?? 0
        spacing = TextSpacing(letter: letter, word: word)
    }
}

extension Array where Element == DrawCommand {
    func textBaseline(last: Bool = false) -> Double? {
        for index in indices {
            switch self[last ? count - index - 1 : index] {
            case .text(_, _, _, let point, _), .strokedText(_, _, _, let point, _, _): return point.y
            case .group(_, let effects, let children) where !effects.paintsOnlyShadows:
                if let baseline = children.textBaseline(last: last) { return baseline }
            default: continue
            }
        }
        return nil
    }
}

final class Engine {
    struct TextMeasurementKey: Hashable {
        let text: String
        let font: CTFont
        let spacing: TextSpacing
        let isKerning: Bool
        // Fonts can be equal and differ in these.
        private let isCapitalized: Bool
        private let isUnkerned: Bool

        init(text: String, font: CTFont, spacing: TextSpacing, isKerning: Bool = false) {
            self.text = text
            self.font = font
            self.spacing = spacing
            self.isKerning = isKerning
            let synthesis = fontSynthesis(of: font)
            isCapitalized = synthesis?.capitalScale != nil
            isUnkerned = synthesis?.disablesKerning == true
        }
    }

    var viewport: CGSize
    var scale: Double
    var scrollbarStyle: ScrollbarStyle = .overlay
    var sheet: StyleSheet
    var timeline: DocumentTimeline?
    var images: [String: DecodedImage]
    var visitedLink: ((String) -> Bool)?
    var imageProvider: LayoutEngine.ImageProvider?
    var canvasProvider: LayoutEngine.CanvasProvider?
    var videoControlsProvider: LayoutEngine.VideoControlsProvider?
    let scrollOffsets: ElementScrollOffsets
    private(set) var hasScrollContainers = false
    fileprivate(set) var hasQueryContainers = false
    fileprivate(set) var capitalizesText = false
    fileprivate(set) var hasFixedBoxes = false
    fileprivate(set) var hasAbsoluteBoxes = false
    fileprivate var hasStickyBoxes = false
    private(set) var sticky: StickyLayout?
    /// Set for any style that can take a box out of the normal paint order.
    fileprivate var hasPositionedBoxes = false
    fileprivate var hasStackingLevels: Bool { hasPositionedBoxes || timeline?.changesStacking == true }
    fileprivate(set) var positionedOrder: PositionedOrder?
    var scrollGeometry: ScrollGeometry?

    func expireEffects(in root: Box) -> Bool {
        guard let timeline else { return false }
        switch timeline.expireEffects(in: root, fonts: fonts, sheet: sheet) {
        case .unchanged: return false
        case .rebuild:
            // Inline groups and layout-affecting animated styles require relayout.
            relayoutForAnimation(root)
            return true
        case .paint: break
        }
        scrollGeometry = nil
        if hasStackingLevels { positionedOrder = PositionedOrder(root: root) }
        return true
    }
    struct IntrinsicWidthKey: Hashable {
        let box: ObjectIdentifier
        let width: Double
        let percentagesAreAuto: Bool
        let maxContent: Bool
        var height: Double?
    }

    struct MinimumWidthKey: Hashable {
        let box: ObjectIdentifier
        let width: Double
        var height: Double?
    }

    var fonts: FontBook
    var requestFonts: ((Set<String>) -> Void)?
    private var matched: [ObjectIdentifier: StyleSheet.MatchedRules] = [:]
    var textMeasurements: [TextMeasurementKey: Double] = [:]
    var textFallbackFonts: [TextMeasurementKey: [CTFont]] = [:]
    var asciiFontCoverage: [ObjectIdentifier: Bool] = [:]

    func clearTextMeasurements() {
        textMeasurements.removeAll(keepingCapacity: true)
        textFallbackFonts.removeAll(keepingCapacity: true)
        asciiFontCoverage.removeAll(keepingCapacity: true)
    }
    var columnMinimums: [ObjectIdentifier: (width: Double, height: Double)] = [:]
    var intrinsicWidths: [IntrinsicWidthKey: Double] = [:]
    var minimumWidths: [MinimumWidthKey: Double] = [:]
    private(set) var prepareGeneration: UInt64 = 0
    /// Counts the cells, flex and grid containers around the box in progress. See `TableMeasure.maximum`.
    private(set) var percentageColumnBarriers = 0
    var besideFloatsSizes: [BesideFloatsKey: CGSize] = [:]
    var definiteHeight = DefiniteHeight()
    /// Whether any `svg` box has shown elements of another one.
    var sharesSVGElements = false
    /// Counts the changes that can leave the unused contents of a query container out of date.
    private var cascadeGeneration: UInt64 = 0
    private(set) var inlineOutlines = Set<ObjectIdentifier>()
    var generatedAttributes = Set<String>()
    /// Whether a box that was built since the last full build shows a counter.
    var usesCounters = false
    weak var counterRoot: Box?
    var propagatedFirstLine: FirstLineStyle?
    private(set) var topLayerBoxes: [ObjectIdentifier: Box] = [:]

    func discardOtherContainerContents() { cascadeGeneration &+= 1 }

    func clearMatches() {
        matched.removeAll(keepingCapacity: true)
        scrollGeometry = nil
    }

    func evictMatches(for ids: Set<ObjectIdentifier>) {
        for id in ids {
            matched.removeValue(forKey: id)
        }
    }

    func originatingStyle(for node: Node, inheriting parent: ComputedStyle) -> ComputedStyle {
        let rules = matched[ObjectIdentifier(node)] ?? sheet.match(node)
        return sheet.style(for: rules, inheriting: parent)
    }

    init(
        viewport: CGSize,
        sheet: StyleSheet,
        images: [String: DecodedImage],
        fonts: FontBook,
        scale: Double = 1,
        scrollOffsets: ElementScrollOffsets = ElementScrollOffsets()
    ) {
        self.viewport = viewport
        self.scale = Self.validScale(scale)
        self.sheet = sheet
        self.images = images
        self.fonts = fonts
        self.scrollOffsets = scrollOffsets
    }

    static func validScale(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 1
    }

    func reflow(_ box: Box, parent: Box? = nil, rebuilding elements: Set<ObjectIdentifier> = []) -> Box {
        let flattened = box.childrenBeforeFlattening != nil
        if !box.isAnonymousBox,
            elements.contains(ObjectIdentifier(box.node))
                || (elements.isEmpty && (box.hasViewportTypography || flattened))
        {
            return build(box.node, parent: parent)
        }
        if parent == nil { topLayerBoxes.removeAll(keepingCapacity: true) }
        if box.dependsOnViewport, box.viewport != viewport { box.image = nil }
        box.viewport = viewport
        box.frame = .zero
        box.ellipsized = nil
        box.columnRules.removeAll(keepingCapacity: true)
        box.framesetRules.removeAll(keepingCapacity: true)
        box.columnFragments = nil
        box.legendLayout = nil
        box.lines.removeAll(keepingCapacity: true)
        box.textStrokes.removeAll(keepingCapacity: true)
        box.emphasisMarks.removeAll(keepingCapacity: true)
        box.textSources.removeAll(keepingCapacity: true)
        box.interactionFragments.removeAll(keepingCapacity: true)
        box.decoratedInlines.removeAll(keepingCapacity: true)
        box.inlineLayers.removeAll(keepingCapacity: true)
        box.unshiftedBaselines = nil
        if box.isTopLayer && box.displayKind != .none {
            topLayerBoxes[ObjectIdentifier(box.node)] = box
            if let backdrop = box.backdrop {
                if elements.isEmpty && backdrop.hasViewportTypography {
                    box.backdrop = buildBackdrop(for: box.node, parent: box)
                } else {
                    backdrop.viewport = viewport
                    backdrop.frame = .zero
                    backdrop.preparedState = nil
                }
            }
        }
        // Text-only reflow keeps the viewport and cascade. Visit the original
        // children so even a boxless target is found with its inherited style.
        if let original = box.childrenBeforeFlattening {
            box.children = original
            box.childrenBeforeFlattening = nil
        }
        for index in box.children.indices {
            box.children[index] = reflow(
                box.children[index],
                parent: box.isAnonymousBox && box.pseudoElement == nil ? parent : box,
                rebuilding: elements
            )
        }
        if flattened {
            prepareFormattingChildren(of: box)
        } else {
            blockifyItems(of: box)
        }
        if parent == nil { resolveCounters(in: box) }
        return box
    }

    final class SiblingStyles {
        var previous: (rules: StyleSheet.MatchedRules, values: ComputedStyle)?
    }

    func build(_ node: Node, parent: Box? = nil, siblings: SiblingStyles? = nil) -> Box {
        if parent == nil {
            inlineOutlines.removeAll(keepingCapacity: true)
            generatedAttributes.removeAll(keepingCapacity: true)
            topLayerBoxes.removeAll(keepingCapacity: true)
            hasQueryContainers = false
            usesCounters = false
            hasFixedBoxes = false
            hasAbsoluteBoxes = false
            hasStickyBoxes = false
            hasPositionedBoxes = false
        }
        let cascaded = cascadedStyle(for: node, parent: parent, siblings: siblings)
        let responsiveFont = hasViewportTypography(cascaded)
        let style = resolvedFontSize(in: cascaded, parent: parent)
        let box = Box(node: node, style: style, parent: parent, engine: self)
        guard NativeStackLimit().hasSpace else { return box }
        if box.isTopLayer && box.displayKind != .none {
            topLayerBoxes[ObjectIdentifier(node)] = box
            box.backdrop = buildBackdrop(for: node, parent: box)
        }
        if box.displayKind == .inline {
            let outlineStyle = box["outline-style"].lowercased()
            if !outlineStyle.isEmpty, outlineStyle != "none", outlineStyle != "hidden" {
                inlineOutlines.insert(ObjectIdentifier(node))
            }
        }
        box.hasViewportTypography = responsiveFont
        box.counterChanges = CounterChanges(style: style, isListItem: box.isListItem)
        if box.isQueryContainer {
            hasQueryContainers = true
            let est = estimateContainerSize(for: box, parent: parent)
            box.resolvedContainerSize = (
                width: est.width,
                height: box.isSizeContainer ? (est.height ?? 0) : nil
            )
        }
        buildChildren(of: box)
        if parent == nil { resolveCounters(in: box) }
        return box
    }

    private func buildChildren(of box: Box) {
        let node = box.node
        if node.tag == "select" {
            if node.isListBox { box.children = buildRows(in: box) }
            let control = SelectControl(box, engine: self)
            box.select = control
            if !control.label.isEmpty {
                box.children = [build(Node(tag: "#text", data: control.label), parent: box)]
            }
        } else if node.isButtonInput {
            let label = node.buttonInputLabel
            if !label.isEmpty {
                box.children = [build(Node(tag: "#text", data: label), parent: box)]
            }
        } else if box.displayKind != .none, !box.isReplaced || box.reservesImage, !box.usesTextControl,
            !box.hidesElementChildren
        {
            if !box.isGenerated, !node.tag.hasPrefix("#"), !box.isReplaced,
                applyElementReplacedContent(to: box)
            {
                prepareFormattingChildren(of: box)
                return
            }
            if box.isListItem, !box.isReplaced, let marker = buildMarker(for: box) {
                box.children.append(marker)
                box.hasViewportTypography = box.hasViewportTypography || marker.hasViewportTypography
            }
            if let generated = buildGenerated("before", for: node, parent: box) {
                box.children.append(generated)
                box.hasViewportTypography = box.hasViewportTypography || generated.hasViewportTypography
            }
            let skippedTags: Set<String> = [
                "#comment", "head", "meta", "link", "style", "script", "template", "title", "base",
            ]
            if node.isHTMLDetails {
                let summary = node.disclosureSummary
                if let summary {
                    let item = build(summary, parent: box)
                    if item.displayKind == .none {
                        box.hiddenChildren.append(summary)
                    } else {
                        box.children.append(item)
                    }
                }
                if node["open"] != nil {
                    let bodyNodes = node.flatTreeChildren.filter {
                        $0 !== summary && !skippedTags.contains($0.tag)
                    }
                    if let wrapper = buildDetailsContent(for: node, parent: box, children: bodyNodes) {
                        box.children.append(wrapper)
                        box.hasViewportTypography =
                            box.hasViewportTypography || wrapper.hasViewportTypography
                    }
                }
            } else {
                let contentChildren = node.flatTreeChildren
                // Siblings share the same inherited values, containers and root font.
                // Keep reuse local to this parent and this pass through its children.
                let siblings = contentChildren.count > 1 ? SiblingStyles() : nil
                for child in contentChildren where !skippedTags.contains(child.tag) {
                    let item = build(child, parent: box, siblings: siblings)
                    if item.displayKind == .none {
                        box.hiddenChildren.append(child)
                    } else {
                        box.children.append(item)
                    }
                }
            }
            if let generated = buildGenerated("after", for: node, parent: box) {
                box.children.append(generated)
                box.hasViewportTypography = box.hasViewportTypography || generated.hasViewportTypography
            }
        }
        prepareFormattingChildren(of: box)
    }

    private func rebuildChildren(of box: Box) {
        box.children.removeAll(keepingCapacity: true)
        box.hiddenChildren.removeAll(keepingCapacity: true)
        box.childrenBeforeFlattening = nil
        buildChildren(of: box)
        if capitalizesText { markWordStarts(in: box) }
    }

    private func resizeContainer(_ box: Box, to size: (width: Double, height: Double?)) {
        box.otherContents.begin(layout: prepareGeneration, cascade: cascadeGeneration)
        let previous = box.resolvedContainerSize
        guard previous?.width != size.width || previous?.height != size.height else { return }
        box.resolvedContainerSize = size
        let reused = previous.flatMap {
            box.otherContents.exchange(
                .init(
                    children: box.children,
                    childrenBeforeFlattening: box.childrenBeforeFlattening,
                    hiddenChildren: box.hiddenChildren,
                    layout: prepareGeneration
                ),
                at: .init(width: $0.width, height: $0.height),
                for: .init(width: size.width, height: size.height)
            )
        }
        if let reused {
            box.children = reused.children
            box.childrenBeforeFlattening = reused.childrenBeforeFlattening
            box.hiddenChildren = reused.hiddenChildren
            if !topLayerBoxes.isEmpty {
                box.visitStyleTree { [self] in
                    if $0.isTopLayer { topLayerBoxes[ObjectIdentifier($0.node)] = $0 }
                }
            }
        } else {
            rebuildChildren(of: box)
            resolveCounters(inContainer: box)
        }
        timeline?.applyEffects(toContentsOf: box, fonts: fonts, sheet: sheet)
    }

    private func estimateContainerSize(for box: Box, parent: Box?) -> (width: Double, height: Double?) {
        let basisWidth =
            box.positioning == .fixed
            ? viewport.width
            : (parent?.ancestorContainerWidth ?? parent?.resolvedContainerSize?.width ?? viewport.width)
        let basisHeight: Double? =
            box.positioning == .fixed
            ? viewport.height
            : (parent?.resolvedContainerSize?.height ?? parent?.ancestorContainerHeight ?? viewport.height)
        prepare(box, width: basisWidth)
        let extra = box.extras
        let outerWidth: Double
        if let specified = box.dimension("width", basisWidth) {
            outerWidth = box.clampWidth(specified, in: basisWidth, defaultMax: specified)
        } else if box.positioning == .fixed || box.positioning == .absolute,
            let left = box.value("left", basisWidth), let right = box.value("right", basisWidth)
        {
            let insetWidth = max(0, basisWidth - left - right - box.margin.horizontal)
            outerWidth = box.clampWidth(insetWidth, in: basisWidth, defaultMax: insetWidth)
        } else {
            let avail = max(0, basisWidth - box.margin.horizontal)
            outerWidth = box.clampWidth(avail, in: basisWidth, defaultMax: avail)
        }
        let contentWidth = max(0, outerWidth - extra.width)
        let contentHeight: Double?
        let heightBasis = basisHeight ?? viewport.height
        if let specified = box.dimension("height", heightBasis, percentagesAreAuto: basisHeight == nil) {
            let limits = box.heightLimits(in: basisHeight)
            let clamped = max(limits.lowerBound, min(specified, limits.upperBound))
            contentHeight = max(0, clamped - extra.height)
        } else if box.positioning == .fixed || box.positioning == .absolute,
            let top = box.value("top", heightBasis), let bottom = box.value("bottom", heightBasis)
        {
            contentHeight = max(0, heightBasis - top - bottom - box.margin.vertical - extra.height)
        } else {
            contentHeight = nil
        }
        return (width: contentWidth, height: contentHeight)
    }

    // CSS Display §2.5. Generate children (including pseudo-elements)
    // with their own inherited style before removing boxless wrappers.
    private func prepareFormattingChildren(of box: Box) {
        if box.children.contains(where: { $0.displayKind == .contents }) {
            box.childrenBeforeFlattening = box.children
            box.children = box.children.flatMap { $0.displayKind == .contents ? $0.children : [$0] }
        }
        if box.displayKind != .contents { fixupTableChildren(of: box) }
        if box.isLegacyFlexbox { wrapInlineChildren(of: box) }
        blockifyItems(of: box)
    }

    /// CSS Display 3 §2.7. The items of a flex or grid container are block-level. The other
    /// inline-level values only differ from their block-level counterparts on a line.
    private func blockifyItems(of box: Box) {
        guard box.isFlex || box.isGrid else { return }
        for item in box.children where item.displayKind == .inline && !item.outOfFlow {
            if item.node.tag != "#text", item.node.tag != "br" { item.displayKind = .block }
        }
    }

    /// Whether a new viewport changes values that a box keeps. The cascade also computes the numbers.
    func hasViewportTypography(_ cascaded: ComputedStyle) -> Bool {
        cascaded.hasViewportNumbers
            || [
                "font-size", "line-height", "letter-spacing", "word-spacing", "text-indent", "border-spacing",
            ].contains { key in cascaded[key].map(CSSLength.dependsOnViewport) ?? false }
    }

    private func buildDetailsContent(for node: Node, parent: Box, children: [Node]) -> Box? {
        let rules = sheet.match(node, pseudoElement: "details-content")
        let cascaded = cascadedStyle(for: node, parent: parent, rules: rules)
        let style = resolvedFontSize(in: cascaded, parent: parent)
        guard style.displayKind != .none else {
            parent.hiddenChildren.append(contentsOf: children)
            return nil
        }
        let wrapperNode = Node(tag: "#anonymous-box")
        wrapperNode.parent = node
        let wrapper = Box(
            node: wrapperNode,
            style: style,
            parent: parent,
            engine: self,
            pseudoElement: "details-content"
        )
        wrapper.hasViewportTypography = hasViewportTypography(cascaded)
        let siblings = children.count > 1 ? SiblingStyles() : nil
        for child in children {
            let item = build(child, parent: wrapper, siblings: siblings)
            if item.displayKind == .none {
                wrapper.hiddenChildren.append(child)
            } else {
                wrapper.children.append(item)
            }
        }
        prepareFormattingChildren(of: wrapper)
        return wrapper
    }

    private func buildBackdrop(for node: Node, parent: Box) -> Box? {
        let cascaded = cascadedStyle(for: node, parent: parent, pseudoElement: "backdrop")
        let style = resolvedFontSize(in: cascaded, parent: parent)
        guard style.displayKind != .none else { return nil }
        let generated = Node(tag: "#generated")
        generated.parent = node
        let box = Box(
            node: generated,
            style: style,
            parent: parent,
            engine: self,
            isGenerated: true,
            pseudoElement: "backdrop"
        )
        box.hasViewportTypography = hasViewportTypography(cascaded)
        return box
    }

    private func buildGenerated(_ pseudoElement: String, for node: Node, parent: Box) -> Box? {
        guard let rules = sheet.matchGeneratedContent(node, pseudoElement: pseudoElement) else { return nil }
        let cascaded = cascadedStyle(for: node, parent: parent, rules: rules)
        guard let content = generatedContentParsed(cascaded["content"], on: node) else {
            return nil
        }
        let style = resolvedFontSize(in: cascaded, parent: parent)
        let generated = Node(tag: "#generated")
        // The pseudo box is never inserted into `node.children`. Its private
        // parent link lets existing inline interaction lookup reach the
        // originating element without exposing generated content to DOM APIs.
        generated.parent = node
        let box = Box(
            node: generated,
            style: style,
            parent: parent,
            engine: self,
            isGenerated: true,
            pseudoElement: pseudoElement
        )
        box.hasViewportTypography = hasViewportTypography(cascaded)
        box.counterChanges = CounterChanges(style: style, isListItem: box.isListItem)
        populateGenerated(content, on: box)
        if box.isListItem, !box.isReplaced, let marker = buildMarker(for: box) {
            box.children.insert(marker, at: 0)
        }
        return box.displayKind == .none ? nil : box
    }

    func cascadedStyle(
        for node: Node,
        parent: Box?,
        pseudoElement: String? = nil,
        siblings: SiblingStyles? = nil
    ) -> ComputedStyle {
        if node.tag == "#text" {
            let inherited = parent?.unanimatedStyle ?? [:]
            var style: ComputedStyle = [:]
            for property in Self.textInheritedProperties {
                if let value = inherited[property] { style[property] = value }
            }
            // Text in a flex or grid container lays out its own lines.
            if let parent, parent.isFlex || parent.isGrid || parent.displayKind == .contents {
                for property in Self.blockInheritedProperties { style[property] = inherited[property] }
            }
            return style
        }

        let source =
            (node.tag == "#generated" || (node.tag == "#anonymous-box" && pseudoElement != nil))
            ? node.parent ?? node : node
        if pseudoElement == "marker", let parent { return markerStyle(for: source, parent: parent) }
        let rules: StyleSheet.MatchedRules
        if let pseudoElement {
            rules = sheet.match(source, pseudoElement: pseudoElement)
        } else {
            let id = ObjectIdentifier(source)
            rules = matched[id] ?? sheet.match(source)
            matched[id] = rules
        }
        return cascadedStyle(for: source, parent: parent, rules: rules, siblings: siblings)
    }

    private func cascadedStyle(
        for source: Node,
        parent: Box?,
        rules: StyleSheet.MatchedRules,
        siblings: SiblingStyles? = nil
    ) -> ComputedStyle {
        var style: ComputedStyle
        if let previous = siblings?.previous, rules.matchesSameRules(as: previous.rules) {
            style = previous.values
        } else {
            style = sheet.style(
                for: rules,
                inheriting: parent?.unanimatedStyle ?? [:],
                containers: parent?.childContainers ?? [],
                rootFontSize: parent?.rootFontSize ?? 16
            )
            siblings?.previous = (rules, style)
        }
        // HTML presentational hints still depend on the individual element.
        if source.isListBox {
            style["overflow-x"] = "hidden"
            style["overflow-y"] = "auto"
        }
        return style
    }

    func resolvedFontSize(in original: ComputedStyle, parent: Box?) -> ComputedStyle {
        var style = original
        let containers = parent?.childContainers ?? []
        let parentSize = parent?.unanimatedFontSize ?? 16
        let root = parent?.node.tag == "html" ? parent : parent?.rootBox
        if let size = style["font-size"],
            let pixels = CSSLength(
                fontSize: parentSize,
                viewport: viewport,
                rootFontSize: parent?.rootFontSize ?? 16,
                zeroAdvance: parent?.zeroAdvance,
                capHeight: parent?.capHeight,
                xHeight: parent?.xHeight,
                icAdvance: parent?.icAdvance,
                lineHeight: parent?.lineHeight,
                rootZeroAdvance: root?.zeroAdvance,
                rootCapHeight: root?.capHeight,
                rootXHeight: root?.xHeight,
                rootIcAdvance: root?.icAdvance,
                rootLineHeight: root?.lineHeight,
                containerWidth: containers.first(where: { $0.width != nil })?.width,
                containerHeight: containers.first(where: { $0.height != nil })?.height
            )
            .resolve(size, basis: parentSize)
        {
            // Only a calculation can be negative.
            style["font-size"] = "\(max(0, pixels))px"
        }
        return style
    }

    fileprivate struct PaintStyleUpdate {
        let attributesChanged: Bool
        let changedIDs: Set<ObjectIdentifier>?
        let ancestorIDs: Set<ObjectIdentifier>?
        var effectsChanged = false
        var invalidatesScrollGeometry = false
        var invalidatedSVG = Set<ObjectIdentifier>()
        var changedBoxes: [(box: Box, parent: Box?)] = []
        var previous:
            [(
                box: Box, style: ComputedStyle, cascaded: ComputedStyle,
                animatedBase: [String: String?], inheritedAnimatedBase: [String: String?], color: Color
            )] = []

        init(
            attributesChanged: Bool = false,
            changedIDs: Set<ObjectIdentifier>? = nil,
            ancestorIDs: Set<ObjectIdentifier>? = nil
        ) {
            self.attributesChanged = attributesChanged
            self.changedIDs = changedIDs
            self.ancestorIDs = ancestorIDs
        }

        func restore() {
            for entry in previous.reversed() {
                entry.box.style = entry.style
                entry.box.cascadedStyle = entry.cascaded
                entry.box.animatedBaseStyle = entry.animatedBase
                entry.box.inheritedAnimatedBaseStyle = entry.inheritedAnimatedBase
                entry.box.color = entry.color
            }
        }
    }

    /// Re-cascades an existing tree without invoking block, flex, grid or inline
    /// layout. Every changed value must be independently paint-only.
    fileprivate func updatePaintStyles(
        _ box: Box,
        parent: Box? = nil,
        parentInheritedChanged: Bool = false,
        update: inout PaintStyleUpdate
    ) -> Bool {
        if parent == nil { discardOtherContainerContents() }
        let nodeID = ObjectIdentifier(box.node)
        let isSVGInvalidated = update.invalidatedSVG.contains(nodeID)
        if isSVGInvalidated { box.discardSVGImage() }

        let shouldRecascade: Bool
        let isAncestor: Bool
        if let changedIDs = update.changedIDs, let ancestorIDs = update.ancestorIDs {
            let isGeneratedChanged =
                (box.isGenerated || box.pseudoElement != nil)
                && box.node.parent.map { changedIDs.contains(ObjectIdentifier($0)) } == true
            let isSelfChanged = changedIDs.contains(nodeID) || isGeneratedChanged
            isAncestor = ancestorIDs.contains(nodeID) || box.isAnonymousBox
            if parent != nil, !parentInheritedChanged, !isSelfChanged, !isSVGInvalidated, !isAncestor {
                return true
            }
            shouldRecascade = parentInheritedChanged || isSelfChanged
        } else {
            shouldRecascade = true
            isAncestor = true
        }

        // Foreign, table, select, details and dialog subtrees can change structure or top-layer state.
        if update.attributesChanged,
            box.node.namespace != .html || box.isTable || box.displayKind.isTablePart || box.select != nil
                || box.node.tag == "details" || box.node.isHTMLDialog
        {
            return false
        }
        if box.backdrop != nil, shouldRecascade { return false }
        if box.isAnonymousBox && box.pseudoElement == nil {
            for child in box.styleChildren
            where !updatePaintStyles(
                child,
                parent: parent,
                parentInheritedChanged: parentInheritedChanged,
                update: &update
            ) {
                return false
            }
            return true
        }

        var styleChanged = false
        if shouldRecascade {
            let cascaded = cascadedStyle(for: box.node, parent: parent, pseudoElement: box.pseudoElement)
            // Equal used font sizes can have different dependencies on the next viewport size.
            if update.attributesChanged, !box.hasViewportTypography, hasViewportTypography(cascaded) {
                return false
            }
            let updated = resolvedFontSize(in: cascaded, parent: parent)
            if updated != box.cascadedStyle {
                styleChanged = true
                let changed = updated.changedNames(from: box.cascadedStyle)
                guard changed.allSatisfy({ Self.paintOnlyProperties.contains($0) }) else { return false }
                // Adding or removing a filter can change the containing block.
                for name in ["filter", "backdrop-filter"] where changed.contains(name) {
                    if hasAbsoluteBoxes || update.attributesChanged { return false }
                    let previous = box.cascadedStyle[name] ?? "none"
                    if hasFixedBoxes, (previous == "none") != ((updated[name] ?? "none") == "none") {
                        return false
                    }
                }
                if update.attributesChanged, changed.contains("background-image") { return false }
                // Inline groups, fragment decorations and text visibility are baked into line commands.
                if box.isInlineContainer || box.node.tag == "#text" {
                    if changed.contains(where: {
                        ["opacity", "filter", "backdrop-filter", "mix-blend-mode", "visibility"].contains($0)
                            || $0.hasPrefix("background-")
                            || $0.hasPrefix("border-")
                    }) {
                        return false
                    }
                }
                if !update.invalidatesScrollGeometry,
                    changed.contains(where: { Self.scrollGeometryInvalidatingProperties.contains($0) })
                {
                    update.invalidatesScrollGeometry = true
                }

                if update.attributesChanged {
                    update.previous.append(
                        (
                            box, box.style, box.cascadedStyle, box.animatedBaseStyle,
                            box.inheritedAnimatedBaseStyle, box.color
                        )
                    )
                }
                box.cascadedStyle = updated
                if box.node.tag == "svg", changed.contains("visibility") { box.discardSVGImage() }
                if !changed.isDisjoint(with: ComputedStyle.stackingProperties) { hasPositionedBoxes = true }
                if updated.hasViewportNumbers { box.hasViewportTypography = true }
                box.style.fontSizeBasis = updated.fontSizeBasis
                for property in changed {
                    if box.animatedBaseStyle[property] != nil {
                        box.animatedBaseStyle.updateValue(updated[property], forKey: property)
                    } else if let parent, Box.isInheritedAnimatedProperty(property),
                        parent.animatedBaseStyle[property] != nil
                            || parent.inheritedAnimatedBaseStyle[property] != nil,
                        box.inheritsAnimatedProperty(property, from: parent, sheet: sheet)
                    {
                        box.inheritedAnimatedBaseStyle.updateValue(updated[property], forKey: property)
                        box.style[property] = box.inheritedValue(of: property, from: parent)
                    } else {
                        box.inheritedAnimatedBaseStyle.removeValue(forKey: property)
                        box.style[property] = updated[property]
                    }
                }
                box.color = parseColor(box.style["color"] ?? "") ?? parent?.color ?? Color(0, 0, 0, 1)
                if box.isGenerated || box.pseudoElement != nil || box.node.isElement {
                    update.changedBoxes.append((box, parent))
                }
            } else if box.isGenerated || box.pseudoElement != nil || box.node.isElement,
                let animName = box.cascadedStyle["animation-name"],
                !animName.isEmpty, animName.lowercased() != "none"
            {
                // Declaration `!important` priority or inherited keyframe values can change
                // a running CSS animation even when the cascaded values are unchanged.
                update.changedBoxes.append((box, parent))
            }
        }

        if let changedIDs = update.changedIDs, !shouldRecascade {
            for child in box.hiddenChildren where changedIDs.contains(ObjectIdentifier(child)) {
                if cascadedStyle(for: child, parent: box).displayKind != .none { return false }
            }
        } else {
            for child in box.hiddenChildren
            where cascadedStyle(for: child, parent: box).displayKind != .none {
                return false
            }
        }

        if shouldRecascade, !box.node.tag.hasPrefix("#"), !box.isReplaced || !box.generatedContent.isEmpty,
            box.select == nil, !box.usesTextControl, !box.hidesElementChildren, !generatedContentMatches(box)
        {
            return false
        }

        if styleChanged || isAncestor {
            for child in box.styleChildren
            where !updatePaintStyles(
                child,
                parent: box,
                parentInheritedChanged: styleChanged,
                update: &update
            ) {
                return false
            }
        }

        // Opacity and filter can change stacking contexts without reflow.
        if parent == nil {
            if let timeline {
                switch timeline.updateChanged(
                    update.changedBoxes,
                    sheet: sheet,
                    viewport: viewport,
                    fonts: fonts
                ) {
                case .rebuild: return false
                case .paint: update.effectsChanged = true
                case .unchanged: break
                }
            }
            if hasStackingLevels
                && (update.invalidatesScrollGeometry || update.effectsChanged || update.changedIDs == nil)
            {
                positionedOrder = PositionedOrder(root: box)
            }
        }
        return true
    }

    private func generatedContentMatches(_ box: Box) -> Bool {
        if box.isListItem, !markerMatches(box) { return false }
        let children = box.styleChildren.dropFirst(box.markerBox == nil ? 0 : 1)
        for (pseudo, child) in [("before", children.first), ("after", children.last)] {
            let existing = child.flatMap { $0.pseudoElement == pseudo ? $0.generatedContent : nil }
            guard let rules = sheet.matchGeneratedContent(box.node, pseudoElement: pseudo) else {
                if existing != nil { return false }
                continue
            }
            let style = sheet.style(
                for: rules,
                inheriting: box.style,
                containers: box.childContainers,
                rootFontSize: box.rootFontSize
            )
            let expected =
                style.displayKind == .none
                ? nil : generatedContent(style["content"], on: box.node)
            if existing != expected { return false }
        }
        return true
    }

    static let textInheritedProperties =
        [
            "font-family", "font-size", "font-weight", "font-width", "font-style", "color", "letter-spacing",
            "word-spacing", "line-height", "white-space-collapse", "text-wrap-mode", "text-wrap-style",
            "text-transform", "text-shadow",
            "text-emphasis-style", "text-emphasis-color", "text-emphasis-position", "text-emphasis-skip",
            "-webkit-text-fill-color", "-webkit-text-stroke-width", "-webkit-text-stroke-color",
            "paint-order",
            "overflow-wrap", "word-break", "line-break", "hyphens",
            "hyphenate-character", "hyphenate-limit-chars",
            "cursor", "pointer-events", "visibility", "tab-size",
        ] + CSSFontProperties.details

    private static let blockInheritedProperties = [
        "text-align", "text-align-last", "text-justify", "text-indent", "direction",
    ]

    private static let paintOnlyProperties: Set<String> = [
        "accent-color", "backdrop-filter", "background-attachment", "background-blend-mode",
        "background-clip",
        "background-color", "background-image", "background-origin", "background-position",
        "background-position-x", "background-position-y",
        "-webkit-mask-position-x", "-webkit-mask-position-y",
        "background-repeat", "background-size", "border-bottom-color", "border-left-color",
        "border-right-color", "border-top-color", "box-shadow", "caret-color", "cursor", "filter",
        "mix-blend-mode", "opacity", "pointer-events", "visibility",
    ]

    private static let scrollGeometryInvalidatingProperties: Set<String> = [
        "visibility", "cursor", "pointer-events", "outline-style", "box-shadow",
        "opacity", "filter", "backdrop-filter", "clip-path", "transform", "mix-blend-mode",
    ]

    func prepare(_ box: Box, width: Double, overrides: AnchorLayoutOverride? = nil) {
        if overrides == nil,
            let prepared = box.preparedState,
            prepared.generation == prepareGeneration,
            prepared.width == width,
            prepared.scale == scale
        {
            return
        }
        let marginFallback = box.value("margin", width, overrides: overrides) ?? 0
        box.margin = Edges(
            top: box.value("margin-top", width, overrides: overrides) ?? marginFallback,
            right: box.value("margin-right", width, overrides: overrides) ?? marginFallback,
            bottom: box.value("margin-bottom", width, overrides: overrides) ?? marginFallback,
            left: box.value("margin-left", width, overrides: overrides) ?? marginFallback
        )
        box.border = Edges(
            top: box.borderWidth(styleKey: "border-top-style", widthKey: "border-top-width", scale: scale),
            right: box.borderWidth(
                styleKey: "border-right-style",
                widthKey: "border-right-width",
                scale: scale
            ),
            bottom: box.borderWidth(
                styleKey: "border-bottom-style",
                widthKey: "border-bottom-width",
                scale: scale
            ),
            left: box.borderWidth(styleKey: "border-left-style", widthKey: "border-left-width", scale: scale)
        )
        if box.isTable { tableState(of: box) }
        if let shared = box.collapsedBorder { box.border = shared }
        if box.hasCollapsedBorders {
            box.padding = Edges()
        } else {
            let paddingFallback = box.value("padding", width) ?? 0
            // Only a calculation can be negative. CSS Values 4 §10.12 clamps it.
            func padding(_ side: String) -> Double { max(0, box.value(side, width) ?? paddingFallback) }
            box.padding = Edges(
                top: padding("padding-top"),
                right: padding("padding-right"),
                bottom: padding("padding-bottom"),
                left: padding("padding-left")
            )
        }
        box.select?.addInsets(to: &box.padding)
        if overrides != nil {
            box.preparedState = nil
        } else {
            box.preparedState = (width: width, scale: scale, generation: prepareGeneration)
        }
    }

    enum WidthConstraint {
        case available, minContent, maxContent
    }

    func intrinsic(
        _ box: Box,
        width: Double,
        percentagesAreAuto: Bool = false,
        maxContent: Bool = false
    ) -> Double {
        guard NativeStackLimit().hasSpace else { return 0 }
        prepare(box, width: width)
        if let size = box.dimension("width", width, percentagesAreAuto: percentagesAreAuto) {
            return box.isTable ? max(size, minimumTableWidth(of: box, width: width)) : size
        }
        return intrinsicContentWidth(
            of: box,
            width: width,
            percentagesAreAuto: percentagesAreAuto,
            maxContent: maxContent
        )
    }

    /// Measure a prepared box whose width wasn't specified.
    func intrinsicContentWidth(
        of box: Box,
        width: Double,
        percentagesAreAuto: Bool,
        maxContent: Bool = false
    ) -> Double {
        box.measuredIntrinsicWidth = true
        // The unwrapped advance of a text node has no containing-block dependencies.
        let isText = box.node.tag == "#text"
        let id = ObjectIdentifier(box)
        var key = IntrinsicWidthKey(
            box: id,
            width: isText ? 0 : width,
            percentagesAreAuto: isText || percentagesAreAuto,
            maxContent: !isText && maxContent,
            height: definiteHeight.key(for: id)
        )
        if let cached = intrinsicWidths[key] { return cached }
        if isText {
            let result = preferredInlineWidth(of: box, width: width, percentagesAreAuto: percentagesAreAuto)
            intrinsicWidths[key] = result
            return result
        }
        let (result, usesHeight) = measuring(box) { height in
            measureContentWidth(
                of: box,
                width: width,
                height: height,
                percentagesAreAuto: percentagesAreAuto,
                maxContent: maxContent
            )
        }
        if usesHeight { key.height = definiteHeight.value }
        intrinsicWidths[key] = result
        return result
    }

    private func measureContentWidth(
        of box: Box,
        width: Double,
        height: Double?,
        percentagesAreAuto: Bool,
        maxContent: Bool,
        clampOwnLimits: Bool = true
    ) -> Double {
        if box.isPercentageColumnBarrier { percentageColumnBarriers += 1 }
        defer { if box.isPercentageColumnBarrier { percentageColumnBarriers -= 1 } }
        let avail = max(0, width - box.extras.width)
        var preferred = 0.0
        let ratio = box.preferredRatio
        if ratio != nil, box.usesPercentageHeight { definiteHeight.isUsed = true }
        if let ratio, let own = box.dimension("height", height ?? 0, percentagesAreAuto: height == nil) {
            preferred = max(0, ratio.width(forHeight: own) - box.extras.width)
            if box.hasAutomaticContentWidth {
                preferred = max(preferred, minimumContent(of: box, width: width, height: height))
            }
        } else if box.containment != .none {
            preferred = emptyWidth(of: box)
        } else if let control = box.select {
            preferred = box.usesContentFieldSizing ? control.selectedLabelWidth : control.widestLabel
        } else if box.usesTextControl {
            preferred = box.usesContentFieldSizing ? box.textControlContentWidth() : box.textControlWidth
        } else if let size = box.nativeControlSize {
            preferred = size.width
        } else if let width = box.widthFromRatio(filling: 0, height: height) {
            preferred = width - box.extras.width
        } else if let size = box.naturalDimensions?.size {
            preferred = size.width
        } else if let embeddedViewportSize = box.embeddedViewportSize {
            preferred = embeddedViewportSize.width
        } else if box.isTable {
            preferred = measureTable(box, basis: avail).maximum(
                allowsPercentages: percentageColumnBarriers == 0
                    && IntrinsicSizeKeyword(box["width"]) != .maxContent
            )
        } else if box.isMultiColumn {
            preferred = measureMultiColumnWidth(of: box, width: avail, maxContent: true)
        } else if box.isGrid {
            preferred = preferredGridWidth(of: box, width: width, height: height, constraint: .maxContent)
        } else if box.isFlex {
            preferred = preferredFlexWidth(
                of: box,
                width: avail,
                percentagesAreAuto: percentagesAreAuto,
                constraint: maxContent ? .maxContent : .available
            )
        } else {
            preferred = preferredInlineWidth(
                of: box,
                width: avail,
                percentagesAreAuto: percentagesAreAuto,
                constraint: maxContent ? .maxContent : .available
            )
        }
        let outer = preferred + box.extras.width
        guard clampOwnLimits else { return outer }
        return box.clampWidth(
            outer,
            through: ratio,
            in: width,
            height: height,
            defaultMax: maxContent ? .infinity : width,
            percentagesAreAuto: percentagesAreAuto
        )
    }

    /// Fit a prepared box to its content. A fit-content maximum must measure
    /// the content independently of the preferred width it will constrain.
    func shrinkToFit(
        _ box: Box,
        width: Double,
        available: Double,
        percentagesAreAuto: Bool = false
    ) -> Double {
        if let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) { return filled }
        let maximum = intrinsicContentWidth(
            of: box,
            width: width,
            percentagesAreAuto: percentagesAreAuto,
            maxContent: true
        )
        guard available < maximum else { return maximum }
        return min(max(minimumContentWidth(of: box, width: width), available), maximum)
    }

    func minimumIntrinsicWidth(of box: Box, width: Double) -> Double {
        guard NativeStackLimit().hasSpace else { return 0 }
        prepare(box, width: width)
        if let specified = box.dimension("width", width, percentagesAreAuto: true) {
            if (box.isReplaced || box.node.tag == "img") && box["max-width"].contains("%") {
                return box.clampWidth(specified, in: 0)
            }
            return box.isTable ? max(specified, minimumTableWidth(of: box, width: width)) : specified
        }
        return minimumContentWidth(of: box, width: width)
    }

    /// Measure a prepared box's content before any specified width caps its automatic minimum.
    func minimumContentWidth(of box: Box, width: Double) -> Double {
        box.measuredIntrinsicWidth = true
        let isText = box.node.tag == "#text"
        let id = ObjectIdentifier(box)
        var key = MinimumWidthKey(box: id, width: isText ? 0 : width, height: definiteHeight.key(for: id))
        if let cached = minimumWidths[key] { return cached }
        if isText {
            var start = TextIndent.LineStart.first
            let result = minimumTextWidth(box, indent: TextIndent(box, basis: 0), start: &start)
            minimumWidths[key] = result
            return result
        }
        let isField = box.usesTextControl || box.usesNativeRange || box.select != nil
        if box.isReplaced || isField || box.nativeControlSize != nil {
            let natural = intrinsicContentWidth(
                of: box,
                width: width,
                percentagesAreAuto: true,
                maxContent: true
            )
            // CSS Sizing 3 §5.2.2: a compressible replaced element resolves a
            // percentage width or max-width against zero for its min-content
            // contribution, so `max-width: 100%` lets its container shrink. The
            // width of a field compresses too. Its `max-width` does not in other
            // engines (CSSWG issue 6348), and buttons never compress.
            if isField, box["width"].contains("%") {
                return box.clampWidth(box.dimension("width", 0) ?? natural, in: 0, defaultMax: .infinity)
            }
            if box.isReplaced, box["width"].contains("%") || box["max-width"].contains("%") {
                let compressed = box["width"].contains("%") ? box.dimension("width", 0) ?? natural : natural
                return box.clampWidth(compressed, in: 0)
            }
            return natural
        }
        let (result, usesHeight) = measuring(box) { height in
            measureMinimumContentWidth(of: box, width: width, height: height)
        }
        if usesHeight { key.height = definiteHeight.value }
        minimumWidths[key] = result
        return result
    }

    private func measureMinimumContentWidth(
        of box: Box,
        width: Double,
        height: Double?,
        clampOwnLimits: Bool = true
    ) -> Double {
        let ratio = box.preferredRatio
        if ratio != nil, box.usesPercentageHeight { definiteHeight.isUsed = true }
        var content = 0.0
        if let ratio, let own = box.dimension("height", height ?? 0, percentagesAreAuto: height == nil) {
            content = max(0, ratio.width(forHeight: own) - box.extras.width)
            if box.hasAutomaticContentWidth {
                content = max(content, minimumContent(of: box, width: width, height: height))
            }
        } else {
            content = minimumContent(of: box, width: width, height: height)
        }
        let outer = content + box.extras.width
        guard clampOwnLimits else { return outer }
        return box.clampWidth(
            outer,
            through: ratio,
            in: width,
            height: height,
            percentagesAreAuto: true
        )
    }

    /// The narrowest content box that fits the contents of a box that is not replaced.
    /// `width` and `height` are those of the containing block.
    private func minimumContent(of box: Box, width: Double, height: Double?) -> Double {
        guard box.containment == .none else { return emptyWidth(of: box) }
        let available = max(0, width - box.extras.width)
        var content = 0.0
        if box.isTable {
            content = measureTable(box, basis: available).minimum
        } else if box.isMultiColumn {
            content = measureMultiColumnWidth(of: box, width: available, maxContent: false)
        } else if box.isGrid {
            content = preferredGridWidth(of: box, width: width, height: height, constraint: .minContent)
        } else if box.isFlex {
            content = preferredFlexWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                constraint: .minContent
            )
        } else if box.textWrapModeKind == .nowrap {
            content = preferredInlineWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                constraint: .minContent
            )
        } else if let indent = TextIndent(box, basis: 0) {
            var start = TextIndent.LineStart.first
            content = minimumIndentedWidth(of: box, width: available, indent: indent, start: &start)
        } else {
            for child in box.children where !child.outOfFlow {
                let childWidth = minimumIntrinsicWidth(of: child, width: available)
                content = max(content, childWidth + child.margin.horizontal)
            }
        }
        return content
    }

    func layoutDocument(_ root: Box) {
        scrollGeometry = nil
        discardOtherContainerContents()
        timeline?.update(root, sheet: sheet, viewport: viewport, fonts: fonts)
        relayoutForAnimation(root)
    }

    func relayoutForAnimation(_ root: Box) {
        scrollGeometry = nil
        sticky?.reset()
        hasScrollContainers = false
        prepareGeneration &+= 1
        columnMinimums.removeAll(keepingCapacity: true)
        intrinsicWidths.removeAll(keepingCapacity: true)
        minimumWidths.removeAll(keepingCapacity: true)
        besideFloatsSizes.removeAll(keepingCapacity: true)
        definiteHeight.dependents.removeAll(keepingCapacity: true)
        if capitalizesText { markWordStarts(in: root) }
        layout(root, width: viewport.width, height: viewport.height)
        root.propagateOverflowToViewport(offsets: scrollOffsets)
        if hasAbsoluteBoxes || hasFixedBoxes { positionOutOfFlowBoxes(in: root) }
        positionedOrder = hasStackingLevels ? PositionedOrder(root: root) : nil
        columnMinimums.removeAll(keepingCapacity: true)
        intrinsicWidths.removeAll(keepingCapacity: true)
        minimumWidths.removeAll(keepingCapacity: true)
        besideFloatsSizes.removeAll(keepingCapacity: true)
        definiteHeight.dependents.removeAll(keepingCapacity: true)
        // Flex and grid can measure an item several times. Clamp positions only
        // against the final geometry, never against a speculative measurement.
        root.resolveOverflow(offsets: scrollOffsets)
        sticky = hasStickyBoxes ? StickyLayout(in: root, viewport: viewport) : nil
        timeline?.updateReferenceBoxes(root)
        requestPendingFonts()
    }

    func requestPendingFonts() {
        guard !fonts.demand.sources.isEmpty else { return }
        requestFonts?(fonts.demand.sources)
        fonts.demand.sources.removeAll(keepingCapacity: true)
    }

    func intrinsicKeywordWidth(
        of box: Box,
        width: Double,
        available: Double,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        let rawWidth = overrides?.string(for: "width", in: box.style) ?? box["width"]
        guard let keyword = IntrinsicSizeKeyword(rawWidth) else { return nil }
        return resolveWidthKeyword(keyword, of: box, width: width, available: available, forLimit: false)
    }

    func resolveWidthKeyword(
        _ keyword: IntrinsicSizeKeyword,
        of box: Box,
        width: Double,
        available: Double,
        fittedWidth: Double? = nil,
        forLimit: Bool
    ) -> Double? {
        func unclampedMaxContent(percentagesAreAuto: Bool) -> Double {
            measuring(box) { height in
                measureContentWidth(
                    of: box,
                    width: width,
                    height: height,
                    percentagesAreAuto: percentagesAreAuto,
                    maxContent: true,
                    clampOwnLimits: false
                )
            }.width
        }
        func unclampedMinContent() -> Double {
            measuring(box) { height in
                measureMinimumContentWidth(of: box, width: width, height: height, clampOwnLimits: false)
            }.width
        }
        switch keyword {
        case .maxContent:
            if !forLimit, let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) {
                return filled
            }
            return forLimit
                ? unclampedMaxContent(percentagesAreAuto: false)
                : intrinsicContentWidth(of: box, width: width, percentagesAreAuto: false, maxContent: true)
        case .minContent:
            if !forLimit, let filled = box.widthFromRatio(filling: available, height: definiteHeight.value) {
                return filled
            }
            return forLimit ? unclampedMinContent() : minimumContentWidth(of: box, width: width)
        case .fitContent:
            return fittedWidth
                ?? shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
        case .fitContentLimit(let argument):
            let maxWidth = unclampedMaxContent(percentagesAreAuto: true)
            let minWidth = unclampedMinContent()
            guard let raw = box.length(argument, width) else {
                return fittedWidth
                    ?? shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
            }
            let limit = box.borderBoxLength(max(0, raw), extra: box.extras.width)
            return min(maxWidth, max(minWidth, limit))
        case .stretch:
            return available
        }
    }

    func layout(
        _ box: Box,
        width: Double,
        height: Double? = nil,
        stretch: (width: Bool, height: Bool) = (false, false),
        fitContentWidth: Bool = false,
        forcedWidth: Double? = nil,
        forcedHeight: Double? = nil,
        forcedHeightIsDefinite: Bool = true,
        ignoreSpecifiedHeight: Bool = false,
        availableWidth: Double? = nil,
        parent: BlockParent? = nil,
        overrides: AnchorLayoutOverride? = nil
    ) {
        guard NativeStackLimit().hasSpace else { return }
        let outerHeight = definiteHeight.value
        defer { definiteHeight.value = outerHeight }
        definiteHeight.value = height
        prepare(box, width: width, overrides: overrides)
        box.overflowExtent = .zero
        box.startOverflow = 0
        box.flowOffsetY = 0
        box.ellipsized = nil
        box.columnRules.removeAll(keepingCapacity: true)
        box.framesetRules.removeAll(keepingCapacity: true)
        box.columnFragments = nil
        box.legendLayout = nil
        box.firstLineBaseline = nil
        box.lines.removeAll(keepingCapacity: true)
        box.textStrokes.removeAll(keepingCapacity: true)
        box.emphasisMarks.removeAll(keepingCapacity: true)
        box.textSources.removeAll(keepingCapacity: true)
        box.interactionFragments.removeAll(keepingCapacity: true)
        box.decoratedInlines.removeAll(keepingCapacity: true)
        box.inlineLayers.removeAll(keepingCapacity: true)
        box.unshiftedBaselines = nil
        func prop(_ key: String) -> String {
            overrides?.string(for: key, in: box.style) ?? box[key]
        }
        let extra = box.extras
        let available = availableWidth ?? max(0, width - box.margin.horizontal)
        let preferred = intrinsicKeywordWidth(
            of: box,
            width: width,
            available: available,
            overrides: overrides
        )
        let ratio = box.preferredRatio
        // Stretch fills the margin box when no preferred size resolves. Keep
        // the full containing block for percentages and apply min/max below.
        let stretchHeight = stretch.height ? height.map { max(0, $0 - box.margin.vertical) } : nil
        // The row reads a cell's own height, and it never limits the content (CSS 2.2 §17.5.3).
        let isCell = box.isTableCell
        let heightKeyword = IntrinsicSizeKeyword(prop("height"))
        let ownHeight: Double? =
            if isCell || ignoreSpecifiedHeight {
                nil
            } else if box.ignoresContentHeight {
                extra.height
            } else if let dim = box.dimension(
                "height",
                height ?? 0,
                percentagesAreAuto: height == nil,
                overrides: overrides
            ) {
                dim
            } else if heightKeyword == .stretch {
                height.map { max(extra.height, $0 - box.margin.vertical) }
            } else {
                nil
            }
        let specifiedHeight = forcedHeight ?? ownHeight ?? stretchHeight
        let definiteWidth =
            forcedWidth
            ?? box.dimension("width", width, overrides: overrides)
            ?? (stretch.width ? available : nil)
        let specifiedWidth = forcedWidth ?? preferred ?? definiteWidth
        var transferredWidth: Double?
        if specifiedWidth == nil, let specifiedHeight, let ratio {
            transferredWidth = self.width(
                of: box,
                through: ratio,
                height: specifiedHeight,
                in: width,
                overrides: overrides
            )
        }
        lazy var fittedWidth = shrinkToFit(box, width: width, available: available, percentagesAreAuto: true)
        var outer: Double
        if let resolved = specifiedWidth ?? transferredWidth {
            outer = resolved
        } else if box.isTable {
            outer = fittedTableWidth(of: box, available: available)
        } else if let filled = box.widthFromRatio(filling: available, height: height, overrides: overrides) {
            outer = filled
        } else if fitContentWidth {
            outer = fittedWidth
        } else if box.displayKind.isInlinePrefixed || box.isReplaced
            || box.select != nil || box.node.tag == "img" || box.nativeControlSize != nil
            || box.usesTextControl
        {
            // CSS 2 §10.3.2. A replaced element keeps its natural width in a narrower container.
            let useIntrinsicWidth =
                box.isReplaced || box.nativeControlSize != nil || box.usesTextControl
            outer = intrinsic(box, width: available, maxContent: useIntrinsicWidth)
        } else {
            outer = available
        }
        if forcedWidth == nil {
            let keywordMax = IntrinsicSizeKeyword(prop("max-width")).flatMap {
                resolveWidthKeyword(
                    $0,
                    of: box,
                    width: width,
                    available: available,
                    fittedWidth: fittedWidth,
                    forLimit: true
                )
            }
            let keywordMin = IntrinsicSizeKeyword(prop("min-width")).flatMap {
                resolveWidthKeyword(
                    $0,
                    of: box,
                    width: width,
                    available: available,
                    fittedWidth: fittedWidth,
                    forLimit: true
                )
            }
            outer = box.clampWidth(
                outer,
                through: definiteWidth == nil ? ratio : nil,
                in: width,
                height: height,
                defaultMax: keywordMax ?? .infinity,
                overrides: overrides
            )
            if let keywordMin { outer = max(outer, keywordMin) }
        }
        if box.isTable { outer = max(outer, minimumTableWidth(of: box, width: available)) }
        let w = max(0, outer - extra.width)
        if parent != nil {
            // CSS 2 §10.3.3: resolve auto margins before positioning descendants.
            let remaining = max(0, available - w - extra.width)
            if prop("margin-left") == "auto" {
                box.margin.left = prop("margin-right") == "auto" ? (remaining / 2).layoutUnit() : remaining
                box.preparedState = nil
            }
            if prop("margin-right") == "auto" {
                box.margin.right = remaining - (prop("margin-left") == "auto" ? box.margin.left : 0)
                box.preparedState = nil
            }
        }
        let limits =
            forcedHeight.map { max(extra.height, $0)...max(extra.height, $0) }
            ?? (isCell ? extra.height ... .infinity : box.heightLimits(in: height, overrides: overrides))
        let minimum = limits.lowerBound - extra.height
        let maximum = limits.upperBound - extra.height
        let fixed =
            specifiedHeight
            ?? (heightKeyword == nil || heightKeyword == .stretch ? ratio?.height(forWidth: outer) : nil)
        let h = forcedHeightIsDefinite ? fixed.map { max(minimum, min($0 - extra.height, maximum)) } : nil
        let empty = box.containment == .both ? emptyHeight(of: box) : nil
        if box.isQueryContainer {
            let actualHeight = empty.map { h ?? max(minimum, min($0, maximum)) }
            resizeContainer(box, to: (width: w, height: actualHeight))
        }
        if box.isPercentageColumnBarrier { percentageColumnBarriers += 1 }
        defer { if box.isPercentageColumnBarrier { percentageColumnBarriers -= 1 } }
        let flowButton = box.isFlowButton
        // CSS 2 §10.1 & §10.5: the root element's containing block is the
        // initial containing block, whose dimensions match the viewport.
        let childHeight = box.node.tag == "#document" ? height : h
        definiteHeight.value = box.isGrid || box.isTable ? nil : childHeight
        var natural = 0.0
        if box.skipsContents {
            natural = empty ?? 0
        } else if box.node.tag == "#text" {
            var lines: InlineLines?
            natural = inline([.box(box, nil)], in: box, y: 0, width: w, lines: &lines)
        } else if box.isReplaced {
            natural = h ?? box.embeddedViewportSize?.height ?? box.naturalDimensions?.size.height ?? 0
        } else if let size = box.nativeControlSize {
            natural = size.height
        } else if box.usesTextControl {
            natural =
                box.usesContentFieldSizing ? box.textControlContentHeight(width: w) : box.textControlHeight
        } else if box.select != nil, box.node.isListBox {
            natural = box.layoutListBox(width: w)
        } else if box.isGrid {
            natural = grid(box, width: w, height: h, heightLimits: minimum...maximum)
        } else if box.isFlex {
            natural = flex(box, width: w, height: h, heightLimits: minimum...maximum)
        } else if box.isTable {
            natural = table(
                box,
                width: w,
                height: h,
                heightLimits: minimum...maximum,
                heightCoversCaptions: forcedHeight != nil || ownHeight == nil && stretchHeight != nil
            )
        } else if box.isFrameset {
            natural = frameset(box, width: w, height: h)
        } else if box.isMultiColumn {
            natural = multiColumn(box, width: w, height: h)
        } else {
            natural = blockWithFloats(box, width: w, height: childHeight, parent: flowButton ? nil : parent)
            if box.select != nil || box.node.isButtonInput, box.children.isEmpty {
                natural = box.lineHeight
            }
        }
        let contentHeight = empty ?? natural
        let minHeightKeyword = IntrinsicSizeKeyword(prop("min-height"))
        let maxHeightKeyword = IntrinsicSizeKeyword(prop("max-height"))
        let keywordMinHeight = minHeightKeyword.flatMap { $0 == .stretch ? nil : natural }
        let keywordMaxHeight = maxHeightKeyword.flatMap { $0 == .stretch ? nil : natural }
        let effectiveMinimum = max(minimum, keywordMinHeight ?? 0)
        let effectiveMaximum = min(maximum, keywordMaxHeight ?? .infinity)
        var used = h ?? contentHeight
        if specifiedHeight == nil, ratio != nil, !box.isReplaced,
            prop("min-height").isEmpty || prop("min-height") == "auto",
            !box.overflow.scrollable
        {
            used = max(used, contentHeight)
        }
        used =
            box.isTable ? natural : max(effectiveMinimum, min(used, max(effectiveMinimum, effectiveMaximum)))
        let tableWidth = box.isTable ? (box.tableState?.layout?.width ?? w) : w
        box.frame.size = CGSize(width: tableWidth + extra.width, height: used + extra.height)
        if isCell {
            // A cell reports its free space here until the table aligns its content.
            box.flowOffsetY = max(0, used - natural)
        } else if let aligned = Self.blockAlignContentOffset(for: box, free: used - natural) {
            box.flowOffsetY += aligned
        } else if flowButton {
            // HTML buttons center their anonymous flow box when it fits. Flex and
            // grid buttons distribute the available space in their own layout.
            box.flowOffsetY = max(0, (used - natural) / 2)
        }
        // A block that clamps its lines has reported where the rest of them end.
        let bottom = max(natural, box.overflowExtent.height)
        box.overflowExtent.height = box.select != nil && box.node.isListBox ? 0 : max(0, bottom - used)
        if box.overflow.scrollable { hasScrollContainers = true }
    }

    /// CSS Box Alignment 3 §5.1: block-container `align-content` shifts in-flow content
    /// vertically when there is free block space; overflow defaults to `safe`.
    private static func blockAlignContentOffset(for box: Box, free: Double) -> Double? {
        guard !box.isGrid, !box.isFlex, !box.isTable, !box.isReplaced,
            box.select == nil, !box.usesTextControl, box.nativeControlSize == nil,
            box.containment != .both, box.node.tag != "#text",
            box.displayKind.isBlockAlignableContainer
        else { return nil }
        let raw = box["align-content"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let alignment = BoxAlignment(raw)
        if alignment.kind == .normal { return nil }
        if free < 0, !alignment.isUnsafe { return 0 }
        switch alignment.kind {
        case .center: return free / 2
        case .end, .flexEnd, .lastBaseline: return free
        case .start, .flexStart, .baseline, .firstBaseline, .stretch: return 0
        default: return nil
        }
    }

    func position(
        _ child: Box,
        in area: CGRect,
        parent: Box,
        content: CGRect,
        overrides: AnchorLayoutOverride? = nil
    ) {
        let fixed = child.isViewportFixed
        let usesGridArea =
            parent.isGrid && !child.isTopLayer && child.positioning != .fixed
            && (parent.positioning != .static || parent.establishesFixedContainingBlock)
        let area =
            usesGridArea
            ? gridAbsoluteContainingBlock(for: child, in: parent, paddingBox: area)
            : area
        let w = area.width
        let h = area.height
        definiteHeight.value = h
        defer { definiteHeight.value = nil }
        prepare(child, width: w, overrides: overrides)
        let margin = child.margin
        var left = child.value("left", w, overrides: overrides)
        var right = child.value("right", w, overrides: overrides)
        var top = child.value("top", h, overrides: overrides)
        let bottom = child.value("bottom", h, overrides: overrides)
        let isStatic = (x: left == nil && right == nil, y: top == nil && bottom == nil)
        if !parent.isFlex {
            if usesGridArea {
                if isStatic.x {
                    if parent.directionKind.isRTL { right = 0 } else { left = 0 }
                }
                if isStatic.y { top = 0 }
            } else {
                let place = child.staticPosition(in: parent, content: content)
                let origin = fixed ? CGPoint(x: content.minX, y: content.minY) : .zero
                if isStatic.x {
                    let x = origin.x + place.point.x - area.minX
                    if place.startsAtRight { right = w - x } else { left = x }
                }
                if isStatic.y { top = origin.y + place.point.y - area.minY }
            }
        }
        let justifySelf = absposSelfAlignment(child, property: "justify-self", overrides: overrides)
        let alignSelf = absposSelfAlignment(child, property: "align-self", overrides: overrides)
        let stretchX =
            !justifySelf.isSafe && !justifySelf.isUnsafe
            && (justifySelf.kind == .normal || justifySelf.kind == .stretch)
        let stretchY =
            !alignSelf.isSafe && !alignSelf.isUnsafe
            && (alignSelf.kind == .normal || alignSelf.kind == .stretch)
        layoutOutOfFlow(
            child,
            in: area.size,
            insets: (left, right, top, bottom),
            stretch: (stretchX, stretchY),
            overrides: overrides
        )
        func childProp(_ key: String) -> String {
            overrides?.string(for: key, in: child.style) ?? child[key]
        }
        var resolvedMargin = margin
        var alignOffsetX = 0.0
        if let left, let right {
            let remaining = w - left - right - child.frame.width
            let autoLeft = childProp("margin-left") == "auto"
            let autoRight = childProp("margin-right") == "auto"
            if autoLeft && autoRight {
                if remaining >= 0 {
                    resolvedMargin.left = (remaining / 2).layoutUnit()
                    resolvedMargin.right = remaining - resolvedMargin.left
                } else if parent.directionKind.isRTL {
                    resolvedMargin.right = 0
                    resolvedMargin.left = remaining
                } else {
                    resolvedMargin.left = 0
                    resolvedMargin.right = remaining
                }
            } else if autoLeft {
                resolvedMargin.left = remaining - resolvedMargin.right
            } else if autoRight {
                resolvedMargin.right = remaining - resolvedMargin.left
            } else if !isStatic.x {
                alignOffsetX = absposAlignOffset(
                    justifySelf,
                    available: w - left - right - resolvedMargin.horizontal,
                    used: Double(child.frame.width),
                    containerRTL: parent.directionKind.isRTL,
                    selfRTL: child.directionKind.isRTL,
                    isInline: true
                )
            }
        }
        var alignOffsetY = 0.0
        if let top, let bottom {
            let remaining = h - top - bottom - child.frame.height
            let autoTop = childProp("margin-top") == "auto"
            let autoBottom = childProp("margin-bottom") == "auto"
            if autoTop && autoBottom {
                let half = max(0, remaining / 2).layoutUnit()
                resolvedMargin.top = half
                resolvedMargin.bottom = max(0, remaining - half)
            } else if autoTop {
                resolvedMargin.top = remaining - resolvedMargin.bottom
            } else if autoBottom {
                resolvedMargin.bottom = remaining - resolvedMargin.top
            } else if !isStatic.y {
                alignOffsetY = absposAlignOffset(
                    alignSelf,
                    available: h - top - bottom - resolvedMargin.vertical,
                    used: Double(child.frame.height),
                    containerRTL: false,
                    selfRTL: false,
                    isInline: false
                )
            }
        }
        child.margin = resolvedMargin
        child.preparedState = nil
        var staticOrigin = CGPoint.zero
        if parent.isFlex, isStatic.x || isStatic.y {
            staticOrigin = staticFlexOffset(of: child, in: parent, size: content.size)
            if fixed {
                staticOrigin.x += content.minX
                staticOrigin.y += content.minY
            }
        }
        let x =
            left.map { area.minX + $0 + resolvedMargin.left + alignOffsetX }
            ?? right.map { area.maxX - $0 - child.frame.width - resolvedMargin.right }
            ?? (staticOrigin.x + resolvedMargin.left)
        let y =
            top.map { area.minY + $0 + resolvedMargin.top + alignOffsetY }
            ?? bottom.map { area.maxY - $0 - child.frame.height - resolvedMargin.bottom }
            ?? (staticOrigin.y + resolvedMargin.top)
        child.frame.origin = CGPoint(x: x, y: y)
        if parent.isGrid, !child.isTopLayer {
            let shift = staticGridOffset(
                of: child,
                in: parent,
                size: usesGridArea ? area.size : content.size
            )
            if isStatic.x { child.frame.origin.x += shift.x }
            if isStatic.y { child.frame.origin.y += shift.y }
        }
    }

    private func absposSelfAlignment(
        _ child: Box,
        property: String,
        overrides: AnchorLayoutOverride? = nil
    ) -> BoxAlignment {
        let raw = overrides?.string(for: property, in: child.style) ?? child[property]
        let alignment = BoxAlignment(raw)
        if alignment.position.isEmpty
            || (!alignment.isSafe && !alignment.isUnsafe && alignment.kind == .auto)
        {
            return BoxAlignment("normal")
        }
        return alignment
    }

    private func absposAlignOffset(
        _ alignment: BoxAlignment,
        available: Double,
        used: Double,
        containerRTL: Bool,
        selfRTL: Bool,
        isInline: Bool
    ) -> Double {
        let free = available - used
        if alignment.isSafe, free < 0 {
            return (isInline && containerRTL) ? free : 0
        }
        switch alignment.kind {
        case .center:
            return free / 2
        case .start, .flexStart:
            return (isInline && containerRTL) ? free : 0
        case .end, .flexEnd:
            return (isInline && containerRTL) ? 0 : free
        case .selfStart:
            return (isInline && selfRTL) ? free : 0
        case .selfEnd:
            return (isInline && selfRTL) ? 0 : free
        case .left, .top:
            return 0
        case .right, .bottom:
            return free
        default:
            return 0
        }
    }
}
