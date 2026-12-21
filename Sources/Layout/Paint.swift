import CSS
import CoreText
import DOM
import Foundation
import Graphics
import Platform

/// Layout positions stay in the viewport's untransformed coordinate system.
/// Snap local edges first, then carry the full transform into paint and hit testing.
struct PaintSpace {
    private let scale: Double
    private var offset: CGPoint = .zero

    init(scale: Double) {
        self.scale = scale
    }

    func translated(by box: Box) -> Self {
        guard box.isInlineContainer || box.transformEffect == nil else { return self }
        var result = self
        let value = box["translate"]
        if !value.isEmpty, value != "none", !box.hasDepthTranslation(value) {
            let components = splitWhitespace(value)
            let lengths = box.lengths
            if (1...3).contains(components.count),
                let x = lengths.resolve(components[0], basis: box.frame.width),
                let y = lengths.resolve(components.dropFirst().first ?? "0", basis: box.frame.height)
            {
                result.offset.x += x
                result.offset.y += y
            }
        }
        let transform = box["transform"]
        if !transform.isEmpty, transform != "none",
            let translation = box.lengths.translation(for: transform, size: box.frame.size)
        {
            result.offset.x += translation.x
            result.offset.y += translation.y
        }
        return result
    }

    func map(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: offset.x, dy: offset.y)
    }

    func snapped(_ rect: CGRect) -> CGRect {
        map(rect.snapped(to: scale))
    }
}

/// CSS 2 Appendix E. Block backgrounds are immediate. Defer the remaining
/// phases together with their hit testing, preserving tree order within each.
private final class FlowPaint {
    var floats: [() -> Void] = []
    var inline: [() -> Void] = []
    var positioned: [(level: Int, paint: () -> Void)] = []

    func finish() {
        for paint in floats { paint() }
        for paint in inline { paint() }
        for item in positioned.sorted(by: { $0.level < $1.level }) { item.paint() }
    }
}

/// CSS 2 Appendix E.2, steps 8–9. Nonnegative positioned descendants paint
/// after in-flow content in their nearest stacking context. An auto z-index
/// on a relative or absolute ancestor leaves them in the same context.
struct PositionedOrder {
    private(set) var contexts: [ObjectIdentifier: [ObjectIdentifier]] = [:]
    private(set) var deferred: Set<ObjectIdentifier> = []

    init(root: Box) {
        var remaining = [root]
        while let context = remaining.popLast() {
            var pending = [(box: Box, allowStatic: Bool)]()
            var entries = [(id: ObjectIdentifier, level: Int)]()
            func descend(_ box: Box) {
                for child in box.children.reversed() {
                    pending.append((child, box.allowsStaticIndex))
                }
            }
            descend(context)
            while let (box, allowStatic) = pending.popLast() {
                // Top-layer boxes paint after the root stacking context in activation
                // order, each establishing its own independent stacking context.
                if box.isTopLayer {
                    if !box.children.isEmpty { remaining.append(box) }
                    continue
                }
                let level = box.stackLevel(allowStatic: allowStatic)
                let isolates =
                    box.positioning == .fixed || box["position"] == "sticky"
                    || (level != nil && Int(box["z-index"]) != nil)
                    || box.insetClipPath != nil || box.establishesFixedContainingBlock
                    || box["transform-style"].lowercased() == "preserve-3d"
                    || box.groupEffects != nil || box.hasImageMask || box["isolation"] == "isolate"
                if isolates {
                    if !box.children.isEmpty { remaining.append(box) }
                } else {
                    descend(box)
                }
                if let level = level ?? (isolates ? 0 : nil), level >= 0 {
                    entries.append((ObjectIdentifier(box), level))
                }
            }
            guard !entries.isEmpty else { continue }
            let order = entries.sorted { $0.level < $1.level }.map(\.id)
            contexts[ObjectIdentifier(context)] = order
            deferred.formUnion(order)
        }
    }
}

extension Engine {
    func paint(
        _ root: Box,
        scroll: Double,
        canvasHeight: Double? = nil,
        scale: Double,
        candidates: [Node],
        embeddedContentProvider: LayoutEngine.EmbeddedContentProvider?,
        selection: SelectionPaint? = nil,
        controlSelectionPalette: SelectionPalette = .fallback,
        transparent: Bool = false,
        observesGeometry: Bool = false,
        recording: ScrollSnapshot.Recording? = nil
    ) -> LayoutResult {
        let pass = PaintPass(
            engine: self,
            root: root,
            scroll: scroll,
            candidates: candidates,
            canvasHeight: canvasHeight,
            scale: scale,
            embeddedContentProvider: embeddedContentProvider,
            selection: selection,
            controlSelectionPalette: controlSelectionPalette,
            observesGeometry: observesGeometry,
            recording: recording
        )
        return pass.run(transparent: transparent)
    }
}

private final class PaintPass {
    private let engine: Engine
    private let root: Box
    private let scroll: Double
    private let candidates: [Node]
    private let canvas: CGRect
    private let scale: Double
    private let embeddedContentProvider: LayoutEngine.EmbeddedContentProvider?
    private let selection: SelectionPaint?
    private let controlSelectionPalette: SelectionPalette
    private let observesGeometry: Bool
    private let html: Box?
    private let canvasSource: Box?
    private let viewportSpace: PaintSpace
    private let stack = NativeStackLimit()
    private let order: PositionedOrder?
    private let recording: ScrollSnapshot.Recording?
    private let retained: ScrollGeometry?
    private let collecting: Bool
    private let delta: Double
    private let visible: CGRect
    private var bands: [ObjectIdentifier: ScrollGeometry.Band] = [:]
    private var parents: [Box] = []
    private var orderedChildren: [ObjectIdentifier: [Box]] = [:]

    private var result: LayoutResult
    private var interactions: InteractionGeometry
    private var observedInline = Set<ObjectIdentifier>()
    private var elidedAtomics = Set<ObjectIdentifier>()
    private var inlineBounds: [ObjectIdentifier: CGRect] = [:]
    private var deferred: [ObjectIdentifier: () -> Void] = [:]

