import CSS
import CoreText
import DOM
import Foundation
import Graphics
import Platform

public struct LayoutResult {
    public var displayList: DisplayList
    var overlayDeadline: ContinuousClock.Instant?
    public var frames: [ObjectIdentifier: CGRect]
    /// Content rectangles available to embedded documents after replacement sizing.
    public var embeddedViewports: [ObjectIdentifier: CGRect]
    /// Embedded document paint order, used when their visible areas overlap.
    public internal(set) var embeddedViewportOrder: [ObjectIdentifier] = []
    public var contentHeight: Double
    package internal(set) var usesDarkColorScheme = false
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
    private var textIndexScroll = CGPoint.zero
    private var hasUnpaintedStyleUpdates = false
    private var needsRebuildForPaint = false
    /// Set only while servicing an isolated fixed-leaf transform write.
    /// ClientGeometry consumes it immediately to refresh an existing rect cache.
    private var geometryUpdatedViewportFixedBox: Box?
    private var isolatedDisplayChange: (node: Node, inserted: Bool)?
    /// Set only while servicing an isolated out-of-flow inset write.
    /// ClientGeometry consumes it immediately to translate one cached rect.
    private var geometryUpdatedOutOfFlowClientBox: (box: Box, oldOrigin: CGPoint)?
    private var geometryUpdatedViewportFixedHitRegionIsUnclipped = false
    package var requiresPaintRebuild: Bool { needsRebuildForPaint }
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

    package var viewportScrollLeft: Double {
        get { engine.scrollOffsets.viewportLeft }
        set { engine.scrollOffsets.viewportLeft = clampedViewportLeft(newValue) }
    }

    package func clampedViewportLeft(_ value: Double) -> Double {
        root.clampedViewportLeft(value, viewport: engine.viewport)
    }

    package func clientBoxes(scroll: Double) -> [ObjectIdentifier: ClientBox] {
        let offset = CGPoint(x: viewportScrollLeft, y: scroll)
        engine.sticky?.update(scroll: offset)
        return root.clientBoxes(
            scroll: offset,
            scale: engine.scale,
            viewport: engine.viewport,
            transforms: engine.positionedOrder != nil,
            sticky: engine.sticky,
            at: engine.timeline?.currentInstant ?? .now
        )
    }

    /// Only the requested absolute block is indexed. The normal client walk
    /// still handles transforms, scrolling, offsets and the viewport along its path.
    package func isolatedDisplayBoxes(scroll: Double) -> (
        target: ObjectIdentifier, boxes: [ObjectIdentifier: ClientBox]
    )? {
        guard let change = isolatedDisplayChange else { return nil }
        defer { isolatedDisplayChange = nil }
        let id = ObjectIdentifier(change.node)
        guard change.inserted else { return (id, [:]) }

        // Require a direct chain of block boxes. Flattened and fragmented ancestors
        // can depend on sibling lines and need the full geometry walk.
        var path = [Box]()
        var parent = root
        for node in change.node.flatTreeElementAncestors.reversed() {
            guard let next = parent.children.first(where: { $0.node === node }),
                next.displayKind == .block, !next.isGenerated, !next.isAnonymousBox,
                !next.isInlineContainer
            else { return nil }
            path.append(next)
            parent = next
        }
        guard parent.node === change.node else { return nil }
        let boxes = root.clientBoxes(
            scroll: CGPoint(x: viewportScrollLeft, y: scroll),
            scale: engine.scale,
            viewport: engine.viewport,
            transforms: engine.positionedOrder != nil,
            sticky: engine.sticky,
            at: engine.timeline?.currentInstant ?? .now,
            path: path[...]
        )
        return (id, boxes)
    }

    package func refreshUpdatedClientBox(in cached: inout [ObjectIdentifier: ClientBox]) -> Bool {
        if let box = geometryUpdatedViewportFixedBox {
            let id = ObjectIdentifier(box.node)
            guard var client = cached[id],
                client.refreshViewportFixedLeafRect(
                    from: box,
                    scale: engine.scale,
                    transforms: engine.positionedOrder != nil
                )
            else { return false }
            cached[id] = client
            return true
        }
        guard let update = geometryUpdatedOutOfFlowClientBox else { return false }
        let id = ObjectIdentifier(update.box.node)
        guard var client = cached[id],
            client.refreshOutOfFlowLeafRect(from: update.box, oldOrigin: update.oldOrigin)
        else { return false }
        cached[id] = client
        return true
    }

