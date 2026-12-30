import CoreGraphics
import DOM
import Graphics

/// A clickable fragment and its HTML browsing context target.
public struct LinkRegion: Sendable, Equatable {
    public let nodeID: ObjectIdentifier
    public package(set) var rect: CGRect
    public let href: String
    public let target: String?
}

/// One position in sequential keyboard navigation. Rectangles are expressed
/// in viewport CSS pixels, including portions that are currently off screen.
public struct FocusTarget: Sendable, Identifiable, Equatable {
    public let id: ObjectIdentifier
    public let href: String?
    public let target: String?
    public package(set) var rects: [CGRect]
    public let tabIndex: Int?
    package var scrollClip: CGRect?
    package var isRangeInput = false
    package struct TextInput: Sendable, Equatable {
        package let editable: Bool
        package let secure: Bool
        package let selection: Range<Int>
        package let marked: Range<Int>?
        package let value: String?
        package struct Stop: Sendable, Equatable {
            package let offset: Int
            package let x: Double
        }
        package struct Line: Sendable, Equatable {
            package let top: Double
            package let height: Double
            package let stops: [Stop]
        }
        package let lines: [Line]
        package var origin: CGPoint
        package var canCopy: Bool { !secure && !selection.isEmpty }
    }
    package var textInput: TextInput?
    package var acceptsTextInput: Bool { textInput != nil }
    package var bounds: CGRect { rects.reduce(CGRect.null) { $0.union($1) } }

    package func offset(by point: CGPoint, clippedTo clip: CGRect? = nil) -> Self {
        var result = self
        result.rects = rects.map { $0.offsetBy(dx: point.x, dy: point.y) }
        let local = scrollClip?.offsetBy(dx: point.x, dy: point.y)
        result.scrollClip = clip.map { local?.intersection($0) ?? $0 } ?? local
        if let input = textInput, clip != nil || !input.lines.isEmpty {
            result.textInput?.origin = CGPoint(x: input.origin.x + point.x, y: input.origin.y + point.y)
        }
        return result
    }

    public init(id: ObjectIdentifier, href: String?, target: String? = nil, rects: [CGRect], tabIndex: Int?) {
        self.id = id
        self.href = href
        self.target = target
        self.rects = rects
        self.tabIndex = tabIndex
    }
}

/// Retain only curved boundaries and enclosing 3D/2D transforms in addition to
/// the rectangular intersection in the current coordinate space.
struct HitClip: Sendable {
    private final class OuterTransform: Sendable {
        let transform: Transform3D
        let clip: HitClip

        init(transform: Transform3D, clip: HitClip) {
            self.transform = transform
            self.clip = clip
        }
    }

    var bounds: CGRect
    private var curves: [HitBoundary] = []
    private var outer: OuterTransform?
    private(set) var transformDepth = 0

    init(bounds: CGRect) { self.bounds = bounds }

    private init(bounds: CGRect, curves: [HitBoundary], outer: OuterTransform?, transformDepth: Int) {
        self.bounds = bounds
        self.curves = curves
        self.outer = outer
        self.transformDepth = transformDepth
    }

    func transformed(by transform: Transform3D) -> Self {
        if transform.isIdentity { return self }
        return Self(
            bounds: .infinite,
            curves: [],
            outer: OuterTransform(transform: transform, clip: self),
            transformDepth: transformDepth + 1
        )
    }

    func intersecting(_ rect: CGRect, radii: CornerRadii) -> Self {
        var result = self
        result.bounds = bounds.intersection(rect)
        if radii != .zero, !result.bounds.isEmpty {
            result.curves.append(HitBoundary(path: radii.path(in: rect)))
        }
        return result
    }

    func intersecting(_ path: CGPath, evenOdd: Bool = false) -> Self {
        var result = self
        result.bounds = bounds.intersection(path.boundingBoxOfPath)
        if !result.bounds.isEmpty { result.curves.append(HitBoundary(path: path, evenOdd: evenOdd)) }
        return result
    }

    func contains(_ point: CGPoint) -> Bool {
        unprojectAndCheck(point) != nil
    }

