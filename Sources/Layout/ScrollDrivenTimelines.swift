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
            let subjectStart =
                horizontal
                ? Double(subjectFrame.minX - contentOrigin.x)
                : Double(subjectFrame.minY - contentOrigin.y)
            let subjectSize = horizontal ? Double(subjectFrame.width) : Double(subjectFrame.height)
            let portSize = horizontal ? Double(scrollportSize.width) : Double(scrollportSize.height)
            let insetStart = inset.start.resolve(scrollportSize: portSize, lengths: lengths)
            let insetEnd = inset.end.resolve(scrollportSize: portSize, lengths: lengths)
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

    func applyScrollTimelines(
        in root: Box,
        rootSource: ScrollTimelineSource,
        fonts: FontBook?,
        sheet: StyleSheet?
    ) {
        var changed = false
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
                        contentOrigin: paddingOrigin
                    )
                } else if box.propagatesOverflowToViewport {
                    rootSource
                } else {
                    nil
                }

            var currentNamed = named
            let declared = ScrollTimeline.definitions(in: box.style)
            if !declared.isEmpty {
                let source = ownScroll ?? rootSource
                for def in declared {
                    currentNamed[def.name] = .scroll(
                        sample: source.sample(for: def.axis),
                        writingMode: writingMode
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
                    currentNamed[def.name] = .view(metrics: metrics, lengths: box.lengths)
                }
            }

            let targetNode = box.isGenerated ? box.node.parent : box.node
            if let targetNode, targetNode.isElement {
                let key = Target(targetNode, pseudo: box.pseudoElement)
                if let state = states[key], state.node === targetNode {
                    for anim in (state.cssAnimations + state.webAnimations) where anim.isScrollDriven {
                        let nextProgress: Double?
                        let nextViewMapping: ViewTimelineKeyframeMapping?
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
                            switch currentNamed[name] {
                            case .scroll(let sample, _):
                                nextProgress = anim.rule.range.progress(
                                    scrollOffset: sample.offset,
                                    maxScroll: sample.maxScroll,
                                    lengths: box.lengths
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
                        }
                        if anim.scrollProgress != nextProgress
                            || anim.rule.viewKeyframeMapping != nextViewMapping
                        {
                            anim.scrollProgress = nextProgress
                            anim.rule.viewKeyframeMapping = nextViewMapping
                            changed = true
                        }
                    }
                }
            }

            let childNearest = ownScroll ?? nearest
            for child in box.children {
                visit(child, parentOrigin: contentOrigin, nearest: childNearest, named: currentNamed)
            }
        }
        visit(root, parentOrigin: .zero, nearest: rootSource, named: [:])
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
        let rootWritingMode = root.children.first { $0.node.tag == "html" }?["writing-mode"] ?? ""
        let rootSource = DocumentTimeline.ScrollTimelineSource(
            x: DocumentTimeline.ScrollTimelineSample(offset: 0, maxScroll: 0),
            y: DocumentTimeline.ScrollTimelineSample(offset: scroll, maxScroll: maxRootY),
            writingMode: rootWritingMode,
            scrollportSize: engine.viewport,
            contentOrigin: .zero
        )
        timeline.applyScrollTimelines(
            in: root,
            rootSource: rootSource,
            fonts: engine.fonts,
            sheet: engine.sheet
        )
    }
}