    init(
        engine: Engine,
        root: Box,
        scroll: Double,
        candidates: [Node],
        canvasHeight: Double?,
        scale: Double,
        embeddedContentProvider: LayoutEngine.EmbeddedContentProvider?,
        selection: SelectionPaint?,
        controlSelectionPalette: SelectionPalette,
        observesGeometry: Bool,
        recording: ScrollSnapshot.Recording?
    ) {
        self.engine = engine
        self.root = root
        self.scroll = scroll
        self.candidates = candidates
        self.recording = recording
        canvas = CGRect(
            x: 0,
            y: 0,
            width: engine.viewport.width,
            height: canvasHeight ?? engine.viewport.height
        )
        self.scale = scale
        self.embeddedContentProvider = embeddedContentProvider
        self.selection = selection
        self.controlSelectionPalette = controlSelectionPalette
        self.observesGeometry = observesGeometry
        // Fixed descendants do not follow the document translation. Selection
        // and full-page captures can also change what a line paints.
        let canReuse = !engine.hasFixedBoxes && selection == nil && canvasHeight == nil
        let retained =
            canReuse
            ? engine.scrollGeometry.flatMap {
                $0.revision == root.node.selectorRevision && $0.observed == observesGeometry ? $0 : nil
            } : nil
        self.retained = retained
        collecting = canReuse && retained == nil
        let delta = (retained?.scroll ?? scroll) - scroll
        self.delta = delta
        // Snapping either edge can cross the viewport boundary by one device pixel.
        visible = canvas.offsetBy(dx: 0, dy: -delta).insetBy(dx: 0, dy: -1 / scale)
        let initialFrames: [ObjectIdentifier: CGRect]
        if let retained {
            initialFrames =
                delta == 0 ? retained.frames : retained.frames.mapValues { $0.offsetBy(dx: 0, dy: delta) }
        } else {
            initialFrames = [:]
        }
        result = LayoutResult(
            displayList: DisplayList(size: canvas.size),
            frames: initialFrames,
            embeddedViewports: [:],
            contentHeight: root.frame.height + root.overflowExtent.height,
            links: []
        )
        interactions =
            retained?.interactions
            ?? InteractionGeometry(inlineOutlines: engine.inlineOutlines, candidates: candidates)
        html = root.children.first { $0.node.tag == "html" }
        let body = html?.children.first { $0.node.tag == "body" }
        canvasSource = html?.hasBackground != true ? body : html
        viewportSpace = PaintSpace(scale: scale)
        order = engine.positionedOrder
        if let retained {
            result.ancestorClips = retained.clips
            result.ancestorClips.offsetY = delta
            result.overridesNativeFocus = retained.overridesNativeFocus
            interactions.prepareForScroll(by: delta)
        }
    }

    func run(transparent: Bool) -> LayoutResult {
        if !transparent { result.displayList.commands.append(.fill(canvas, Color(repeating: 1), radius: 0)) }
        if let source = canvasSource, let html {
            // The propagated body background uses the root's positioning box.
            let rootRect = html.frame.offsetBy(dx: 0, dy: -scroll)
            engine.paintBackground(
                source,
                rect: rootRect,
                in: viewportSpace,
                radii: .zero,
                root: html,
                recording: recording,
                commands: &result.displayList.commands
            )
        }
        visit(
            root,
            at: CGPoint(x: 0, y: -scroll),
            in: viewportSpace,
            clippingTo: HitClip(bounds: canvas),
            fixedClip: HitClip(bounds: canvas),
            absoluteClip: HitClip(bounds: canvas),
            observationParent: nil
        )
        // CSS Position 4 §Top Layer: paint top-layer boxes and their ::backdrop
        // pseudo-elements after the root stacking context in activation order,
        // free of any ancestor clips, transforms or effects.
        for element in root.node.topLayerElements {
            guard let topBox = engine.topLayerBoxes[ObjectIdentifier(element)] else { continue }
            if let backdrop = topBox.backdrop {
                visit(
                    backdrop,
                    at: .zero,
                    in: viewportSpace,
                    clippingTo: HitClip(bounds: canvas),
                    fixedClip: HitClip(bounds: canvas),
                    absoluteClip: HitClip(bounds: canvas),
                    observationParent: nil
                )
            }
            visit(
                topBox,
                at: .zero,
                in: viewportSpace,
                clippingTo: HitClip(bounds: canvas),
                fixedClip: HitClip(bounds: canvas),
                absoluteClip: HitClip(bounds: canvas),
                observationParent: nil
            )
        }
        // Non-atomic inline boxes are flattened by line layout. Their client
        // bounds are the union of fragments owned by them and their children.
        for (id, bounds) in inlineBounds where observedInline.contains(id) {
            result.frames[id] = bounds
        }
        if let retained {
            interactions.applyCached(retained.cachedInteractions, delta: delta, to: &result)
        } else {
            let cached = interactions.apply(to: &result, candidates: candidates)
            if collecting {
                ScrollGeometry.Band.includeDescendants(of: parents, in: &bands)
                var childTables: [ObjectIdentifier: ScrollGeometry.ChildBandTable] = [:]
                childTables.reserveCapacity(orderedChildren.count)
                for (id, ordered) in orderedChildren {
                    childTables[id] = ScrollGeometry.ChildBandTable(ordered: ordered, bands: bands)
                }
                interactions.prepareForScroll(by: 0)
                engine.scrollGeometry = ScrollGeometry(
                    scroll: scroll,
                    revision: root.node.selectorRevision,
                    observed: observesGeometry,
                    frames: result.frames,
                    clips: result.ancestorClips,
                    overridesNativeFocus: result.overridesNativeFocus,
                    interactions: interactions,
                    bands: bands,
                    childTables: childTables,
                    cachedInteractions: cached
                )
            }
        }
        return result
    }

