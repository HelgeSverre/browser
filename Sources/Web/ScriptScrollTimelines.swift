import CSS
import CoreGraphics
import DOM
import Foundation
import JavaScript
import Layout

enum ScriptTimelineSource {
    case automatic
    case none
    case element(Node, JSObject)
}

/// The script-visible state for the Scroll-driven Animations timelines. The
/// source wrapper is retained and traced: a timeline can outlive the script
/// variable that originally named its source element.
class ScrollTimelineState: TimelineState {
    let axis: String
    weak var sourceNode: Node?
    let sourceObject: JSObject?
    let sourceIsNull: Bool

    init(bridge: ScriptBridge, source: ScriptTimelineSource, axis: String) {
        self.axis = axis
        switch source {
        case .automatic:
            sourceNode = nil
            sourceObject = nil
            sourceIsNull = false
        case .none:
            sourceNode = nil
            sourceObject = nil
            sourceIsNull = true
        case .element(let node, let object):
            sourceNode = node
            sourceObject = object
            sourceIsNull = false
        }
        super.init(bridge: bridge, origin: 0)
    }

    override var isProgressBased: Bool { true }

    func isHorizontal(in bridge: ScriptBridge, source: Node? = nil) -> Bool {
        if axis == "x" { return true }
        if axis == "y" { return false }
        let node = source ?? sourceNode ?? bridge.document.firstElementChild
        let writingMode = node.flatMap { bridge.computedStyle($0, nil)["writing-mode"] } ?? ""
        return ScrollTimelineAxis(rawValue: axis)?.isHorizontal(writingMode: writingMode) ?? false
    }

    func sourceBox(in bridge: ScriptBridge) -> ClientBox? {
        guard !sourceIsNull else { return nil }
        let node = sourceNode ?? bridge.document.firstElementChild
        return node.flatMap { bridge.clientGeometry?.box(for: $0) }
    }

    func scrollSample(in bridge: ScriptBridge) -> (offset: Double, extent: Double)? {
        guard let box = sourceBox(in: bridge) else { return nil }
        let horizontal = isHorizontal(in: bridge)
        let offset = horizontal ? Double(box.scrollOffset.x) : Double(box.scrollOffset.y)
        let extent =
            horizontal
            ? Double(box.scrollSize.width - box.size.width) : Double(box.scrollSize.height - box.size.height)
        guard extent > 0, extent.isFinite else { return nil }
        return (min(extent, abs(offset)), extent)
    }

    func progress(in bridge: ScriptBridge) -> Double? {
        scrollSample(in: bridge).map { $0.offset / $0.extent }
    }

    /// CSS `scroll(nearest ...)` is equivalent to an explicit source only
    /// when no intervening element scrolls on the selected axis.
    func isNearestSource(for target: Node, in bridge: ScriptBridge) -> Bool {
        guard let source = sourceNode, source.contains(target) else { return false }
        let horizontal = isHorizontal(in: bridge, source: source)
        for node in target.elementAncestors {
            guard let box = bridge.clientGeometry?.box(for: node) else { return false }
            let scrolls =
                horizontal
                ? box.scrollSize.width > box.size.width : box.scrollSize.height > box.size.height
            if node === source { return scrolls }
            if scrolls { return false }
        }
        return false
    }

    override func currentTime(in bridge: ScriptBridge) -> JSValue? {
        progress(in: bridge).map { .object(bridge.typedOM.make(.unit($0 * 100, "percent"))) }
    }

    override func numericTime(in bridge: ScriptBridge) -> Double? {
        progress(in: bridge).map { $0 * 100 }
    }

    override func duration(in bridge: ScriptBridge) -> JSValue {
        .object(bridge.typedOM.make(.unit(100, "percent")))
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        if let sourceObject { graph.visit(.object(sourceObject)) }
    }
}

final class ViewTimelineState: ScrollTimelineState {
    weak var subjectNode: Node?
    let subjectObject: JSObject
    let inset: ViewTimelineInset

    init(
        bridge: ScriptBridge,
        subject: (Node, JSObject),
        axis: String,
        inset: ViewTimelineInset
    ) {
        subjectNode = subject.0
        subjectObject = subject.1
        self.inset = inset
        super.init(bridge: bridge, source: .automatic, axis: axis)
    }

    func nearestSource(in bridge: ScriptBridge) -> Node? {
        subjectNode?.elementAncestors.first { node in
            guard let box = bridge.clientGeometry?.box(for: node) else { return false }
            return isHorizontal(in: bridge, source: node)
                ? box.scrollSize.width > box.size.width : box.scrollSize.height > box.size.height
        } ?? bridge.document.firstElementChild
    }

    override func progress(in bridge: ScriptBridge) -> Double? {
        guard let metrics = metrics(in: bridge) else { return nil }
        let span = metrics.cover.end - metrics.cover.start
        guard span > 0 else { return nil }
        // The timeline can precede or follow its cover interval. Effects handle fill separately.
        return (metrics.scrollOffset - metrics.cover.start) / span
    }

