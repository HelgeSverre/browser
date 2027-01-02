import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Layout
import Synchronization

/// Opt-in trace of synchronous forced layouts triggered by script geometry reads.
/// Zero-cost when absent (`ClientGeometry.trace == nil`).
package final class ForcedLayoutTrace: Sendable {
    package struct Entry: Sendable, Equatable {
        package let duration: Duration
        package let triggers: [String]
        package let reader: String
        package enum Kind: String, Sendable {
            case full
            case text = "text-reflow"
            case flow = "block-reflow"
        }
        package let kind: Kind

        package init(
            duration: Duration,
            triggers: [String],
            reader: String,
            kind: Kind = .full
        ) {
            self.duration = duration
            self.triggers = triggers
            self.reader = reader
            self.kind = kind
        }
    }

    private let storage = Mutex<[Entry]>([])

    package init() {}

    package func record(_ entry: Entry) {
        storage.withLock { $0.append(entry) }
    }

    package var entries: [Entry] {
        storage.withLock { $0 }
    }

    package var count: Int {
        storage.withLock(\.count)
    }

    package var totalDuration: Duration {
        storage.withLock { $0.reduce(.zero) { $0 + $1.duration } }
    }

    /// Formats total forced-layout count, total milliseconds, and trigger -> reader breakdown.
    package func summary() -> String {
        let recorded = entries
        guard !recorded.isEmpty else {
            return "Forced layouts: 0 (0.00 ms)"
        }
        func milliseconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) * 1e3 + Double(parts.attoseconds) / 1e15
        }
        let totalMS = milliseconds(recorded.reduce(.zero) { $0 + $1.duration })
        let counts = Dictionary(grouping: recorded, by: \.kind).mapValues(\.count)
        let kinds: [Entry.Kind] = [.full, .text, .flow]
        let breakdown = kinds.compactMap { kind in
            counts[kind].map { "\($0) \(kind.rawValue)" }
        }.joined(separator: ", ")
        var lines: [String] = []
        if counts[.full] != recorded.count {
            lines.append(
                String(
                    format: "Forced layouts: %d (%@, %.2f ms total)",
                    recorded.count,
                    breakdown,
                    totalMS
                )
            )
        } else {
            lines.append(
                String(format: "Forced layouts: %d (%.2f ms total)", recorded.count, totalMS)
            )
        }
        struct Key: Hashable {
            let triggers: String
            let reader: String
            let kind: Entry.Kind
        }
        var grouped: [Key: (count: Int, duration: Duration)] = [:]
        for entry in recorded {
            let triggerLabel = entry.triggers.isEmpty ? "initial" : entry.triggers.joined(separator: "+")
            let key = Key(
                triggers: triggerLabel,
                reader: entry.reader,
                kind: entry.kind
            )
            let current = grouped[key] ?? (0, .zero)
            grouped[key] = (current.count + 1, current.duration + entry.duration)
        }
        let sorted = grouped.sorted { lhs, rhs in
            if lhs.value.duration != rhs.value.duration { return lhs.value.duration > rhs.value.duration }
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            return (lhs.key.triggers, lhs.key.reader) < (rhs.key.triggers, rhs.key.reader)
        }
        for (key, stats) in sorted {
            let kind = key.kind == .full ? "" : " [\(key.kind.rawValue)]"
            lines.append(
                String(
                    format: "  %dx  %.2f ms  %@ -> %@%@",
                    stats.count,
                    milliseconds(stats.duration),
                    key.triggers,
                    key.reader,
                    kind
                )
            )
        }
        return lines.joined(separator: "\n")
    }
}

/// Keep the viewport, but don't prolong the lifetime of a paint tree. A document
/// that never reads geometry never indexes boxes or triggers a reflow here.
final class ClientGeometry {
    private weak var layout: LayoutEngine?
    var hasPresentedLayout: Bool { layout != nil }
    var hasCurrentLayout: Bool { layout != nil || measurement != nil }
    /// A retained tree can still describe the previous document while a
    /// batched mutation awaits its next geometry read or presentation.
    var hasRetainedLayout: Bool {
        layout != nil || measurement != nil || presentedCandidate != nil || measurementCandidate != nil
            || textPresentedCandidate != nil
    }
    /// The last displayed tree can be reused for a pending text update after
    /// Page validates that the presentation environment still matches it.
    var presentedTextCandidate: LayoutEngine? {
        textChange == nil ? nil : textPresentedCandidate
    }
    /// The document changed since the last frame it presented.
    private(set) var awaitsPresentation = true
    /// New observer targets and scrolling can need sampling without a layout invalidation.
    var needsObserverSample = false
    var trace: ForcedLayoutTrace?
    private var pendingTriggers: [String] = []

    func ensureLayout() {
        _ = currentLayout(reader: "ensureLayout")
    }
    func usesStyleAttribute(_ name: String) -> Bool {
        (layout ?? measurement ?? presentedCandidate ?? measurementCandidate ?? textPresentedCandidate)?
            .usesStyleAttribute(name)
            ?? true
    }
    private var measurement: LayoutEngine?
    private weak var presentedCandidate: LayoutEngine?
    private var beganWithInlineStyle = false
    // Nil means another attribute can also affect matches outside the edited elements.
    private(set) var inlineStyleTargets: Set<ObjectIdentifier>?
    var inlineStyleCandidate: LayoutEngine? {
        textChange == nil && beganWithInlineStyle ? presentedCandidate : nil
    }
    private var measurementCandidate: LayoutEngine?
    /// Keep a pending presented tree alive until Page validates and consumes
    /// its text update. Presentation normally holds this tree weakly.
    private var textPresentedCandidate: LayoutEngine?
    private struct BoxIndex {
        var values: [ObjectIdentifier: ClientBox]
        /// A missing entry only means hidden for this target. Other reads require a full index.
        var only: ObjectIdentifier?
    }
    private var retainedBoxes: BoxIndex?
    /// Hit regions can follow the narrow fixed-leaf transform fast path only
    /// when LayoutEngine can recreate the exact single unclipped region.
    private var retainedHitRegions: [HitRegion]?
    private var retainedHitNodes: [ObjectIdentifier: Node]?
    private struct WeakNode {
        weak var node: Node?
    }
    private weak var childListPresentedCandidate: LayoutEngine?
    private var childListMeasurementCandidate: LayoutEngine?
    private var dirtyChildParents: [WeakNode] = []
    private var dirtyChildParentIDs: Set<ObjectIdentifier> = []
    private var styledChildren: [ObjectIdentifier: WeakNode] = [:]
    private var headStyleOwners: (head: WeakNode, ids: Set<ObjectIdentifier>)?
    private var bodyStyleOwners: (body: WeakNode, ids: Set<ObjectIdentifier>)?
    private var textChange: (parent: Node, previous: [Node])?
    private(set) var viewport: LayoutViewport?
    /// A script can measure a frame before the embedding page first paints it.
    var measureInitialViewport: (() -> Void)?
    private var boxes: BoxIndex? {
        didSet { if boxes == nil { svgText = nil } }
    }
    private var svgText: (element: Node, layout: SVGTextLayout)?
    private var cachedHitRegions: [HitRegion]? {
        didSet { cachedHitNodes = nil }
    }
    /// An automated pointer can outlive the headless host's temporary paint
    /// tree. Keep just the translated targets until the frame changes.
    var automationRegions: (selectors: UInt64, sheets: UInt64, regions: [DocumentHitRegion])?
    /// A hit region stores an object identity so the layout result stays independent
    /// from the DOM. Resolve those identities once per painted region cache rather
    /// than walking the flat tree for every CSSOM hit test.
    private var cachedHitNodes: [ObjectIdentifier: Node]?
    /// Object identities keep detached nodes out of the geometry cache.
    private var styleMutation: ScriptBridge.RetainedStyleMutation?
    var didRequestViewportScroll: ((LayoutEngine, LayoutViewport) -> Void)?
    var didScroll: ((Node?) -> Void)?
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var requestedScroll: Double?
    private var viewportSmoothScroll: SmoothScroll?
    private var elementSmoothScrolls: [ObjectIdentifier: SmoothScroll] = [:]
    private var isSteppingSmoothScroll = false
    private var isFullyInvalidated = false
    private var hasResizeObservers = false
    weak var resizeObservers: ResizeObservers? {
        didSet {
            hasResizeObservers = resizeObservers != nil
            if hasResizeObservers { isFullyInvalidated = false }
        }
    }
    // Preserve the first synchronous layout, which initializes the document timeline.
    private var hasLaidOut = false
    var currentStyleContext: (() -> (StyleSheet, DocumentTimeline)?)?
    private let rebuild: (LayoutViewport) -> LayoutEngine?