    private func visit(
        _ box: Box,
        at point: CGPoint,
        in parent: PaintSpace,
        clippingTo inheritedClip: HitClip,
        fixedClip inheritedFixedClip: HitClip,
        absoluteClip inheritedAbsoluteClip: HitClip,
        observationParent: ObjectIdentifier?,
        enclosingPort: ScrollPort? = nil,
        inheritedVisibility: String = "",
        ancestorTextVisible: Bool = true,
        overflowClips: [DrawCommand] = [],
        absoluteClips inheritedAbsoluteClips: [DrawCommand] = [],
        flow inheritedFlow: FlowPaint? = nil,
        parentPerspective: Transform3D? = nil,
        in3DContext: Bool = false,
        inTransform: Bool = false,
        context3DTransform: Transform3D = .identity,
        context3DOuterClip: HitClip? = nil,
        skipHits: Bool = false,
        inherited3DPlaneHidesBackface: Bool = false
    ) {
        guard stack.hasSpace, recording?.supported != false else { return }
        let space = parent.translated(by: box)
        let local = box.positionedFrame(
            at: point,
            parentSize:
                box.node.parent.flatMap { result.frames[ObjectIdentifier($0)]?.size } ?? engine.viewport
        )
        let rect = space.map(local)
        if let recording, !recording.accepts(box, rect: rect) { return }
        let enteredFixed = (box.positioning == .fixed || box.isTopLayer) && recording?.inFixedLayer == false
        if enteredFixed { recording?.inFixedLayer = true }
        defer { if enteredFixed { recording?.inFixedLayer = false } }
        let bounds = space.snapped(local)
        let port =
            box.isScrollContainer && box.overflowExtent != .zero
            ? ScrollPort(box: box, bounds: rect.inset(by: box.border), parent: enclosingPort)
            : enclosingPort
        if !box.isGenerated {
            let id = ObjectIdentifier(box.node)
            if let port { result.scrollPorts[id] = port }
            if retained == nil { result.frames[id] = rect }
            if observesGeometry, retained == nil, box.isInlineContainer { observedInline.insert(id) }
        }
        let cursor = box["cursor"]
        let pointerEvents = box["pointer-events"]
        let visibility = box["visibility"].isEmpty ? inheritedVisibility : box["visibility"]
        if retained == nil, !box.isGenerated {
            interactions.record(
                box.node,
                bounds: rect,
                usesOwnBounds: box.display != "inline",
                cursor: cursor,
                pointerEvents: pointerEvents,
                visibility: visibility
            )
        }
        let clipPath = box.insetClip(in: local)
        let pathBounds = clipPath.map { space.map($0.rect) }
        let observe = observesGeometry && retained == nil && !box.isGenerated
        if observe { result.ancestorClips.record(box, parent: observationParent, path: pathBounds) }
        if Box.isVisibilityHidden(visibility) { return }
        // Enter every parent before its ordinary and deferred descendants.
        if collecting, !box.children.isEmpty { parents.append(box) }
        if box.select != nil, box.node.isListBox {
            result.listBoxes.append(ListBoxSnapshot(box, rect: rect))
        }
        let effects = engine.groupEffects(
            for: box,
            rect: local,
            space: space,
            parentPerspective: parentPerspective,
            recording: recording
        )
        let boxTransform: Transform3D =
            effects?.transformEffect?(.now).transform ?? effects?.transform ?? .identity
        let ownPlaneHidden: Bool
        let ownHitBase: HitClip
        let planeTransform: Transform3D
        let planeClipDepth: Int
        let opens3DContext: Bool
        let clears3DPlaneOnExit: Bool
        let childContext3DTransform: Transform3D
        let childContext3DOuterClip: HitClip?
        let childSkipHits: Bool
        let childPlaneHidesBackface: Bool
        let childIn3DContext = effects.map(\.preserves3D) ?? in3DContext

        if !in3DContext && effects?.preserves3D != true {
            let hidesThis =
                (effects?.hidesBackface == true && boxTransform.facesBackward)
                || (!boxTransform.isIdentity && boxTransform.isSingular)
            ownPlaneHidden = skipHits || hidesThis
            ownHitBase = boxTransform.isIdentity ? inheritedClip : inheritedClip.transformed(by: boxTransform)
            planeTransform = boxTransform
            planeClipDepth = ownHitBase.transformDepth
            opens3DContext = false
            clears3DPlaneOnExit = false
            childContext3DTransform = .identity
            childContext3DOuterClip = nil
            childSkipHits = ownPlaneHidden
            childPlaneHidesBackface = false
        } else if !in3DContext && effects?.preserves3D == true {
            let accumulated = boxTransform
            let outerClip = inheritedClip
            ownPlaneHidden =
                skipHits
                || (effects?.hidesBackface == true && accumulated.facesBackward)
                || (!accumulated.isIdentity && accumulated.isSingular)
            ownHitBase = accumulated.isIdentity ? outerClip : outerClip.transformed(by: accumulated)
            planeTransform = accumulated
            planeClipDepth = ownHitBase.transformDepth
            opens3DContext = !skipHits
            clears3DPlaneOnExit = false
            childContext3DTransform = accumulated
            childContext3DOuterClip = outerClip
            childSkipHits = skipHits
            childPlaneHidesBackface = effects?.hidesBackface == true
        } else if effects == nil {
            let accumulated = context3DTransform
            let outerClip = context3DOuterClip ?? inheritedClip
            ownPlaneHidden =
                skipHits
                || (inherited3DPlaneHidesBackface && accumulated.facesBackward)
                || (!accumulated.isIdentity && accumulated.isSingular)
            ownHitBase = inheritedClip
            planeTransform = accumulated
            planeClipDepth = outerClip.transformDepth + (accumulated.isIdentity ? 0 : 1)
            opens3DContext = false
            clears3DPlaneOnExit = false
            childContext3DTransform = accumulated
            childContext3DOuterClip = outerClip
            childSkipHits = skipHits
            childPlaneHidesBackface = inherited3DPlaneHidesBackface
        } else if effects?.preserves3D == true {
            let accumulated = context3DTransform.concatenating(boxTransform)
            let outerClip = context3DOuterClip ?? inheritedClip
            ownPlaneHidden =
                skipHits
                || (effects?.hidesBackface == true && accumulated.facesBackward)
                || (!accumulated.isIdentity && accumulated.isSingular)
            ownHitBase = accumulated.isIdentity ? outerClip : outerClip.transformed(by: accumulated)
            planeTransform = accumulated
            planeClipDepth = ownHitBase.transformDepth
            opens3DContext = false
            clears3DPlaneOnExit = !skipHits
            childContext3DTransform = accumulated
            childContext3DOuterClip = outerClip
            childSkipHits = skipHits
            childPlaneHidesBackface = effects?.hidesBackface == true
        } else {
            let accumulated = context3DTransform.concatenating(boxTransform)
            let outerClip = context3DOuterClip ?? inheritedClip
            ownPlaneHidden =
                skipHits
                || (effects?.hidesBackface == true && accumulated.facesBackward)
                || (!accumulated.isIdentity && accumulated.isSingular)
            ownHitBase = accumulated.isIdentity ? outerClip : outerClip.transformed(by: accumulated)
            planeTransform = accumulated
            planeClipDepth = ownHitBase.transformDepth
            opens3DContext = false
            clears3DPlaneOnExit = !skipHits
            childContext3DTransform = .identity
            childContext3DOuterClip = nil
            childSkipHits = ownPlaneHidden
            childPlaneHidesBackface = false
        }

        if opens3DContext {
            interactions.begin3DContext()
        }
        defer {
            if opens3DContext {
                interactions.end3DContext()
            } else if clears3DPlaneOnExit {
                interactions.clearActive3DPlane()
            }
        }
        if !ownPlaneHidden
            && (opens3DContext || clears3DPlaneOnExit || (in3DContext && interactions.needsActive3DPlane))
        {
            interactions.set3DPlane(transform: planeTransform, clipDepth: planeClipDepth)
        }

        let hitClip =
            clipPath.map { ownHitBase.intersecting(space.map($0.rect), radii: $0.radii) } ?? ownHitBase
        let fixedBase =
            box.establishesFixedContainingBlock && !boxTransform.isIdentity ? ownHitBase : inheritedFixedClip
        let fixedClip =
            clipPath.map { fixedBase.intersecting(space.map($0.rect), radii: $0.radii) } ?? fixedBase
        let radii = box.cornerRadii(in: rect.size)
        if !box.isGenerated && !ownPlaneHidden {
            interactions.recordHit(
                box.node,
                bounds: rect,
                clippingTo: hitClip,
                radii: radii,
                cursor: cursor,
                pointerEvents: pointerEvents
            )
        }
        let start = result.displayList.commands.count
        if let clipPath {
            if clipPath.rect.isEmpty {
                result.displayList.commands.append(.clip(.zero, radii: .zero))
            } else {
                let snapped = space.snapped(clipPath.rect)
                result.displayList.commands.append(
                    .clip(snapped, radii: clipPath.radii.fitted(to: snapped.size))
                )
            }
        }
        let filterStart = result.displayList.commands.count
        let imageStart = recording?.uncachedImages.count ?? 0
        let childInTransform =
            inTransform || effects?.transform.isIdentity == false || effects?.transformEffect != nil
            || effects?.preserves3D == true || effects?.hasSpatialFilters == true
        let paintViewport = childInTransform ? .infinite : canvas
        let childPerspective = box.childPerspective(in: rect)
        var scrollLayer: CGRect?
        let textVisible = ancestorTextVisible && effects?.isAlwaysTransparent != true
        // While selecting or scrolling horizontally, expose the original
        // line, including the part normally covered by the ellipsis.
        let ellipsized = box.ellipsized.flatMap { content in
            box.scrollOffset.x == 0 && selection?.containsText(in: box) != true ? content : nil
        }
        if let ellipsized { elidedAtomics.formUnion(ellipsized.hidden) }
        // Transparent boxes retain their hit regions and focusability.
        defer {
            // Elision affects only paint. Preserve all child geometry and
            // hit regions, including those behind the marker.
            if !elidedAtomics.isEmpty, elidedAtomics.contains(ObjectIdentifier(box)) {
                result.displayList.commands.removeSubrange(start...)
            } else if let effects {
                if let recording {
                    if effects.transformEffect != nil {
                        if imageStart < recording.uncachedImages.count {
                            recording.supported = false
                        }
                    } else if effects.hasSpatialFilters || !effects.transform.isIdentity {
                        for i in imageStart..<recording.uncachedImages.count {
                            var imageRect = recording.uncachedImages[i]
                            if effects.hasSpatialFilters {
                                imageRect = effects.filterOutputBounds(for: imageRect)
                            }
                            if !effects.transform.isIdentity {
                                imageRect = effects.transform.projectedBounds(of: imageRect) ?? canvas
                            }
                            recording.uncachedImages[i] = imageRect
                        }
                    }
                }
                if clipPath != nil, !effects.filters.isEmpty {
                    if effects.isAlwaysTransparent {
                        result.displayList.commands.removeSubrange(start...)
                    } else {
                        // CSS Filter Effects 1 / Masking 1: apply filter before clip-path,
                        // then mask/opacity/transform outside the clip.
                        let filterOnly = GroupEffects(opacity: 1, filters: effects.filters)
                        let innerClip =
                            (inTransform || !effects.transform.isIdentity
                                || effects.transformEffect != nil || effects.preserves3D)
                            ? CGRect.infinite : canvas
                        result.displayList.commands.isolate(
                            filterOnly,
                            from: filterStart,
                            clippedTo: innerClip,
                            in3DContext: false,
                            recording: recording
                        )
                        result.displayList.commands.append(.restore)
                        var outerEffects = effects
                        outerEffects.filters = []
                        let needsOuterGroup =
                            in3DContext
                            || outerEffects.opacity < 1
                            || outerEffects.opacityEffect != nil
                            || outerEffects.mask != nil
                            || !outerEffects.transform.isIdentity
                            || outerEffects.transformEffect != nil
                            || outerEffects.preserves3D
                            || outerEffects.hidesBackface
                        if needsOuterGroup {
                            result.displayList.commands.isolate(
                                outerEffects,
                                from: start,
                                clippedTo: inTransform ? .infinite : canvas,
                                in3DContext: in3DContext,
                                recording: recording
                            )
                        }
                    }
                } else {
                    if clipPath != nil { result.displayList.commands.append(.restore) }
                    result.displayList.commands.isolate(
                        effects,
                        from: start,
                        clippedTo: inTransform ? .infinite : canvas,
                        in3DContext: in3DContext,
                        recording: recording
                    )
                }
            } else if clipPath != nil {
                result.displayList.commands.append(.restore)
            }
            recording?.record(
                box,
                commands: start..<result.displayList.commands.count,
                isolated: effects != nil || clipPath != nil || scrollLayer != nil || box.ellipsized != nil
            )
        }
        if !rect.isEmpty {
            paintDecorations(
                box,
                local: local,
                bounds: bounds,
                radii: radii,
                in: space,
                viewport: paintViewport
            )
        }
        let content = box.contentBox(in: local)
        if box.embedsDocument, !box.isGenerated {
            let id = ObjectIdentifier(box.node)
            result.embeddedViewports[id] = space.map(content)
            result.embeddedViewportOrder.append(id)
        }
        let scrolled = box.scrolledContent(in: local)
        let origin = space.map(scrolled).origin
        let clip =
            (box.clipsContents && !box.propagatesOverflowToViewport) || box.isReplaced && radii != .zero
        var contentClip = hitClip
        let positioned = order?.contexts[ObjectIdentifier(box)]
        let flow = positioned == nil ? inheritedFlow : nil
        var clips = positioned == nil ? overflowClips : []
        let absBaseClips = positioned == nil ? inheritedAbsoluteClips : []
        if clip {
            let area = box.isReplaced ? content : box.overflow.clip(local.inset(by: box.border))
            let innerRadii =
                box.overflow.clipsX == box.overflow.clipsY
                ? radii.inset(from: local, to: area) : .zero
            let snapped = space.snapped(area)
            let command = DrawCommand.clip(snapped, radii: innerRadii)
            if let port, port.box === box, port.hasScrollableOverflow, box.backgroundColor?.w != 1 {
                // The renderer clips to its destination after any ancestor
                // rotation has brought offscreen content into view.
                scrollLayer = snapped
            }
            result.displayList.commands.append(command)
            if order != nil { clips.append(command) }
            let rect = space.map(area)
            contentClip = hitClip.intersecting(rect, radii: innerRadii)
            if observe { result.ancestorClips.recordOverflow(box, bounds: rect, frame: space.map(local)) }
        }
        // CSS 2.1 §11.1.1: overflow clips an absolutely positioned descendant
        // only when its containing block is at or inside the clipping box.
        let isAbsoluteContainingBlock = box.positioning != .static || box.establishesFixedContainingBlock
        let nextAbsoluteClip = isAbsoluteContainingBlock ? contentClip : inheritedAbsoluteClip
        let nextAbsoluteClips = isAbsoluteContainingBlock ? clips : absBaseClips
        let contentStart = result.displayList.commands.count
        let childParent = observe ? ObjectIdentifier(box.node) : observationParent
        let paintContents = {
            if !ownPlaneHidden && (in3DContext || effects?.preserves3D == true)
                && self.interactions.needsActive3DPlane
            {
                self.interactions.set3DPlane(transform: planeTransform, clipDepth: planeClipDepth)
            }
            self.paintBoxContents(
                box,
                rect: rect,
                bounds: bounds,
                content: content,
                origin: origin,
                in: space,
                contentClip: contentClip,
                port: port,
                cursor: cursor,
                pointerEvents: pointerEvents,
                textVisible: textVisible,
                ellipsized: ellipsized,
                viewport: paintViewport,
                skipHits: ownPlaneHidden
            )
        }
        func paintChild(_ child: Box, flow: FlowPaint? = nil, bandChecked: Bool = false) {
            if child.isTopLayer { return }
            let fixed = child.positioning == .fixed
            let absolute = child.positioning == .absolute
            let id = ObjectIdentifier(child)
            if !childInTransform, !bandChecked, retained?.bands[id]?.misses(visible) == true { return }
            let delayed = order?.deferred.contains(id) == true
            let replayClips = fixed ? [] : (absolute ? nextAbsoluteClips : clips)
            func paint() {
                visit(
                    child,
                    at: fixed ? .zero : scrolled.origin,
                    in: fixed ? viewportSpace : space,
                    clippingTo: fixed ? fixedClip : (absolute ? nextAbsoluteClip : contentClip),
                    fixedClip: fixedClip,
                    absoluteClip: fixed ? fixedClip : nextAbsoluteClip,
                    observationParent: childParent,
                    enclosingPort: fixed ? nil : port,
                    inheritedVisibility: visibility,
                    ancestorTextVisible: textVisible,
                    overflowClips: replayClips,
                    absoluteClips: fixed ? [] : nextAbsoluteClips,
                    flow: delayed ? nil : flow,
                    parentPerspective: fixed ? nil : childPerspective,
                    in3DContext: fixed ? false : childIn3DContext,
                    inTransform: fixed ? false : childInTransform,
                    context3DTransform: fixed ? .identity : childContext3DTransform,
                    context3DOuterClip: fixed ? nil : childContext3DOuterClip,
                    skipHits: fixed ? false : childSkipHits,
                    inherited3DPlaneHidesBackface: fixed ? false : childPlaneHidesBackface
                )
            }
            if delayed {
                // Overflow clips have been restored by the positioned phase.
                // Replay only clips that enclose the descendant's containing block.
                deferred[id] = {
                    if !replayClips.isEmpty {
                        self.result.displayList.commands.append(contentsOf: replayClips)
                    }
                    paint()
                    if !replayClips.isEmpty {
                        for _ in replayClips { self.result.displayList.commands.append(.restore) }
                    }
                }
            } else {
                paint()
            }
        }

        func visitChildren(_ body: (Box, Bool) -> Void) {
            if let table = retained?.childTables[ObjectIdentifier(box)] {
                if !childInTransform {
                    table.forEachVisible(in: visible) { body($0, true) }
                } else {
                    for child in table.ordered { body(child, false) }
                }
                return
            }
            let ordered = box.childrenInPaintOrder(hasPositionedBoxes: order != nil)
            if collecting, ordered.count > 1 {
                orderedChildren[ObjectIdentifier(box)] = ordered
            }
            for child in ordered { body(child, false) }
        }

        // Flex and grid items ignore float. In normal flow, let ordinary
        // blocks share the queues, keeping clips and effects self-contained.
        let layers =
            flow
            ?? (!box.allowsStaticIndex
                && box.children.contains { engine.floatSide(of: $0) != nil && !$0.outOfFlow }
                ? FlowPaint() : nil)
        if let layers {
            if !box.lines.isEmpty || !box.interactionFragments.isEmpty || box.isReplaced
                || box.select != nil || box.usesNativeRange
            {
                layers.inline.append(paintContents)
            }
            visitChildren { child, bandChecked in
                if let level = child.stackLevel(allowStatic: false) {
                    if level < 0 {
                        paintChild(child, bandChecked: bandChecked)
                    } else {
                        layers.positioned.append((level, { paintChild(child, bandChecked: bandChecked) }))
                    }
                } else if engine.floatSide(of: child) != nil {
                    layers.floats.append { paintChild(child, bandChecked: bandChecked) }
                } else if child.display.hasPrefix("inline") {
                    layers.inline.append { paintChild(child, bandChecked: bandChecked) }
                } else if child.display != "block" || child.clipsContents || child.groupEffects != nil
                    || child.hasImageMask || child.hasTransformEffect
                    || child.isReplaced && child.hasBorderRadius
                {
                    paintChild(child, bandChecked: bandChecked)
                } else {
                    paintChild(child, flow: layers, bandChecked: bandChecked)
                }
            }
            if flow == nil { layers.finish() }
        } else {
            paintContents()
            visitChildren { child, bandChecked in paintChild(child, bandChecked: bandChecked) }
        }
        if let scrollLayer, !scrollLayer.isEmpty {
            result.displayList.commands.isolateScrollingText(from: contentStart, in: scrollLayer)
        }
        if clip { result.displayList.commands.append(.restore) }
        if collecting, port == nil, layers == nil, effects == nil {
            bands[ObjectIdentifier(box)] = ScrollGeometry.Band(box: box, rect: rect, origin: origin)
        }
        if let positioned, !deferred.isEmpty {
            // An auto-level ancestor can enqueue further entries in this order.
            for id in positioned { deferred.removeValue(forKey: id)?() }
        }
        if let style = box.style["outline-style"]?.lowercased(), style == "solid" || style == "none" {
            result.overridesNativeFocus.insert(ObjectIdentifier(box.node))
            if style == "solid" {
                box.paintOutline(
                    in: interactions.outlineRects(for: box, bounds: bounds),
                    scale: scale,
                    viewport: paintViewport,
                    commands: &result.displayList.commands
                )
            }
        }
    }

