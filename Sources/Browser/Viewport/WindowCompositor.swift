import CoreGraphics
import Graphics
import Layout
import Rendering
import Synchronization
import Web

/// A wheel event can arrive while the document executor is still in layout.
/// Sample the newest offset again just before rendering the committed frame.
final class ScrollUpdate: Sendable {
    static let preparationDelay = Duration.milliseconds(100)
    private let replacement:
        (document: ObjectIdentifier, paintedScroll: Double, awaitingFirstScroll: Bool, settled: Bool)?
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

        // A preview moves the displayed offset while the last document paint stays put.
        // Recover that paint position even if the preview already reached the request.
        old?.revision = request.revision
        if let previous, previous.request.revision != request.revision, old == request {
            replacement = (
                previous.documentID, previous.request.scroll + previous.previewScrollOffset,
                previous.awaitingFirstScroll, previous.preparedScrollWhileIdle
            )
        } else {
            replacement = nil
        }
    }

    /// A second revision can keep the document busy for the entire approach.
    /// Shift half of the trailing raster margin ahead, leaving room to reverse.
    func recordingCenter(for frame: Frame, in range: ScrollRange) -> Double {
        let offset = frame.request.scroll
        guard let replacement, replacement.document == frame.documentID,
            !frame.hasDocumentScrollRequest, offset != replacement.paintedScroll
        else { return offset }
        let lead = range.viewportHeight / 2
        return range.clamped(offset + (offset > replacement.paintedScroll ? lead : -lead))
    }

    /// Protect a settled page or an expensive replacement before the next task.
    /// A speculative recording must not trigger more recordings during a burst.
    func shouldPrepareReplacement(_ frame: Frame, preparationTime: Duration) -> Bool {
        guard let replacement, replacement.awaitingFirstScroll, !moved,
            frame.documentID == replacement.document,
            frame.height > frame.request.cssSize.height, !frame.hasDocumentScrollRequest
        else { return false }
        return replacement.settled || preparationTime >= Self.preparationDelay
    }

    var latest: Double? { state.withLock { $0.offset } }
    var isMoving: Bool { moved || latest != nil }
    var isRendering: Bool { state.withLock { $0.isRendering } }

    func move(to offset: Double) {
        state.withLock { $0.offset = offset }
    }

    /// A document frame may have started painting at an intermediate offset
    /// while native input continued to advance a presented preview. Defer it
    /// only when the still-pending request is precisely that newer input.
    func shouldDeferPresentation(
        of document: Frame,
        from request: FrameRequest,
        after preview: Frame?,
        pending: FrameRequest?
    ) -> Bool {
        state.withLock { state in
            guard let latest = state.offset, let preview, preview.isScrollPreview, let pending,
                latest == pending.scroll, !document.hasDocumentScrollRequest,
                !document.taskDeadlineChanged, document.height == preview.height,
                !request.revealSearch, request.revealTarget == nil
            else { return false }
            var matchingPending = request
            matchingPending.scroll = pending.scroll
            guard pending == matchingPending else { return false }
            let documentOffset = document.request.scroll
            let previewOffset = preview.request.scroll
            let forward =
                pending.scroll >= previewOffset && documentOffset >= request.scroll
                && documentOffset < previewOffset
            let backward =
                pending.scroll <= previewOffset && documentOffset <= request.scroll
                && documentOffset > previewOffset
            return forward || backward
        }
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
    private static let baseStripHeight: CGFloat = 512
    private static let maxStripsPerRegion = 8

    private struct IndexedRegion: Sendable {
        let index: Int
        let firstStrip: Int
        let region: DocumentHitRegion
    }

    let snapshot: ScrollSnapshot
    private let recordedAt: Double
    private let stripHeight: CGFloat
    private let regionStrips: [[IndexedRegion]]
    private let tallRegions: [IndexedRegion]
    private let fixedRegions: [IndexedRegion]

    init(snapshot: ScrollSnapshot, regions: [DocumentHitRegion], recordedAt: Double) {
        self.recordedAt = recordedAt
        self.snapshot = snapshot
        var maxY: CGFloat = 1
        var fixedRegions: [IndexedRegion] = []
        var scrolling: [IndexedRegion] = []
        scrolling.reserveCapacity(regions.count)
        for (index, region) in regions.enumerated() {
            if region.nodeID.map(snapshot.fixed.contains) == true {
                fixedRegions.append(IndexedRegion(index: index, firstStrip: -1, region: region))
            } else {
                if region.rect.maxY.isFinite { maxY = max(maxY, region.rect.maxY) }
                scrolling.append(IndexedRegion(index: index, firstStrip: -1, region: region))
            }
        }
        let desiredStrips = max(1, Int(ceil(maxY / Self.baseStripHeight)))
        let stripCap = max(64, scrolling.count)
        let stripCount = min(desiredStrips, stripCap)
        let resolvedStripHeight =
            desiredStrips > stripCap
            ? max(Self.baseStripHeight, ceil(maxY / CGFloat(stripCount)))
            : Self.baseStripHeight
        stripHeight = resolvedStripHeight

        var strips = Array(repeating: [IndexedRegion](), count: stripCount)
        var tall: [IndexedRegion] = []
        func stripIndex(for y: CGFloat) -> Int {
            let raw = Int(floor(y / resolvedStripHeight))
            return max(0, min(stripCount - 1, raw))
        }
        for entry in scrolling {
            let rect = entry.region.rect
            guard !rect.isNull, rect.minY.isFinite, rect.maxY.isFinite else {
                tall.append(entry)
                continue
            }
            let first = stripIndex(for: rect.minY)
            let last = stripIndex(for: rect.maxY)
            let indexed = IndexedRegion(index: entry.index, firstStrip: first, region: entry.region)
            if last - first + 1 > Self.maxStripsPerRegion {
                tall.append(indexed)
            } else {
                for strip in first...last {
                    strips[strip].append(indexed)
                }
            }
        }
        self.regionStrips = strips
        self.tallRegions = tall
        self.fixedRegions = fixedRegions
    }

    func needsRefresh(at offset: Double, viewportHeight: Double) -> Bool {
        if snapshot.needsRasterization(at: offset) { return true }
        // A recording covers one extra viewport on either side. Once half of that
        // margin is used, check the next half before the document can become busy.
        let lead = viewportHeight / 2
        let travel = offset - recordedAt
        guard abs(travel) >= lead else { return false }
        return snapshot.needsRasterization(at: offset + (travel > 0 ? lead : -lead))
    }

    func position(_ frame: inout Frame, at offset: Double) -> DisplayList? {
        // Intermediate frames move in backing pixels. Keep the exact input
        // for the document paint, including fractional trackpad deltas.
        let range = ScrollRange(viewportHeight: frame.request.cssSize.height, contentHeight: frame.height)
        let scroll = range.clamped(CGFloat(offset).snapped(to: frame.request.rasterScale))
        guard let list = snapshot.displayList(at: scroll) else { return nil }
        let dy = frame.request.scroll - scroll
        let bounds = CGRect(origin: .zero, size: frame.request.cssSize)
        frame.request.scroll = scroll
        frame.isScrollPreview = true
        frame.previewScrollOffset += dy
        frame.inputRegions = visibleInputRegions(at: scroll, in: bounds)
        for i in frame.listBoxes.indices where !snapshot.fixed.contains(frame.listBoxes[i].id) {
            frame.listBoxes[i].rect.origin.y += dy
        }
        return list
    }

    private func visibleInputRegions(at scroll: Double, in bounds: CGRect) -> [DocumentHitRegion] {
        let visibleMinY = CGFloat(scroll)
        let visibleMaxY = visibleMinY + bounds.height
        let stripCount = regionStrips.count
        let firstStrip = max(0, min(stripCount - 1, Int(floor(visibleMinY / stripHeight))))
        let lastStrip = max(0, min(stripCount - 1, Int(floor(visibleMaxY / stripHeight))))

        var matching: [IndexedRegion] = []
        for strip in firstStrip...lastStrip {
            let bucket = regionStrips[strip]
            if strip == firstStrip {
                for entry in bucket
                where entry.region.rect.minY <= visibleMaxY && entry.region.rect.maxY >= visibleMinY {
                    matching.append(entry)
                }
            } else {
                for entry in bucket
                where entry.firstStrip == strip && entry.region.rect.minY <= visibleMaxY
                    && entry.region.rect.maxY >= visibleMinY
                {
                    matching.append(entry)
                }
            }
        }
        for entry in tallRegions
        where entry.region.rect.minY <= visibleMaxY && entry.region.rect.maxY >= visibleMinY {
            matching.append(entry)
        }
        if firstStrip != lastStrip || !tallRegions.isEmpty {
            matching.sort { $0.index < $1.index }
        }

        var result: [DocumentHitRegion] = []
        result.reserveCapacity(matching.count + fixedRegions.count)
        var s = 0
        var f = 0
        while s < matching.count || f < fixedRegions.count {
            let useScrolling: Bool
            if s < matching.count && f < fixedRegions.count {
                useScrolling = matching[s].index < fixedRegions[f].index
            } else {
                useScrolling = s < matching.count
            }
            if useScrolling {
                let hit = matching[s].region
                s += 1
                if let projected = hit.offset(by: -scroll, clippedTo: bounds) {
                    result.append(projected)
                }
            } else {
                let hit = fixedRegions[f].region
                f += 1
                if let projected = hit.offset(by: 0, clippedTo: bounds) {
                    result.append(projected)
                }
            }
        }
        return result
    }
}

/// Between document paints the compositor advances opacity, transform and video.
/// A delayed effect can sleep until its deadline
/// unless another effect is active.
struct WindowAnimation: Sendable {
    fileprivate let source: DisplayList
    fileprivate let opacities: [Double]
    fileprivate let transforms: [Transform3D?]
    private let videoFrames: [CGImage]
    let wake: ContinuousClock.Instant?

    fileprivate init?(_ source: DisplayList, sample: DisplayList.Sample) {
        guard sample.needsFrame || sample.wake != nil else { return nil }
        self.source = source
        opacities = sample.opacities
        transforms = sample.transforms
        videoFrames = sample.videoFrames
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
        guard sample.opacities == opacities, sample.transforms.count == transforms.count,
            videoFrames.elementsEqual(sample.videoFrames, by: { $0 === $1 })
        else {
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