    /// Refresh the one cached hit region that belongs to the same isolated
    /// fixed leaf as `refreshUpdatedClientBox`. This path is
    /// intentionally narrower because a transformed clip, curve, generated
    /// box, or multiple painted fragments needs the regular paint traversal.
    package func refreshUpdatedViewportFixedHitRegion(in cached: inout [HitRegion]) -> Bool {
        guard let box = geometryUpdatedViewportFixedBox,
            geometryUpdatedViewportFixedHitRegionIsUnclipped,
            !box.hasTransformEffect, !box.hasClipPath, !box.hasImageMask,
            box.cornerRadii(in: box.frame.size) == .zero
        else { return false }

        let id = ObjectIdentifier(box.node)
        let matching = cached.indices.filter { cached[$0].nodeID == id }
        guard matching.count == 1 else { return false }

        let bounds = PaintSpace(scale: engine.scale).translated(by: box).map(box.frame)
        let clip = HitClip(bounds: CGRect(origin: .zero, size: engine.viewport))
            .intersecting(bounds, radii: .zero)
        let rect = clip.projectedBounds()
        guard !rect.isNull, !rect.isEmpty else { return false }

        let index = matching[0]
        let previous = cached[index]
        cached[index] = HitRegion(
            nodeID: id,
            clip: clip,
            rect: rect,
            linkHref: previous.linkHref,
            focusID: previous.focusID,
            cursor: previous.cursor,
            containsEmbeddedContent: previous.containsEmbeddedContent,
            hasWheelTarget: previous.hasWheelTarget,
            isVideo: previous.isVideo
        )
        return true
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
        // Synchronous geometry reads can build and discard many layouts in one
        // script turn. If one survives, updateUserActions builds its index on
        // first input using the same full restyle as after a tree mutation.
        if !timeline.isRunningScript {
            userActionMatcher = engine.sheet.userActionMatcher(in: tree.root.node)
        }
    }

    /// Rebuild the edited element's boxes to bind the new text nodes. Other
    /// elements keep their cascade, but line breaks can affect the whole flow.
    package func reflowText(in element: Node) { reflow(rebuilding: [ObjectIdentifier(element)]) }

    private func reflow(rebuilding elements: Set<ObjectIdentifier>) {
        textIndex = nil
        root = engine.reflow(root, rebuilding: elements)
        engine.layoutDocument(root)
    }