    private func paintDecorations(
        _ box: Box,
        local: CGRect,
        bounds: CGRect,
        radii: CornerRadii,
        in space: PaintSpace,
        viewport: CGRect
    ) {
        let shadows = box.shadows(in: bounds, radii: radii)
        for var shadow in shadows where !shadow.inset {
            let margin = shadow.blur * 1.5
            if shadow.silhouette.insetBy(dx: -margin, dy: -margin).intersects(viewport) {
                shadow.coveredByOpaqueBackground =
                    shadow.blur == 0 && shadow.spread > 0 && box !== canvasSource
                    && box.border.horizontal == 0 && box.border.vertical == 0
                    && ["", "border-box"].contains(box["background-clip"].lowercased())
                    && box.backgroundColor?.w == 1
                result.displayList.commands.append(.shadow(shadow))
            }
        }
        guard bounds.intersects(viewport) else { return }
        // CSS 2 §17.5.1. Track backgrounds are visible only under cells
        // originating in that track, including the whole area of a span.
        let unclipped = viewport.isInfinite
        for layer in box.tableBackgrounds {
            guard let source = layer.source else { continue }
            engine.paintBackground(
                source,
                rect: layer.area.offsetBy(dx: local.minX, dy: local.minY),
                in: space,
                radii: .zero,
                tableCell: local,
                recording: recording,
                unclipped: unclipped,
                commands: &result.displayList.commands
            )
        }
        if box !== canvasSource && !box.isTableTrack {
            engine.paintBackground(
                box,
                rect: local,
                in: space,
                radii: radii,
                recording: recording,
                unclipped: unclipped,
                commands: &result.displayList.commands
            )
        }
        for shadow in shadows where shadow.inset {
            result.displayList.commands.append(.shadow(shadow))
        }
        box.paintBorder(
            in: bounds,
            radii: radii,
            viewport: viewport,
            scale: scale,
            commands: &result.displayList.commands
        )
        if let type = box.nativeCheckable {
            box.paintCheckable(type, in: bounds, commands: &result.displayList.commands)
        }
    }