    func metrics(in bridge: ScriptBridge) -> ViewTimelineMetrics? {
        guard let subject = subjectNode, let subjectBox = bridge.clientGeometry?.box(for: subject),
            let subjectFrame = subjectBox.rects.first
        else { return nil }
        guard let node = nearestSource(in: bridge), let source = bridge.clientGeometry?.box(for: node),
            let frame = source.rects.first
        else { return nil }
        let horizontal = isHorizontal(in: bridge, source: node)
        let subjectStart = horizontal ? Double(subjectFrame.minX) : Double(subjectFrame.minY)
        let subjectSize = horizontal ? Double(subjectFrame.width) : Double(subjectFrame.height)
        guard subjectSize >= 0 else { return nil }
        let portSize = horizontal ? Double(source.size.width) : Double(source.size.height)
        let extent = horizontal ? Double(source.scrollSize.width) : Double(source.scrollSize.height)
        guard extent > portSize else { return nil }
        let offset = horizontal ? Double(source.scrollOffset.x) : Double(source.scrollOffset.y)
        // Recover the physical subject position using the signed CSSOM
        // displacement. Timeline progress uses distance from the start edge.
        let origin = horizontal ? source.scrollRangeOrigin.x : source.scrollRangeOrigin.y
        let portStart: Double
        if source.scrollsViewport {
            portStart = 0
        } else {
            portStart = horizontal ? frame.minX + source.borderOffset.x : frame.minY + source.borderOffset.y
        }
        let padding: (start: Double, end: Double)?
        switch (inset.start, inset.end) {
        case (.auto, _), (_, .auto):
            padding = bridge.resolvedScrollPadding(
                of: node,
                horizontal: horizontal,
                scrollportSize: portSize
            )
        default:
            padding = nil
        }
        func pixels(_ edge: ViewTimelineInsetEdge, automaticInset: Double) -> Double {
            switch edge {
            case .auto: return automaticInset
            case .percentage(let ratio): return portSize * ratio
            case .length(let value, "px"): return value
            case .length, .calculation:
                return edge.resolve(scrollportSize: portSize, lengths: bridge.timelineLengths(for: subject))
            }
        }
        // Client rectangles already include the current scroll displacement.
        return ViewTimelineMetrics(
            subjectStart: subjectStart - portStart + offset + origin,
            subjectSize: subjectSize,
            scrollportSize: portSize,
            insetStart: pixels(inset.start, automaticInset: padding?.start ?? 0),
            insetEnd: pixels(inset.end, automaticInset: padding?.end ?? 0),
            scrollOffset: abs(offset)
        )
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        super.visitReferences(&graph)
        graph.visit(.object(subjectObject))
    }
}

extension ScriptBridge {
    func installScrollTimelineInterfaces(inheriting animationTimeline: JSObject) {
        let scroll = context.installHostInterface(
            "ScrollTimeline",
            length: 0,
            inheriting: animationTimeline
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = arguments.first ?? .undefined
            let source = try scrollTimelineSource(from: options)
            let axis = try scrollTimelineAxis(from: options)
            object.hostState = ScrollTimelineState(bridge: self, source: source, axis: axis)
        }
        scroll.getter("source") { receiver in
            let state = try TimelineState.from(receiver) as? ScrollTimelineState
            guard let state, let bridge = state.bridge else { return .null }
            if let source = state.sourceObject { return .object(source) }
            if state.sourceIsNull { return .null }
            return bridge.document.firstElementChild.map(bridge.wrap) ?? .null
        }
        scroll.getter("axis") { receiver in
            guard let state = try TimelineState.from(receiver) as? ScrollTimelineState else {
                throw JSError.type("Expected a ScrollTimeline")
            }
            return .string(state.axis)
        }

        let view = context.installHostInterface(
            "ViewTimeline",
            length: 0,
            inheriting: scroll.prototype
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = arguments.first ?? .undefined
            guard case .object(let optionsObject) = options else {
                throw JSError.type("ViewTimelineOptions requires a subject")
            }
            let subjectValue = try context.property("subject", of: .object(optionsObject))
            guard case .object(let subjectObject) = subjectValue,
                let subject = nodeWrapperTarget(subjectObject), subject.isElement
            else { throw JSError.type("ViewTimeline subject must be an Element") }
            let axis = try scrollTimelineAxis(from: options)
            let inset = try viewTimelineInset(from: options)
            object.hostState = ViewTimelineState(
                bridge: self,
                subject: (subject, subjectObject),
                axis: axis,
                inset: inset
            )
        }
        view.getter("subject") { receiver in
            guard let state = try TimelineState.from(receiver) as? ViewTimelineState else {
                throw JSError.type("Expected a ViewTimeline")
            }
            return .object(state.subjectObject)
        }
        view.getter("source") { receiver in
            guard let state = try TimelineState.from(receiver) as? ViewTimelineState,
                let bridge = state.bridge
            else { return .null }
            return bridge.wrap(state.nearestSource(in: bridge))
        }
        for name in ["startOffset", "endOffset"] {
            view.getter(name) { receiver in
                guard let state = try TimelineState.from(receiver) as? ViewTimelineState else {
                    throw JSError.type("Expected a ViewTimeline")
                }
                guard let bridge = state.bridge, let metrics = state.metrics(in: bridge) else { return .null }
                let offset = name == "startOffset" ? metrics.cover.start : metrics.cover.end
                return .object(bridge.typedOM.make(.unit(offset, "px")))
            }
        }
        view.getter("inset") { [weak self] receiver in
            guard let self, let state = try TimelineState.from(receiver) as? ViewTimelineState else {
                throw JSError.type("Expected a ViewTimeline")
            }
            func typed(_ edge: ViewTimelineInsetEdge) -> JSValue {
                switch edge {
                case .auto: return .object(typedOM.make(.keyword("auto"), property: "view-timeline-inset"))
                case .percentage(let ratio): return .object(typedOM.make(.unit(ratio * 100, "percent")))
                case .length(let value, let unit): return .object(typedOM.make(.unit(value, unit)))
                case .calculation(let expression): return .object(typedOM.make(expression))
                }
            }
            return try context.makeArray([typed(state.inset.start), typed(state.inset.end)])
        }
    }

