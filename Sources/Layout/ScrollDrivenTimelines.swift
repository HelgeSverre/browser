import CSS
import CoreGraphics
import DOM
import Foundation

extension DocumentTimeline {
    // MARK: - CSS Scroll-driven Animations Phase 1 & 2

    package struct ScrollTimelineSample: Sendable, Equatable {
        package let offset: Double
        package let maxScroll: Double

        package init(offset: Double, maxScroll: Double) {
            self.offset = offset.isFinite ? max(0, offset) : 0
            self.maxScroll = maxScroll.isFinite ? max(0, maxScroll) : 0
        }
    }

    struct ScrollTimelineSource {
        let x: ScrollTimelineSample
        let y: ScrollTimelineSample
        let writingMode: String
        let scrollportSize: CGSize
        let contentOrigin: CGPoint
        let scroller: Box?

        func sample(for axis: ScrollTimelineAxis) -> ScrollTimelineSample {
            axis.isHorizontal(writingMode: writingMode) ? x : y
        }

        func viewMetrics(
            for subjectFrame: CGRect,
            axis: ScrollTimelineAxis,
            inset: ViewTimelineInset,
            lengths: CSSLength
        ) -> ViewTimelineMetrics {
            let horizontal = axis.isHorizontal(writingMode: writingMode)
            // Frames already exclude scrolling, but RTL content can extend
            // to the left of the padding origin.
            let subjectStart =
                horizontal
                ? Double(subjectFrame.minX - contentOrigin.x + (scroller?.reachableStartOverflow ?? 0))
                : Double(subjectFrame.minY - contentOrigin.y)
            let subjectSize = horizontal ? Double(subjectFrame.width) : Double(subjectFrame.height)
            let portSize = horizontal ? Double(scrollportSize.width) : Double(scrollportSize.height)
            // Automatic edges use the source's scroll padding, while explicit
            // lengths are relative to the subject and percentages to the port.
            let padding =
                inset.start == .auto || inset.end == .auto
                ? scroller?.scrollPadding(in: scrollportSize) ?? Edges() : Edges()
            let insetStart =
                inset.start == .auto
                ? (horizontal ? padding.left : padding.top)
                : inset.start.resolve(scrollportSize: portSize, lengths: lengths)
            let insetEnd =
                inset.end == .auto
                ? (horizontal ? padding.right : padding.bottom)
                : inset.end.resolve(scrollportSize: portSize, lengths: lengths)
            return ViewTimelineMetrics(
                subjectStart: subjectStart,
                subjectSize: subjectSize,
                scrollportSize: portSize,
                insetStart: insetStart,
                insetEnd: insetEnd,
                scrollOffset: sample(for: axis).offset
            )
        }
    }

    enum NamedTimelineEntry {
        case scroll(sample: ScrollTimelineSample, writingMode: String)
        case view(metrics: ViewTimelineMetrics, lengths: CSSLength)
    }

    /// Sources and consumers can occur in either order. Each scope collects only
    /// its own names and resolves consumers after visiting the whole subtree.
    private final class TimelineScope {
        enum Declaration {
            case unique(NamedTimelineEntry)
            case ambiguous
        }

        let names: Set<String>?
        var declarations: [String: Declaration] = [:]
        var consumers: [(AnimationInstance, String, CSSLength)] = []

        init(_ value: String) {
            names = value == "all" ? nil : Set(splitTopLevel(value, separator: ","))
        }

        func register(_ name: String, entry: NamedTimelineEntry) {
            declarations[name] = declarations[name] == nil ? .unique(entry) : .ambiguous
        }
    }

    private struct ExplicitTimelineGeometry {
        let frame: CGRect
        let lengths: CSSLength
        /// The nearest ancestor scroll container for a view subject.
        let nearest: ScrollTimelineSource
        /// The source represented by this element when it itself scrolls.
        let selfSource: ScrollTimelineSource?
    }