    private func paintBoxContents(
        _ box: Box,
        rect: CGRect,
        bounds: CGRect,
        content: CGRect,
        origin: CGPoint,
        in space: PaintSpace,
        contentClip: HitClip,
        port: ScrollPort?,
        cursor: String,
        pointerEvents: String,
        textVisible: Bool,
        ellipsized: EllipsizedContent?,
        viewport: CGRect,
        skipHits: Bool
    ) {
        if box.usesNativeRange, bounds.intersects(viewport) {
            box.paintRange(in: space.snapped(content), commands: &result.displayList.commands)
        }
        if let field = box.textGeometry {
            paintTextControl(
                field,
                in: box,
                bounds: bounds,
                content: content,
                origin: origin,
                space: space,
                viewport: viewport
            )
        }
        for (fragment, target) in box.interactionFragments {
            let rect = fragment.offsetBy(dx: origin.x, dy: origin.y)
            if retained == nil {
                interactions.record(target, fragment: rect, decoratedAncestors: box.decoratedInlines)
            }
            if let port {
                box.forEachInlineAncestor(of: target) { result.scrollPorts[$0] = port }
            }
            if observesGeometry, retained == nil, !rect.isEmpty {
                box.forEachInlineAncestor(of: target) { id in
                    inlineBounds[id] = inlineBounds[id]?.union(rect) ?? rect
                }
            }
            if !skipHits {
                interactions.recordHit(
                    target,
                    bounds: rect,
                    clippingTo: contentClip,
                    cursor: cursor,
                    pointerEvents: pointerEvents
                )
            }
        }
        paintReplacedContent(
            box,
            rect: rect,
            bounds: bounds,
            content: content,
            origin: origin,
            in: space,
            contentClip: contentClip,
            cursor: cursor,
            pointerEvents: pointerEvents,
            viewport: viewport,
            skipHits: skipHits
        )
        paintLines(
            box,
            content: content,
            origin: origin,
            in: space,
            contentClip: contentClip,
            port: port,
            textVisible: textVisible,
            ellipsized: ellipsized,
            viewport: viewport,
            skipHits: skipHits
        )
    }