    /// Shape fields again after an edit or a caret move. Selectors that depend on a value go
    /// through `updateUserActions`, so typing never restyles the document.
    package func reflowTextControls(_ controls: Set<ObjectIdentifier>) {
        reflow(rebuilding: controls)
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
        let nextSheet = engine.sheet.resized(to: size)
        let fontsChanged = engine.fonts.resize(to: size)
        let featureValuesChanged = engine.fonts.updateFeatureValues(nextSheet.fontFeatureValues)
        let mediaChanged = fontsChanged || featureValuesChanged || engine.sheet.mediaChanges(at: size)
        let recascade =
            controlsChanged || newScale != engine.scale || mediaChanged || engine.hasQueryContainers
        // A selector that was outside its media range may have changed while
        // the interaction matcher was ignoring it.
        if mediaChanged && !engine.sheet.userActions.isEmpty { engine.clearMatches() }
        engine.scrollbarStyle = newStyle
        engine.scale = newScale
        engine.viewport = size
        engine.sheet = nextSheet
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
            engine.sticky?.followsPage != true, !engine.hasAutoContentVisibility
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
        var selectedFragments: [TextSelectionFragment] = []
        var selectedNodes = Set<ObjectIdentifier>()
        if let selection, !selection.isCollapsed {
            let text = renderedText(scroll: scroll)
            selectedFragments = text.fragments(for: selection, scroll: scroll)
            if engine.hasAutoContentVisibility {
                selectedNodes = text.selectedNodeIDs(for: selection)
            }
        }
        let layers = customHighlights ?? customHighlightsProvider?() ?? []
        let highlights = makeSelectionPaint(
            selectedFragments: selectedFragments,
            customHighlights: layers,
            selectedNodes: selectedNodes,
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
        selectedNodes: Set<ObjectIdentifier> = [],
        scroll: Double,
        palette: SelectionPalette
    ) -> SelectionPaint? {
        var customLayers: [SelectionPaint.CustomLayer] = []
        var allSelectedNodes = selectedNodes
        if !customHighlights.isEmpty {
            let ordered = customHighlights.enumerated().sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority < rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }
            for (_, layer) in ordered {
                if case .custom(let name) = layer.kind, !engine.sheet.hasHighlightStyle(named: name) {
                    continue
                }
                var fragments: [TextSelectionFragment] = []
                for range in layer.ranges where !range.isCollapsed {
                    fragments.append(contentsOf: selectionFragments(for: range, scroll: scroll))
                    if engine.hasAutoContentVisibility {
                        allSelectedNodes.formUnion(renderedText(scroll: scroll).selectedNodeIDs(for: range))
                    }
                }
                guard !fragments.isEmpty else { continue }
                customLayers.append(
                    SelectionPaint.CustomLayer(
                        kind: layer.kind,
                        rectsByContainer: SelectionPaint.index(fragments)
                    )
                )
            }
        }
        guard !selectedFragments.isEmpty || !customLayers.isEmpty || !allSelectedNodes.isEmpty else {
            return nil
        }
        return SelectionPaint(
            selectedFragments,
            customHighlights: customLayers,
            selectedNodes: allSelectedNodes,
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

    private func presentationViewport(scroll: Double) -> LayoutViewport {
        LayoutViewport(
            size: engine.viewport,
            scroll: scroll,
            scrollLeft: viewportScrollLeft,
            scale: engine.scale,
            scrollbarStyle: engine.scrollbarStyle
        )
    }

    /// Resize observations read laid-out boxes. Paint must still resolve visibility,
    /// sticky geometry, and deadlines that depend on the displayed frame.
    package func resizeObservationViewport(scroll: Double) -> LayoutViewport? {
        guard !needsRebuildForPaint, !engine.hasAutoContentVisibility, !engine.hasStickyBoxes,
            engine.scrollOffsets.nextOverlayDeadline == nil, engine.timeline?.nextDeadline == nil,
            engine.timeline?.hasScrollDrivenAnimations != true
        else { return nil }
        return presentationViewport(scroll: scroll)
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
        if publishesGeometry && engine.hasAutoContentVisibility {
            if engine.updateContentVisibility(
                for: root,
                scroll: scroll,
                canvasHeight: canvasHeight,
                selection: activeSelection
            ) {
                textIndex = nil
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
            hasUnpaintedStyleUpdates = false
            scrollPorts = result.scrollPorts
            // Only presented scrollbars need a wake. Geometry probes and
            // offscreen scroll snapshots must not alter the live deadline.
            engine.scrollOffsets.nextOverlayDeadline = result.overlayDeadline
            engine.timeline?.didPaint(result.displayList)
        }
        if publishesGeometry, let didPresent {
            didPresent(self, presentationViewport(scroll: scroll), result)
        }
        observer?(engine.viewport, result)
        return result
    }

    /// Interaction changes can affect siblings and ancestors, generated content,
    /// or previously hidden elements. Keep the parsed sheet and loaded assets.
    package func updateUserActions(_ changes: UserActionState) -> Bool {
        let repaintsCaret =
            changes.contains(.focus)
            && (interactionCandidates.contains(where: \.isTextEntryControl)
                || engine.hasAutoContentVisibility)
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
        if wheel, engine.scrollbarStyle == .overlay, box.scrollbarWidth != .none {
            engine.scrollOffsets.revealOverlay(for: box.node)
        }
        engine.scrollOffsets[box.node] = next
        textIndex = nil
        return CGVector(dx: next.x - previous.x, dy: next.y - previous.y)
    }

    package enum AttributeStyleUpdate { case unchanged, paint, rebuild }

    package enum GeometryStyleUpdate: Equatable {
        case unchanged
        case paintOnly
        case repositionedOutOfFlow
        case reflow
        case rebuild
    }

    private lazy var attributeSelectors = engine.sheet.attributeSelectorNames

    /// For attributes without native semantics, only a selector or a generated
    /// value can change an existing layout.
    package func usesStyleAttribute(_ name: String) -> Bool {
        attributeSelectors.contains(name) || engine.generatedAttributes.contains(name)
    }

    private func usesGeneratedStyleAttribute(_ name: String) -> Bool {
        engine.generatedAttributes.contains(name)
    }

    /// An attribute may affect other elements through selectors.
    package func updateAttributeStyles() -> AttributeStyleUpdate {
        if needsRebuildForPaint { return .rebuild }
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
        let hadUnpainted = hasUnpaintedStyleUpdates
        guard !update.previous.isEmpty || update.effectsChanged || hadUnpainted else {
            return engine.sheet.hasSelectionRules ? .paint : .unchanged
        }
        textIndex = nil
        return .paint
    }

    package var documentElement: Node { root.node }

    package func updateForChildListChanges(
        parents: [Node],
        styledChildren: Set<ObjectIdentifier>,
        isStylesheetAffecting: (Node) -> Bool
    ) -> GeometryStyleUpdate {
        guard !needsRebuildForPaint else { return .rebuild }
        let update = engine.updateChildListChanges(
            root,
            parents: parents,
            styledChildren: styledChildren,
            isStylesheetAffecting: isStylesheetAffecting
        )
        switch update {
        case .unchanged:
            return .unchanged
        case .reflow:
            reflowAfterStyleChange()
            return .reflow
        case .paintOnly, .repositionedOutOfFlow, .rebuild:
            return .rebuild
        }
    }

    /// Recompute geometry after updating boxes in place. Text and paint
    /// still refer to the previous geometry until they are refreshed.
    func reflowAfterStyleChange() {
        textIndex = nil
        engine.layoutDocument(root)
        hasUnpaintedStyleUpdates = true
    }

    /// Classifies and applies isolated style/attribute updates for script
    /// geometry reads without forcing a full layout rebuild when changes are
    /// paint-only, isolated block sizing changes or out-of-flow repositioning.
    package func updateForGeometry(
        inlineStyleTarget: ObjectIdentifier? = nil,
        inlineStyleTargets: Set<ObjectIdentifier>? = nil,
        classMutation: (target: ObjectIdentifier, changedNames: Set<String>, usesQuirksMode: Bool)? = nil
    ) -> GeometryStyleUpdate {
        // Only the edited element can have different matches when the
        // attribute is not referenced by other selectors or generated content.
        let isolatedTarget: ObjectIdentifier?
        if let mutation = classMutation {
            let isolated =
                !mutation.usesQuirksMode && !usesStyleAttribute("class")
                && (inlineStyleTarget == nil
                    || (inlineStyleTarget == mutation.target && !usesStyleAttribute("style")))
                && engine.sheet.classMutationCanRetainOtherMatches(mutation.changedNames)
            isolatedTarget = isolated ? mutation.target : nil
        } else {
            isolatedTarget = usesStyleAttribute("style") ? nil : inlineStyleTarget
        }
        // A presenter may batch several independent inline writes into a single paint.
        // Attribute selectors and generated content still require checking other matches.
        let batch = inlineStyleTargets.flatMap { targets in
            inlineStyleTarget == nil && classMutation == nil && !targets.isEmpty
                && !usesStyleAttribute("style") ? targets : nil
        }
        if let batch {
            engine.evictMatches(for: batch)
            engine.scrollGeometry = nil
        } else if let isolatedTarget {
            engine.evictMatches(for: [isolatedTarget])
            engine.scrollGeometry = nil
        } else {
            engine.clearMatches()
        }
        userActionMatcher = nil
        geometryUpdatedViewportFixedBox = nil
        geometryUpdatedViewportFixedHitRegionIsUnclipped = false
        geometryUpdatedOutOfFlowClientBox = nil
        isolatedDisplayChange = nil
        let classPath =
            inlineStyleTarget == nil
            ? isolatedTarget.flatMap { target in
                classMutationAncestors(of: target).map { (target, $0) }
            } : nil
        let result = engine.updateGeometryStyles(
            root,
            inlineStyleTarget: inlineStyleTarget,
            retainingOtherMatches: isolatedTarget != nil || batch != nil,
            classPath: classPath,
            inlineStyleTargets: batch
        )
        geometryUpdatedViewportFixedBox = result.updatedViewportFixedBox
        geometryUpdatedViewportFixedHitRegionIsUnclipped = result.updatedViewportFixedHitRegionIsUnclipped
        geometryUpdatedOutOfFlowClientBox = result.updatedOutOfFlowClientBox
        switch result.update {
        case .unchanged:
            return .unchanged
        case .paintOnly:
            textIndex = nil
            hasUnpaintedStyleUpdates = true
            if result.requiresPaintRebuild { needsRebuildForPaint = true }
            return .paintOnly
        case .reflow:
            if result.relayoutInPlace {
                guard !needsRebuildForPaint else { return .rebuild }
                reflowAfterStyleChange()
                if result.requiresPaintRebuild { needsRebuildForPaint = true }
                return .reflow
            }
            guard let inlineStyleTarget, classMutation == nil, !needsRebuildForPaint else { return .rebuild }
            textIndex = nil
            root = engine.reflow(root, rebuilding: [inlineStyleTarget])
            engine.layoutDocument(root)
            hasUnpaintedStyleUpdates = true
            return .reflow
        case .repositionedOutOfFlow:
            textIndex = nil
            hasUnpaintedStyleUpdates = true
            if result.requiresPaintRebuild { needsRebuildForPaint = true }
            return .repositionedOutOfFlow
        case .rebuild:
            if let isolatedTarget, let update = reflowPositionedDisplay(isolatedTarget) {
                return update
            }
            return .rebuild
        }
    }

    /// A display:none child has a place in the flat tree, but no box. Restore
    /// its position among its siblings before reflow so counters, static
    /// positions and paint order see the same sequence as a fresh build.
    private func reflowPositionedDisplay(_ target: ObjectIdentifier) -> GeometryStyleUpdate? {
        guard !needsRebuildForPaint else { return nil }
        var pending = [root]
        while let parent = pending.popLast() {
            let children = parent.styleChildren
            let hidden = parent.hiddenChildren.firstIndex { ObjectIdentifier($0) == target }
            let visible = children.firstIndex { ObjectIdentifier($0.node) == target }
            guard hidden != nil || visible != nil else {
                pending.append(contentsOf: children)
                continue
            }
            // Flattened contents, table fixup and generated siblings need the
            // full formatting-child preparation pass.
            guard parent.node.namespace == .html, parent.displayKind == .block,
                parent.node.tag != "details",
                !parent.isAnonymousBox, !parent.isGenerated,
                !children.contains(where: {
                    $0.displayKind == .contents || $0.isGenerated || $0.isAnonymousBox
                        || $0.pseudoElement != nil
                })
            else { return nil }
            let changed: Box
            if let hidden {
                let node = parent.hiddenChildren[hidden]
                guard node.namespace == .html, !node.isHTMLDialog else { return nil }
                let style = engine.cascadedStyle(for: node, parent: parent)
                guard style.displayKind != .none, style.displayKind != .contents,
                    style.positionValue == .absolute
                else { return nil }
                let siblings = parent.node.flatTreeChildren
                guard let index = siblings.firstIndex(where: { $0 === node }) else { return nil }
                let preceding = Set(siblings[..<index].map(ObjectIdentifier.init))
                let insertion = children.prefix { preceding.contains(ObjectIdentifier($0.node)) }.count
                changed = engine.build(node, parent: parent)
                parent.hiddenChildren.remove(at: hidden)
                parent.children.insert(changed, at: insertion)
            } else if let visible {
                let child = children[visible]
                guard child.positioning == .absolute, !child.isTopLayer, child.node.namespace == .html,
                    engine.cascadedStyle(for: child.node, parent: parent).displayKind == .none
                else { return nil }
                changed = parent.children.remove(at: visible)
                parent.hiddenChildren.append(child.node)
            } else {
                return nil
            }
            textIndex = nil
            if engine.layoutIsolatedAbsolute(changed, in: parent, root: root, inserting: hidden != nil) {
                isolatedDisplayChange = (changed.node, hidden != nil)
            } else {
                root = engine.reflow(root)
                engine.layoutDocument(root)
            }
            hasUnpaintedStyleUpdates = true
            return .reflow
        }
        return nil
    }

    /// Rebuild independently styled subtrees, then run ordinary flow and
    /// positioning over the retained document. This rejects changes that can
    /// alter the box tree or make selectors on another element match.
    package func reflowStyleSubtrees(
        inlineStyleTargets: Set<ObjectIdentifier>,
        selectorTargets: Set<ObjectIdentifier>,
        hasClassMutation: Bool,
        classNames: Set<String>,
        attributeNames: Set<String>,
        hasTextChange: Bool = false
    ) -> GeometryStyleUpdate {
        let targets = inlineStyleTargets.union(selectorTargets)
        // This path lays out the whole flow. A resized query container
        // rebuilds its children with the new size during layoutDocument.
        guard !targets.isEmpty, !needsRebuildForPaint, !engine.hasAutoContentVisibility,
            engine.timeline?.needsBoxSync != true,
            !hasClassMutation || !classNames.isEmpty,
            !hasClassMutation
                || engine.sheet.classMutationCanRetainOtherMatches(classNames, reflowingContainers: true),
            !hasClassMutation || !usesGeneratedStyleAttribute("class"),
            inlineStyleTargets.isEmpty || !usesStyleAttribute("style")
        else { return .rebuild }

        if !attributeNames.isEmpty,
            !engine.sheet.attributeMutationCanRetainOtherMatches(attributeNames, reflowingContainers: true)
        {
            // A nonlocal attribute selector requires checking every match.
            // Its fallback skips the pending text update, so rebuild when a
            // text mutation shares this layout task.
            return hasClassMutation || hasTextChange ? .rebuild : updateForGeometry()
        }

        var found = [ObjectIdentifier: (box: Box, parent: Box)]()
        func visit(_ parent: Box) {
            for child in parent.styleChildren {
                let id = ObjectIdentifier(child.node)
                if targets.contains(id) { found[id] = (child, parent) }
                visit(child)
            }
        }
        visit(root)
        guard found.count == targets.count else { return .rebuild }

        let outerTargets = Set(
            found.compactMap { id, entry in
                entry.box.node.flatTreeElementAncestors.contains {
                    let ancestor = ObjectIdentifier($0)
                    return ancestor != id && targets.contains(ancestor)
                } ? nil : id
            }
        )
        guard !outerTargets.isEmpty else { return .rebuild }
        if let animated = engine.timeline?.animatedTargets, !animated.isEmpty {
            let animatedIDs = Set(animated.map(\.element))
            guard
                outerTargets.allSatisfy({ target in
                    guard let entry = found[target] else { return false }
                    return !animatedIDs.contains(target)
                        && !entry.box.node.flatTreeDescendants.contains {
                            animatedIDs.contains(ObjectIdentifier($0))
                        }
                })
            else { return .rebuild }
        }

        // The selector checks above prove that the mutations cannot change a
        // match on another element. Preserve those cached matches across the
        // reflow, because a mixed control and text update otherwise repeats
        // selector matching for every unchanged sibling in the document.
        engine.evictMatches(for: targets)
        engine.scrollGeometry = nil
        userActionMatcher = nil
        for target in outerTargets {
            guard let entry = found[target],
                entry.box.node.namespace == .html,
                !entry.box.isAnonymousBox, !entry.box.isGenerated, !entry.box.isTopLayer,
                entry.box.node.shadowRoot == nil,
                entry.box.node.tag != "body", entry.box.node.tag != "html"
            else { return .rebuild }
            let updated = engine.cascadedStyle(for: entry.box.node, parent: entry.parent)
            let changed = updated.changedNames(from: entry.box.cascadedStyle)
            guard Self.canReflowRetainedStyleSubtree(changed)
            else { return .rebuild }
            if changed.contains(where: { $0.hasPrefix("--") }) {
                let candidate = engine.build(entry.box.node, parent: entry.parent)
                guard Self.sameRetainedSubtreeStructure(entry.box, candidate) else { return .rebuild }
            }
        }

        isolatedDisplayChange = nil
        if let replacement = replaceRetainedStyleSubtrees(found, targets: outerTargets),
            engine.relayoutRetainedStyleSubtrees(
                root,
                parent: replacement.parent,
                retaining: replacement.retaining
            )
        {
            textIndex = nil
            hasUnpaintedStyleUpdates = true
        } else {
            root = engine.reflow(root, rebuilding: outerTargets)
            reflowAfterStyleChange()
        }
        return .reflow
    }

    /// A mixed style and text update commonly changes a few absolute controls
    /// beside one in-flow text subtree. Keep the unaffected absolute siblings
    /// when all changed in-flow children share a positioned parent. The layout
    /// pass below verifies that parent did not resize before it reuses them.
    private func replaceRetainedStyleSubtrees(
        _ found: [ObjectIdentifier: (box: Box, parent: Box)],
        targets: Set<ObjectIdentifier>
    ) -> (parent: Box, retaining: [Box])? {
        guard !engine.usesCounters, !engine.capitalizesText, !engine.hasStickyBoxes,
            !engine.hasFixedBoxes, !engine.hasScrollContainers, !engine.hasAutoContentVisibility,
            engine.topLayerBoxes.isEmpty, engine.timeline?.animatedTargets.isEmpty != false,
            engine.sheet.positionTryRules.isEmpty,
            let firstTarget = targets.first, let sharedParent = found[firstTarget]?.parent,
            !isInOutOfFlowSubtree(sharedParent),
            sharedParent.node.namespace == .html,
            sharedParent.displayKind == .block, sharedParent.positioning != .static,
            !sharedParent.isAnonymousBox, !sharedParent.isGenerated,
            !sharedParent.isInlineContainer, !sharedParent.isTable,
            sharedParent.childrenBeforeFlattening == nil,
            found.values.allSatisfy({ $0.parent === sharedParent }),
            sharedParent.children.allSatisfy({ child in
                !child.outOfFlow || canRetainPosition(of: child, in: sharedParent)
            })
        else { return nil }

        var replacements: [(parent: Box, index: Int, box: Box)] = []
        let retaining = sharedParent.children.filter { child in
            !targets.contains(ObjectIdentifier(child.node)) && child.outOfFlow
        }
        guard !retaining.isEmpty else { return nil }
        for target in targets {
            guard let entry = found[target], entry.parent.childrenBeforeFlattening == nil,
                let index = entry.parent.children.firstIndex(where: { $0 === entry.box })
            else { return nil }
            let replacement = engine.build(entry.box.node, parent: entry.parent)
            guard Self.sameRetainedSubtreeStructure(entry.box, replacement),
                !hasOutOfFlowDescendant(replacement)
            else { return nil }
            if replacement.outOfFlow {
                guard canRetainPosition(of: replacement, in: sharedParent) else { return nil }
            }
            replacements.append((entry.parent, index, replacement))
        }
        for replacement in replacements {
            replacement.parent.children[replacement.index] = replacement.box
        }
        return (sharedParent, retaining)
    }

    /// Normal-flow layout reaches a positioned parent's final size before the
    /// retained-sibling validation. An out-of-flow parent is sized later by
    /// `positionOutOfFlowBoxes`, so retain neither it nor any descendant.
    private func isInOutOfFlowSubtree(_ target: Box) -> Bool {
        var pending = [(box: root, hasOutOfFlowAncestor: false)]
        while let entry = pending.popLast() {
            let hasOutOfFlowAncestor = entry.hasOutOfFlowAncestor || entry.box.outOfFlow
            if entry.box === target { return hasOutOfFlowAncestor }
            for child in entry.box.children {
                pending.append((child, hasOutOfFlowAncestor))
            }
        }
        return true
    }

    private func canRetainPosition(of box: Box, in parent: Box) -> Bool {
        let area = parent.containingPaddingBox(in: parent.frame)
        return box.outOfFlow && box.positioning == .absolute
            && !box.isTopLayer
            && !box.isGenerated
            && !box.isOutsideMarker
            && box.value("left", area.width) != nil
            && box.value("top", area.height) != nil
            && !hasAnchorDependence(box)
            && !hasOutOfFlowDescendant(box)
            && !hasTransformDescendant(box)
    }

    private func hasAnchorDependence(_ box: Box) -> Bool {
        var pending = [box]
        while let current = pending.popLast() {
            let style = current.style
            if let name = style["anchor-name"], !name.isEmpty, name != "none" { return true }
            if let anchor = style["position-anchor"], !anchor.isEmpty, anchor != "auto" { return true }
            if let fallbacks = style["position-try-fallbacks"], !fallbacks.isEmpty, fallbacks != "none" {
                return true
            }
            pending.append(contentsOf: current.children)
        }
        return false
    }

    private func hasOutOfFlowDescendant(_ box: Box) -> Bool {
        var pending = box.children
        while let child = pending.popLast() {
            if child.outOfFlow { return true }
            pending.append(contentsOf: child.children)
        }
        return false
    }

    private func hasTransformDescendant(_ box: Box) -> Bool {
        var pending = box.children
        while let child = pending.popLast() {
            if child.hasTransformEffect || child.style.hasTransformProperties { return true }
            pending.append(contentsOf: child.children)
        }
        return false
    }

    private static func canReflowRetainedStyleSubtree(_ changed: Set<String>) -> Bool {
        let structural: Set<String> = [
            "display", "position", "float", "content", "contain", "container",
            "container-name", "container-type", "content-visibility",
        ]
        return changed.isDisjoint(with: structural)
    }

    private static func sameRetainedSubtreeStructure(_ previous: Box, _ candidate: Box) -> Bool {
        guard previous.node === candidate.node,
            previous.displayKind == candidate.displayKind,
            previous.isAnonymousBox == candidate.isAnonymousBox,
            previous.isGenerated == candidate.isGenerated,
            previous.pseudoElement == candidate.pseudoElement,
            previous.outOfFlow == candidate.outOfFlow,
            previous.isReplaced == candidate.isReplaced,
            previous.hiddenChildren.map(ObjectIdentifier.init)
                == candidate.hiddenChildren.map(ObjectIdentifier.init),
            previous.styleChildren.count == candidate.styleChildren.count
        else { return false }
        return zip(previous.styleChildren, candidate.styleChildren).allSatisfy {
            sameRetainedSubtreeStructure($0, $1)
        }
    }

    /// Follow style parents, including anonymous boxes and unflattened
    /// display:contents. Hidden children have a style parent but no box.
    private func classMutationAncestors(of target: ObjectIdentifier) -> Set<ObjectIdentifier>? {
        var ancestors = Set<ObjectIdentifier>()
        func find(_ box: Box) -> Bool {
            if ObjectIdentifier(box.node) == target { return true }
            guard
                box.hiddenChildren.contains(where: { ObjectIdentifier($0) == target })
                    || box.styleChildren.reversed().contains(where: find)
            else { return false }
            ancestors.insert(ObjectIdentifier(box.node))
            return true
        }
        return find(root) ? ancestors : nil
    }

    /// Updates the affected path for a direct class write whose selectors cannot
    /// change any other element. This keeps the existing box tree and avoids a
    /// full document recascade for paint changes and positioned display toggles.
    package func updateForIsolatedClassMutation(
        target: ObjectIdentifier,
        changedNames: Set<String>,
        usesQuirksMode: Bool
    ) -> GeometryStyleUpdate? {
        guard !needsRebuildForPaint, !usesQuirksMode,
            engine.sheet.classMutationCanRetainOtherMatches(changedNames),
            var ancestorIDs = classMutationAncestors(of: target)
        else { return nil }

        // A rule for a pseudo-element can change without changing the
        // originating element's own computed style.
        ancestorIDs.insert(target)
        engine.evictMatches(for: [target])
        engine.scrollGeometry = nil
        userActionMatcher = nil
        var update = Engine.PaintStyleUpdate(
            attributesChanged: true,
            changedIDs: [target],
            ancestorIDs: ancestorIDs
        )
        guard engine.updatePaintStyles(root, update: &update) else {
            update.restore()
            if !usesStyleAttribute("class"), let result = reflowPositionedDisplay(target) { return result }
            engine.clearMatches()
            return .rebuild
        }
        guard !update.previous.isEmpty || update.effectsChanged else { return .unchanged }
        textIndex = nil
        hasUnpaintedStyleUpdates = true
        return .paintOnly
    }

    /// Fast-path `offsetWidth`/`offsetHeight`/`clientWidth`/`clientHeight` for
    /// elements whose border-box / padding-box extent is provably independent
    /// of the rest of the document.
    package func definiteDimension(for node: Node, isClient: Bool, isHorizontal: Bool) -> Double? {
        guard !engine.hasQueryContainers, !engine.hasAutoContentVisibility else { return nil }
        return Engine.definiteDimension(
            for: node,
            isClient: isClient,
            isHorizontal: isHorizontal,
            sheet: engine.sheet,
            environment: LayoutViewport(
                size: engine.viewport,
                scale: engine.scale,
                scrollbarStyle: engine.scrollbarStyle
            ),
            timeline: engine.timeline
        )
    }

    /// Resolve against the current cascade when no valid box tree remains.
    package static func definiteDimension(
        for node: Node,
        isClient: Bool,
        isHorizontal: Bool,
        sheet: StyleSheet,
        viewport: LayoutViewport,
        timeline: DocumentTimeline
    ) -> Double? {
        Engine.definiteDimension(
            for: node,
            isClient: isClient,
            isHorizontal: isHorizontal,
            sheet: sheet.resized(to: viewport.size),
            environment: viewport,
            timeline: timeline
        )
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

    package func rangeRects(for selection: TextSelection, scroll: Double) -> [CGRect] {
        renderedText(scroll: scroll).rangeGeometryRects(for: selection, scroll: scroll)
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
        let moves = engine.sticky?.followsPage == true && scroll != nil && scroll != textIndexScroll.y
        if let textIndex, !moves, textIndexScroll.x == viewportScrollLeft { return textIndex }
        let scroll = scroll ?? 0
        let index = RenderedText(
            root: root,
            frames: paintFrame(scroll: 0, stickyScroll: scroll, publishesGeometry: false).frames,
            viewport: engine.viewport,
            sticky: engine.sticky
        )
        textIndex = index
        textIndexScroll = CGPoint(x: viewportScrollLeft, y: scroll)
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