    func applyScrollTimelines(
        in root: Box,
        rootSource: ScrollTimelineSource,
        fonts: FontBook?,
        sheet: StyleSheet?
    ) {
        var changed = false
        var requestedSources = Set<ObjectIdentifier>()
        var requestedSubjects = Set<ObjectIdentifier>()
        // An explicit source or subject can still supply progress when the
        // target has no box. Use its interpolation context until layout can
        // provide the target's full font and container metrics.
        typealias DeferredSample = (
            animation: AnimationInstance, binding: ScriptProgressTimelineBinding, lengths: CSSLength
        )
        var deferred: [AnimationHandle: DeferredSample] = [:]
        for state in states.values {
            for animation in state.webAnimations where animation.isScrollDriven {
                guard let binding = animation.scriptTimeline else { continue }
                deferred[animation.handle] = (animation, binding, state.context.cssLength)
                switch binding {
                case .scroll(let source, _): requestedSources.insert(source)
                case .view(let subject, _, _): requestedSubjects.insert(subject)
                }
            }
        }
        var explicitGeometry: [ObjectIdentifier: ExplicitTimelineGeometry] = [:]

        var scopes: [TimelineScope] = []
        func scope(for name: String) -> TimelineScope? {
            scopes.last { $0.names?.contains(name) ?? true }
        }

        func update(
            _ animation: AnimationInstance,
            _ progress: Double?,
            _ mapping: ViewTimelineKeyframeMapping?
        ) {
            if animation.scrollProgress != progress || animation.rule.viewKeyframeMapping != mapping {
                animation.scrollProgress = progress
                animation.rule.viewKeyframeMapping = mapping
                changed = true
            }
        }

        func sampleNamed(_ anim: AnimationInstance, entry: NamedTimelineEntry?, lengths: CSSLength) {
            let nextProgress: Double?
            let nextViewMapping: ViewTimelineKeyframeMapping?
            switch entry {
            case .scroll(let sample, _):
                nextProgress = anim.rule.range.progress(
                    scrollOffset: sample.offset,
                    maxScroll: sample.maxScroll,
                    lengths: lengths
                )
                nextViewMapping = nil
            case .view(let metrics, let subjectLengths):
                nextProgress = anim.rule.range.viewProgress(
                    metrics: metrics,
                    lengths: subjectLengths
                )
                nextViewMapping = anim.rule.range.viewKeyframeMapping(
                    metrics: metrics,
                    lengths: subjectLengths
                )
            case nil:
                nextProgress = nil
                nextViewMapping = nil
            }
            update(anim, nextProgress, nextViewMapping)
        }

        func visit(
            _ box: Box,
            parentOrigin: CGPoint,
            nearest: ScrollTimelineSource,
            named: [String: NamedTimelineEntry]
        ) {
            let origin = box.isViewportFixed ? .zero : parentOrigin
            let boxFrame = CGRect(
                x: origin.x + box.frame.minX,
                y: origin.y + box.frame.minY,
                width: box.frame.width,
                height: box.frame.height
            )
            let paddingOrigin = CGPoint(
                x: boxFrame.minX + box.border.left,
                y: boxFrame.minY + box.border.top
            )
            let contentOrigin = CGPoint(
                x: paddingOrigin.x + box.padding.left,
                y: paddingOrigin.y + box.padding.top
            )
            let writingMode = box["writing-mode"]
            let ownScroll: ScrollTimelineSource? =
                if box.isScrollContainer && !box.propagatesOverflowToViewport {
                    ScrollTimelineSource(
                        x: ScrollTimelineSample(
                            offset: abs(Double(box.scrollOffset.x)),
                            maxScroll: Double(box.scrollableExtent.width)
                        ),
                        y: ScrollTimelineSample(
                            offset: abs(Double(box.scrollOffset.y)),
                            maxScroll: Double(box.scrollableExtent.height)
                        ),
                        writingMode: writingMode,
                        scrollportSize: box.frame.inset(by: box.border).size,
                        contentOrigin: paddingOrigin,
                        scroller: box
                    )
                } else if box.propagatesOverflowToViewport {
                    rootSource
                } else {
                    nil
                }

            let scopeValue = box.style["timeline-scope"] ?? "none"
            if scopeValue != "none" { scopes.append(TimelineScope(scopeValue)) }
            var currentNamed = named
            func declare(_ name: String, _ entry: NamedTimelineEntry) {
                if let owner = scope(for: name) {
                    owner.register(name, entry: entry)
                } else {
                    currentNamed[name] = entry
                }
            }
            let declared = ScrollTimeline.definitions(in: box.style)
            if !declared.isEmpty {
                let source = ownScroll ?? rootSource
                for def in declared {
                    declare(
                        def.name,
                        .scroll(
                            sample: source.sample(for: def.axis),
                            writingMode: writingMode
                        )
                    )
                }
            }
            let declaredViews = ScrollTimeline.viewDefinitions(in: box.style)
            if !declaredViews.isEmpty {
                for def in declaredViews {
                    let metrics = nearest.viewMetrics(
                        for: boxFrame,
                        axis: def.axis,
                        inset: def.inset,
                        lengths: box.lengths
                    )
                    declare(def.name, .view(metrics: metrics, lengths: box.lengths))
                }
            }

            let targetNode = box.isGenerated ? box.node.parent : box.node
            if !box.isGenerated, let targetNode, targetNode.isElement {
                let identity = ObjectIdentifier(targetNode)
                if requestedSources.contains(identity) || requestedSubjects.contains(identity) {
                    explicitGeometry[identity] = ExplicitTimelineGeometry(
                        frame: boxFrame,
                        lengths: box.lengths,
                        nearest: nearest,
                        selfSource: ownScroll
                    )
                }
            }
            if let targetNode, targetNode.isElement {
                let key = Target(targetNode, pseudo: box.pseudoElement)
                if let state = states[key], state.node === targetNode {
                    for anim in (state.cssAnimations + state.webAnimations) where anim.isScrollDriven {
                        let nextProgress: Double?
                        let nextViewMapping: ViewTimelineKeyframeMapping?
                        if anim.scriptTimeline != nil {
                            deferred[anim.handle]?.lengths = box.lengths
                            continue
                        }
                        switch anim.rule.timeline {
                        case .auto, .none:
                            nextProgress = nil
                            nextViewMapping = nil
                        case .scroll(let scroller, let axis):
                            let source: ScrollTimelineSource
                            switch scroller {
                            case .root: source = rootSource
                            case .selfElement: source = ownScroll ?? rootSource
                            case .nearest: source = nearest
                            }
                            let sample = source.sample(for: axis)
                            nextProgress = anim.rule.range.progress(
                                scrollOffset: sample.offset,
                                maxScroll: sample.maxScroll,
                                lengths: box.lengths
                            )
                            nextViewMapping = nil
                        case .view(let axis, let inset):
                            let metrics = nearest.viewMetrics(
                                for: boxFrame,
                                axis: axis,
                                inset: inset,
                                lengths: box.lengths
                            )
                            nextProgress = anim.rule.range.viewProgress(
                                metrics: metrics,
                                lengths: box.lengths
                            )
                            nextViewMapping = anim.rule.range.viewKeyframeMapping(
                                metrics: metrics,
                                lengths: box.lengths
                            )
                        case .named(let name):
                            if let owner = scope(for: name) {
                                owner.consumers.append((anim, name, box.lengths))
                            } else {
                                sampleNamed(anim, entry: currentNamed[name], lengths: box.lengths)
                            }
                            continue
                        }
                        update(anim, nextProgress, nextViewMapping)
                    }
                }
            }

            let childNearest = ownScroll ?? nearest
            for child in box.children {
                visit(child, parentOrigin: contentOrigin, nearest: childNearest, named: currentNamed)
            }
            if scopeValue != "none" {
                let owner = scopes.removeLast()
                for (anim, name, lengths) in owner.consumers {
                    if case .unique(let entry) = owner.declarations[name] {
                        sampleNamed(anim, entry: entry, lengths: lengths)
                    } else {
                        sampleNamed(anim, entry: nil, lengths: lengths)
                    }
                }
            }
        }
        visit(root, parentOrigin: .zero, nearest: rootSource, named: [:])
        for (animation, binding, targetLengths) in deferred.values {
            let progress: Double?
            let mapping: ViewTimelineKeyframeMapping?
            switch binding {
            case .scroll(let source, let axis):
                guard let source = explicitGeometry[source]?.selfSource else {
                    progress = nil
                    mapping = nil
                    break
                }
                let sample = source.sample(for: axis)
                guard sample.maxScroll > 0 else {
                    progress = nil
                    mapping = nil
                    break
                }
                progress = animation.rule.range.progress(
                    scrollOffset: sample.offset,
                    maxScroll: sample.maxScroll,
                    lengths: targetLengths
                )
                mapping = nil
            case .view(let subject, let axis, let inset):
                guard let subject = explicitGeometry[subject] else {
                    progress = nil
                    mapping = nil
                    break
                }
                let metrics = subject.nearest.viewMetrics(
                    for: subject.frame,
                    axis: axis,
                    inset: inset,
                    lengths: subject.lengths
                )
                // Insets belong to the view subject. Attachment offsets use the animated target.
                progress = animation.rule.range.viewProgress(metrics: metrics, lengths: targetLengths)
                mapping = animation.rule.range.viewKeyframeMapping(metrics: metrics, lengths: targetLengths)
            }
            update(animation, progress, mapping)
        }
        let time = now()
        if changed || needsBoxSync {
            _ = syncBoxTree(in: root, fonts: fonts, sheet: sheet, at: time)
        }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }
}

extension LayoutEngine {
    /// Sample all CSS Scroll-driven Animations (`scroll()`, `view()`, named timelines,
    /// `animation-range`) against the current document and element scroll offsets without
    /// scheduling wall-clock timers.
    package func refreshScrollTimelines(scroll: Double) {
        guard let timeline = engine.timeline, timeline.hasScrollDrivenAnimations else { return }
        let maxRootY = max(0, contentHeight - engine.viewport.height)
        let rootElement = root.children.first { $0.node.tag == "html" }
        let rootSource = DocumentTimeline.ScrollTimelineSource(
            x: DocumentTimeline.ScrollTimelineSample(offset: 0, maxScroll: 0),
            y: DocumentTimeline.ScrollTimelineSample(offset: scroll, maxScroll: maxRootY),
            writingMode: rootElement?["writing-mode"] ?? "",
            scrollportSize: engine.viewport,
            contentOrigin: .zero,
            scroller: rootElement
        )
        timeline.applyScrollTimelines(
            in: root,
            rootSource: rootSource,
            fonts: engine.fonts,
            sheet: engine.sheet
        )
    }
}