    private func paintTextControl(
        _ field: TextControlGeometry,
        in box: Box,
        bounds: CGRect,
        content: CGRect,
        origin: CGPoint,
        space: PaintSpace,
        viewport: CGRect
    ) {
        if box.node.userActionState.contains(.focus) {
            interactions.textLines = field.inputLines
            interactions.textOrigin = origin
        }
        guard bounds.intersects(viewport) else { return }
        var hint = Color(0.33, 0.33, 0.33, 1)
        if field.showsPlaceholder {
            let rules = engine.sheet.match(box.node, pseudoElement: "placeholder")
            let style = engine.sheet.style(for: rules, inheriting: [:])
            if let color = style["color"] { hint = parseColor(color) ?? box.color }
            if let opacity = Double(style["opacity"] ?? "") { hint.w *= Float(opacity) }
        }
        let highlight = engine.sheet.selectionStyle(for: box.node, originatingStyle: box.style)
            .colors(currentColor: box.color)
        let palette =
            highlight.map {
                SelectionPalette(foreground: $0.foreground ?? box.color, background: $0.background)
            } ?? controlSelectionPalette
        field.paint(
            box: box,
            bounds: space.map(content),
            origin: origin,
            placeholderColor: hint,
            palette: palette,
            scale: scale,
            commands: &result.displayList.commands
        )
    }

    private func paintReplacedContent(
        _ box: Box,
        rect: CGRect,
        bounds: CGRect,
        content: CGRect,
        origin: CGPoint,
        in space: PaintSpace,
        contentClip: HitClip,
        cursor: String,
        pointerEvents: String,
        viewport: CGRect,
        skipHits: Bool
    ) {
        paintImage(box, rect: rect, content: content, in: space, viewport: viewport)
        if box.node.tag == "video", box.node["controls"] != nil,
            let state = engine.videoControlsProvider?(box.node)
        {
            result.displayList.commands.append(
                contentsOf: videoControlsCommands(content: space.snapped(content), state: state)
            )
        }
        if let control = box.select, rect.intersects(viewport),
            let indicator = control.indicatorCommand(
                in: bounds.inset(by: box.border),
                color: box.color,
                scale: scale
            )
        {
            result.displayList.commands.append(indicator)
        }
        if box.embedsDocument, !box.isGenerated,
            space.map(content).intersects(contentClip.bounds),
            let child = embeddedContentProvider?(
                ObjectIdentifier(box.node),
                content.size,
                scale,
                engine.scrollbarStyle
            )
        {
            result.displayList.append(child, at: origin, clippedTo: contentClip.bounds)
            if !skipHits {
                interactions.recordHit(
                    box.node,
                    bounds: space.map(content),
                    clippingTo: contentClip,
                    cursor: cursor,
                    pointerEvents: pointerEvents,
                    containsEmbeddedContent: true
                )
            }
        }
    }

    private func paintImage(
        _ box: Box,
        rect: CGRect,
        content: CGRect,
        in space: PaintSpace,
        viewport: CGRect
    ) {
        guard box.image != nil || box.node.tag == "svg", rect.intersects(viewport) else { return }
        if let recording,
            box.image?.rasterize != nil
                || (box.node.tag == "svg" && box.image?.naturalSize != content.size),
            recording.shouldDeferImage(in: rect)
        {
            return
        }
        if box.node.tag == "svg" {
            // A scale change rebuilds the box. During reflow distinct
            // CSS viewport sizes can share the same bitmap dimensions.
            if box.image?.naturalSize != content.size {
                box.image = SVGImage.rasterize(
                    box.node,
                    size: content.size,
                    scale: scale,
                    currentColor: box.color,
                    sheet: engine.sheet,
                    rootStyle: box.style
                ).map { DecodedImage(bitmap: $0, naturalSize: content.size) }
            }
            if let bitmap = box.image?.bitmap {
                // Draw one bitmap pixel per backing pixel. Clip excess
                // allocation instead of resampling to the snapped edges.
                let clip = space.snapped(content)
                let size = CGSize(
                    width: Double(bitmap.width) / scale,
                    height: Double(bitmap.height) / scale
                )
                let destination = CGRect(origin: clip.origin, size: size)
                result.displayList.commands.append(
                    .image(bitmap, destination),
                    bounds: destination,
                    clippedTo: clip
                )
            }
        } else if let image = box.image {
            let fitted = box.objectRect(image.naturalSize, in: content)
            let destination = space.snapped(fitted)
            let clip = space.snapped(content)
            let sampling: BitmapSampling
            if let videoFrame = image.videoFrame {
                sampling = .video(videoFrame)
            } else {
                sampling =
                    switch box["image-rendering"] {
                    case "pixelated": .pixelated
                    case "crisp-edges", "optimizespeed": .crispEdges
                    default: .auto
                    }
            }
            // Resolve the crop from the fitted image's CSS pixel edges.
            // Keep the visible area on the same backing grid as its box.
            if image.rasterize == nil, image.videoFrame == nil, case .auto = sampling,
                !clip.contains(destination),
                let command = image.cropped(
                    in: space.map(fitted.snapped(to: 1)),
                    visible: destination.intersection(clip),
                    scale: scale
                )
            {
                result.displayList.commands.append(command)
            } else {
                result.displayList.commands.append(
                    .image(
                        image.bitmap(for: destination.size, scale: scale),
                        destination,
                        sampling: sampling
                    ),
                    bounds: destination,
                    clippedTo: clip
                )
            }
        }
    }

