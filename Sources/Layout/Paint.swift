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
                let isolates = box.isStackingContext(level: level)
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
    /// The cells whose backgrounds are below the collapsed borders of their table.
    private var cellsBelowBorders = Set<ObjectIdentifier>()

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
        visit(root, at: CGPoint(x: 0, y: -scroll), in: viewportSpace, context: .root(canvas: canvas))
        // CSS Position 4 §Top Layer: paint top-layer boxes and their ::backdrop
        // pseudo-elements after the root stacking context in activation order,
        // free of any ancestor clips, transforms or effects.
        for element in root.node.topLayerElements {
            guard let topBox = engine.topLayerBoxes[ObjectIdentifier(element)] else { continue }
            if let backdrop = topBox.backdrop {
                visit(backdrop, at: .zero, in: viewportSpace, context: .root(canvas: canvas))
            }
            visit(topBox, at: .zero, in: viewportSpace, context: .root(canvas: canvas))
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

    private struct ClipState {
        let hit: HitClip
        let fixed: HitClip
        let absolute: HitClip
        let overflowCommands: [DrawCommand]
        let absoluteCommands: [DrawCommand]

        static func root(canvas: CGRect) -> Self {
            let clip = HitClip(bounds: canvas)
            return Self(hit: clip, fixed: clip, absolute: clip, overflowCommands: [], absoluteCommands: [])
        }
    }

    private struct Transform3DState {
        struct Step {
            let ownPlaneHidden: Bool
            let ownHitBase: HitClip
            let planeTransform: Transform3D
            let planeClipDepth: Int
            let opens3DContext: Bool
            let clears3DPlaneOnExit: Bool
            let childState: Transform3DState
        }

        let parentPerspective: Transform3D?
        let inTransform: Bool
        let in3DContext: Bool
        let accumulated: Transform3D
        let outerClip: HitClip?
        let planeHidesBackface: Bool
        let skipHits: Bool

        static let root = Self(
            parentPerspective: nil,
            inTransform: false,
            in3DContext: false,
            accumulated: .identity,
            outerClip: nil,
            planeHidesBackface: false,
            skipHits: false
        )

        func entering(
            effects: GroupEffects?,
            boxTransform: Transform3D,
            inheritedClip: HitClip,
            childPerspective: Transform3D?
        ) -> Step {
            let childInTransform =
                inTransform || effects?.transform.isIdentity == false || effects?.transformEffect != nil
                || effects?.preserves3D == true || effects?.hasSpatialFilters == true
            let childIn3DContext = effects.map(\.preserves3D) ?? in3DContext

            func isHidden(_ hidesBackface: Bool, _ transform: Transform3D) -> Bool {
                skipHits || (hidesBackface && transform.facesBackward)
                    || (!transform.isIdentity && transform.isSingular)
            }

            if !in3DContext && effects?.preserves3D != true {
                let ownPlaneHidden = isHidden(effects?.hidesBackface == true, boxTransform)
                let ownHitBase =
                    boxTransform.isIdentity ? inheritedClip : inheritedClip.transformed(by: boxTransform)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: boxTransform,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: false,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: .identity,
                        outerClip: nil,
                        planeHidesBackface: false,
                        skipHits: ownPlaneHidden
                    )
                )
            }
            if !in3DContext && effects?.preserves3D == true {
                let nextAccumulated = boxTransform
                let nextOuterClip = inheritedClip
                let ownPlaneHidden = isHidden(effects?.hidesBackface == true, nextAccumulated)
                let ownHitBase =
                    nextAccumulated.isIdentity
                    ? nextOuterClip : nextOuterClip.transformed(by: nextAccumulated)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: nextAccumulated,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: !skipHits,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: effects?.hidesBackface == true,
                        skipHits: skipHits
                    )
                )
            }
            if effects == nil {
                let nextAccumulated = accumulated
                let nextOuterClip = outerClip ?? inheritedClip
                let ownPlaneHidden = isHidden(planeHidesBackface, nextAccumulated)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: inheritedClip,
                    planeTransform: nextAccumulated,
                    planeClipDepth: nextOuterClip.transformDepth + (nextAccumulated.isIdentity ? 0 : 1),
                    opens3DContext: false,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: planeHidesBackface,
                        skipHits: skipHits
                    )
                )
            }
            let nextAccumulated = accumulated.concatenating(boxTransform)
            let nextOuterClip = outerClip ?? inheritedClip
            let ownPlaneHidden = isHidden(effects?.hidesBackface == true, nextAccumulated)
            let ownHitBase =
                nextAccumulated.isIdentity
                ? nextOuterClip : nextOuterClip.transformed(by: nextAccumulated)
            if effects?.preserves3D == true {
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: nextAccumulated,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: false,
                    clears3DPlaneOnExit: !skipHits,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: effects?.hidesBackface == true,
                        skipHits: skipHits
                    )
                )
            }
            return Step(
                ownPlaneHidden: ownPlaneHidden,
                ownHitBase: ownHitBase,
                planeTransform: nextAccumulated,
                planeClipDepth: ownHitBase.transformDepth,
                opens3DContext: false,
                clears3DPlaneOnExit: !skipHits,
                childState: Transform3DState(
                    parentPerspective: childPerspective,
                    inTransform: childInTransform,
                    in3DContext: childIn3DContext,
                    accumulated: .identity,
                    outerClip: nil,
                    planeHidesBackface: false,
                    skipHits: ownPlaneHidden
                )
            )
        }
    }

    private struct VisitContext {
        let clips: ClipState
        let transform3D: Transform3DState
        let observationParent: ObjectIdentifier?
        let enclosingPort: ScrollPort?
        let inheritedVisibility: String
        let ancestorTextVisible: Bool
        let flow: FlowPaint?

        static func root(canvas: CGRect) -> Self {
            Self(
                clips: .root(canvas: canvas),
                transform3D: .root,
                observationParent: nil,
                enclosingPort: nil,
                inheritedVisibility: "",
                ancestorTextVisible: true,
                flow: nil
            )
        }
    }

    private struct BoxPaintTarget {
        let box: Box
        let rect: CGRect
        let bounds: CGRect
        let content: CGRect
        let origin: CGPoint
        let space: PaintSpace
        let contentClip: HitClip
        let cursor: String
        let pointerEvents: String
        let viewport: CGRect
        let skipHits: Bool
    }

    private func visit(
        _ box: Box,
        at point: CGPoint,
        in parent: PaintSpace,
        context: VisitContext
    ) {
        let inheritedClip = context.clips.hit
        let inheritedFixedClip = context.clips.fixed
        let inheritedAbsoluteClip = context.clips.absolute
        let overflowClips = context.clips.overflowCommands
        let inheritedAbsoluteClips = context.clips.absoluteCommands
        let observationParent = context.observationParent
        let enclosingPort = context.enclosingPort
        let inheritedVisibility = context.inheritedVisibility
        let ancestorTextVisible = context.ancestorTextVisible
        let inheritedFlow = context.flow
        let parentPerspective = context.transform3D.parentPerspective
        let in3DContext = context.transform3D.in3DContext
        let inTransform = context.transform3D.inTransform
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
        let childPerspective = box.childPerspective(in: rect)
        let step = context.transform3D.entering(
            effects: effects,
            boxTransform: boxTransform,
            inheritedClip: inheritedClip,
            childPerspective: childPerspective
        )
        let ownPlaneHidden = step.ownPlaneHidden
        let ownHitBase = step.ownHitBase
        let planeTransform = step.planeTransform
        let planeClipDepth = step.planeClipDepth
        let opens3DContext = step.opens3DContext
        let clears3DPlaneOnExit = step.clears3DPlaneOnExit
        let childTransform3D = step.childState
        let childInTransform = childTransform3D.inTransform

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
        let paintViewport = childInTransform ? .infinite : canvas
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
        let grid = box.tableGridFrame(in: local)
        let gridRadii = grid.map { box.cornerRadii(in: $0.size) } ?? radii
        if !rect.isEmpty, box.collapsedBorder == nil || !cellsBelowBorders.contains(ObjectIdentifier(box)) {
            paintDecorations(
                box,
                local: grid ?? local,
                bounds: grid.map(space.snapped) ?? bounds,
                radii: gridRadii,
                in: space,
                viewport: paintViewport,
                // The borders of the table are below this cell and must stay visible around it.
                insideBorders: box.isTableCell && box.collapsedBorder != nil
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
        let outerClips = positioned == nil ? overflowClips : []
        var clips = outerClips
        var clipCommand: DrawCommand?
        let absBaseClips = positioned == nil ? inheritedAbsoluteClips : []
        if clip {
            let area = box.isReplaced ? content : box.overflowClip(in: local)
            let innerRadii =
                box.overflow.clipsX == box.overflow.clipsY
                ? gridRadii.inset(from: grid ?? local, to: area) : .zero
            let snapped = space.snapped(area)
            let command = DrawCommand.clip(snapped, radii: innerRadii)
            if let port, port.box === box, port.hasScrollableOverflow, box.backgroundColor?.w != 1 {
                // The renderer clips to its destination after any ancestor
                // rotation has brought offscreen content into view.
                scrollLayer = snapped
            }
            clipCommand = command
            if order != nil { clips.append(command) }
            let rect = space.map(area)
            contentClip = hitClip.intersecting(rect, radii: innerRadii)
            if observe {
                result.ancestorClips.recordOverflow(box, bounds: rect, frame: space.map(grid ?? local))
            }
        }
        // CSS 2.1 §11.1.1: overflow clips an absolutely positioned descendant
        // only when its containing block is at or inside the clipping box.
        let isAbsoluteContainingBlock = box.positioning != .static || box.establishesFixedContainingBlock
        let nextAbsoluteClip = isAbsoluteContainingBlock ? contentClip : inheritedAbsoluteClip
        let nextAbsoluteClips = isAbsoluteContainingBlock ? clips : absBaseClips
        let childParent = observe ? ObjectIdentifier(box.node) : observationParent
        let target = BoxPaintTarget(
            box: box,
            rect: rect,
            bounds: bounds,
            content: content,
            origin: origin,
            space: space,
            contentClip: contentClip,
            cursor: cursor,
            pointerEvents: pointerEvents,
            viewport: paintViewport,
            skipHits: ownPlaneHidden
        )
        let paintContents = {
            if !ownPlaneHidden && (in3DContext || effects?.preserves3D == true)
                && self.interactions.needsActive3DPlane
            {
                self.interactions.set3DPlane(transform: planeTransform, clipDepth: planeClipDepth)
            }
            self.paintBoxContents(
                target,
                port: port,
                textVisible: textVisible,
                ellipsized: ellipsized
            )
        }
        func paintChild(_ child: Box, flow: FlowPaint? = nil, bandChecked: Bool = false) {
            if child.isTopLayer { return }
            let fixed = child.positioning == .fixed
            let absolute = child.positioning == .absolute
            let id = ObjectIdentifier(child)
            if !childInTransform, !bandChecked, retained?.bands[id]?.misses(visible) == true { return }
            let delayed = order?.deferred.contains(id) == true
            let escapes = clip && child.escapesTableClip
            let flowClips = escapes ? outerClips : clips
            let absoluteClip = escapes && isAbsoluteContainingBlock ? hitClip : nextAbsoluteClip
            let absoluteClips = escapes && isAbsoluteContainingBlock ? outerClips : nextAbsoluteClips
            let replayClips = fixed ? [] : (absolute ? nextAbsoluteClips : flowClips)
            let childClips = ClipState(
                hit: fixed ? fixedClip : (absolute ? nextAbsoluteClip : escapes ? hitClip : contentClip),
                fixed: fixedClip,
                absolute: fixed ? fixedClip : absoluteClip,
                overflowCommands: replayClips,
                absoluteCommands: fixed ? [] : absoluteClips
            )
            let childContext = VisitContext(
                clips: childClips,
                transform3D: fixed ? .root : childTransform3D,
                observationParent: childParent,
                enclosingPort: fixed ? nil : port,
                inheritedVisibility: visibility,
                ancestorTextVisible: textVisible,
                flow: delayed ? nil : flow
            )
            func paint() {
                visit(
                    child,
                    at: fixed ? .zero : scrolled.origin,
                    in: fixed ? viewportSpace : space,
                    context: childContext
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

        /// Captions outside the clip of their table paint before it opens.
        func visitChildren(outsideClip: Bool = false, _ body: (Box, Bool) -> Void) {
            self.visitChildren(of: box, inTransform: childInTransform) { child, bandChecked in
                if (clip && child.escapesTableClip) == outsideClip { body(child, bandChecked) }
            }
        }

        if let clipCommand {
            if box.hasCaptions {
                visitChildren(outsideClip: true) { paintChild($0, bandChecked: $1) }
            }
            result.displayList.commands.append(clipCommand)
        }
        if let borders = box.tableState?.borders {
            paintCellBackgrounds(
                of: box,
                at: scrolled.origin,
                in: space,
                viewport: paintViewport,
                visibility: visibility,
                inTransform: childInTransform
            )
            borders.paint(
                at: scrolled.origin,
                in: space,
                viewport: paintViewport,
                scale: scale,
                table: box,
                commands: &result.displayList.commands
            )
        }
        let contentStart = result.displayList.commands.count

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

    /// Passes on whether the child is already known to be in the visible band.
    private func visitChildren(of box: Box, inTransform: Bool, _ body: (Box, Bool) -> Void) {
        if let table = retained?.childTables[ObjectIdentifier(box)] {
            if !inTransform {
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

    /// CSS 2.2 Appendix E.2, step 4. All cell backgrounds are below the collapsed borders, which are
    /// below the contents of the cells. Parts of the table with a layer of their own paint later.
    private func paintCellBackgrounds(
        of box: Box,
        at point: CGPoint,
        in space: PaintSpace,
        viewport: CGRect,
        visibility inherited: String,
        inTransform: Bool
    ) {
        visitChildren(of: box, inTransform: inTransform) { child, bandChecked in
            guard child.isTableCell || child.isTableTrack, !child.leavesTableLayer else { return }
            let id = ObjectIdentifier(child)
            if !inTransform, !bandChecked, retained?.bands[id]?.misses(visible) == true { return }
            let visibility = child["visibility"].isEmpty ? inherited : child["visibility"]
            if Box.isVisibilityHidden(visibility) { return }
            let local = child.frame.offsetBy(dx: point.x, dy: point.y)
            guard child.isTableCell else {
                paintCellBackgrounds(
                    of: child,
                    at: child.scrolledContent(in: local).origin,
                    in: space,
                    viewport: viewport,
                    visibility: visibility,
                    inTransform: inTransform
                )
                return
            }
            cellsBelowBorders.insert(id)
            guard !local.isEmpty else { return }
            paintDecorations(
                child,
                local: local,
                bounds: space.snapped(local),
                radii: child.cornerRadii(in: local.size),
                in: space,
                viewport: viewport
            )
        }
    }

    private func paintDecorations(
        _ box: Box,
        local: CGRect,
        bounds: CGRect,
        radii: CornerRadii,
        in space: PaintSpace,
        viewport: CGRect,
        insideBorders: Bool = false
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
                tableCell: insideBorders ? local.inset(by: box.border) : local,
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
                insideBorders: insideBorders,
                recording: recording,
                unclipped: unclipped,
                textMask: { bounds in
                    let origin = space.map(box.scrolledContent(in: local)).origin
                    return GroupMask(
                        commands: box.textSilhouettes(at: origin, scale: self.scale),
                        bounds: bounds,
                        clip: bounds
                    )
                },
                commands: &result.displayList.commands
            )
        }
        for shadow in shadows where shadow.inset {
            result.displayList.commands.append(.shadow(shadow))
        }
        if box.collapsedBorder == nil {
            box.paintBorder(
                in: bounds,
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &result.displayList.commands
            )
        }
        if let type = box.nativeCheckable {
            box.paintCheckable(type, in: bounds, commands: &result.displayList.commands)
        }
    }

    private func paintBoxContents(
        _ target: BoxPaintTarget,
        port: ScrollPort?,
        textVisible: Bool,
        ellipsized: EllipsizedContent?
    ) {
        let box = target.box
        let origin = target.origin
        if box.usesNativeRange, target.bounds.intersects(target.viewport) {
            box.paintRange(in: target.space.snapped(target.content), commands: &result.displayList.commands)
        }
        if let field = box.textGeometry {
            paintTextControl(field, in: target)
        }
        for (fragment, node) in box.interactionFragments {
            let rect = fragment.offsetBy(dx: origin.x, dy: origin.y)
            if retained == nil {
                interactions.record(node, fragment: rect, decoratedAncestors: box.decoratedInlines)
            }
            if let port {
                box.forEachInlineAncestor(of: node) { result.scrollPorts[$0] = port }
            }
            if observesGeometry, retained == nil, !rect.isEmpty {
                box.forEachInlineAncestor(of: node) { id in
                    inlineBounds[id] = inlineBounds[id]?.union(rect) ?? rect
                }
            }
            if !target.skipHits {
                interactions.recordHit(
                    node,
                    bounds: rect,
                    clippingTo: target.contentClip,
                    cursor: target.cursor,
                    pointerEvents: target.pointerEvents
                )
            }
        }
        paintReplacedContent(target)
        paintLines(target, port: port, textVisible: textVisible, ellipsized: ellipsized)
    }

    private func paintTextControl(_ field: TextControlGeometry, in target: BoxPaintTarget) {
        let box = target.box
        let origin = target.origin
        if box.node.userActionState.contains(.focus) {
            interactions.textLines = field.inputLines
            interactions.textOrigin = origin
        }
        guard target.bounds.intersects(target.viewport) else { return }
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
            bounds: target.space.map(target.content),
            origin: origin,
            placeholderColor: hint,
            palette: palette,
            scale: scale,
            commands: &result.displayList.commands
        )
    }

    private func paintReplacedContent(_ target: BoxPaintTarget) {
        let box = target.box
        let content = target.content
        let space = target.space
        let contentClip = target.contentClip
        paintImage(target)
        if box.node.tag == "video", box.node["controls"] != nil,
            let state = engine.videoControlsProvider?(box.node)
        {
            result.displayList.commands.append(
                contentsOf: videoControlsCommands(content: space.snapped(content), state: state)
            )
        }
        if let control = box.select, target.rect.intersects(target.viewport),
            let indicator = control.indicatorCommand(
                in: target.bounds.inset(by: box.border),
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
            result.displayList.append(child, at: target.origin, clippedTo: contentClip.bounds)
            result.embeddedDisplayLists.append(child)
            if !target.skipHits {
                interactions.recordHit(
                    box.node,
                    bounds: space.map(content),
                    clippingTo: contentClip,
                    cursor: target.cursor,
                    pointerEvents: target.pointerEvents,
                    containsEmbeddedContent: true
                )
            }
        }
    }

    private func paintImage(_ target: BoxPaintTarget) {
        let box = target.box
        let rect = target.rect
        let content = target.content
        let space = target.space
        guard box.image != nil || box.node.tag == "svg", rect.intersects(target.viewport) else { return }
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
        _ target: BoxPaintTarget,
        port: ScrollPort?,
        textVisible: Bool,
        ellipsized: EllipsizedContent?
    ) {
        let box = target.box
        let origin = target.origin
        let viewport = target.viewport
        let clipLabel = (box.select != nil || box.node.isButtonInput) && !box.lines.isEmpty
        if clipLabel {
            result.displayList.commands.append(.clip(target.space.snapped(target.content), radius: 0))
        }
        if textVisible, !clipLabel, !target.skipHits {
            for source in box.textSources where source.isVisible {
                guard let owner = source.owner else { continue }
                if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                interactions.recordHit(
                    owner,
                    bounds: source.bounds.offsetBy(dx: origin.x, dy: origin.y),
                    clippingTo: target.contentClip,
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

    fileprivate func isStackingContext(level: Int?) -> Bool {
        positioning == .fixed || self["position"] == "sticky"
            || (level != nil && Int(self["z-index"]) != nil)
            || insetClipPath != nil || establishesFixedContainingBlock
            || self["transform-style"].lowercased() == "preserve-3d"
            || groupEffects != nil || hasImageMask || self["isolation"] == "isolate"
    }

    /// Whether a part of a table paints apart from the table's own backgrounds and borders.
    fileprivate var leavesTableLayer: Bool {
        let level = stackLevel(allowStatic: false)
        return level != nil || isStackingContext(level: level)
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
            let image = source.bitmap(for: geometry.pattern.size, scale: scale)
            effects.mask = GroupMask(
                commands: [
                    repeatValue == "no-repeat"
                        ? .image(image, geometry.bounds)
                        : .tile(image, geometry.bounds, pattern: geometry.pattern)
                ],
                bounds: geometry.bounds,
                clip: clip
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