    enum ScrollBehavior: String {
        case auto, instant, smooth
    }

    private struct SmoothScroll {
        weak var node: Node?
        let start: CGPoint
        let target: CGPoint
        let startTime: ContinuousClock.Instant
        let duration: Duration
        var nextStep: ContinuousClock.Instant

        mutating func advance(to time: ContinuousClock.Instant) -> CGPoint? {
            let end = startTime + duration
            if time >= end { return target }
            guard time >= nextStep else { return nil }
            let elapsed = ClientGeometry.durationSeconds(startTime.duration(to: time))
            let total = max(1e-6, ClientGeometry.durationSeconds(duration))
            let eased = ClientGeometry.easeInOutCubic(min(1, max(0, elapsed / total)))
            nextStep = min(end, time + ClientGeometry.smoothScrollStep)
            return CGPoint(
                x: start.x + (target.x - start.x) * eased,
                y: start.y + (target.y - start.y) * eased
            )
        }
    }

    private static let smoothScrollStep: Duration = .milliseconds(16)

    private static func smoothScrollDuration(from start: CGPoint, to target: CGPoint) -> Duration {
        let distance = hypot(target.x - start.x, target.y - start.y)
        let ms = min(600.0, max(150.0, 150.0 + sqrt(distance) * 8.0))
        return .milliseconds(Int64(ms.rounded()))
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) * 1e-18
    }

    private static func easeInOutCubic(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private static func isSmooth(behavior: ScrollBehavior, cssSmooth: Bool) -> Bool {
        switch behavior {
        case .smooth: return true
        case .instant: return false
        case .auto: return cssSmooth
        }
    }

    var nextSmoothScrollDeadline: ContinuousClock.Instant? {
        var earliest = viewportSmoothScroll?.nextStep
        for scroll in elementSmoothScrolls.values {
            earliest = min(earliest ?? scroll.nextStep, scroll.nextStep)
        }
        return earliest
    }

    @discardableResult
    func advanceSmoothScrolls(at time: ContinuousClock.Instant) -> Bool {
        guard viewportSmoothScroll != nil || !elementSmoothScrolls.isEmpty else { return false }
        isSteppingSmoothScroll = true
        defer { isSteppingSmoothScroll = false }
        var changed = false

        if var smooth = viewportSmoothScroll, let offset = smooth.advance(to: time) {
            viewportSmoothScroll = time >= smooth.startTime + smooth.duration ? nil : smooth
            if let viewport, offset != viewport.scrollOffset,
                let layout = currentLayout(reader: "smoothScroll")
            {
                requestViewportScroll(to: offset, in: layout)
                changed = true
            }
        }

        if !elementSmoothScrolls.isEmpty, let layout = currentLayout(reader: "smoothScroll") {
            for id in Array(elementSmoothScrolls.keys) {
                guard var smooth = elementSmoothScrolls[id] else { continue }
                guard let node = smooth.node, let box = box(for: node) else {
                    elementSmoothScrolls.removeValue(forKey: id)
                    continue
                }
                guard let nextPoint = smooth.advance(to: time) else { continue }
                elementSmoothScrolls[id] = time >= smooth.startTime + smooth.duration ? nil : smooth
                if layout.scroll(box, to: nextPoint) {
                    boxes = nil
                    cachedHitRegions = nil
                    refreshScrollTimelines(in: layout)
                    changed = true
                }
            }
        }

        return changed
    }

    init(viewport: LayoutViewport?, rebuild: @escaping (LayoutViewport) -> LayoutEngine?) {
        self.viewport = viewport
        self.rebuild = rebuild
    }

    /// Media-query listeners may synchronously measure before the next paint.
    func resize(to size: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) {
        let next = LayoutViewport(
            size: size,
            scroll: viewport?.scroll ?? 0,
            scrollLeft: viewport?.scrollLeft ?? 0,
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
        guard viewport != next else { return }
        viewport = next
        invalidate(reason: "resize")
    }

    func didPresent(_ layout: LayoutEngine, viewport: LayoutViewport) {
        isFullyInvalidated = false
        hasLaidOut = true
        let previous = self.viewport?.scrollOffset
        measurement = nil
        presentedCandidate = nil
        textPresentedCandidate = nil
        inlineStyleTargets = nil
        measurementCandidate = nil
        clearChildListChanges()
        retainedBoxes = nil
        retainedHitRegions = nil
        retainedHitNodes = nil
        textChange = nil
        self.layout = layout
        recordHeadStyleOwners(from: layout)
        automationRegions = nil
        awaitsPresentation = false
        needsObserverSample = false
        self.viewport = viewport
        boxes = nil
        cachedHitRegions = nil
        styleMutation = nil
        if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
        if let previous, previous != viewport.scrollOffset {
            viewportSmoothScroll = nil
            didScroll?(nil)
        }
        resizeObservers?.presented(layout)
    }

    private var childListCandidate: LayoutEngine? {
        childListPresentedCandidate ?? childListMeasurementCandidate
    }

    private func clearChildListChanges() {
        childListPresentedCandidate = nil
        childListMeasurementCandidate = nil
        dirtyChildParents.removeAll(keepingCapacity: true)
        dirtyChildParentIDs.removeAll(keepingCapacity: true)
        styledChildren.removeAll(keepingCapacity: true)
    }

    /// A detached child can be restyled and reinserted at its old position.
    /// Keep only weak references and validate connected targets at the next read.
    @discardableResult
    func recordChildStyleChange(on node: Node) -> Bool {
        guard childListCandidate != nil || textChange != nil else { return false }
        styledChildren[ObjectIdentifier(node)] = WeakNode(node: node)
        return true
    }

    private var connectedStyleTargets: Set<ObjectIdentifier> {
        Set(
            styledChildren.compactMap { id, target in
                target.node?.isConnected == true ? id : nil
            }
        )
    }

    func invalidate(
        changingChildrenOf parent: Node? = nil,
        previous: [Node]? = nil,
        reason: String = "dom",
        inlineStyleTarget target: Node? = nil,
        selectorMutation: ScriptBridge.SelectorMutation? = nil
    ) {
        if isFullyInvalidated, trace == nil, !hasResizeObservers {
            return
        }
        let currentPresented = layout
        let currentMeasurement = measurement
        let currentBoxes = boxes
        let currentHitRegions = cachedHitRegions
        let currentHitNodes = cachedHitNodes
        layout = nil
        awaitsPresentation = true
        automationRegions = nil
        boxes = nil
        cachedHitRegions = nil
        if hasResizeObservers { resizeObservers?.invalidated = true }
        if trace != nil, !pendingTriggers.contains(reason) {
            pendingTriggers.append(reason)
        }
        // The splice will resolve styles on new children from their final DOM state.
        if reason == "style-attribute", parent == nil, childListCandidate != nil,
            let styled = target ?? selectorMutation?.target, recordChildStyleChange(on: styled)
        {
            return
        }
        // Text can be written before the independent marker and canvas styles.
        // Keep those later writes with the retained presented tree; a style
        // change without a target remains conservatively invalidated below.
        if reason == "style-attribute", parent == nil, textChange != nil,
            let candidate = textPresentedCandidate,
            target != nil || selectorMutation != nil
        {
            clearChildListChanges()
            if presentedCandidate == nil {
                presentedCandidate = candidate
                beganWithInlineStyle = target != nil
                inlineStyleTargets = []
                measurementCandidate = nil
                retainedBoxes = currentBoxes
                retainedHitRegions = currentHitRegions
                retainedHitNodes = currentHitNodes
            }
            if selectorMutation != nil { beganWithInlineStyle = false }
            if let target {
                inlineStyleTargets?.insert(ObjectIdentifier(target))
            }
            styleMutation = ScriptBridge.RetainedStyleMutation(
                after: styleMutation,
                inline: target,
                selectorMutation: selectorMutation
            )
            isFullyInvalidated = false
            return
        }
        // Isolated style/attribute mutations can reuse the prior box tree when
        // damage classification proves the change is paint-only or out-of-flow
        // repositioning.
        if reason == "style-attribute", parent == nil, textChange == nil {
            clearChildListChanges()
            if let currentPresented {
                presentedCandidate = currentPresented
                beganWithInlineStyle = target != nil
                inlineStyleTargets = []
                measurementCandidate = nil
                retainedBoxes = currentBoxes
                retainedHitRegions = currentHitRegions
                retainedHitNodes = currentHitNodes
            } else if let currentMeasurement {
                presentedCandidate = nil
                measurementCandidate = currentMeasurement
                retainedBoxes = currentBoxes
                retainedHitRegions = currentHitRegions
                retainedHitNodes = currentHitNodes
            }
            measurement = nil
            if selectorMutation != nil { beganWithInlineStyle = false }
            if let target {
                inlineStyleTargets?.insert(ObjectIdentifier(target))
            } else {
                inlineStyleTargets = nil
            }
            // Once a mutation is untracked, a later write cannot replace it.
            if currentPresented != nil || currentMeasurement != nil || styleMutation != nil {
                styleMutation = ScriptBridge.RetainedStyleMutation(
                    after: styleMutation,
                    inline: target,
                    selectorMutation: selectorMutation
                )
            }
            isFullyInvalidated = false
            return
        }
        // Keep a presented candidate through a text replacement. A script can
        // update an independent marker and canvas before changing its label;
        // the next geometry read must apply that batch before it reflows text.
        if let parent {
            if textChange?.parent === parent { return }
            let hasUntrackedPendingCandidate =
                (presentedCandidate != nil || measurementCandidate != nil || textPresentedCandidate != nil)
                && styleMutation == nil && inlineStyleTargets == nil
            if textChange == nil, !hasUntrackedPendingCandidate, let previous, parent.isElement,
                parent.root(composed: false).tag == "#document",
                parent.elementAncestors.allSatisfy(Self.isOrdinaryContent),
                previous.allSatisfy({ child in
                    child.tag == "#text"
                        || (Self.isOrdinaryContent(child)
                            && child.children.allSatisfy { $0.tag == "#text" })
                }),
                let candidate = measurement ?? currentPresented ?? currentMeasurement
                    ?? presentedCandidate ?? measurementCandidate ?? textPresentedCandidate
            {
                clearChildListChanges()
                let wasPresented =
                    currentPresented != nil || presentedCandidate != nil
                    || textPresentedCandidate != nil
                presentedCandidate = nil
                measurementCandidate = nil
                retainedBoxes = nil
                retainedHitRegions = nil
                retainedHitNodes = nil
                measurement = wasPresented ? nil : candidate
                textPresentedCandidate = wasPresented ? candidate : nil
                textChange = (parent, previous)
                isFullyInvalidated = false
                return
            }
        }
        presentedCandidate = nil
        measurementCandidate = nil
        textPresentedCandidate = nil
        styleMutation = nil
        // Retain the existing box tree across child-list mutations so hidden
        // insertions/removals avoid layout and visible splices reuse unaffected
        // sibling subtrees and styles.
        if reason == "child-list", let parent, textChange == nil, parent.isElement,
            !parent.isInsideStyleElement, parent.root(composed: false).tag == "#document",
            currentPresented != nil || currentMeasurement != nil || childListCandidate != nil
        {
            if childListCandidate == nil {
                childListPresentedCandidate = currentPresented
                childListMeasurementCandidate = currentMeasurement
                retainedBoxes = currentBoxes
                retainedHitRegions = currentHitRegions
                retainedHitNodes = currentHitNodes
            }
            let parentID = ObjectIdentifier(parent)
            if dirtyChildParentIDs.insert(parentID).inserted {
                dirtyChildParents.append(WeakNode(node: parent))
            }
            measurement = nil
            isFullyInvalidated = false
            return
        }
        clearChildListChanges()
        retainedBoxes = nil
        retainedHitRegions = nil
        retainedHitNodes = nil
        textChange = nil
        measurement = nil
        isFullyInvalidated = !hasResizeObservers && trace == nil
    }

    private static func isOrdinaryContent(_ node: Node) -> Bool {
        node.namespace == .html && node.shadowRoot == nil && !node.isListedControl
            && !node.isStyleSheetOwner && !["script", "slot", "option"].contains(node.tag)
    }

    private func recordHeadStyleOwners(from layout: LayoutEngine) {
        let rootNode = layout.documentElement
        let html = rootNode.tag == "#document" ? rootNode.firstElementChild : rootNode
        if let head = html?.children.first(where: { $0.tag == "head" }) {
            let ids = Set(
                head.flatTreeChildren.filter(\.containsStyleSheetAffectingNode).map(ObjectIdentifier.init)
            )
            headStyleOwners = (WeakNode(node: head), ids)
        } else {
            headStyleOwners = nil
        }
        if let body = html?.children.first(where: { $0.tag == "body" }) {
            let ids = Set(
                body.flatTreeChildren.filter(\.containsStyleSheetAffectingNode).map(ObjectIdentifier.init)
            )
            bodyStyleOwners = (WeakNode(node: body), ids)
        } else {
            bodyStyleOwners = nil
        }
    }

    private func styleOwnersUnchanged(for parent: Node) -> Bool {
        let snapshot: (WeakNode, Set<ObjectIdentifier>)?
        if parent.tag == "head" {
            snapshot = headStyleOwners.map { ($0.head, $0.ids) }
        } else if parent.tag == "body" {
            snapshot = bodyStyleOwners.map { ($0.body, $0.ids) }
        } else {
            return true
        }
        guard let (weakParent, ids) = snapshot, weakParent.node === parent else { return false }
        let current = Set(
            parent.flatTreeChildren.filter(\.containsStyleSheetAffectingNode).map(ObjectIdentifier.init)
        )
        return current == ids
    }

    /// Publish fresh measurements to image load handlers even if the next
    /// paint has not run yet. Never update a provisional script measurement.
    func refreshImages(_ images: [String: DecodedImage], provider: @escaping LayoutEngine.ImageProvider)
        -> ObjectIdentifier?
    {
        // An intrinsic size can move the target even if the host released
        // the paint tree before the image arrived.
        automationRegions = nil
        guard let layout else { return nil }
        if layout.refreshImages(images, provider: provider) {
            boxes = nil
            cachedHitRegions = nil
            resizeObservers?.invalidated = true
        }
        return ObjectIdentifier(layout)
    }

    /// Update a clean provisional script measurement in place when initial
    /// document assets finish decoding, preserving its cascade and layout for
    /// first presentation.
    func refreshMeasurementImages(
        _ images: [String: DecodedImage],
        provider: @escaping LayoutEngine.ImageProvider
    ) -> Bool {
        automationRegions = nil
        guard layout == nil, let current = measurement, textChange == nil, !current.requiresPaintRebuild
        else { return false }
        if current.refreshImages(images, provider: provider) {
            boxes = nil
            cachedHitRegions = nil
            resizeObservers?.invalidated = true
        }
        return !current.requiresPaintRebuild
    }

    /// A script measurement can also be the last presented tree if a forced
    /// read applied a pending mutation in place. Invalidation clears layout
    /// until that update has succeeded.
    func reusableMeasurement(for target: LayoutViewport) -> LayoutEngine? {
        guard let viewport,
            viewport.size == target.size,
            viewport.scale == target.scale,
            viewport.scrollbarStyle == target.scrollbarStyle
        else { return nil }
        if let layout {
            return awaitsPresentation && !layout.requiresPaintRebuild ? layout : nil
        }
        if let measurement {
            if textChange != nil,
                !reflowPendingText(in: measurement, reader: nil)
            {
                self.measurement = nil
                return nil
            }
            return measurement.requiresPaintRebuild ? nil : measurement
        }
        guard textChange == nil, presentedCandidate == nil, let candidate = measurementCandidate else {
            return nil
        }
        measurementCandidate = nil
        retainedBoxes = nil
        retainedHitRegions = nil
        retainedHitNodes = nil
        let mutation = styleMutation
        styleMutation = nil
        switch mutation?.updateGeometry(in: candidate) ?? candidate.updateForGeometry() {
        case .unchanged, .paintOnly, .repositionedOutOfFlow:
            guard !candidate.requiresPaintRebuild else { return nil }
            measurement = candidate
            isFullyInvalidated = false
            boxes = nil
            cachedHitRegions = nil
            if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
            return candidate
        case .reflow:
            guard !candidate.requiresPaintRebuild else { return nil }
            measurement = candidate
            isFullyInvalidated = false
            boxes = nil
            cachedHitRegions = nil
            if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
            refreshScrollTimelines(in: candidate)
            return candidate
        case .rebuild:
            return nil
        }
    }

    func resizeBoxes(for targets: Set<ObjectIdentifier>) -> [ObjectIdentifier: ResizeBox] {
        currentLayout(reader: "resizeBoxes")?.resizeBoxes(for: targets) ?? [:]
    }

    func containerSnapshots(for node: Node, pseudoElement: String? = nil) -> [ContainerSnapshot] {
        currentLayout(reader: "containerSnapshots")?.containerSnapshots(
            for: node,
            pseudoElement: pseudoElement
        ) ?? []
    }

    /// The used values of an element's box, or of its generated box.
    func usedBox(for node: Node, pseudoElement: String?) -> CSSUsedBox? {
        if let pseudoElement {
            return currentLayout(reader: "usedBox")?.generatedBox(for: node, pseudoElement: pseudoElement)
        }
        guard let client = box(for: node, reader: "usedBox"), var used = client.used else { return nil }
        if client.isAbsolutelyPositioned,
            let container = client.offsetParent.flatMap({ box(for: $0, reader: "usedBox")?.size })
                ?? viewport?.size
        {
            let (left, top) = (client.offset.x - used.margin.left, client.offset.y - used.margin.top)
            used.inset = (
                top: top,
                right: container.width - client.offset.x - used.borderSize.width - used.margin.right,
                bottom: container.height - client.offset.y - used.borderSize.height - used.margin.bottom,
                left: left
            )
        }
        return used
    }

    func svgBoundingBox(of node: Node) -> CGRect? {
        currentLayout(reader: "svgBoundingBox")?.svgBoundingBox(of: node)
    }

    func svgPath(of node: Node) -> CGPath? {
        currentLayout(reader: "svgPath")?.svgPath(of: node)
    }

    func svgLengths(of node: Node) -> SVGLengthContext? {
        currentLayout(reader: "svgLengths")?.svgLengths(of: node)
    }

    /// Maps an element's coordinates to its nearest viewport, or to viewport coordinates.
    func svgTransform(of node: Node, toScreen: Bool) -> CGAffineTransform? {
        guard
            let transform = currentLayout(reader: "svgTransform")?.svgTransform(
                of: node,
                toOutermost: toScreen
            )
        else {
            return nil
        }
        guard toScreen else { return transform }
        let outermost = node.elementAncestors.prefix { $0.namespace == .svg }.last { $0.tag == "svg" }
        return outermost.flatMap { box(for: $0, reader: "svgTransform")?.svgTransform }.map(
            transform.concatenating
        )
    }

    /// Scripts measure one text element repeatedly, so keep its characters until layout changes.
    func svgTextLayout(of text: Node) -> SVGTextLayout? {
        guard let layout = currentLayout(reader: "svgTextLayout") else { return nil }
        if let svgText, svgText.element === text { return svgText.layout }
        guard let characters = layout.svgTextLayout(of: text) else { return nil }
        svgText = (text, characters)
        return characters
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        currentLayout(reader: "frameViewports")?.embeddedViewports() ?? [:]
    }

    func resolveViewport(readingLeft: Bool = false) -> LayoutViewport? {
        // A narrower document can clamp a pending horizontal position before
        // the next paint. Avoid a layout read for the usual unscrolled origin.
        if readingLeft, let viewport, viewport.scrollLeft != 0,
            let layout = currentLayout(reader: "scrollX"), viewport.scrollLeft != layout.viewportScrollLeft
        {
            setViewportScroll(viewport.scroll, in: layout)
            didScroll?(nil)
        }
        guard viewport == nil, let measure = measureInitialViewport else { return viewport }
        measureInitialViewport = nil
        measure()
        // A frame without a box can get one later.
        if viewport == nil { measureInitialViewport = measure }
        return viewport
    }

    private func currentLayout(reader: String) -> LayoutEngine? {
        if let layout { return layout }
        if let candidate = presentedTextCandidate {
            textPresentedCandidate = nil
            if reflowPendingText(in: candidate, reader: reader) {
                presentedCandidate = nil
                layout = candidate
                return candidate
            }
            presentedCandidate = nil
            measurementCandidate = nil
            inlineStyleTargets = nil
            styleMutation = nil
            textChange = nil
        }
        if let measurement {
            guard textChange != nil else { return measurement }
            if reflowPendingText(in: measurement, reader: reader) { return measurement }
            self.measurement = nil
        }
        if let candidate = presentedCandidate ?? measurementCandidate {
            let wasPresented = candidate === presentedCandidate
            let savedBoxes = retainedBoxes
            let savedHitRegions = retainedHitRegions
            let savedHitNodes = retainedHitNodes
            presentedCandidate = nil
            measurementCandidate = nil
            retainedBoxes = nil
            retainedHitRegions = nil
            retainedHitNodes = nil
            let mutation = styleMutation
            styleMutation = nil
            let start = trace.map { _ in ContinuousClock.now }
            switch mutation?.updateGeometry(in: candidate) ?? candidate.updateForGeometry() {
            case .unchanged, .paintOnly:
                if wasPresented { layout = candidate } else { measurement = candidate }
                isFullyInvalidated = false
                boxes = savedBoxes
                if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
                return candidate
            case .reflow:
                if wasPresented { layout = candidate } else { measurement = candidate }
                isFullyInvalidated = false
                boxes = nil
                cachedHitRegions = nil
                cachedHitNodes = nil
                if let start, let trace {
                    trace.record(
                        .init(
                            duration: start.duration(to: .now),
                            triggers: pendingTriggers,
                            reader: reader,
                            kind: .flow
                        )
                    )
                }
                pendingTriggers.removeAll(keepingCapacity: true)
                // A subject or scrollport can resize without a scroll event.
                refreshScrollTimelines(in: candidate)
                if let viewport, let partial = candidate.isolatedDisplayBoxes(scroll: viewport.scroll) {
                    boxes = BoxIndex(values: partial.boxes, only: partial.target)
                }
                return candidate
            case .repositionedOutOfFlow:
                if wasPresented { layout = candidate } else { measurement = candidate }
                isFullyInvalidated = false
                if var savedBoxes, savedBoxes.only == nil {
                    if candidate.refreshUpdatedClientBox(in: &savedBoxes.values) {
                        boxes = savedBoxes
                    } else {
                        boxes = nil
                    }
                } else {
                    boxes = nil
                }
                if var savedHitRegions,
                    candidate.refreshUpdatedViewportFixedHitRegion(in: &savedHitRegions)
                {
                    cachedHitRegions = savedHitRegions
                    cachedHitNodes = savedHitNodes
                } else {
                    cachedHitRegions = nil
                }
                if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
                return candidate
            case .rebuild:
                break
            }
        }
        if let candidate = childListCandidate {
            let wasPresented = candidate === childListPresentedCandidate
            let savedBoxes = retainedBoxes
            let savedHitRegions = retainedHitRegions
            let savedHitNodes = retainedHitNodes
            let rawParents = dirtyChildParents
            let styled = connectedStyleTargets
            clearChildListChanges()
            retainedBoxes = nil
            retainedHitRegions = nil
            retainedHitNodes = nil
            let parents = rawParents.compactMap(\.node)
            if parents.count == rawParents.count,
                !parents.isEmpty,
                parents.allSatisfy({
                    $0.isElement && !$0.isInsideStyleElement
                        && $0.root(composed: false).tag == "#document"
                        && styleOwnersUnchanged(for: $0)
                })
            {
                let start = trace.map { _ in ContinuousClock.now }
                switch candidate.updateForChildListChanges(
                    parents: parents,
                    styledChildren: styled,
                    isStylesheetAffecting: { $0.containsStyleSheetAffectingNode }
                ) {
                case .unchanged:
                    if wasPresented { layout = candidate } else { measurement = candidate }
                    isFullyInvalidated = false
                    boxes = savedBoxes
                    cachedHitRegions = savedHitRegions
                    cachedHitNodes = savedHitNodes
                    if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
                    return candidate
                case .reflow:
                    if wasPresented { layout = candidate } else { measurement = candidate }
                    isFullyInvalidated = false
                    boxes = nil
                    cachedHitRegions = nil
                    cachedHitNodes = nil
                    if let start, let trace {
                        trace.record(
                            .init(
                                duration: start.duration(to: .now),
                                triggers: pendingTriggers,
                                reader: reader,
                                kind: .flow
                            )
                        )
                    }
                    pendingTriggers.removeAll(keepingCapacity: true)
                    refreshScrollTimelines(in: candidate)
                    return candidate
                case .paintOnly, .repositionedOutOfFlow, .rebuild:
                    break
                }
            }
        }
        guard let viewport = resolveViewport() else { return nil }
        // Consecutive script reads and writes can share a synchronous measurement
        // until a style change, resize or real paint replaces it.
        if let trace {
            let start = ContinuousClock.now
            let rebuilt = rebuild(viewport)
            let duration = start.duration(to: .now)
            measurement = rebuilt
            isFullyInvalidated = false
            if rebuilt != nil {
                let triggers = pendingTriggers
                pendingTriggers.removeAll(keepingCapacity: true)
                trace.record(
                    ForcedLayoutTrace.Entry(
                        duration: duration,
                        triggers: triggers,
                        reader: reader,
                        kind: .full
                    )
                )
            }
        } else {
            measurement = rebuild(viewport)
            isFullyInvalidated = false
        }
        if let measurement {
            hasLaidOut = true
            recordHeadStyleOwners(from: measurement)
            refreshScrollTimelines(in: measurement)
        }
        boxes = nil
        cachedHitRegions = nil
        return measurement
    }

    /// Apply the pending text replacement to a tree which Page has verified
    /// is still the latest presentation for its viewport and resources.
    func applyPresentedTextCandidate() -> Bool {
        guard let candidate = presentedTextCandidate else { return false }
        textPresentedCandidate = nil
        guard reflowPendingText(in: candidate, reader: nil) else {
            presentedCandidate = nil
            measurementCandidate = nil
            inlineStyleTargets = nil
            styleMutation = nil
            textChange = nil
            return false
        }
        presentedCandidate = nil
        layout = candidate
        return true
    }

    /// Apply a same-parent text replacement to a retained layout. Pending
    /// independent style writes are resolved first so a script can update a
    /// marker, drawing surface and text label in one turn without discarding
    /// the previously presented tree.
    private func reflowPendingText(in measurement: LayoutEngine, reader: String?) -> Bool {
        guard let change = textChange else { return true }
        textChange = nil
        let styled = connectedStyleTargets
        styledChildren.removeAll(keepingCapacity: true)
        // A different text slot, element order or identity could change
        // :empty, sibling and ancestor selector matches anywhere in the tree.
        let children = change.parent.children
        if styled.isEmpty, children.count == change.previous.count,
            zip(children, change.previous).allSatisfy({ current, old in
                current === old || (current.tag == "#text" && old.tag == "#text")
            })
        {
            let start = trace.map { _ in ContinuousClock.now }
            let mutation = styleMutation
            styleMutation = nil
            let targets = inlineStyleTargets
            inlineStyleTargets = nil
            var reflowedStyles = false
            if mutation != nil || targets != nil {
                // Apply independent inline writes and the changed text parent
                // in one retained reflow. GeometryDamage rejects a replaced
                // canvas or grid item in its narrower in-place paths, but a
                // rebuilt subtree followed by ordinary flow is still safe.
                guard mutation?.selectorMutations.isEmpty != false else { return false }
                let styleTargets = mutation?.inlineStyleTargets ?? targets ?? []
                guard !styleTargets.isEmpty,
                    case .reflow = measurement.reflowStyleSubtrees(
                        inlineStyleTargets: styleTargets.union([ObjectIdentifier(change.parent)]),
                        selectorTargets: [],
                        hasClassMutation: false,
                        classNames: [],
                        attributeNames: [],
                        usesQuirksMode: mutation?.usesQuirksMode == true
                    )
                else { return false }
                reflowedStyles = true
            }
            if !reflowedStyles, !measurement.reflowTextSubtree(in: change.parent) {
                measurement.reflowText(in: change.parent)
            }
            if let trace, let reader, let start {
                let duration = start.duration(to: .now)
                let triggers = pendingTriggers
                pendingTriggers.removeAll(keepingCapacity: true)
                trace.record(
                    ForcedLayoutTrace.Entry(
                        duration: duration,
                        triggers: triggers,
                        reader: reader,
                        kind: .text
                    )
                )
            }
            refreshScrollTimelines(in: measurement)
            return true
        }
        // Style writes after a child-list mutation use the existing broader
        // damage classifier. They cannot safely combine with this fast path.
        guard styleMutation == nil, inlineStyleTargets == nil,
            change.parent.isElement, !change.parent.isInsideStyleElement,
            change.parent.root(composed: false).tag == "#document",
            styleOwnersUnchanged(for: change.parent)
        else { return false }
        let start = trace.map { _ in ContinuousClock.now }
        switch measurement.updateForChildListChanges(
            parents: [change.parent],
            styledChildren: styled,
            isStylesheetAffecting: { $0.containsStyleSheetAffectingNode }
        ) {
        case .unchanged:
            isFullyInvalidated = false
            if !pendingTriggers.isEmpty { pendingTriggers.removeAll(keepingCapacity: true) }
            return true
        case .reflow:
            isFullyInvalidated = false
            boxes = nil
            cachedHitRegions = nil
            cachedHitNodes = nil
            if let start, let trace, let reader {
                trace.record(
                    .init(
                        duration: start.duration(to: .now),
                        triggers: pendingTriggers,
                        reader: reader,
                        kind: .flow
                    )
                )
            }
            pendingTriggers.removeAll(keepingCapacity: true)
            refreshScrollTimelines(in: measurement)
            return true
        case .paintOnly, .repositionedOutOfFlow, .rebuild:
            return false
        }
    }

    func measureText<Result>(_ measure: (LayoutEngine, Double) -> Result?) -> Result? {
        guard let viewport, let current = currentLayout(reader: "measureText") else { return nil }
        return measure(current, viewport.scroll)
    }

    func box(for node: Node) -> ClientBox? {
        box(for: node, reader: "box")
    }

    /// Fast-path definite-extent reads (`offsetWidth`, `offsetHeight`,
    /// `clientWidth`, `clientHeight`) when layout is invalidated by style or
    /// DOM edits and the target's dimensions are provably independent of the
    /// rest of the document. Returns `nil` when a clean layout already exists
    /// or when full layout is required.
    func definiteDimension(for node: Node, isClient: Bool, isHorizontal: Bool) -> Double? {
        if layout != nil || (measurement != nil && textChange == nil) { return nil }
        if let candidate = presentedCandidate ?? measurementCandidate ?? measurement {
            return candidate.definiteDimension(for: node, isClient: isClient, isHorizontal: isHorizontal)
        }
        guard hasLaidOut, let viewport, let (sheet, timeline) = currentStyleContext?() else { return nil }
        return LayoutEngine.definiteDimension(
            for: node,
            isClient: isClient,
            isHorizontal: isHorizontal,
            sheet: sheet,
            viewport: viewport,
            timeline: timeline
        )
    }

    private func box(for node: Node, reader: String) -> ClientBox? {
        guard let viewport = resolveViewport(), let layout = currentLayout(reader: reader) else { return nil }
        let id = ObjectIdentifier(node)
        if let boxes, boxes.only == nil || boxes.only == id { return boxes.values[id] }
        let all = layout.clientBoxes(scroll: viewport.scroll)
        boxes = BoxIndex(values: all)
        return all[id]
    }

    func svgRects(for node: Node) -> [CGRect] {
        guard node.namespace == .svg,
            let outermost = node.elementAncestors.prefix(while: { $0.namespace == .svg })
                .last(where: { $0.tag == "svg" }),
            outermost !== node,
            let layout = currentLayout(reader: "svgRects"),
            let svgBox = box(for: outermost, reader: "svgRects"),
            let svgTransform = svgBox.svgTransform
        else { return [] }
        return layout.svgClientRects(of: node, contentTransform: svgTransform)
    }

    func elementDidScroll(_ node: Node) {
        needsObserverSample = true
        if !isSteppingSmoothScroll {
            elementSmoothScrolls.removeValue(forKey: ObjectIdentifier(node))
        }
        boxes = nil
        cachedHitRegions = nil
        didScroll?(node)
    }

    func scroll(
        _ node: Node,
        axis: WritableKeyPath<CGPoint, CGFloat>,
        to value: Double,
        behavior: ScrollBehavior = .auto
    ) -> Bool {
        if axis == \.x { return scroll(node, toLeft: value, top: nil, behavior: behavior) }
        return scroll(node, toLeft: nil, top: value, behavior: behavior)
    }

    @discardableResult
    func scroll(
        _ node: Node,
        toLeft left: Double?,
        top: Double?,
        relative: Bool = false,
        behavior: ScrollBehavior = .instant
    ) -> Bool {
        scrollWithDelta(node, toLeft: left, top: top, relative: relative, behavior: behavior).changed
    }

    private func scrollWithDelta(
        _ node: Node,
        toLeft left: Double?,
        top: Double?,
        relative: Bool = false,
        behavior: ScrollBehavior = .instant
    ) -> (changed: Bool, delta: CGVector) {
        guard left != nil || top != nil,
            let box = box(for: node, reader: "scroll"),
            let layout = currentLayout(reader: "scroll")
        else { return (false, .zero) }
        if box.scrollsViewport {
            let changed = scrollViewport(to: top, left: left, relative: relative, behavior: behavior)
            return (changed, .zero)
        }
        let point = Self.scrollTarget(from: box.scrollOffset, left: left, top: top, relative: relative)
        let maxOffset = CGPoint(
            x: max(0, box.scrollSize.width - box.size.width),
            y: max(0, box.scrollSize.height - box.size.height)
        )
        let clamped = layout.clampedScrollOffset(for: box, to: point)
        let target = layout.snappedScrollOffset(
            for: node,
            from: box.scrollOffset,
            proposed: clamped,
            maxOffset: maxOffset,
            portSize: box.size
        )
        let id = ObjectIdentifier(node)
        let delta = CGVector(dx: target.x - box.scrollOffset.x, dy: target.y - box.scrollOffset.y)
        if Self.isSmooth(behavior: behavior, cssSmooth: layout.isSmoothScroll(for: node)) {
            guard target != box.scrollOffset else {
                elementSmoothScrolls.removeValue(forKey: id)
                return (false, .zero)
            }
            let startTime = now()
            let duration = Self.smoothScrollDuration(from: box.scrollOffset, to: target)
            elementSmoothScrolls[id] = SmoothScroll(
                node: node,
                start: box.scrollOffset,
                target: target,
                startTime: startTime,
                duration: duration,
                nextStep: min(startTime + duration, startTime + Self.smoothScrollStep)
            )
            return (true, delta)
        }
        elementSmoothScrolls.removeValue(forKey: id)
        let changed = layout.scroll(box, to: target)
        if changed {
            boxes = nil
            cachedHitRegions = nil
            refreshScrollTimelines(in: layout)
        }
        return (changed, changed ? delta : .zero)
    }

    func interactionLayout() -> LayoutResult? {
        guard let viewport, var layout = currentLayout(reader: "interactionLayout") else { return nil }
        if layout.requiresPaintRebuild {
            self.layout = nil
            measurement = nil
            boxes = nil
            cachedHitRegions = nil
            guard let rebuilt = currentLayout(reader: "interactionLayout") else { return nil }
            layout = rebuilt
        }
        let savedPresent = layout.didPresent
        let savedObserver = layout.paintObserver
        layout.didPresent = nil
        layout.paintObserver = nil
        defer {
            layout.didPresent = savedPresent
            layout.paintObserver = savedObserver
        }
        let result = layout.paint(scroll: viewport.scroll)
        cachedHitRegions = result.hitRegions
        return result
    }

    private func hitRegions() -> [HitRegion]? {
        if hasCurrentLayout, let cachedHitRegions { return cachedHitRegions }
        return interactionLayout()?.hitRegions
    }

    /// CSSOM View §5 hit-testing in viewport CSS coordinates, retargeted to `scope`.
    func elements(at point: CGPoint, in document: Node, retargetTo scope: Node) -> [Node] {
        guard let viewport,
            point.x.isFinite, point.y.isFinite,
            point.x >= 0, point.y >= 0,
            point.x < viewport.size.width, point.y < viewport.size.height,
            let regions = hitRegions()
        else { return [] }

        let nodesByID: [ObjectIdentifier: Node]
        if let cachedHitNodes {
            nodesByID = cachedHitNodes
        } else {
            var resolved: [ObjectIdentifier: Node] = [:]
            for node in document.flatTreeDescendants where node.isElement {
                resolved[ObjectIdentifier(node)] = node
            }
            cachedHitNodes = resolved
            nodesByID = resolved
        }

        var result: [Node] = []
        var seen = Set<ObjectIdentifier>()
        for region in regions.reversed() where region.contains(point) {
            guard let node = nodesByID[region.nodeID], node.isConnected,
                node.root(composed: true) === document
            else { continue }
            if node.namespace == .svg, node.tag == "svg",
                let svgTransform = box(for: node, reader: "elementFromPoint")?.svgTransform,
                let layout = currentLayout(reader: "elementFromPoint")
            {
                for hit in layout.svgHitTargets(at: point, outermost: node, contentTransform: svgTransform) {
                    let target = hit.retargeted(against: scope)
                    if seen.insert(ObjectIdentifier(target)).inserted {
                        result.append(target)
                    }
                }
            }
            let target = node.retargeted(against: scope)
            if seen.insert(ObjectIdentifier(target)).inserted {
                result.append(target)
            }
        }
        if let rootElement = document.firstElementChild,
            seen.insert(ObjectIdentifier(rootElement)).inserted
        {
            result.append(rootElement)
        }
        return result
    }

    func element(at point: CGPoint, in document: Node, retargetTo scope: Node) -> Node? {
        elements(at: point, in: document, retargetTo: scope).first
    }

    /// CSSOM View §5 `document.caretPositionFromPoint(x, y)`.
    func caretPosition(at point: CGPoint, in document: Node) -> (node: Node, offset: Int, rect: CGRect?)? {
        guard let viewport,
            point.x.isFinite, point.y.isFinite,
            point.x >= 0, point.y >= 0,
            point.x < viewport.size.width, point.y < viewport.size.height
        else { return nil }
        if let hit = currentLayout(reader: "caretPosition")?.caretPosition(
            at: point,
            scroll: viewport.scroll
        ) {
            return (hit.node, hit.offset, hit.rect)
        }
        guard let target = element(at: point, in: document, retargetTo: document) else { return nil }
        let frame = box(for: target)?.rects.first
        return (target, 0, frame.map { CGRect(x: $0.minX, y: $0.minY, width: 0, height: $0.height) })
    }

    enum ScrollLogicalPosition: String {
        case start, center, end, nearest
    }

    /// CSSOM View §6 scroll an element into view across scrollable ancestors and the viewport.
    @discardableResult
    func scrollIntoView(
        _ node: Node,
        block: ScrollLogicalPosition,
        inline: ScrollLogicalPosition,
        behavior: ScrollBehavior = .auto
    ) -> Bool {
        guard let viewport, let targetBox = box(for: node, reader: "scrollIntoView"),
            let layout = currentLayout(reader: "scrollIntoView"),
            var target = layout.revealedElement(node, client: targetBox)
        else { return false }
        var scrolled = false
        var stoppedByFixed = targetBox.isFixedToViewport

        var ancestor = node.flatTreeParent
        while !stoppedByFixed, let current = ancestor {
            if current.isElement, let ancestorBox = box(for: current) {
                if !ancestorBox.scrollsViewport, let port = ancestorBox.scrollArea {
                    let area = target.area(in: ancestorBox)
                    let previous = ancestorBox.scrollOffset
                    var dx: CGFloat = 0
                    var dy: CGFloat = 0
                    if ancestorBox.scrollSize.width > ancestorBox.size.width {
                        dx = Self.scrollAxisDelta(
                            targetStart: area.minX,
                            targetEnd: area.maxX,
                            containerStart: port.minX,
                            containerEnd: port.maxX,
                            alignment: inline
                        )
                    }
                    if ancestorBox.scrollSize.height > ancestorBox.size.height {
                        dy = Self.scrollAxisDelta(
                            targetStart: area.minY,
                            targetEnd: area.maxY,
                            containerStart: port.minY,
                            containerEnd: port.maxY,
                            alignment: block
                        )
                    }
                    if dx != 0 || dy != 0 {
                        let step = scrollWithDelta(
                            current,
                            toLeft: dx != 0 ? previous.x + dx : nil,
                            top: dy != 0 ? previous.y + dy : nil,
                            behavior: behavior
                        )
                        if step.changed {
                            scrolled = true
                            target.scroll(by: step.delta)
                        }
                    }
                }
                if ancestorBox.isFixedToViewport { stoppedByFixed = true }
            }
            ancestor = current.flatTreeParent
        }

        if !stoppedByFixed {
            let area = target.area(in: nil)
            let port = layout.scrollArea(of: viewport.size)
            let dy = Self.scrollAxisDelta(
                targetStart: area.minY,
                targetEnd: area.maxY,
                containerStart: port.minY,
                containerEnd: port.maxY,
                alignment: block
            )
            if dy != 0, scrollViewport(to: viewport.scroll + dy, behavior: behavior) {
                scrolled = true
            }
        }
        return scrolled
    }

    private static func scrollAxisDelta(
        targetStart: CGFloat,
        targetEnd: CGFloat,
        containerStart: CGFloat,
        containerEnd: CGFloat,
        alignment: ScrollLogicalPosition
    ) -> CGFloat {
        switch alignment {
        case .start:
            return targetStart - containerStart
        case .end:
            return targetEnd - containerEnd
        case .center:
            return (targetStart + targetEnd) / 2 - (containerStart + containerEnd) / 2
        case .nearest:
            let startDelta = targetStart - containerStart
            let endDelta = targetEnd - containerEnd
            if (startDelta < 0 && endDelta > 0) || (startDelta > 0 && endDelta < 0) {
                return 0
            }
            let targetSize = targetEnd - targetStart
            let containerSize = containerEnd - containerStart
            if (startDelta < 0 && targetSize <= containerSize)
                || (endDelta > 0 && targetSize > containerSize)
            {
                return startDelta
            }
            if (endDelta > 0 && targetSize <= containerSize)
                || (startDelta < 0 && targetSize > containerSize)
            {
                return endDelta
            }
            return 0
        }
    }

    private static func scrollTarget(from start: CGPoint, left: Double?, top: Double?, relative: Bool)
        -> CGPoint
    {
        func coordinate(_ value: Double?, from origin: Double) -> Double {
            guard let value else { return origin }
            let distance = value.isFinite ? value : 0
            return relative ? origin + distance : distance
        }
        return CGPoint(x: coordinate(left, from: start.x), y: coordinate(top, from: start.y))
    }

    func scrollViewport(
        to top: Double?,
        left: Double? = nil,
        relative: Bool = false,
        behavior: ScrollBehavior = .instant
    ) -> Bool {
        guard left != nil || top != nil, let layout = currentLayout(reader: "scrollViewport"),
            let viewport
        else { return false }
        let start = CGPoint(x: layout.viewportScrollLeft, y: viewport.scroll)
        var target = Self.scrollTarget(from: start, left: left, top: top, relative: relative)
        if top != nil {
            let clamped = min(
                max(0, target.y.isFinite ? target.y : 0),
                max(0, layout.contentHeight - viewport.size.height)
            )
            target.y = layout.snappedViewportScrollOffset(
                from: start.y,
                proposed: clamped,
                viewportSize: viewport.size
            )
        }
        target.x = layout.clampedViewportLeft(target.x)
        guard target != start else {
            viewportSmoothScroll = nil
            return false
        }
        if Self.isSmooth(behavior: behavior, cssSmooth: layout.isSmoothScroll) {
            let startTime = now()
            let duration = Self.smoothScrollDuration(from: start, to: target)
            viewportSmoothScroll = SmoothScroll(
                start: start,
                target: target,
                startTime: startTime,
                duration: duration,
                nextStep: min(startTime + duration, startTime + Self.smoothScrollStep)
            )
            return true
        }
        viewportSmoothScroll = nil
        requestViewportScroll(to: target, in: layout)
        return true
    }

    private func requestViewportScroll(to target: CGPoint, in layout: LayoutEngine) {
        requestedScroll = target.y
        setViewportScroll(target.y, left: target.x, in: layout)
        // A scroll handler may change the layout before the next paint.
        if let viewport { didRequestViewportScroll?(layout, viewport) }
        refreshScrollTimelines(in: layout)
        didScroll?(nil)
    }

    /// A queued pointer may have been hit-tested at a different scroll position.
    /// Use it for event handlers and caret placement without dispatching a scroll
    /// or undoing a newer paint. A script's own scroll request still takes effect.
    func withPresentedScroll<Result>(_ offset: Double, _ operation: () throws -> Result) rethrows -> Result {
        guard let viewport, offset != viewport.scroll else { return try operation() }
        setViewportScroll(offset)
        defer { setViewportScroll(requestedScroll ?? viewport.scroll) }
        return try operation()
    }

    private func setViewportScroll(_ offset: Double, left: Double? = nil, in layout: LayoutEngine? = nil) {
        guard let viewport else { return }
        if let left, let layout { layout.viewportScrollLeft = left }
        let scrollLeft = layout?.viewportScrollLeft ?? viewport.scrollLeft
        guard offset != viewport.scroll || scrollLeft != viewport.scrollLeft else { return }
        needsObserverSample = true
        self.viewport = LayoutViewport(
            size: viewport.size,
            scroll: offset,
            scrollLeft: scrollLeft,
            scale: viewport.scale,
            scrollbarStyle: viewport.scrollbarStyle
        )
        boxes = nil
        cachedHitRegions = nil
    }

    /// Samples only while the layout timeline has an active scroll-driven
    /// effect; `LayoutEngine` performs that fast guard before walking boxes.
    func refreshScrollTimelines(in existingLayout: LayoutEngine? = nil) {
        guard let layout = existingLayout ?? currentLayout(reader: "scrollTimeline") else { return }
        layout.refreshScrollTimelines(scroll: viewport?.scroll ?? 0)
    }

    func takeRequestedScroll() -> Double? {
        defer { requestedScroll = nil }
        return requestedScroll
    }
}