    private func paintLines(
        _ box: Box,
        content: CGRect,
        origin: CGPoint,
        in space: PaintSpace,
        contentClip: HitClip,
        port: ScrollPort?,
        textVisible: Bool,
        ellipsized: EllipsizedContent?,
        viewport: CGRect,
        skipHits: Bool
    ) {
        let clipLabel = (box.select != nil || box.node.isButtonInput) && !box.lines.isEmpty
        if clipLabel { result.displayList.commands.append(.clip(space.snapped(content), radius: 0)) }
        if textVisible, !clipLabel, !skipHits {
            for source in box.textSources where source.isVisible {
                guard let owner = source.owner else { continue }
                if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                interactions.recordHit(
                    owner,
                    bounds: source.bounds.offsetBy(dx: origin.x, dy: origin.y),
                    clippingTo: contentClip,
                    cursor: source.cursor,
                    pointerEvents: source.pointerEvents,
                    selectableText: source.selectable
                )
            }
        }
        func shouldPaintLine(_ command: DrawCommand) -> Bool {
            if case .text(let text, let font, _, let point, _) = command {
                if text == " " { return false }
                if viewport.isInfinite { return true }
                let outset = CTFontGetSize(font) * 2
                let y = point.y + origin.y
                return y >= -outset && y <= viewport.height + outset
                    && point.x + origin.x <= viewport.width + outset
            }
            return true
        }
        if let commands = selection?.lines(
            in: box,
            origin: origin,
            scale: scale,
            shouldPaint: shouldPaintLine
        ) {
            result.displayList.commands.append(contentsOf: commands)
        } else {
            for command in ellipsized?.lines ?? box.lines where shouldPaintLine(command) {
                // Align decoration fills with the final glyph baseline, retaining fractional advances.
                result.displayList.commands.append(command.offset(origin, snappingFillYTo: scale))
            }
        }
        if clipLabel { result.displayList.commands.append(.restore) }
    }
}

extension DecodedImage {
    /// Map only the object's content clip to source pixels. Ancestor and viewport
    /// clips must not change which source samples contribute to the visible pixels.
    fileprivate func cropped(in destination: CGRect, visible: CGRect, scale: Double) -> DrawCommand? {
        guard !visible.isEmpty, destination.intersects(visible),
            destination.width * scale * 2 <= CGFloat(bitmap.width),
            destination.height * scale * 2 <= CGFloat(bitmap.height)
        else { return nil }
        func region(in image: CGImage) -> CGRect {
            CGRect(
                x: (visible.minX - destination.minX) * CGFloat(image.width) / destination.width,
                y: (visible.minY - destination.minY) * CGFloat(image.height) / destination.height,
                width: visible.width * CGFloat(image.width) / destination.width,
                height: visible.height * CGFloat(image.height) / destination.height
            )
        }
        let source = region(in: bitmap)
        // An aligned crop already contains complete mip blocks. Otherwise
        // start the filter at the finer level's own enclosing pixel edges.
        if let cropSource {
            let detail = region(in: cropSource)
            let blocks = source.integral.applying(CGAffineTransform(scaleX: 2, y: 2))
            if detail.integral != blocks {
                return .image(cropSource, visible, sampling: .cropped(detail))
            }
        }
        return .image(bitmap, visible, sampling: .cropped(source))
    }
}

extension Box {
    /// CSS Images §4. Position the concrete object in the content box before
    /// snapping either edge. A cover crop can leave negative space on one axis.
    fileprivate func objectRect(_ natural: CGSize, in content: CGRect) -> CGRect {
        let size = natural.fittedImageSize(in: content.size, fit: self["object-fit"])
        let value = self["object-position"]
        if value.isEmpty, size == content.size { return content }
        let remaining = CGSize(width: content.width - size.width, height: content.height - size.height)
        let offset = position(splitWhitespace(value), in: remaining)
        return CGRect(origin: content.origin, size: size).offsetBy(dx: offset.x, dy: offset.y)
    }

    func contentBox(in rect: CGRect) -> CGRect {
        rect.inset(by: border).inset(by: padding)
    }
}

extension Box {
    fileprivate var allowsStaticIndex: Bool { isFlex || isGrid }

    fileprivate func stackLevel(allowStatic: Bool) -> Int? {
        if positioning != .static { return Int(self["z-index"]) ?? 0 }
        if allowStatic, let level = Int(self["z-index"]) { return level }
        return insetClipPath == nil ? nil : 0
    }

    fileprivate func childrenInPaintOrder(hasPositionedBoxes: Bool) -> [Box] {
        guard children.count > 1 else { return children }
        if !hasPositionedBoxes {
            // Only clip-path can elevate a static child when no box is positioned or has z-index.
            var seenClip = false
            var needsSort = false
            for child in children {
                if child.style["clip-path"] != nil, child.insetClipPath != nil {
                    seenClip = true
                } else if seenClip {
                    needsSort = true
                    break
                }
            }
            if !needsSort { return children }
        }
        let allowStatic = allowsStaticIndex
        var previous = (level: Int.min, phase: 0)
        var sorted = true
        for child in children {
            let key: (level: Int, phase: Int)
            if let level = child.stackLevel(allowStatic: allowStatic) {
                key = (level, 1)
            } else {
                key = (0, 0)
            }
            if key < previous {
                sorted = false
                break
            }
            previous = key
        }
        if sorted { return children }
        // CSS 2 Appendix E. Positioned siblings at auto and zero share a
        // level above ordinary flow. Stable sorting preserves their tree order.
        let keyed = children.map { child -> (box: Box, level: Int, phase: Int) in
            if let level = child.stackLevel(allowStatic: allowStatic) {
                return (child, level, 1)
            }
            return (child, 0, 0)
        }
        return keyed.sorted { ($0.level, $0.phase) < ($1.level, $1.phase) }.map(\.box)
    }

    fileprivate func shadows(in rect: CGRect, radii: CornerRadii) -> [BoxShadow] {
        let value = self["box-shadow"]
        guard !value.isEmpty, value != "none" else { return [] }
        return splitTopLevel(value, separator: ",").reversed().compactMap { entry in
            let tokens = splitWhitespace(entry)
            let inset = tokens.contains("inset")
            let sizes = tokens.compactMap { length($0, rect.width) }
            guard (2...4).contains(sizes.count), sizes.count == 2 || sizes[2] >= 0 else { return nil }
            let ink = tokens.compactMap(parseColor).first ?? color
            let box = inset ? rect.inset(by: border) : rect
            return BoxShadow(
                box,
                color: ink,
                radii: radii.inset(from: rect, to: box),
                blur: sizes.count > 2 ? sizes[2] : 0,
                offset: CGSize(width: sizes[0], height: sizes[1]),
                spread: sizes.count > 3 ? sizes[3] : 0,
                inset: inset
            )
        }
    }
}