    private func unprojectAndCheck(_ point: CGPoint) -> CGPoint? {
        let local: CGPoint
        if let outer {
            guard let parentPoint = outer.clip.unprojectAndCheck(point),
                let mapped = outer.transform.unproject(parentPoint)
            else { return nil }
            local = mapped
        } else {
            local = point
        }
        guard bounds.contains(local), curves.allSatisfy({ $0.contains(local) }) else { return nil }
        return local
    }

    func projectedBounds(stoppingAtDepth targetDepth: Int = 0) -> CGRect {
        projecting(bounds, stoppingAtDepth: targetDepth)
    }

    private func projecting(_ rect: CGRect, stoppingAtDepth targetDepth: Int) -> CGRect {
        let clipped = bounds.intersection(rect)
        guard !clipped.isNull, !clipped.isEmpty else { return .null }
        guard transformDepth > targetDepth, let outer else { return clipped }
        let mapped = outer.transform.projectedBounds(of: clipped) ?? .infinite
        return outer.clip.projecting(mapped, stoppingAtDepth: targetDepth)
    }
}

private struct HitBoundary: @unchecked Sendable {
    // An immutable path that only read-only hit testing uses.
    private let path: CGPath
    private let rule: CGPathFillRule

    init(path: CGPath, evenOdd: Bool = false) {
        self.path = path
        rule = evenOdd ? .evenOdd : .winding
    }

    func contains(_ point: CGPoint) -> Bool { path.contains(point, using: rule) }
}

/// A painted element area used for pointer targeting.
package struct HitRegion: Sendable {
    package let nodeID: ObjectIdentifier
    let clip: HitClip
    package let rect: CGRect

    package func contains(_ point: CGPoint) -> Bool { clip.contains(point) }

    package let linkHref: String?
    package let focusID: ObjectIdentifier?
    package let cursor: String
    package let containsEmbeddedContent: Bool
    package let hasWheelTarget: Bool
    package let isVideo: Bool
}

/// Keep inline fragments associated with the element that owns them, even
/// when the line breaks change on resize. Paint order is retained separately
/// for pointer targeting and link activation.
struct InteractionGeometry {
    private let inlineOutlines: Set<ObjectIdentifier>
    private let candidates: Set<ObjectIdentifier>
    private var translation = 0.0

    init(inlineOutlines: Set<ObjectIdentifier>, candidates: [Node]) {
        self.inlineOutlines = inlineOutlines
        self.candidates = Set(candidates.map(ObjectIdentifier.init))
    }

    private struct Rendered {
        let rect: CGRect
        let usesOwnBounds: Bool
    }

    private struct InteractionStyle {
        let cursor: String
        let pointerEvents: String
        let visibility: String
    }

    private struct RecordedHit {
        let node: Node
        let clip: HitClip
        let rect: CGRect
        let cursor: String
        let pointerEvents: String
        let selectableText: Bool?
        let containsEmbeddedContent: Bool
        let pseudoElement: String?
    }

    private struct Context3D {
        struct Plane {
            let transform: Transform3D
            let clipDepth: Int
            var localBounds: CGRect = .null
            var hits: [RecordedHit] = []
        }

        var planes: [Plane] = []
        var activePlaneIndex: Int?
    }

    private enum FragmentOwners {
        case none
        case single(Node)
        case multiple([Node])
    }

    var textLines: [FocusTarget.TextInput.Line] = []
    var textOrigin = CGPoint.zero
    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var fragmentOwners: [ObjectIdentifier: FragmentOwners] = [:]
    private var rendered: [ObjectIdentifier: Rendered] = [:]
    private var paintOrder: [ObjectIdentifier] = []
    private var painted = Set<ObjectIdentifier>()
    private var styles: [ObjectIdentifier: InteractionStyle] = [:]
    private var hits: [RecordedHit] = []
    private var contexts3D: [Context3D] = []

    var needsActive3DPlane: Bool {
        guard let last = contexts3D.last else { return false }
        return last.activePlaneIndex == nil
    }

    mutating func begin3DContext() {
        contexts3D.append(Context3D())
    }

    mutating func set3DPlane(transform: Transform3D, clipDepth: Int) {
        guard !contexts3D.isEmpty else { return }
        let last = contexts3D.count - 1
        contexts3D[last].planes.append(Context3D.Plane(transform: transform, clipDepth: clipDepth))
        contexts3D[last].activePlaneIndex = contexts3D[last].planes.count - 1
    }