    private func scrollTimelineSource(from options: JSValue) throws -> ScriptTimelineSource {
        guard case .object(let object) = options else {
            if case .undefined = options { return .automatic }
            throw JSError.type("ScrollTimelineOptions must be an object")
        }
        let value = try context.property("source", of: .object(object))
        switch value {
        case .undefined: return .automatic
        case .null: return .none
        case .object(let source):
            guard let node = nodeWrapperTarget(source), node.isElement else {
                throw JSError.type("ScrollTimeline source must be an Element")
            }
            return .element(node, source)
        default: throw JSError.type("ScrollTimeline source must be an Element")
        }
    }

    private func scrollTimelineAxis(from options: JSValue) throws -> String {
        guard case .object(let object) = options else { return "block" }
        let value = try context.property("axis", of: .object(object))
        if case .undefined = value { return "block" }
        let axis = try context.string(value)
        guard ["block", "inline", "x", "y"].contains(axis) else {
            throw JSError.type("Invalid scroll timeline axis")
        }
        return axis
    }

    private func viewTimelineInset(from options: JSValue) throws -> ViewTimelineInset {
        guard case .object(let object) = options else { return .auto }
        let value = try context.property("inset", of: .object(object))
        switch value {
        case .undefined, .null: return .auto
        case .string(let text):
            guard let inset = ScrollTimeline.parseInset(text.text) else {
                throw JSError.type("Invalid ViewTimeline inset")
            }
            return inset
        case .number(let number):
            return ViewTimelineInset(start: .length(number, "px"), end: .length(number, "px"))
        case .object(let object):
            var edges: [ViewTimelineInsetEdge] = []
            let iterable = try context.forEachIterable(value) { item in
                guard edges.count < 2, case .object(let edge) = item else {
                    throw JSError.type("Expected one or two typed ViewTimeline insets")
                }
                edges.append(try typedInsetEdge(edge))
            }
            if !iterable { edges.append(try typedInsetEdge(object)) }
            guard let start = edges.first, let end = edges.last else {
                throw JSError.type("Empty ViewTimeline inset")
            }
            return ViewTimelineInset(start: start, end: end)
        default: throw JSError.type("Invalid ViewTimeline inset")
        }
    }

    private func typedInsetEdge(_ object: JSObject) throws -> ViewTimelineInsetEdge {
        if let keyword = object.hostState as? KeywordStyleValue, keyword.value == "auto" { return .auto }
        return ViewTimelineInsetEdge(offset: try AnimationRangeOffset(typed: object, context: context))
    }
}

extension AnimationRangeOffset {
    init(typed object: JSObject, context: JSContext) throws {
        guard let number = try object.numericState?.number(context) else {
            throw JSError.type("Expected a length or percentage")
        }
        if let percent = try number.converted(to: "percent", checkpoint: context.hostIterationStep) {
            self = .percentage(percent / 100)
        } else if let px = try number.converted(to: "px", checkpoint: context.hostIterationStep) {
            self = .length(px, "px")
        } else if case .unit = number.root,
            case .length(let value, let unit) = ScrollTimeline.parseRangeEdge(number.cssText)
        {
            // Preserve relative lengths until the timeline is sampled.
            self = .length(value, unit)
        } else if case .math = number.root,
            case .calculation(let expression) = ScrollTimeline.parseRangeEdge(number.cssText)
        {
            self = .calculation(expression)
        } else {
            throw JSError.type("Expected a length or percentage")
        }
    }
}