extension Engine {
    fileprivate func groupEffects(
        for box: Box,
        rect: CGRect,
        space: PaintSpace,
        parentPerspective: Transform3D?,
        recording: ScrollSnapshot.Recording?
    ) -> GroupEffects? {
        let base = box.groupEffects
        let preserves3D = box.preserves3D
        let hidesBackface = box.hidesBackface
        let pageBounds = space.map(rect)
        let liveTransform = box.resolvedTransformEffect(
            in: pageBounds,
            parentPerspective: parentPerspective
        )
        let transform: Transform3D
        if liveTransform != nil {
            transform = .identity
        } else {
            let ownTransform = box.hasTransformEffect ? box.resolvedTransform(in: pageBounds) : .identity
            if let parentPerspective, !ownTransform.isIdentity || preserves3D {
                transform = parentPerspective.concatenating(ownTransform)
            } else {
                transform = ownTransform
            }
        }
        guard
            base != nil || box.hasImageMask || !transform.isIdentity || liveTransform != nil || preserves3D
                || hidesBackface
        else {
            return nil
        }
        var effects = base ?? GroupEffects(opacity: 1)
        effects.transform = transform
        effects.transformEffect = liveTransform?.sample
        effects.transformRelease = liveTransform?.release
        effects.preserves3D = preserves3D
        effects.hidesBackface = hidesBackface
        if box.hasImageMask {
            func area(_ name: String) -> CGRect {
                let value = box[name]
                return space.snapped(box.backgroundBox(value.isEmpty ? "border-box" : value, in: rect))
            }
            let clip = area("mask-clip")
            let origin = area("mask-origin")
            let repeatValue = box["mask-repeat"]
            // A failed mask image contributes transparent black.
            guard let url = cssResourceURLs(in: box["mask-image"]).first,
                let source = images[url.value],
                let geometry = BackgroundGeometry(
                    box: box,
                    area: origin,
                    visible: clip,
                    intrinsic: source.tileSize(in: origin.size),
                    scale: scale,
                    size: box["mask-size"],
                    position: box["mask-position"],
                    repeatValue: repeatValue
                )
            else { return GroupEffects(opacity: 0) }
            if let recording, source.rasterize != nil {
                if liveTransform != nil {
                    recording.supported = false
                } else if recording.shouldDeferImage(in: effects.transform.projectedBounds(of: clip) ?? clip)
                {
                    // The mask clips the entire group, including overflowing children.
                    return GroupEffects(opacity: 0)
                }
            }
            effects.mask = ImageMask(
                image: source.bitmap(for: geometry.pattern.size, scale: scale),
                bounds: geometry.bounds,
                clip: clip,
                pattern: repeatValue == "no-repeat" ? nil : geometry.pattern
            )
        }
        return effects
    }
}

extension Box {
    var hasImageMask: Bool {
        self["mask-image"].prefix(4).lowercased() == "url("
    }

    var groupEffects: GroupEffects? {
        let value = self["opacity"]
        let opacity = value.isEmpty || value == "1" ? 1 : normalizedComponent(value) ?? 1
        let filter = self["filter"]
        let rawOperations =
            filter.isEmpty || filter == "none"
            ? []
            : filterOperations(filter, lengths: lengths, currentColor: color) ?? []
        let operations = rawOperations.filter { operation in
            if case .blur(let radius) = operation, radius <= 0 { return false }
            return true
        }
        guard opacity < 1 || !operations.isEmpty || opacityEffect != nil else { return nil }
        var effects = GroupEffects(
            opacity: opacity,
            filters: operations,
            opacityEffect: opacityEffect?.sample
        )
        effects.opacityRelease = opacityEffect?.release
        return effects
    }
}

extension GroupEffects {
    var isAlwaysTransparent: Bool { opacity == 0 && opacityEffect == nil }
}

extension Array where Element == DrawCommand {
    /// Text on a transparent scrolling layer blends with its siblings before
    /// the page. Keep the clip outside the layer and bound it to the port,
    /// regardless of the size of its contents.
    fileprivate mutating func isolateScrollingText(from start: Int, in bounds: CGRect) {
        guard
            self[start...].contains(where: {
                if case .text = $0 { return true }
                return false
            })
        else { return }
        let contents = Array(self[start...])
        removeSubrange(start...)
        var effects = GroupEffects(opacity: 1)
        effects.hasDescendantTransformEffect = DrawCommand.hasTransformEffect(in: contents)
        append(.group(bounds: bounds, effects: effects, commands: contents))
    }

    mutating func isolate(
        _ effects: GroupEffects,
        from start: Int,
        clippedTo clip: CGRect = .infinite,
        in3DContext: Bool = false,
        recording: ScrollSnapshot.Recording? = nil
    ) {
        guard start < count else { return }
        guard !effects.isAlwaysTransparent else {
            removeSubrange(start...)
            return
        }
        let contents = Array(self[start...])
        removeSubrange(start...)
        var effects = effects
        let hasDescendantTransform = DrawCommand.hasTransformEffect(in: contents)
        effects.hasDescendantTransformEffect = hasDescendantTransform
        let hasLiveTransform = effects.transformEffect != nil || hasDescendantTransform
        guard var bounds = DrawCommand.paintBounds(of: contents) else {
            if hasLiveTransform {
                append(.group(bounds: .null, effects: effects, commands: contents))
            }
            return
        }
        bounds = effects.filterOutputBounds(for: bounds)
        if let mask = effects.mask { bounds = bounds.intersection(mask.bounds).intersection(mask.clip) }
        guard !bounds.isNull, !bounds.isEmpty else {
            if hasDescendantTransform, let mask = effects.mask, !mask.bounds.isEmpty, !mask.clip.isEmpty {
                append(.group(bounds: .null, effects: effects, commands: contents))
            }
            return
        }
        if effects.transformEffect != nil {
            effects.localBounds = bounds
        }
        if !in3DContext {
            let transformed: CGRect
            if effects.preserves3D {
                let planes = Plane3D.collect(from: contents, effects: effects)
                transformed = Plane3D.projectedBounds(of: planes) ?? clip
            } else {
                transformed = effects.transform.projectedBounds(of: bounds) ?? clip
            }
            if !effects.transform.isIdentity { recording?.recordRotation(from: bounds, to: transformed) }
            bounds = transformed.intersection(clip)
            if bounds.isNull || bounds.isEmpty {
                guard hasLiveTransform else { return }
                bounds = .null
            }
        }
        append(.group(bounds: bounds, effects: effects, commands: contents))
    }

    /// A second clip along the same fractional boundary would square its coverage.
    mutating func append(
        _ command: DrawCommand,
        bounds: CGRect,
        clippedTo clip: CGRect,
        radii: CornerRadii = .zero
    ) {
        guard clip.intersects(bounds) else { return }
        if radii == .zero, clip.contains(bounds) {
            append(command)
        } else {
            append(.clip(clip, radii: radii))
            append(command)
            append(.restore)
        }
    }
}

extension CGRect {
    func inset(by edges: Edges) -> CGRect {
        CGRect(
            x: minX + edges.left,
            y: minY + edges.top,
            width: max(0, width - edges.horizontal),
            height: max(0, height - edges.vertical)
        )
    }

    func snapped(to scale: Double) -> CGRect {
        let x = minX.snapped(to: scale)
        let y = minY.snapped(to: scale)
        return CGRect(x: x, y: y, width: maxX.snapped(to: scale) - x, height: maxY.snapped(to: scale) - y)
    }
}
