import CoreGraphics
import Graphics
import Layout
import Rendering
import Synchronization
import Web

/// A wheel event can arrive while the document executor is still in layout.
/// Sample the newest offset again just before rendering the committed frame.
final class ScrollUpdate: Sendable {
    let retained: ScrollContent?
    let unavailable: Bool
    private let moved: Bool
    private struct State {
        var offset: Double?
        var isRendering = false
    }

    private let state = Mutex(State())

    init(from previous: Frame?, to request: FrameRequest) {
        moved = previous.map { $0.request.scroll != request.scroll || $0.isScrollPreview } ?? false
        var old = previous?.request
        old?.scroll = request.scroll
        retained = old == request ? previous?.scrolling : nil
        unavailable = old == request && previous?.scrollPreviewUnavailable == true
    }

    var latest: Double? { state.withLock { $0.offset } }
    var isMoving: Bool { moved || latest != nil }
    var isRendering: Bool { state.withLock { $0.isRendering } }

    func move(to offset: Double) {
        state.withLock { $0.offset = offset }
    }

    /// A subsequent preview would overtake this drawable before the document
    /// task returns to AppKit. Newer input is already in the pending request.
    func beginRendering() -> Double? {
        state.withLock {
            $0.isRendering = true
            return $0.offset
        }
    }
}

struct ScrollContent: Sendable {
    let snapshot: ScrollSnapshot
    let regions: [DocumentHitRegion]

    func position(_ frame: inout Frame, at offset: Double) -> DisplayList? {
        // Intermediate frames move in backing pixels. Keep the exact input
        // for the document paint, including fractional trackpad deltas.
        let range = ScrollRange(viewportHeight: frame.request.cssSize.height, contentHeight: frame.height)
        let scroll = range.clamped(CGFloat(offset).snapped(to: frame.request.rasterScale))
        guard let list = snapshot.displayList(at: scroll) else { return nil }
        let dy = frame.request.scroll - scroll
        let shift = CGPoint(x: 0, y: dy)
        let bounds = CGRect(origin: .zero, size: frame.request.cssSize)
        func move(_ target: FocusTarget) -> FocusTarget {
            snapshot.fixed.contains(target.id) ? target : target.offset(by: shift)
        }
        frame.request.scroll = scroll
        frame.isScrollPreview = true
        frame.inputRegions = regions.compactMap { hit in
            let fixed = hit.nodeID.map(snapshot.fixed.contains) == true
            return hit.offset(by: fixed ? 0 : -scroll, clippedTo: bounds)
        }
        frame.focusTargets = frame.focusTargets.map(move)
        frame.programmaticFocusTargets = frame.programmaticFocusTargets.map(move)
        for i in frame.links.indices where !snapshot.fixed.contains(frame.links[i].nodeID) {
            frame.links[i].rect.origin.y += dy
        }
        for i in frame.listBoxes.indices where !snapshot.fixed.contains(frame.listBoxes[i].id) {
            frame.listBoxes[i].rect.origin.y += dy
        }
        return list
    }
}

/// Between document paints only composited effects (opacity and transform) can
/// change in this immutable list. A delayed effect can sleep until its deadline
/// unless another effect is active.
struct WindowAnimation: Sendable {
    fileprivate let source: DisplayList
    fileprivate let opacities: [Double]
    fileprivate let transforms: [Transform3D?]
    let wake: ContinuousClock.Instant?

    fileprivate init?(_ source: DisplayList, sample: DisplayList.Sample) {
        guard sample.needsFrame || sample.wake != nil else { return nil }
        self.source = source
        opacities = sample.opacities
        transforms = sample.transforms
        wake = sample.needsFrame ? nil : sample.wake
    }

    private static func transformsEqual(_ a: Transform3D?, _ b: Transform3D?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case (let lhs?, let rhs?):
            if lhs == rhs { return true }
            for col in 0..<4 {
                for row in 0..<4 {
                    let x = lhs.matrix[col][row]
                    let y = rhs.matrix[col][row]
                    if x == y || (x.isNaN && y.isNaN) { continue }
                    return false
                }
            }
            return true
        default:
            return false
        }
    }

    fileprivate func matches(_ sample: DisplayList.Sample) -> Bool {
        guard sample.opacities == opacities, sample.transforms.count == transforms.count else {
            return false
        }
        for i in transforms.indices where !Self.transformsEqual(sample.transforms[i], transforms[i]) {
            return false
        }
        return true
    }
}

/// Serializes all draws to one window surface independently of script and
/// layout. Scroll and animation between commits use only the last immutable frame.
actor WindowCompositor {
    private var renderer: MetalRenderer?

    func draw(_ frame: Frame, list: DisplayList, target: WindowTarget?, scrolling: ScrollUpdate?) throws
        -> Frame
    {
        try Task.checkCancellation()
        var frame = frame
        var commands = list
        if target != nil, let offset = scrolling?.beginRendering(), offset != frame.request.scroll,
            let adjusted = frame.scrolling?.position(&frame, at: offset)
        {
            commands = adjusted
        }
        (frame.image, frame.animation) = try render(
            commands,
            scale: frame.request.rasterScale,
            target: target
        )
        return frame
    }

    func render(
        _ list: DisplayList,
        scale: Double,
        target: WindowTarget?,
        at time: ContinuousClock.Instant? = nil
    ) throws -> (image: CGImage?, animation: WindowAnimation?) {
        try Task.checkCancellation()
        let sample = list.sampled(at: time ?? .now)
        let image = try renderSampled(sample.list, scale: scale, target: target)
        return (image, WindowAnimation(list, sample: sample))
    }

    /// A step may last for many refreshes. Advance the schedule even when
    /// the visible samples match and no new drawable is needed.
    func advance(_ previous: WindowAnimation, at time: ContinuousClock.Instant? = nil)
        -> (list: DisplayList?, animation: WindowAnimation?)
    {
        let sample = previous.source.sampled(at: time ?? .now)
        let list = previous.matches(sample) ? nil : sample.list
        return (list, WindowAnimation(previous.source, sample: sample))
    }

    func renderSampled(_ list: DisplayList, scale: Double, target: WindowTarget?) throws -> CGImage? {
        try Task.checkCancellation()
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.renderSampled(list, scale: scale, into: target)
            return nil
        }
        return try SoftwareRenderer.renderSampled(list, scale: scale)
    }

    func scroll(_ frame: Frame, to offset: Double, target: WindowTarget, during update: ScrollUpdate) throws
        -> Frame?
    {
        try Task.checkCancellation()
        guard !update.isRendering, let content = frame.scrolling else { return nil }
        var frame = frame
        frame.taskDeadlineChanged = false
        frame.focus = nil
        guard let list = content.position(&frame, at: offset) else { return nil }
        return try draw(frame, list: list, target: target, scrolling: nil)
    }
}
