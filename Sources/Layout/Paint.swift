import CSS
import CoreText
import DOM
import Darwin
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

    func finish() {
        for paint in floats { paint() }
        for paint in inline { paint() }
    }
}

extension Engine {
    func paint(
        _ root: Box,
        scroll: Double,
        stickyScroll: Double? = nil,
        canvasHeight: Double? = nil,
        scale: Double,
        candidates: [Node],
        embeddedContentProvider: LayoutEngine.EmbeddedContentProvider?,
        selection: SelectionPaint? = nil,
        controlSelectionPalette: SelectionPalette = .fallback,
        transparent: Bool = false,
        observesGeometry: Bool = false,
        recording: ScrollSnapshot.Recording? = nil,
        hasStackSpace: (() -> Bool)? = nil,
        reportLowStack: ((String) -> Void)? = nil
    ) -> LayoutResult {
        sticky?.update(scroll: stickyScroll ?? scroll)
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
            recording: recording,
            hasStackSpace: hasStackSpace,
            reportLowStack: reportLowStack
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
    private let hasStackSpaceOverride: (() -> Bool)?
    private let reportLowStack: ((String) -> Void)?
    private var reportedLowStack = false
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
    /// Parts of the painted lines that wait for the box of their inline stacking context.
    private var inlineLayers: [ObjectIdentifier: InlineLayer] = [:]
    /// Whether an element filters its backdrop.
    private var readsBackdrop = false
    /// The root element, if its effects also apply to the canvas background.
    private let canvasGroup: Box?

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
        recording: ScrollSnapshot.Recording?,
        hasStackSpace: (() -> Bool)? = nil,
        reportLowStack: ((String) -> Void)? = nil
    ) {
        self.engine = engine
        self.root = root
        self.scroll = scroll
        self.candidates = candidates
        self.recording = recording
        self.hasStackSpaceOverride = hasStackSpace
        self.reportLowStack = reportLowStack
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
        // Fixed and sticky boxes do not follow the document translation. Selection
        // and full-page captures can also change what a line paints.
        let canReuse =
            !engine.hasFixedBoxes && engine.sticky?.followsPage != true && selection == nil
            && canvasHeight == nil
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
        canvasGroup = html.flatMap { $0.isCanvasGroup ? $0 : nil }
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
        if !transparent { result.displayList.commands.append(.fill(canvas, canvasBaseColor(), radius: 0)) }
        if canvasGroup == nil { paintCanvasBackground() }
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

    /// CSS Color Adjustment 1 §2.2: the root element's used `color-scheme`
    /// selects the light or dark system `Canvas` background color.
    private func canvasBaseColor() -> Color {
        let schemes = splitWhitespace(html?["color-scheme"] ?? "").map(ColorSchemeKeyword.init)
        let isDark = schemes.contains(.dark) && (engine.sheet.prefersDark || !schemes.contains(.light))
        return isDark
            ? Color(Float(0x12) / 255, Float(0x12) / 255, Float(0x12) / 255, 1)
            : Color(repeating: 1)
    }

    private func paintCanvasBackground() {
        guard let source = canvasSource, let html else { return }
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

    private struct ClipState {
        let hit: HitClip
        let fixed: HitClip
        let absolute: HitClip
        let overflowCommands: [DrawCommand]
        let absoluteCommands: [DrawCommand]
        let fixedCommands: [DrawCommand]

        static func root(canvas: CGRect) -> Self {
            let clip = HitClip(bounds: canvas)
            return Self(
                hit: clip,
                fixed: clip,
                absolute: clip,
                overflowCommands: [],
                absoluteCommands: [],
                fixedCommands: []
            )
        }

        /// The clips of the in-flow children of a box. CSS 2.1 §11.1.1: overflow clips a positioned
        /// descendant only when its containing block is at or inside the clipping box.
        func inside(
            _ box: Box,
            containsFixed: Bool,
            content: HitClip,
            commands: [DrawCommand],
            path: BoxClip?,
            restartsOrder: Bool
        ) -> Self {
            let containsAbsolute = containsFixed || box.positioning != .static
            return Self(
                hit: content,
                fixed: containsFixed
                    ? content : fixed.intersecting(path),
                absolute: containsAbsolute ? content : absolute,
                overflowCommands: commands,
                absoluteCommands: containsAbsolute ? commands : restartsOrder ? [] : absoluteCommands,
                fixedCommands: containsFixed ? commands : restartsOrder ? [] : fixedCommands
            )
        }

        /// The clips of a child, which belong to its containing block.
        func applying(to child: Box) -> Self {
            guard child.outOfFlow else { return self }
            let isFixed = child.positioning == .fixed
            let clip = isFixed ? fixed : absolute
            let commands = isFixed ? fixedCommands : absoluteCommands
            return Self(
                hit: clip,
                fixed: fixed,
                absolute: clip,
                overflowCommands: commands,
                absoluteCommands: commands,
                fixedCommands: fixedCommands
            )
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

    private final class VisitContext {
        let clips: ClipState
        let transform3D: Transform3DState
        let observationParent: ObjectIdentifier?
        let enclosingPort: ScrollPort?
        let inheritedVisibility: Visibility
        let ancestorTextVisible: Bool
        let flow: FlowPaint?
        let fixedBackgroundArea: CGRect?

        init(
            clips: ClipState,
            transform3D: Transform3DState,
            observationParent: ObjectIdentifier?,
            enclosingPort: ScrollPort?,
            inheritedVisibility: Visibility,
            ancestorTextVisible: Bool,
            flow: FlowPaint?,
            fixedBackgroundArea: CGRect? = nil
        ) {
            self.clips = clips
            self.transform3D = transform3D
            self.observationParent = observationParent
            self.enclosingPort = enclosingPort
            self.inheritedVisibility = inheritedVisibility
            self.ancestorTextVisible = ancestorTextVisible
            self.flow = flow
            self.fixedBackgroundArea = fixedBackgroundArea
        }

        static func root(canvas: CGRect) -> VisitContext {
            VisitContext(
                clips: .root(canvas: canvas),
                transform3D: .root,
                observationParent: nil,
                enclosingPort: nil,
                inheritedVisibility: .visible,
                ancestorTextVisible: true,
                flow: nil
            )
        }
    }

    private final class VisitFrame {
        let box: Box
        let context: VisitContext
        let rect: CGRect
        let bounds: CGRect
        let scrolledOrigin: CGPoint
        let origin: CGPoint
        let space: PaintSpace
        let paintViewport: CGRect
        let port: ScrollPort?
        let visibility: Visibility
        let textVisible: Bool
        let isHidden: Bool
        let enteredFixed: Bool
        let opens3DContext: Bool
        let clears3DPlaneOnExit: Bool
        let ownPlaneHidden: Bool
        let planeTransform: Transform3D
        let planeClipDepth: Int
        let childInTransform: Bool
        let childTransform3D: Transform3DState
        let childParent: ObjectIdentifier?
        let hitClip: HitClip
        let pageClip: BoxClip?
        let containsFixed: Bool
        let clip: Bool
        let clips: [DrawCommand]
        let innerClips: ClipState
        let positioned: PositionedOrder.Context?
        let background: PaintMark?
        let flow: FlowPaint?
        let effects: GroupEffects?
        let clipPath: BoxClip?
        let clipsDirectly: Bool
        let start: Int
        let filterStart: Int
        let imageStart: Int
        let scrollLayer: CGRect?
        let target: BoxPaintTarget
        let ellipsized: EllipsizedContent?
        let fixedBackgroundArea: CGRect?

        init(
            box: Box,
            context: VisitContext,
            rect: CGRect,
            bounds: CGRect,
            scrolledOrigin: CGPoint,
            origin: CGPoint,
            space: PaintSpace,
            paintViewport: CGRect,
            port: ScrollPort?,
            visibility: Visibility,
            textVisible: Bool,
            isHidden: Bool,
            enteredFixed: Bool,
            opens3DContext: Bool,
            clears3DPlaneOnExit: Bool,
            ownPlaneHidden: Bool,
            planeTransform: Transform3D,
            planeClipDepth: Int,
            childInTransform: Bool,
            childTransform3D: Transform3DState,
            childParent: ObjectIdentifier?,
            hitClip: HitClip,
            pageClip: BoxClip?,
            containsFixed: Bool,
            clip: Bool,
            clips: [DrawCommand],
            innerClips: ClipState,
            positioned: PositionedOrder.Context?,
            background: PaintMark?,
            flow: FlowPaint?,
            effects: GroupEffects?,
            clipPath: BoxClip?,
            clipsDirectly: Bool,
            start: Int,
            filterStart: Int,
            imageStart: Int,
            scrollLayer: CGRect?,
            target: BoxPaintTarget,
            ellipsized: EllipsizedContent?,
            fixedBackgroundArea: CGRect?
        ) {
            self.box = box
            self.context = context
            self.rect = rect
            self.bounds = bounds
            self.scrolledOrigin = scrolledOrigin
            self.origin = origin
            self.space = space
            self.paintViewport = paintViewport
            self.port = port
            self.visibility = visibility
            self.textVisible = textVisible
            self.isHidden = isHidden
            self.enteredFixed = enteredFixed
            self.opens3DContext = opens3DContext
            self.clears3DPlaneOnExit = clears3DPlaneOnExit
            self.ownPlaneHidden = ownPlaneHidden
            self.planeTransform = planeTransform
            self.planeClipDepth = planeClipDepth
            self.childInTransform = childInTransform
            self.childTransform3D = childTransform3D
            self.childParent = childParent
            self.hitClip = hitClip
            self.pageClip = pageClip
            self.containsFixed = containsFixed
            self.clip = clip
            self.clips = clips
            self.innerClips = innerClips
            self.positioned = positioned
            self.background = background
            self.flow = flow
            self.effects = effects
            self.clipPath = clipPath
            self.clipsDirectly = clipsDirectly
            self.start = start
            self.filterStart = filterStart
            self.imageStart = imageStart
            self.scrollLayer = scrollLayer
            self.target = target
            self.ellipsized = ellipsized
            self.fixedBackgroundArea = fixedBackgroundArea
        }
    }

    private struct PreparedChild {
        let box: Box
        let point: CGPoint
        let space: PaintSpace
        let context: VisitContext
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
        let isHidden: Bool
        let skipHits: Bool
    }

    private func reportLowStackOnce() {
        guard !reportedLowStack else { return }
        reportedLowStack = true
        result.stoppedForLowStack = true
        let message = "Layout: PaintPass.visit stopped early because the thread stack is low"
        if let reportLowStack {
            reportLowStack(message)
        } else {
            Darwin.fputs(message + "\n", stderr)
            Darwin.fflush(stderr)
        }
    }

    private func visit(
        _ box: Box,
        at point: CGPoint,
        in parent: PaintSpace,
        context: VisitContext
    ) {
        guard recording?.supported != false else { return }
        guard hasStackSpaceOverride?() ?? stack.hasSpace else {
            reportLowStackOnce()
            return
        }
        guard let frame = enterVisit(box, at: point, in: parent, context: context) else { return }
        if frame.clip, let clipCommand = frame.clips.last {
            if frame.box.hasCaptions {
                visitChildren(of: frame, outsideClip: true) { paintChild($0, in: frame, bandChecked: $1) }
            }
            result.displayList.commands.append(clipCommand)
        }
        let skipsContents = frame.box.skipsContents
        if !skipsContents && !frame.isHidden {
            paintTableBorders(
                of: frame.box,
                at: frame.scrolledOrigin,
                in: frame.space,
                viewport: frame.paintViewport,
                visibility: frame.visibility,
                inTransform: frame.childInTransform
            )
        }
        let contentStart = result.displayList.commands.count

        // Flex and grid items ignore float. In normal flow, let ordinary
        // blocks share the queues, keeping clips and effects self-contained.
        let layers = skipsContents ? nil : (frame.flow ?? flowPaint(of: frame.box))
        if !skipsContents {
            if let layers {
                if hasInlineContent(frame.box) {
                    layers.inline.append { self.paintContents(of: frame) }
                }
                visitChildren(of: frame, outsideClip: false) { child, bandChecked in
                    if order?.deferred.contains(ObjectIdentifier(child)) == true {
                        paintChild(child, in: frame, bandChecked: bandChecked)
                    } else if engine.floatSide(of: child) != nil {
                        layers.floats.append { self.paintChild(child, in: frame, bandChecked: bandChecked) }
                    } else if child.displayKind == .inline || child.displayKind.isInlinePrefixed {
                        layers.inline.append { self.paintChild(child, in: frame, bandChecked: bandChecked) }
                    } else if child.displayKind != .block || child.clipsContents || child.hasTransformEffect
                        || child.isReplaced && child.hasBorderRadius
                    {
                        paintChild(child, in: frame, bandChecked: bandChecked)
                    } else {
                        paintChild(child, in: frame, flow: layers, bandChecked: bandChecked)
                    }
                }
                if frame.flow == nil { layers.finish() }
            } else {
                paintContents(of: frame)
                visitChildren(of: frame, outsideClip: false) { child, bandChecked in
                    paintChild(child, in: frame, bandChecked: bandChecked)
                }
            }
        }
        if let scrollLayer = frame.scrollLayer, !scrollLayer.isEmpty {
            result.displayList.commands.isolateScrollingText(from: contentStart, in: scrollLayer)
        }
        if frame.clip { result.displayList.commands.append(.restore) }
        if !frame.isHidden, frame.box.isScrollContainer,
            frame.bounds.intersects(frame.paintViewport)
        {
            let paddingBox = frame.bounds.inset(by: frame.box.border)
            let scrollbarCommands = Scrollbar.drawCommands(
                for: frame.box,
                in: paddingBox,
                style: engine.scrollbarStyle,
                scale: scale
            )
            if !scrollbarCommands.isEmpty {
                result.displayList.commands.append(contentsOf: scrollbarCommands)
            }
        }
        if !frame.isHidden, frame.box.allowsResize,
            let grip = frame.box.resizeHandleRect(in: frame.bounds),
            frame.bounds.intersects(frame.paintViewport)
        {
            result.displayList.commands.append(
                contentsOf: ResizeHandle.drawCommands(
                    in: grip.snapped(to: scale),
                    corner: frame.box.resizeCorner,
                    isDark: frame.box.usesDarkControlScheme
                )
            )
        }
        if collecting, frame.port == nil, layers == nil, frame.effects == nil {
            recordBand(frame.box, rect: frame.rect, origin: frame.origin)
        }
        if let positioned = frame.positioned, !deferred.isEmpty {
            // An auto-level ancestor can enqueue further entries in this order.
            for id in positioned.front { deferred.removeValue(forKey: id)?() }
            if let background = frame.background {
                // The negative levels come last, once all their ancestors have been visited.
                // Then their commands and hit regions move beneath the in-flow content.
                let end = paintMark
                for id in positioned.behind { deferred.removeValue(forKey: id)?() }
                movePaint(since: end, behind: background)
            }
        }
        leaveVisit(frame)
    }

    // These steps do not recurse. Their temporary values stay out of the stack frame of `visit`,
    // which limits how deep boxes and embedded documents can nest.

    private func enterVisit(
        _ box: Box,
        at point: CGPoint,
        in parent: PaintSpace,
        context: VisitContext
    ) -> VisitFrame? {
        let inheritedClip = context.clips.hit
        let observationParent = context.observationParent
        let enclosingPort = context.enclosingPort
        let inheritedVisibility = context.inheritedVisibility
        let ancestorTextVisible = context.ancestorTextVisible
        let inheritedFlow = context.flow
        let parentPerspective = context.transform3D.parentPerspective
        let in3DContext = context.transform3D.in3DContext
        let space = parent.translated(by: box)
        let local = box.positionedFrame(
            at: point,
            parentSize:
                box.node.parent.flatMap { result.frames[ObjectIdentifier($0)]?.size } ?? engine.viewport
        )
        let rect = space.map(local)
        if let recording, !recording.accepts(box, rect: rect) { return nil }
        let enteredFixed = (box.isViewportFixed || box.isTopLayer) && recording?.inFixedLayer == false
        if enteredFixed { recording?.inFixedLayer = true }
        var committed = false
        defer { if !committed && enteredFixed { recording?.inFixedLayer = false } }
        let bounds = space.snapped(local)
        let port =
            box.isScrollContainer
                && (box.scrollableExtent != .zero || box.containsOverscroll != (false, false))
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
        let visibilityRaw = box["visibility"]
        let visibility = visibilityRaw.isEmpty ? inheritedVisibility : Visibility(visibilityRaw)
        if retained == nil, !box.isGenerated {
            interactions.record(
                box.node,
                bounds: rect,
                usesOwnBounds: box.displayKind != .inline,
                cursor: cursor,
                pointerEvents: pointerEvents,
                visibility: visibilityRaw.isEmpty ? context.inheritedVisibility.rawKeyword : visibilityRaw
            )
        }
        let clipPath = box.clipPath(in: local)
        let pageClip = clipPath.map { $0.offset(by: space.map(.zero).origin) }
        let observe = observesGeometry && retained == nil && !box.isGenerated
        if observe { result.ancestorClips.record(box, parent: observationParent, path: pageClip?.bounds) }
        let isHidden = visibility.isHidden
        if isHidden && box.isCollapsedTrack || box.isInCollapsedTrack { return nil }
        if isHidden, !inheritedVisibility.isHidden, !engine.hasVisibleDescendant(box) {
            return nil
        }
        // Enter every parent before its ordinary and deferred descendants.
        if collecting, !box.children.isEmpty { parents.append(box) }
        if !isHidden { recordListBox(box, rect: rect) }
        let effects = groupEffects(
            of: box,
            local: local,
            bounds: bounds,
            in: space,
            parentPerspective: parentPerspective,
            clipPath: pageClip,
            isHidden: isHidden
        )
        let boxTransform = effects?.currentTransform ?? .identity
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
        if !ownPlaneHidden
            && (opens3DContext || clears3DPlaneOnExit || (in3DContext && interactions.needsActive3DPlane))
        {
            interactions.set3DPlane(transform: planeTransform, clipDepth: planeClipDepth)
        }

        let hitClip = ownHitBase.intersecting(pageClip)
        let radii = box.cornerRadii(in: rect.size)
        // CSSOM View §5. A hit resolves to the element associated with the box. For the box of
        // a pseudo-element that is the element it originates from.
        if let hitTarget = box.isGenerated ? box.node.parent : box.node, !ownPlaneHidden, !isHidden {
            interactions.recordHit(
                hitTarget,
                bounds: rect,
                clippingTo: hitClip,
                radii: radii,
                cursor: cursor,
                pointerEvents: pointerEvents,
                pseudoElement: box.pseudoElement
            )
        }
        let start = result.displayList.commands.count
        // Other shapes clip the surface of the group.
        let clipsDirectly = clipPath != nil && clipPath?.path == nil && effects?.clipShape == nil
        if let clipPath, clipsDirectly { append(clipPath, in: space) }
        let filterStart = result.displayList.commands.count
        let imageStart = recording?.uncachedImages.count ?? 0
        let paintViewport = childInTransform ? .infinite : canvas
        var scrollLayer: CGRect?
        let textVisible = ancestorTextVisible && canShow(effects)
        // While selecting or scrolling horizontally, expose the original
        // line, including the part normally covered by the ellipsis.
        let ellipsized = box.ellipsized.flatMap { content in
            box.scrollOffset.x == 0 && selection?.containsText(in: box) != true ? content : nil
        }
        if let ellipsized { elidedAtomics.formUnion(ellipsized.hidden) }
        if box === canvasGroup { paintCanvasBackground() }
        let ownFixedBackgroundArea =
            box.establishesFixedContainingBlock
            ? space.snapped(local.inset(by: box.border))
            : context.fixedBackgroundArea
        if !isHidden {
            paintBoxDecorations(
                box,
                local: local,
                bounds: bounds,
                radii: radii,
                in: space,
                viewport: paintViewport,
                fixedArea: ownFixedBackgroundArea
            )
        }
        let content = box.contentBox(in: local)
        if !isHidden { recordEmbeddedViewport(box, rect: space.map(content)) }
        let scrolled = box.scrolledContent(in: local)
        let origin = space.map(scrolled).origin
        let clip =
            (box.clipsContents && !box.propagatesOverflowToViewport) || box.clipsCollapsedSpan
            || box.isReplaced && radii != .zero
        let positioned = order?.contexts[ObjectIdentifier(box)]
        let background = positioned?.behind.isEmpty == false ? paintMark : nil
        let flow = positioned == nil ? inheritedFlow : nil
        var clips = positioned == nil ? context.clips.overflowCommands : []
        let contentClip =
            clip
            ? clipContents(
                of: box,
                local: local,
                content: content,
                radii: radii,
                space: space,
                port: port,
                hitClip: hitClip,
                observe: observe,
                clips: &clips,
                scrollLayer: &scrollLayer
            ) : hitClip
        let containsFixed =
            (engine.hasAbsoluteBoxes || engine.hasFixedBoxes) && box.establishesFixedContainingBlock
        let innerClips = context.clips.inside(
            box,
            containsFixed: containsFixed,
            content: contentClip,
            commands: clips,
            path: pageClip,
            restartsOrder: positioned != nil
        )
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
            isHidden: isHidden,
            skipHits: ownPlaneHidden
        )
        committed = true
        return VisitFrame(
            box: box,
            context: context,
            rect: rect,
            bounds: bounds,
            scrolledOrigin: scrolled.origin,
            origin: origin,
            space: space,
            paintViewport: paintViewport,
            port: port,
            visibility: visibility,
            textVisible: textVisible,
            isHidden: isHidden,
            enteredFixed: enteredFixed,
            opens3DContext: opens3DContext,
            clears3DPlaneOnExit: clears3DPlaneOnExit,
            ownPlaneHidden: ownPlaneHidden,
            planeTransform: planeTransform,
            planeClipDepth: planeClipDepth,
            childInTransform: childInTransform,
            childTransform3D: childTransform3D,
            childParent: childParent,
            hitClip: hitClip,
            pageClip: pageClip,
            containsFixed: containsFixed,
            clip: clip,
            clips: clips,
            innerClips: innerClips,
            positioned: positioned,
            background: background,
            flow: flow,
            effects: effects,
            clipPath: clipPath,
            clipsDirectly: clipsDirectly,
            start: start,
            filterStart: filterStart,
            imageStart: imageStart,
            scrollLayer: scrollLayer,
            target: target,
            ellipsized: ellipsized,
            fixedBackgroundArea: ownFixedBackgroundArea
        )
    }

    private func paintContents(of frame: VisitFrame) {
        if !frame.ownPlaneHidden
            && (frame.context.transform3D.in3DContext || frame.effects?.preserves3D == true)
            && interactions.needsActive3DPlane
        {
            interactions.set3DPlane(transform: frame.planeTransform, clipDepth: frame.planeClipDepth)
        }
        paintBoxContents(
            frame.target,
            port: frame.port,
            textVisible: frame.textVisible,
            ellipsized: frame.ellipsized
        )
    }

    private func prepareChild(
        _ child: Box,
        in frame: VisitFrame,
        flow: FlowPaint?,
        bandChecked: Bool
    ) -> PreparedChild? {
        if child.isTopLayer { return nil }
        let fixed = child.isViewportFixed
        let id = ObjectIdentifier(child)
        if !frame.childInTransform, !bandChecked, retained?.bands[id]?.misses(visible) == true { return nil }
        let delayed = order?.deferred.contains(id) == true
        let childClips =
            frame.clip && child.escapesTableClip
            ? frame.context.clips.inside(
                frame.box,
                containsFixed: frame.containsFixed,
                content: frame.hitClip,
                commands: Array(frame.clips.dropLast()),
                path: frame.pageClip,
                restartsOrder: frame.positioned != nil
            ) : frame.innerClips
        let childContext = self.childContext(
            for: child,
            in: childClips,
            transform3D: frame.childTransform3D,
            observationParent: frame.childParent,
            port: frame.port,
            visibility: frame.visibility,
            textVisible: frame.textVisible,
            flow: delayed ? nil : flow,
            fixedBackgroundArea: frame.fixedBackgroundArea
        )
        let point = fixed ? .zero : child.attachmentOrigin(frame.scrolledOrigin)
        let space = fixed ? viewportSpace : frame.space
        if delayed {
            // Overflow clips have been restored by the positioned phase.
            // Replay only clips that enclose the descendant's containing block.
            let replayClips = childContext.clips.overflowCommands
            deferred[id] = {
                if !replayClips.isEmpty {
                    self.result.displayList.commands.append(contentsOf: replayClips)
                }
                self.visit(child, at: point, in: space, context: childContext)
                if !replayClips.isEmpty {
                    for _ in replayClips { self.result.displayList.commands.append(.restore) }
                }
            }
            return nil
        }
        return PreparedChild(box: child, point: point, space: space, context: childContext)
    }

    private func paintChild(
        _ child: Box,
        in frame: VisitFrame,
        flow: FlowPaint? = nil,
        bandChecked: Bool = false
    ) {
        guard let next = prepareChild(child, in: frame, flow: flow, bandChecked: bandChecked) else {
            return
        }
        visit(next.box, at: next.point, in: next.space, context: next.context)
    }

    /// Captions outside the clip of their table paint before it opens.
    private func visitChildren(
        of frame: VisitFrame,
        outsideClip: Bool,
        _ body: (Box, Bool) -> Void
    ) {
        visitChildren(of: frame.box, inTransform: frame.childInTransform) { child, bandChecked in
            if (frame.clip && child.escapesTableClip) == outsideClip { body(child, bandChecked) }
        }
    }

    private func leaveVisit(_ frame: VisitFrame) {
        if !frame.isHidden {
            paintOutline(of: frame.box, bounds: frame.bounds, viewport: frame.paintViewport)
        }
        finishEffects(frame)
        if frame.opens3DContext {
            interactions.end3DContext()
        } else if frame.clears3DPlaneOnExit {
            interactions.clearActive3DPlane()
        }
        if frame.enteredFixed { recording?.inFixedLayer = false }
    }

    private func finishEffects(_ frame: VisitFrame) {
        let box = frame.box
        let start = frame.start
        let filterStart = frame.filterStart
        let imageStart = frame.imageStart
        let inTransform = frame.context.transform3D.inTransform
        let in3DContext = frame.context.transform3D.in3DContext
        var effects = frame.effects
        var clipsDirectly = frame.clipsDirectly
        if readsBackdrop, box.limitsBackdrop,
            result.displayList.commands[start...].contains(where: \.readsBackdrop)
        {
            // The filters of the descendants must not see past a surface with these effects.
            var limited = effects ?? GroupEffects(opacity: 1)
            limited.limitsBackdrop = true
            if clipsDirectly, limited.filters.isEmpty,
                case .clip(let rect, let radii) = result.displayList.commands[start]
            {
                result.displayList.commands.remove(at: start)
                limited.clipShape = ClipShape(path: radii.path(in: rect), evenOdd: false)
                clipsDirectly = false
            }
            effects = limited
        }
        // Elision affects only paint. Preserve all child geometry and
        // hit regions, including those behind the marker.
        if !elidedAtomics.isEmpty, elidedAtomics.contains(ObjectIdentifier(box)) {
            result.displayList.commands.removeSubrange(start...)
        } else if let effects {
            if let recording {
                // Scrolling changes the pixels behind the element.
                if effects.backdrop != nil { recording.supported = false }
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
            if clipsDirectly, !effects.filters.isEmpty {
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
                        recording: recording,
                        referenceBounds: frame.bounds
                    )
                    result.displayList.commands.append(.restore)
                    var outerEffects = effects
                    outerEffects.filters = []
                    let needsOuterGroup =
                        in3DContext
                        || outerEffects.opacity < 1
                        || outerEffects.opacityEffect != nil
                        || outerEffects.mask != nil
                        || outerEffects.blendMode != .normal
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
                if clipsDirectly { result.displayList.commands.append(.restore) }
                result.displayList.commands.isolate(
                    effects,
                    from: start,
                    clippedTo: inTransform ? .infinite : canvas,
                    in3DContext: in3DContext,
                    recording: recording,
                    referenceBounds: frame.bounds
                )
            }
        } else if clipsDirectly {
            result.displayList.commands.append(.restore)
        }
        recording?.record(
            box,
            commands: start..<result.displayList.commands.count,
            isolated: effects != nil || frame.clipPath != nil || frame.scrollLayer != nil
                || box.ellipsized != nil
        )
    }

    private func groupEffects(
        of box: Box,
        local: CGRect,
        bounds: CGRect,
        in space: PaintSpace,
        parentPerspective: Transform3D?,
        clipPath: BoxClip?,
        isHidden: Bool
    ) -> GroupEffects? {
        let effects = engine.groupEffects(
            for: box,
            rect: local,
            space: space,
            parentPerspective: parentPerspective,
            clipPath: clipPath,
            isolates: order?.isolated.contains(ObjectIdentifier(box)) == true,
            backdrop: isHidden ? nil : box.backdropFilter(at: bounds, in: local, space: space),
            recording: recording
        )
        if effects?.backdrop != nil { readsBackdrop = true }
        return effects
    }

    /// New queues for a box that contains floats, unless its items ignore them.
    private func flowPaint(of box: Box) -> FlowPaint? {
        guard !box.isFlex, !box.isGrid,
            box.children.contains(where: { engine.floatSide(of: $0) != nil && !$0.outOfFlow })
        else { return nil }
        return FlowPaint()
    }

    private func hasInlineContent(_ box: Box) -> Bool {
        !box.lines.isEmpty || !box.interactionFragments.isEmpty || box.isReplaced || box.select != nil
            || box.usesNativeRange || box.isFileInput || box.usesNativeColor
            || inlineLayers[ObjectIdentifier(box.node)] != nil
    }

    private func childContext(
        for child: Box,
        in clips: ClipState,
        transform3D: Transform3DState,
        observationParent: ObjectIdentifier?,
        port: ScrollPort?,
        visibility: Visibility,
        textVisible: Bool,
        flow: FlowPaint?,
        fixedBackgroundArea: CGRect?
    ) -> VisitContext {
        let fixed = child.isViewportFixed
        var port = fixed ? nil : port
        while let scroller = port, child.bypasses(scroller.box) { port = scroller.parent }
        return VisitContext(
            clips: clips.applying(to: child),
            transform3D: fixed ? .root : transform3D,
            observationParent: observationParent,
            enclosingPort: port,
            inheritedVisibility: visibility,
            ancestorTextVisible: textVisible,
            flow: flow,
            fixedBackgroundArea: fixed ? nil : fixedBackgroundArea
        )
    }

    /// The background, borders and shadows, unless they are below the collapsed borders of the table.
    private func paintBoxDecorations(
        _ box: Box,
        local: CGRect,
        bounds: CGRect,
        radii: CornerRadii,
        in space: PaintSpace,
        viewport: CGRect,
        fixedArea: CGRect? = nil
    ) {
        guard !space.map(local).isEmpty,
            !box.hidesEmptyTableCell,
            box.collapsedBorder == nil || !cellsBelowBorders.contains(ObjectIdentifier(box))
        else { return }
        let grid = box.tableGridFrame(in: local)
        paintDecorations(
            box,
            local: grid ?? local,
            bounds: grid.map(space.snapped) ?? bounds,
            radii: grid.map { box.cornerRadii(in: $0.size) } ?? radii,
            in: space,
            viewport: viewport,
            // The borders of the table are below this cell and must stay visible around it.
            insideBorders: box.isTableCell && box.collapsedBorder != nil,
            fixedArea: fixedArea
        )
    }

    private func recordEmbeddedViewport(_ box: Box, rect: CGRect) {
        guard box.embedsDocument, !box.isGenerated else { return }
        let id = ObjectIdentifier(box.node)
        result.embeddedViewports[id] = rect
        result.embeddedViewportOrder.append(id)
    }

    /// The collapsed borders of a table, above the backgrounds of its cells.
    private func paintTableBorders(
        of box: Box,
        at point: CGPoint,
        in space: PaintSpace,
        viewport: CGRect,
        visibility: Visibility,
        inTransform: Bool
    ) {
        guard let borders = box.tableState?.borders else { return }
        paintCellBackgrounds(
            of: box,
            at: point,
            in: space,
            viewport: viewport,
            visibility: visibility,
            inTransform: inTransform
        )
        borders.paint(
            at: point,
            in: space,
            viewport: viewport,
            scale: scale,
            table: box,
            commands: &result.displayList.commands
        )
    }

    private func recordListBox(_ box: Box, rect: CGRect) {
        guard box.select != nil, box.node.isListBox else { return }
        result.listBoxes.append(ListBoxSnapshot(box, rect: rect))
    }

    private func recordBand(_ box: Box, rect: CGRect, origin: CGPoint) {
        guard var band = ScrollGeometry.Band(box: box, rect: rect, origin: origin) else { return }
        if let layer = inlineLayers[ObjectIdentifier(box.node)], !band.include(layer) { return }
        bands[ObjectIdentifier(box)] = band
    }

    private func canShow(_ effects: GroupEffects?) -> Bool { effects?.isAlwaysTransparent != true }

    /// Adds the command that clips to the overflow edge of a box, and returns the clip for hits on its
    /// contents. `visit` runs the command once the parts outside that edge are painted.
    private func clipContents(
        of box: Box,
        local: CGRect,
        content: CGRect,
        radii: CornerRadii,
        space: PaintSpace,
        port: ScrollPort?,
        hitClip: HitClip,
        observe: Bool,
        clips: inout [DrawCommand],
        scrollLayer: inout CGRect?
    ) -> HitClip {
        let tableGrid = box.tableGridFrame(in: local)
        let grid = tableGrid ?? local
        let radii = tableGrid.map { box.cornerRadii(in: $0.size) } ?? radii
        let area =
            if box.isReplaced {
                content
            } else if box.clipsCollapsedSpan {
                box.overflowClip(in: local).intersection(local.inset(by: box.border))
            } else {
                box.overflowClip(in: local)
            }
        let innerRadii =
            box.clipsCollapsedSpan || box.overflow.clipsX == box.overflow.clipsY
            ? radii.inset(from: grid, to: area) : .zero
        let snapped = space.snapped(area)
        let command = DrawCommand.clip(snapped, radii: innerRadii)
        if let port, port.box === box, port.hasScrollableOverflow, box.backgroundColor?.w != 1 {
            // The renderer clips to its destination after any ancestor
            // rotation has brought offscreen content into view.
            scrollLayer = snapped
        }
        clips.append(command)
        let rect = space.map(area)
        if observe { result.ancestorClips.recordOverflow(box, bounds: rect, frame: space.map(grid)) }
        return hitClip.intersecting(rect, radii: innerRadii)
    }

    private func append(_ clipPath: BoxClip, in space: PaintSpace) {
        guard case .rounded(let radii, let isEllipse) = clipPath.outline else { return }
        guard !clipPath.bounds.isEmpty else {
            result.displayList.commands.append(.clip(.zero, radii: .zero))
            return
        }
        let edges = isEllipse ? space.map(clipPath.bounds) : space.snapped(clipPath.bounds)
        result.displayList.commands.append(.clip(edges, radii: radii.fitted(to: edges.size)))
    }

    private static let supportedOutlineStyles: Set<String> = [
        "none", "solid", "dotted", "dashed", "double", "groove", "ridge", "inset", "outset", "auto",
    ]

    private func paintOutline(of box: Box, bounds: CGRect, viewport: CGRect) {
        guard let style = box.style["outline-style"]?.lowercased(),
            Self.supportedOutlineStyles.contains(style)
        else { return }
        result.overridesNativeFocus.insert(ObjectIdentifier(box.node))
        guard style != "none" else { return }
        box.paintOutline(
            in: interactions.outlineRects(for: box, bounds: bounds),
            scale: scale,
            viewport: viewport,
            commands: &result.displayList.commands
        )
    }

    private struct PaintMark {
        let commands: Int
        let viewports: Int
        let hits: InteractionGeometry.Mark
    }

    private var paintMark: PaintMark {
        PaintMark(
            commands: result.displayList.commands.count,
            viewports: result.embeddedViewportOrder.count,
            hits: interactions.mark
        )
    }

    private func movePaint(since end: PaintMark, behind start: PaintMark) {
        recording?.moveCommands(
            from: end.commands..<result.displayList.commands.count,
            to: start.commands
        )
        result.displayList.commands.moveTail(from: end.commands, to: start.commands)
        result.embeddedViewportOrder.moveTail(from: end.viewports, to: start.viewports)
        interactions.moveHits(since: end.hits, behind: start.hits)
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
        if collecting, box.children.count > 1 {
            orderedChildren[ObjectIdentifier(box)] = box.children
        }
        for child in box.children { body(child, false) }
    }

    /// CSS 2.2 Appendix E.2, step 4. All cell backgrounds are below the collapsed borders, which are
    /// below the contents of the cells. Parts of the table with a layer of their own paint later.
    private func paintCellBackgrounds(
        of box: Box,
        at point: CGPoint,
        in space: PaintSpace,
        viewport: CGRect,
        visibility inherited: Visibility,
        inTransform: Bool
    ) {
        visitChildren(of: box, inTransform: inTransform) { child, bandChecked in
            guard child.isTableCell || child.isTableTrack, !child.leavesTableLayer else { return }
            let id = ObjectIdentifier(child)
            if !inTransform, !bandChecked, retained?.bands[id]?.misses(visible) == true { return }
            let visibility = child["visibility"].isEmpty ? inherited : child.visibilityKind
            // A hidden row can have visible cells; collapsed tracks always hide their cells.
            if child.isInCollapsedTrack
                || visibility.isHidden && (child.isTableCell || child.isCollapsedTrack)
            {
                return
            }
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
        insideBorders: Bool = false,
        fixedArea: CGRect? = nil
    ) {
        let legendLayout = box.legendLayout
        let topInset = legendLayout?.borderTopInset ?? 0
        let local =
            topInset > 0
            ? CGRect(
                x: local.minX,
                y: local.minY + topInset,
                width: local.width,
                height: max(0, local.height - topInset)
            )
            : local
        let bounds = topInset > 0 ? space.snapped(local) : bounds
        let radii = topInset > 0 ? box.cornerRadii(in: local.size) : radii

        let shadows = box.shadows(in: bounds, radii: radii)
        for var shadow in shadows where !shadow.inset {
            let margin = shadow.blur * 1.5
            if shadow.silhouette.insetBy(dx: -margin, dy: -margin).intersects(viewport) {
                shadow.coveredByOpaqueBackground =
                    shadow.blur == 0 && shadow.spread > 0 && box !== canvasSource
                    && box.border.horizontal == 0 && box.border.vertical == 0
                    && (box["background-clip"].isEmpty
                        || (!box["background-clip"].contains(",")
                            && BackgroundBox(box["background-clip"], default: .paddingBox) == .borderBox))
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
                fixedArea: fixedArea,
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
                fixedArea: fixedArea,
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
            if let legendLayout, legendLayout.borderTopWidth > 0,
                legendLayout.notchMaxX > legendLayout.notchMinX
            {
                let notch = CGRect(
                    x: bounds.minX + legendLayout.notchMinX,
                    y: bounds.minY - 1,
                    width: legendLayout.notchMaxX - legendLayout.notchMinX,
                    height: legendLayout.borderTopWidth + 1
                )
                result.displayList.commands.append(.clipOut(notch, radii: .zero))
                box.paintBorder(
                    in: bounds,
                    radii: radii,
                    viewport: viewport,
                    scale: scale,
                    images: engine.images,
                    commands: &result.displayList.commands
                )
                result.displayList.commands.append(.restore)
            } else {
                box.paintBorder(
                    in: bounds,
                    radii: radii,
                    viewport: viewport,
                    scale: scale,
                    images: engine.images,
                    commands: &result.displayList.commands
                )
            }
        }
        if !box.columnRules.isEmpty {
            box.paintColumnRules(
                in: box.contentBox(in: bounds),
                viewport: viewport,
                scale: scale,
                commands: &result.displayList.commands
            )
        }
        if !box.framesetRules.isEmpty {
            box.paintFramesetRules(
                in: box.contentBox(in: bounds),
                viewport: viewport,
                commands: &result.displayList.commands
            )
        }
        if let type = box.nativeCheckable {
            box.paintCheckable(type, in: bounds, commands: &result.displayList.commands)
        }
        if case .shape(let shape) = box.markerContent {
            box.paintMarker(shape, in: bounds, commands: &result.displayList.commands)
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
        if box.node.isRangeInput, !target.isHidden, target.bounds.intersects(target.viewport) {
            let trackStyle = FormPartStyle(
                box: box,
                pseudoElement: "-webkit-slider-runnable-track",
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            let thumbStyle = FormPartStyle(
                box: box,
                pseudoElement: "-webkit-slider-thumb",
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            box.paintRange(
                in: target.space.snapped(target.content),
                trackStyle: trackStyle,
                thumbStyle: thumbStyle,
                viewport: target.viewport,
                scale: scale,
                commands: &result.displayList.commands
            )
        }
        if box.isProgressElement, !target.isHidden, target.bounds.intersects(target.viewport) {
            let barStyle = FormPartStyle(
                box: box,
                pseudoElement: "-webkit-progress-bar",
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            let valueStyle = FormPartStyle(
                box: box,
                pseudoElement: "-webkit-progress-value",
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            box.paintProgress(
                in: target.space.snapped(target.content),
                barStyle: barStyle,
                valueStyle: valueStyle,
                viewport: target.viewport,
                scale: scale,
                commands: &result.displayList.commands
            )
        }
        if box.isFileInput, !target.isHidden, target.bounds.intersects(target.viewport) {
            let buttonStyle = FormPartStyle(
                box: box,
                pseudoElement: "file-selector-button",
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            box.paintFileInput(
                in: target.space.snapped(target.content),
                buttonStyle: buttonStyle,
                viewport: target.viewport,
                scale: scale,
                commands: &result.displayList.commands
            )
        }
        if box.usesNativeMeter, !target.isHidden, target.bounds.intersects(target.viewport) {
            box.paintMeter(in: target.space.snapped(target.content), commands: &result.displayList.commands)
        }
        if box.usesNativeColor, !target.isHidden, target.bounds.intersects(target.viewport) {
            box.paintColorInput(
                in: target.space.snapped(target.content),
                commands: &result.displayList.commands
            )
        }
        if let field = box.textGeometry, !target.isHidden {
            paintTextControl(field, in: target)
        }
        for (fragment, node) in box.interactionFragments {
            let shift = engine.sticky?.lineOffset(of: node) ?? .zero
            let rect = fragment.offsetBy(dx: origin.x + shift.x, dy: origin.y + shift.y)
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
                if let layer = inlineLayer(of: node, in: box) {
                    inlineLayers[layer, default: InlineLayer()].fragments.append((rect, node))
                } else {
                    recordHit(of: node, fragment: rect, in: target)
                }
            }
        }
        if let layer = inlineLayers[ObjectIdentifier(box.node)], box.isInlineContainer {
            paint(layer, in: target, textVisible: textVisible)
        }
        if !target.isHidden {
            paintReplacedContent(target)
        } else if box.node.tag == "svg" {
            paintImage(target)
            if !target.skipHits { recordVisibleShapes(target) }
        }
        paintLines(target, port: port, textVisible: textVisible, ellipsized: ellipsized)
    }

    /// The inline stacking context that paints an element in the lines of a block, if it has a level.
    private func inlineLayer(of node: Node, in box: Box) -> ObjectIdentifier? {
        box.inlineLayer(of: node).flatMap { order?.inlineContexts.contains($0) == true ? $0 : nil }
    }

    private func paint(_ layer: InlineLayer, in target: BoxPaintTarget, textVisible: Bool) {
        if !target.skipHits {
            for (rect, node) in layer.fragments { recordHit(of: node, fragment: rect, in: target) }
            if textVisible {
                for source in layer.text { recordHit(of: source, in: target) }
            }
        }
        for command in layer.commands where !layer.canCull || isNear(command, viewport: target.viewport) {
            appendLine(command, in: target.viewport)
        }
    }

    /// Appends a command of a line in page coordinates. An inline stacking context gets its part.
    private func appendLine(_ command: DrawCommand, in viewport: CGRect) {
        guard case .group(_, var effects, let children) = command, let layer = effects.inlineLayer else {
            if !command.isClearText { result.displayList.commands.append(command) }
            return
        }
        effects.inlineLayer = nil
        if order?.inlineContexts.contains(layer) == true {
            let shift = engine.sticky?.inlineOffsets[layer]?.own ?? .zero
            inlineLayers[layer, default: InlineLayer()].commands +=
                shift == .zero ? children : children.map { $0.offset(shift) }
            // A filter can move text into the viewport.
            inlineLayers[layer]?.canCull = effects.isTrivial
            return
        }
        let start = result.displayList.commands.count
        for child in children { appendLine(child, in: viewport) }
        if !effects.isTrivial { result.displayList.commands.isolate(effects, from: start) }
    }

    /// Whether a command of a line can show in the viewport.
    private func isNear(_ command: DrawCommand, at origin: CGPoint = .zero, viewport: CGRect) -> Bool {
        let text: String
        let font: CTFont
        let point: CGPoint
        let strokePad: Double
        switch command {
        case .text(let value, let textFont, _, let textOrigin, _):
            text = value
            font = textFont
            point = textOrigin
            strokePad = 0
        case .strokedText(let value, let textFont, _, let textOrigin, _, let stroke):
            text = value
            font = textFont
            point = textOrigin
            strokePad = stroke.width * 0.5
        default:
            return true
        }
        if text == " " { return false }
        if viewport.isInfinite { return true }
        let outset = CTFontGetSize(font) * 2 + strokePad
        let y = point.y + origin.y
        return y >= -outset && y <= viewport.height + outset
            && point.x + origin.x <= viewport.width + outset
    }

    private func recordHit(of node: Node, fragment: CGRect, in target: BoxPaintTarget) {
        interactions.recordHit(
            node,
            bounds: fragment,
            clippingTo: target.contentClip,
            cursor: target.cursor,
            pointerEvents: target.pointerEvents
        )
    }

    private func recordHit(of text: TextSource, at origin: CGPoint = .zero, in target: BoxPaintTarget) {
        guard let owner = text.owner else { return }
        interactions.recordHit(
            owner,
            bounds: text.bounds.offsetBy(dx: origin.x, dy: origin.y),
            clippingTo: target.contentClip,
            cursor: text.cursor,
            pointerEvents: text.pointerEvents,
            selectableText: text.selectable
        )
    }

    private func recordVisibleShapes(_ target: BoxPaintTarget) {
        guard target.rect.intersects(target.contentClip.bounds) else { return }
        for shape in engine.visibleShapes(in: target.box) {
            var place = CGAffineTransform(translationX: target.origin.x, y: target.origin.y)
            guard let path = shape.path.copy(using: &place) else { continue }
            interactions.recordHit(
                shape.node,
                bounds: path.boundingBoxOfPath,
                clippingTo: target.contentClip.intersecting(path),
                cursor: target.cursor,
                pointerEvents: target.pointerEvents
            )
        }
    }

    private func paintTextControl(_ field: TextControlGeometry, in target: BoxPaintTarget) {
        let box = target.box
        let origin = target.origin
        if box.node.userActionState.contains(.focus) {
            interactions.textLines = field.inputLines
            interactions.textOrigin = origin
        }
        guard target.bounds.intersects(target.viewport) else { return }
        let placeholder =
            field.showsPlaceholder
            ? TextControlPlaceholderStyle(
                box: box,
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale
            )
            : nil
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
            placeholder: placeholder,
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
        if box.node.tag == "video", let state = engine.videoControlsProvider?(box.node) {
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
            readsBackdrop = readsBackdrop || child.commands.contains(where: \.readsBackdrop)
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
        guard box.image != nil || box.generatedGradient != nil || box.node.tag == "svg",
            rect.intersects(target.viewport)
        else { return }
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
                engine.rasterizeSVG(box, size: content.size, scale: scale)
            }
            if let bitmap = box.image?.bitmap {
                // Draw one bitmap pixel per backing pixel. Clip excess
                // allocation instead of resampling to the snapped edges.
                let clip = space.snapped(content)
                let size = CGSize(
                    width: Double(bitmap.width) / scale,
                    height: Double(bitmap.height) / scale
                )
                let originOffset = SVGRenderer.overflowOrigin(for: box)
                let overflow = SVGRenderer.overflowVisibility(of: box.node, style: box.style)
                let destination = CGRect(
                    x: clip.minX + originOffset.x,
                    y: clip.minY + originOffset.y,
                    width: size.width,
                    height: size.height
                )
                let drawClip: CGRect
                if overflow.x && overflow.y {
                    drawClip = destination
                } else if overflow.x {
                    drawClip = CGRect(
                        x: destination.minX,
                        y: clip.minY,
                        width: destination.width,
                        height: clip.height
                    )
                } else if overflow.y {
                    drawClip = CGRect(
                        x: clip.minX,
                        y: destination.minY,
                        width: clip.width,
                        height: destination.height
                    )
                } else {
                    drawClip = clip
                }
                result.displayList.commands.append(
                    .image(bitmap, destination),
                    bounds: destination,
                    clippedTo: drawClip
                )
            }
        } else if let gradientString = box.generatedGradient {
            let clip = space.snapped(content)
            guard !clip.isEmpty,
                let geometry = BackgroundGeometry(
                    box: box,
                    area: clip,
                    visible: clip,
                    intrinsic: nil,
                    scale: scale,
                    size: "100% 100%",
                    positionX: "0%",
                    positionY: "0%",
                    repeatValue: "no-repeat"
                ),
                let gradient = Gradient(gradientString, box: box, geometry: geometry)
            else { return }
            result.displayList.commands.append(
                .gradient(gradient, geometry.bounds),
                bounds: geometry.bounds,
                clippedTo: clip
            )
        } else if let image = box.image {
            let fitted = box.objectRect(image.naturalSize, in: content)
            let destination = space.snapped(fitted)
            let clip = space.snapped(content)
            let sampling: BitmapSampling
            if let videoFrame = image.videoFrame {
                sampling = .video(videoFrame)
            } else {
                sampling = box.imageSampling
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
        if let fragments = box.columnFragments {
            for fragment in fragments {
                let clip = CGRect(
                    origin: CGPoint(
                        x: origin.x + fragment.destination.x,
                        y: origin.y + fragment.destination.y
                    ),
                    size: fragment.sourceRect.size
                )
                let shifted = CGPoint(
                    x: origin.x + fragment.destination.x - fragment.sourceRect.minX,
                    y: origin.y + fragment.destination.y - fragment.sourceRect.minY
                )
                result.displayList.commands.append(.clip(clip, radius: 0))
                if textVisible, !clipLabel, !target.skipHits {
                    for source in box.textSources
                    where source.isVisible && source.bounds.intersects(fragment.sourceRect) {
                        guard let owner = source.owner else { continue }
                        if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                        if let node = source.styleSource?.node, let layer = inlineLayer(of: node, in: box) {
                            var source = source
                            let shift = engine.sticky?.lineOffset(of: source.owner) ?? .zero
                            source.offset(CGPoint(x: shifted.x + shift.x, y: shifted.y + shift.y))
                            inlineLayers[layer, default: InlineLayer()].text.append(source)
                        } else {
                            recordHit(of: source, at: shifted, in: target)
                        }
                    }
                }
                for command in ellipsized?.lines ?? box.lines where !command.isClearText {
                    if let bounds = command.verticalBounds,
                        bounds.maxY < fragment.sourceRect.minY || bounds.minY > fragment.sourceRect.maxY
                    {
                        continue
                    }
                    if isNear(command, at: shifted, viewport: viewport) {
                        appendLine(command.offset(shifted, snappingFillYTo: scale), in: viewport)
                    }
                }
                for command in box.emphasisMarks {
                    if let bounds = command.verticalBounds,
                        bounds.maxY < fragment.sourceRect.minY || bounds.minY > fragment.sourceRect.maxY
                    {
                        continue
                    }
                    if isNear(command, at: shifted, viewport: viewport) {
                        appendLine(command.offset(shifted, snappingFillYTo: scale), in: viewport)
                    }
                }
                result.displayList.commands.append(.restore)
            }
            if clipLabel { result.displayList.commands.append(.restore) }
            return
        }
        if textVisible, !clipLabel, !target.skipHits {
            for source in box.textSources where source.isVisible {
                guard let owner = source.owner else { continue }
                if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                if let node = source.styleSource?.node, let layer = inlineLayer(of: node, in: box) {
                    var source = source
                    let shift = engine.sticky?.lineOffset(of: source.owner) ?? .zero
                    source.offset(CGPoint(x: origin.x + shift.x, y: origin.y + shift.y))
                    inlineLayers[layer, default: InlineLayer()].text.append(source)
                } else {
                    recordHit(of: source, at: origin, in: target)
                }
            }
        }
        if let commands = selection?.lines(
            in: box,
            origin: origin,
            scale: scale,
            shouldPaint: { isNear($0, at: origin, viewport: viewport) }
        ) {
            for command in commands { appendLine(command, in: viewport) }
        } else {
            for command in ellipsized?.lines ?? box.lines
            where isNear(command, at: origin, viewport: viewport) && !command.isClearText {
                // Align decoration fills with the final glyph baseline, retaining fractional advances.
                appendLine(command.offset(origin, snappingFillYTo: scale), in: viewport)
            }
        }
        for command in box.emphasisMarks where isNear(command, at: origin, viewport: viewport) {
            appendLine(command.offset(origin, snappingFillYTo: scale), in: viewport)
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
    var hasBoxShadow: Bool {
        let value = self["box-shadow"]
        return !value.isEmpty && value != "none"
    }

    func shadows(in rect: CGRect, radii: CornerRadii, border: Edges? = nil) -> [BoxShadow] {
        let value = self["box-shadow"]
        guard !value.isEmpty, value != "none" else { return [] }
        let activeBorder = border ?? self.border
        return splitTopLevel(value, separator: ",").reversed().compactMap { entry in
            let tokens = splitWhitespace(entry)
            let inset = tokens.contains("inset")
            var sizes: [Double] = []
            for token in tokens {
                guard let size = length(token, rect.width) else { continue }
                sizes.append(sizes.count == 2 ? nonNegative(size, from: token) : size)
            }
            guard (2...4).contains(sizes.count), sizes.count == 2 || sizes[2] >= 0 else { return nil }
            let ink = tokens.compactMap { parseColor($0, currentColor: color) }.first ?? color
            let box = inset ? rect.inset(by: activeBorder) : rect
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
        clipPath: BoxClip?,
        isolates: Bool,
        backdrop: BackdropFilter?,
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
        let transform =
            liveTransform == nil
            ? box.resolvedTransform(in: pageBounds, parentPerspective: parentPerspective) : .identity
        guard
            base != nil || box.hasImageMask || !transform.isIdentity || liveTransform != nil || preserves3D
                || hidesBackface || isolates || clipPath?.path != nil || backdrop != nil
        else {
            return nil
        }
        var effects = base ?? GroupEffects(opacity: 1)
        effects.backdrop = backdrop
        // The shape also clips the backdrop.
        if backdrop != nil || clipPath?.path != nil { effects.clipShape = clipPath?.shape }
        effects.transform = transform
        effects.transformEffect = liveTransform?.sample
        effects.transformRelease = liveTransform?.release
        effects.preserves3D = preserves3D
        effects.hidesBackface = hidesBackface
        // A transparent mask hides the group.
        return masked(effects, for: box, rect: rect, space: space, recording: recording)
            ?? GroupEffects(opacity: 0)
    }
}

extension Box {
    var groupEffects: GroupEffects? {
        let value = self["opacity"]
        let opacity = value.isEmpty || value == "1" ? 1 : normalizedComponent(value) ?? 1
        let operations = operations(ofFilter: "filter") ?? []
        let blendMode = blendMode
        guard opacity < 1 || !operations.isEmpty || opacityEffect != nil || blendMode != .normal else {
            return nil
        }
        var effects = GroupEffects(
            opacity: opacity,
            filters: operations,
            opacityEffect: opacityEffect?.sample
        )
        effects.opacityRelease = opacityEffect?.release
        effects.blendMode = blendMode
        return effects
    }
}

extension Box {
    /// CSS Masking 1 and Filter Effects 1 §5. The canvas background belongs to the root element, whose
    /// effects apply to it too. A transform leaves it in place.
    fileprivate var isCanvasGroup: Bool {
        !hasTransformEffect && !isHidden && (groupEffects != nil || hasImageMask || hasClipPath)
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
            }),
            // An overflow clip does not limit the backdrop of a blended element.
            !self[start...].contains(where: \.isBlended)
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
        recording: ScrollSnapshot.Recording? = nil,
        referenceBounds: CGRect? = nil
    ) {
        let generatesPixels = effects.generatesPixelsWithoutInput
        guard start < count || effects.backdrop != nil || generatesPixels else { return }
        guard !effects.isAlwaysTransparent else {
            removeSubrange(start...)
            return
        }
        let contents = Array(self[start...])
        removeSubrange(start...)
        var effects = effects
        let hasDescendantTransform = DrawCommand.hasTransformEffect(in: contents)
        effects.hasDescendantTransformEffect = hasDescendantTransform
        effects.readsBackdrop = effects.readsBackdrop(under: contents)
        let hasLiveTransform = effects.transformEffect != nil || hasDescendantTransform
        guard
            var bounds = effects.paintBounds(of: contents)
                ?? (generatesPixels ? referenceBounds : nil)
        else {
            if hasLiveTransform {
                append(.group(bounds: .null, effects: effects, commands: contents))
            }
            return
        }
        bounds = effects.filterOutputBounds(for: bounds)
        bounds = effects.covered(bounds)
        guard !bounds.isNull, !bounds.isEmpty else {
            if hasDescendantTransform, effects.mask != nil || effects.clipShape != nil,
                !effects.covered(.infinite).isEmpty
            {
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

extension GroupEffects {
    fileprivate var currentTransform: Transform3D { transformEffect?(.now).transform ?? transform }
}

extension Visibility {
    fileprivate var rawKeyword: String {
        switch self {
        case .visible: "visible"
        case .hidden: "hidden"
        case .collapse: "collapse"
        }
    }
}

extension Box {
    var imageSampling: BitmapSampling {
        switch imageRenderingKind {
        case .pixelated: .pixelated
        case .crispEdges: .crispEdges
        case .auto, .smooth, .highQuality: .auto
        }
    }
}