    mutating func clearActive3DPlane() {
        guard !contexts3D.isEmpty else { return }
        contexts3D[contexts3D.count - 1].activePlaneIndex = nil
    }

    mutating func end3DContext() {
        guard let context = contexts3D.popLast() else { return }
        let nonEmpty = context.planes.filter { !$0.hits.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let order = Plane3D.depthSortedOrder(nonEmpty, transform: \.transform, bounds: \.localBounds)
        for index in order {
            for recorded in nonEmpty[index].hits {
                appendHit(recorded)
            }
        }
    }

    private mutating func appendHit(_ recorded: RecordedHit) {
        if !contexts3D.isEmpty {
            let last = contexts3D.count - 1
            if let index = contexts3D[last].activePlaneIndex {
                contexts3D[last].planes[index].hits.append(recorded)
                let planeRect = recorded.clip.projectedBounds(
                    stoppingAtDepth: contexts3D[last].planes[index].clipDepth
                )
                if !planeRect.isNull, !planeRect.isEmpty {
                    let current = contexts3D[last].planes[index].localBounds
                    contexts3D[last].planes[index].localBounds =
                        current.isNull ? planeRect : current.union(planeRect)
                }
                return
            }
        }
        hits.append(recorded)
    }

    /// A position in paint order, within the plane that receives the next hit.
    struct Mark {
        fileprivate let hits: Int
        fileprivate let plane: Int?
        fileprivate let planes: Int
    }

    var mark: Mark {
        guard let context = contexts3D.last else { return Mark(hits: hits.count, plane: nil, planes: 0) }
        return Mark(
            hits: context.activePlaneIndex.map { context.planes[$0].hits.count } ?? 0,
            plane: context.activePlaneIndex,
            planes: context.planes.count
        )
    }

    /// The hits recorded since `end` move behind those recorded since `start`.
    mutating func moveHits(since end: Mark, behind start: Mark) {
        guard let last = contexts3D.indices.last else {
            hits.moveTail(from: end.hits, to: start.hits)
            return
        }
        var planes = contexts3D[last].planes
        if let plane = start.plane, plane == end.plane, planes.count == end.planes {
            planes[plane].hits.moveTail(from: end.hits, to: start.hits)
            contexts3D[last].planes = planes
            return
        }
        guard planes.count > end.planes else { return }
        var tail = end.planes
        if let plane = start.plane, planes[plane].hits.count > start.hits {
            // The contents of this box share its plane. They stay in front of coplanar boxes.
            var contents = planes[plane]
            contents.hits.removeFirst(start.hits)
            planes[plane].hits.removeSubrange(start.hits...)
            planes.insert(contents, at: start.planes)
            tail += 1
        }
        planes.moveTail(from: tail, to: start.planes)
        contexts3D[last].planes = planes
        contexts3D[last].activePlaneIndex = nil
    }

    /// Keep the layout's fragment ownership and tab order. Only hit tests and
    /// the focused text control depend on which part of the document is shown.
    mutating func prepareForScroll(by delta: Double) {
        translation = delta
        hits = []
        contexts3D = []
        textLines = []
        textOrigin = .zero
    }

    mutating func record(
        _ node: Node,
        bounds: CGRect,
        usesOwnBounds: Bool,
        cursor: String,
        pointerEvents: String,
        visibility: String
    ) {
        guard !node.tag.hasPrefix("#") else { return }
        let id = ObjectIdentifier(node)
        styles[id] = InteractionStyle(cursor: cursor, pointerEvents: pointerEvents, visibility: visibility)
        guard candidates.contains(id) else { return }
        guard !bounds.isEmpty else { return }
        if rendered.updateValue(Rendered(rect: bounds, usesOwnBounds: usesOwnBounds), forKey: id) == nil,
            painted.insert(id).inserted
        {
            paintOrder.append(id)
        }
    }

    mutating func record(_ node: Node, fragment: CGRect, decoratedAncestors: Set<ObjectIdentifier>) {
        guard !fragment.isEmpty else { return }
        // The inline formatter supplies the real element, including for
        // generated text. Outlines and keyboard focus use the same line boxes.
        let nodeID = ObjectIdentifier(node)
        let owners: FragmentOwners
        if let cached = fragmentOwners[nodeID] {
            owners = cached
        } else {
            var list: [Node] = []
            var current: Node? = node
            while let owner = current {
                let id = ObjectIdentifier(owner)
                if let cachedAncestor = fragmentOwners[id] {
                    switch cachedAncestor {
                    case .none: break
                    case .single(let item): list.append(item)
                    case .multiple(let items): list.append(contentsOf: items)
                    }
                    break
                }
                if candidates.contains(id) || inlineOutlines.contains(id) {
                    list.append(owner)
                }
                current = owner.flatTreeParent
            }
            owners = list.isEmpty ? .none : list.count == 1 ? .single(list[0]) : .multiple(list)
            fragmentOwners[nodeID] = owners
        }
        switch owners {
        case .none:
            return
        case .single(let owner):
            let id = ObjectIdentifier(owner)
            if owner !== node, !decoratedAncestors.isEmpty, decoratedAncestors.contains(id) { return }
            fragments[id, default: []].appendFragment(fragment)
            if painted.insert(id).inserted { paintOrder.append(id) }
        case .multiple(let list):
            for owner in list {
                let id = ObjectIdentifier(owner)
                if owner !== node, !decoratedAncestors.isEmpty, decoratedAncestors.contains(id) { continue }
                fragments[id, default: []].appendFragment(fragment)
                if painted.insert(id).inserted { paintOrder.append(id) }
            }
        }
    }

    mutating func recordHit(
        _ node: Node,
        bounds: CGRect,
        clippingTo clip: HitClip,
        radii: CornerRadii = .zero,
        cursor: String,
        pointerEvents: String,
        selectableText: Bool? = nil,
        containsEmbeddedContent: Bool = false,
        pseudoElement: String? = nil
    ) {
        guard !node.tag.hasPrefix("#"), !node.isBlockedByModalDialog else { return }
        let region = clip.intersecting(bounds, radii: radii)
        let projected = region.projectedBounds()
        guard !projected.isNull, !projected.isEmpty else { return }
        appendHit(
            RecordedHit(
                node: node,
                clip: region,
                rect: projected,
                cursor: cursor,
                pointerEvents: pointerEvents,
                selectableText: selectableText,
                containsEmbeddedContent: containsEmbeddedContent,
                pseudoElement: pseudoElement
            )
        )
    }

    @discardableResult
    mutating func apply(to result: inout LayoutResult, candidates: [Node])
        -> ScrollGeometry.CachedInteractions
    {
        fragmentOwners.removeAll()
        var cache = ActionCache(expectedNodeCount: styles.count)
        var links: [ObjectIdentifier: [LinkRegion]] = [:]
        var focusOrder: [Int] = []
        var textInputs: [(index: Int, node: Node)] = []
        for node in candidates where !cache.isExcluded(node) && !isHidden(node) {
            let id = ObjectIdentifier(node)
            let rects = rectangles(for: node)
            guard !rects.isEmpty else { continue }
            let href = node.tag == "a" ? node["href"] : nil
            let target = href == nil ? nil : node["target"]
            if let href {
                links[id] = rects.map { LinkRegion(nodeID: id, rect: $0, href: href, target: target) }
            }
            var focus = FocusTarget(
                id: id,
                href: href,
                target: target,
                rects: rects,
                tabIndex: node.parsedTabIndex
            )
            focus.scrollClip = result.scrollPorts[id]?.ancestor(of: id)?.clip
            focus.isRangeInput = node.isRangeInput
            let index = result.programmaticFocusTargets.count
            if let selection = node.textSelection {
                let focused = node.userActionState.contains(.focus)
                focus.textInput = .init(
                    editable: node["readonly"] == nil,
                    secure: node.isPasswordField,
                    selection: selection.range,
                    marked: node.markedTextRange,
                    value: focused && !node.isPasswordField ? node.editingValue.text : nil,
                    lines: focused ? textLines : [],
                    origin: focused ? textOrigin : .zero
                )
                textInputs.append((index, node))
            }
            result.programmaticFocusTargets.append(focus)
            if focus.tabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable {
                focusOrder.append(index)
            }
        }
        for id in paintOrder {
            if let regions = links[id] { result.links.append(contentsOf: regions) }
        }
        // HTML §6.6.3. Positive tabindex groups come before ordinarily
        // focusable elements. Swift's stable sort preserves tree order in ties.
        focusOrder.sort {
            let lhs = result.programmaticFocusTargets[$0].tabIndex ?? 0
            let rhs = result.programmaticFocusTargets[$1].tabIndex ?? 0
            if lhs == 0 || rhs == 0 { return lhs > rhs }
            return lhs < rhs
        }
        result.focusTargets.reserveCapacity(focusOrder.count)
        for index in focusOrder {
            result.focusTargets.append(result.programmaticFocusTargets[index])
        }
        applyHitRegions(to: &result, cache: &cache)
        return ScrollGeometry.CachedInteractions(
            links: result.links,
            programmaticFocusTargets: result.programmaticFocusTargets,
            focusOrder: focusOrder,
            textInputs: textInputs
        )
    }

    func applyCached(
        _ cached: ScrollGeometry.CachedInteractions,
        delta: Double,
        to result: inout LayoutResult
    ) {
        if delta == 0 {
            result.links = cached.links
        } else {
            var links = cached.links
            for i in links.indices {
                links[i].rect.origin.y += delta
            }
            result.links = links
        }
        var programmatic = cached.programmaticFocusTargets
        if delta != 0 {
            for i in programmatic.indices {
                for j in programmatic[i].rects.indices {
                    programmatic[i].rects[j].origin.y += delta
                }
                if let clip = programmatic[i].scrollClip {
                    programmatic[i].scrollClip = clip.offsetBy(dx: 0, dy: delta)
                }
            }
        }
        for (index, node) in cached.textInputs {
            if let selection = node.textSelection {
                let focused = node.userActionState.contains(.focus)
                programmatic[index].textInput = .init(
                    editable: node["readonly"] == nil,
                    secure: node.isPasswordField,
                    selection: selection.range,
                    marked: node.markedTextRange,
                    value: focused && !node.isPasswordField ? node.editingValue.text : nil,
                    lines: focused ? textLines : [],
                    origin: focused ? textOrigin : .zero
                )
            } else {
                programmatic[index].textInput = nil
            }
        }
        var focusTargets: [FocusTarget] = []
        focusTargets.reserveCapacity(cached.focusOrder.count)
        for index in cached.focusOrder {
            focusTargets.append(programmatic[index])
        }
        result.programmaticFocusTargets = programmatic
        result.focusTargets = focusTargets
        var cache = ActionCache(expectedNodeCount: styles.count)
        applyHitRegions(to: &result, cache: &cache)
    }

    private func applyHitRegions(to result: inout LayoutResult, cache: inout ActionCache) {
        var regions: [HitRegion] = []
        regions.reserveCapacity(hits.count)
        let hasScrollPorts = !result.scrollPorts.isEmpty
        var lastStyleID: ObjectIdentifier?
        var lastStyle: InteractionStyle?
        var lastActionID: ObjectIdentifier?
        var lastAction: (linkHref: String?, focusID: ObjectIdentifier?)?
        var lastWheelID: ObjectIdentifier?
        var lastWheel = false
        for hit in hits {
            let id = ObjectIdentifier(hit.node)
            let isBackdrop = hit.pseudoElement == "backdrop"
            // Inline text and pseudo-element boxes have the computed style of their own box,
            // which may differ from the element's.
            let style: InteractionStyle?
            let visibility: String?
            if hit.pseudoElement != nil {
                style = nil
                visibility = nil
            } else {
                let elementStyle: InteractionStyle?
                if lastStyleID == id {
                    elementStyle = lastStyle
                } else {
                    elementStyle = styles[id]
                    lastStyleID = id
                    lastStyle = elementStyle
                }
                style = hit.selectableText == nil ? elementStyle : nil
                visibility = elementStyle?.visibility
            }
            // Paint already skipped a hidden pseudo-element. A visible one takes hits for a hidden element.
            if let visibility, Self.isVisibilityHidden(visibility) { continue }
            if Self.isPointerEventsNone(style?.pointerEvents ?? hit.pointerEvents) { continue }
            let action: (linkHref: String?, focusID: ObjectIdentifier?)?
            if lastActionID == id {
                action = lastAction
            } else {
                action = cache.action(for: hit.node)
                lastActionID = id
                lastAction = action
            }
            guard let action else { continue }
            let fallback = cache.resolvedCursorFallback(style?.cursor ?? hit.cursor)
            let cursor =
                if !fallback.isEmpty, fallback != "auto" {
                    fallback
                } else if action.linkHref != nil {
                    "pointer"
                } else if hit.selectableText == true {
                    "text"
                } else {
                    "auto"
                }
            let hasWheelTarget: Bool
            if isBackdrop || !hasScrollPorts {
                hasWheelTarget = false
            } else if lastWheelID == id {
                hasWheelTarget = lastWheel
            } else {
                hasWheelTarget = result.scrollPorts[id]?.acceptsWheel == true
                lastWheelID = id
                lastWheel = hasWheelTarget
            }
            regions.append(
                HitRegion(
                    nodeID: id,
                    clip: hit.clip,
                    rect: hit.rect,
                    linkHref: action.linkHref,
                    focusID: action.focusID,
                    cursor: cursor,
                    containsEmbeddedContent: hit.containsEmbeddedContent,
                    // The element's scroll container and media area do not include its ::backdrop.
                    hasWheelTarget: hasWheelTarget,
                    isVideo: !isBackdrop && hit.node.namespace == .html && hit.node.tag == "video"
                )
            )
        }
        result.hitRegions = regions
    }

    private func rectangles(for target: Node) -> [CGRect] {
        let id = ObjectIdentifier(target)
        let fragments = fragments[id] ?? []
        if let rendered = rendered[id], rendered.usesOwnBounds || fragments.isEmpty {
            return [rendered.rect.offsetBy(dx: 0, dy: translation)]
        }
        return shifted(fragments)
    }

    private func shifted(_ rects: [CGRect]) -> [CGRect] {
        translation == 0 ? rects : rects.map { $0.offsetBy(dx: 0, dy: translation) }
    }

    func outlineRects(for box: Box, bounds: CGRect) -> [CGRect] {
        if box.displayKind == .inline, let runs = fragments[ObjectIdentifier(box.node)] {
            return shifted(runs)
        }
        return [bounds]
    }

    private struct ActionCache {
        struct NodeState {
            let isInert: Bool
            let inClosedDetails: Bool
            let linkHref: String?
            let focusID: ObjectIdentifier?
        }

        private var states: [ObjectIdentifier: NodeState] = [:]
        private var modalByDocument: [ObjectIdentifier: Node?] = [:]
        private var modalBlocked: [ObjectIdentifier: Bool] = [:]
        private var inDisabledFieldset: [ObjectIdentifier: Bool] = [:]
        private var firstSummaries: [ObjectIdentifier: ObjectIdentifier?] = [:]
        private var firstLegends: [ObjectIdentifier: ObjectIdentifier?] = [:]
        private var cursorFallbacks: [String: String] = [:]
        private var walkStack: [Node] = []
        private var parentStack: [Node?] = []
        private var modalStack: [Node] = []
        private var fieldsetStack: [Node] = []
        private var lastDocID: ObjectIdentifier?
        private var lastDocTopModal: Node?

        init(expectedNodeCount: Int) {
            if expectedNodeCount > 0 {
                states.reserveCapacity(expectedNodeCount)
            }
        }

        mutating func action(for node: Node) -> (linkHref: String?, focusID: ObjectIdentifier?)? {
            if isBlockedByModal(node) { return nil }
            let state = resolve(node)
            if state.isInert { return nil }
            return (state.linkHref, state.focusID)
        }

        mutating func isExcluded(_ node: Node) -> Bool {
            if node.tag == "input", node["type"]?.asciiLowercased == "hidden" { return true }
            let state = resolve(node)
            if state.isInert || state.inClosedDetails { return true }
            if isBlockedByModal(node) { return true }
            return isDisabledFormControl(node)
        }

        mutating func resolvedCursorFallback(_ value: String) -> String {
            switch value {
            case "auto", "pointer", "text", "default", "move", "grab", "grabbing", "not-allowed", "crosshair",
                "help", "wait", "progress", "col-resize", "row-resize", "ew-resize", "ns-resize",
                "none", "cell", "copy", "alias", "context-menu", "zoom-in", "zoom-out":
                return value
            default:
                if let cached = cursorFallbacks[value] { return cached }
                let start = value.lastIndex(of: ",").map { value.index(after: $0) } ?? value.startIndex
                let fallback = value[start...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                cursorFallbacks[value] = fallback
                return fallback
            }
        }

        private mutating func computeState(
            for candidate: Node,
            id: ObjectIdentifier,
            parent: Node?,
            parentState: NodeState
        ) -> NodeState {
            if parentState.isInert { return parentState }
            let inClosedDetails =
                parentState.inClosedDetails
                || (parent.map {
                    $0.tag == "details" && $0["open"] == nil && firstSummaryID(of: $0) != id
                } ?? false)
            let blocked = isBlockedByModal(candidate)
            let anchorHref = !blocked && candidate.tag == "a" ? candidate["href"] : nil
            let linkHref = anchorHref ?? parentState.linkHref
            let focusID: ObjectIdentifier?
            if (anchorHref != nil || candidate.canReceiveInteraction)
                && !isExcludedKnownNotInert(
                    candidate,
                    inClosedDetails: inClosedDetails,
                    isBlocked: blocked
                )
            {
                focusID = id
            } else {
                focusID = parentState.focusID
            }
            return NodeState(
                isInert: false,
                inClosedDetails: inClosedDetails,
                linkHref: linkHref,
                focusID: focusID
            )
        }

        private mutating func resolve(_ node: Node) -> NodeState {
            let startID = ObjectIdentifier(node)
            if let cached = states[startID] { return cached }
            if node["inert"] != nil {
                let inertState = NodeState(
                    isInert: true,
                    inClosedDetails: false,
                    linkHref: nil,
                    focusID: nil
                )
                states[startID] = inertState
                return inertState
            }
            // Fast path: paint order is mostly top-down, so the flat-tree parent is usually cached.
            let firstParent = node.flatTreeParent
            if firstParent == nil {
                let state = computeState(
                    for: node,
                    id: startID,
                    parent: nil,
                    parentState: NodeState(
                        isInert: false,
                        inClosedDetails: false,
                        linkHref: nil,
                        focusID: nil
                    )
                )
                states[startID] = state
                return state
            }
            if let firstParent, let parentState = states[ObjectIdentifier(firstParent)] {
                let state = computeState(
                    for: node,
                    id: startID,
                    parent: firstParent,
                    parentState: parentState
                )
                states[startID] = state
                return state
            }

            walkStack.removeAll(keepingCapacity: true)
            parentStack.removeAll(keepingCapacity: true)
            walkStack.append(node)
            parentStack.append(firstParent)
            var current = firstParent
            var base: NodeState?
            while let candidate = current {
                let id = ObjectIdentifier(candidate)
                if let cached = states[id] {
                    base = cached
                    break
                }
                if candidate["inert"] != nil {
                    let inertState = NodeState(
                        isInert: true,
                        inClosedDetails: false,
                        linkHref: nil,
                        focusID: nil
                    )
                    states[id] = inertState
                    base = inertState
                    break
                }
                let parent = candidate.flatTreeParent
                walkStack.append(candidate)
                parentStack.append(parent)
                current = parent
            }

            var parentState =
                base ?? NodeState(isInert: false, inClosedDetails: false, linkHref: nil, focusID: nil)
            while let candidate = walkStack.popLast() {
                let parent = parentStack.popLast() ?? nil
                let id = ObjectIdentifier(candidate)
                let state = computeState(
                    for: candidate,
                    id: id,
                    parent: parent,
                    parentState: parentState
                )
                states[id] = state
                parentState = state
            }
            return parentState
        }

        private mutating func isExcludedKnownNotInert(
            _ node: Node,
            inClosedDetails: Bool,
            isBlocked: Bool
        ) -> Bool {
            if node.tag == "input", node["type"]?.asciiLowercased == "hidden" { return true }
            if isBlocked || inClosedDetails { return true }
            return isDisabledFormControl(node)
        }

        private mutating func isBlockedByModal(_ node: Node) -> Bool {
            guard let document = node.nodeDocument else { return false }
            let docID = ObjectIdentifier(document)
            let top: Node?
            if lastDocID == docID {
                top = lastDocTopModal
            } else {
                if let cached = modalByDocument[docID] {
                    top = cached
                } else {
                    let found = document.topModalDialog
                    modalByDocument[docID] = found
                    top = found
                }
                lastDocID = docID
                lastDocTopModal = top
            }
            guard let top else { return false }

            let startID = ObjectIdentifier(node)
            if let cached = modalBlocked[startID] { return cached }

            modalStack.removeAll(keepingCapacity: true)
            var current: Node? = node
            var base = false
            while let candidate = current {
                if candidate === top {
                    base = false
                    break
                }
                let id = ObjectIdentifier(candidate)
                let sameDocument = candidate.nodeDocument === document
                if sameDocument, let cached = modalBlocked[id] {
                    base = cached
                    break
                }
                let parent = candidate.flatTreeParent
                if parent == nil {
                    base = candidate.root(composed: true) === document
                    if sameDocument { modalBlocked[id] = base }
                    break
                }
                if sameDocument { modalStack.append(candidate) }
                current = parent
            }

            while let candidate = modalStack.popLast() {
                modalBlocked[ObjectIdentifier(candidate)] = base
            }
            return base
        }

        private mutating func isDisabledFormControl(_ node: Node) -> Bool {
            switch node.tag {
            case "button", "input", "select", "textarea": break
            default:
                if !node.isFormAssociatedCustomElement { return false }
            }
            if node["disabled"] != nil { return true }
            return isInDisabledFieldset(node)
        }

        private mutating func isInDisabledFieldset(_ node: Node) -> Bool {
            fieldsetStack.removeAll(keepingCapacity: true)
            var current = node
            var base = false
            while let parent = current.parent {
                let childID = ObjectIdentifier(current)
                if parent.tag == "fieldset", parent["disabled"] != nil,
                    firstLegendID(of: parent) != childID
                {
                    base = true
                    break
                }
                let parentID = ObjectIdentifier(parent)
                if let cached = inDisabledFieldset[parentID] {
                    base = cached
                    break
                }
                fieldsetStack.append(parent)
                current = parent
            }
            for ancestor in fieldsetStack.reversed() {
                inDisabledFieldset[ObjectIdentifier(ancestor)] = base
            }
            return base
        }

        private mutating func firstSummaryID(of node: Node) -> ObjectIdentifier? {
            let id = ObjectIdentifier(node)
            if let cached = firstSummaries[id] { return cached }
            let found = node.children.first(where: { $0.tag == "summary" }).map(ObjectIdentifier.init)
            firstSummaries[id] = found
            return found
        }

        private mutating func firstLegendID(of node: Node) -> ObjectIdentifier? {
            let id = ObjectIdentifier(node)
            if let cached = firstLegends[id] { return cached }
            let found = node.children.first(where: { $0.tag == "legend" }).map(ObjectIdentifier.init)
            firstLegends[id] = found
            return found
        }
    }

    private static func isVisibilityHidden(_ raw: String) -> Bool {
        switch raw {
        case "", "visible": false
        case "hidden", "collapse": true
        default: Visibility(raw).isHidden
        }
    }

    private static func isPointerEventsNone(_ raw: String) -> Bool {
        switch raw {
        case "", "auto", "all", "visible", "painted", "fill", "stroke", "visiblepainted", "visiblefill",
            "visiblestroke", "bounding-box":
            false
        case "none":
            true
        default:
            PointerEvents(raw).isNone
        }
    }

    private func isHidden(_ node: Node) -> Bool {
        guard let visibility = styles[ObjectIdentifier(node)]?.visibility else { return false }
        return Self.isVisibilityHidden(visibility)
    }
}

extension Array where Element == CGRect {
    mutating func appendFragment(_ rect: CGRect) {
        if let previous = last, previous.minY == rect.minY, previous.height == rect.height,
            previous.maxX >= rect.minX, rect.maxX >= previous.minX
        {
            self[endIndex - 1] = previous.union(rect)
        } else {
            append(rect)
        }
    }
}
