import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics

/// A committed draw list in document coordinates. Only immutable drawing
/// values and opaque identities cross the document executor. No page-sized
/// texture is needed, even when the document is taller than the GPU limit.
package struct ScrollSnapshot: Sendable {
    private static let baseStripHeight: CGFloat = 512
    private static let maxStripsPerCommand = 8

    private struct ClipSpan: Sendable {
        let openIndex: Int
        var closeIndex: Int
        let parentClip: Int
    }

    private struct IndexedCommand: Sendable {
        let index: Int
        let firstStrip: Int
        let minY: CGFloat
        let maxY: CGFloat
        let enclosingClip: Int
    }

    private struct AnchoredCommand: Sendable {
        let index: Int
        let command: DrawCommand
        let enclosingClip: Int
    }

    private let commands: [DrawCommand]
    private let anchored: IndexSet
    private let viewport: CGRect
    private let scale: Double
    private let uncachedImages: [CGRect]
    private let rotations: [CGRect]
    package let fixed: Set<ObjectIdentifier>
    private let stripHeight: CGFloat
    private let clips: [ClipSpan]
    private let strips: [[IndexedCommand]]
    private let tallCommands: [IndexedCommand]
    private let anchoredCommands: [AnchoredCommand]
    /// Static backdrop sources admitted by `Recording`.
    private let retainedBackdropAreas: [CGRect]
    private let isIndexed: Bool

    init(_ list: DisplayList, recording: Recording, scale: Double) {
        commands = list.commands
        anchored = recording.anchored
        fixed = recording.fixed
        viewport = recording.viewport
        self.scale = scale
        uncachedImages = recording.uncachedImages
        rotations = recording.rotations

        let canvasHeight = max(recording.canvas.height, recording.viewport.height, 1)
        let desiredStrips = max(1, Int(ceil(canvasHeight / Self.baseStripHeight)))
        let stripCap = max(64, list.commands.count)
        let stripCount = min(desiredStrips, stripCap)
        let resolvedStripHeight =
            desiredStrips > stripCap
            ? max(Self.baseStripHeight, ceil(canvasHeight / CGFloat(stripCount)))
            : Self.baseStripHeight
        stripHeight = resolvedStripHeight

        var clips: [ClipSpan] = []
        var openClipStack: [(id: Int, bounds: (minY: CGFloat, maxY: CGFloat)?)] = []
        var strips = Array(repeating: [IndexedCommand](), count: stripCount)
        var tallCommands: [IndexedCommand] = []
        var anchoredCommands: [AnchoredCommand] = []
        var balanced = true

        func stripIndex(for y: CGFloat) -> Int {
            let raw = Int(floor(y / resolvedStripHeight))
            return max(0, min(stripCount - 1, raw))
        }

        for (index, command) in list.commands.enumerated() {
            let enclosing = openClipStack.last?.id ?? -1
            if recording.anchored.contains(index) {
                if let projected = Self.project(command, in: recording.viewport, by: .zero) {
                    anchoredCommands.append(
                        AnchoredCommand(index: index, command: projected, enclosingClip: enclosing)
                    )
                }
                continue
            }
            switch command {
            case .clip(let rect, _):
                let id = clips.count
                clips.append(ClipSpan(openIndex: index, closeIndex: -1, parentClip: enclosing))
                let tightened: (minY: CGFloat, maxY: CGFloat)?
                if !rect.isNull, rect.minY.isFinite, rect.maxY.isFinite {
                    if let parent = openClipStack.last?.bounds {
                        tightened = (max(parent.minY, rect.minY), min(parent.maxY, rect.maxY))
                    } else {
                        tightened = (rect.minY, rect.maxY)
                    }
                } else {
                    tightened = openClipStack.last?.bounds
                }
                openClipStack.append((id: id, bounds: tightened))
            case .clipOut:
                let id = clips.count
                clips.append(ClipSpan(openIndex: index, closeIndex: -1, parentClip: enclosing))
                openClipStack.append((id: id, bounds: openClipStack.last?.bounds))
            case .restore:
                guard let closed = openClipStack.popLast() else {
                    balanced = false
                    break
                }
                clips[closed.id].closeIndex = index
            default:
                guard var range = Self.verticalRange(of: command) else { continue }
                if range.minY.isFinite && range.maxY.isFinite {
                    if let clipBounds = openClipStack.last?.bounds {
                        range.minY = max(range.minY, clipBounds.minY)
                        range.maxY = min(range.maxY, clipBounds.maxY)
                    }
                    guard range.minY <= range.maxY else { continue }
                }
                if !range.minY.isFinite || !range.maxY.isFinite {
                    tallCommands.append(
                        IndexedCommand(
                            index: index,
                            firstStrip: -1,
                            minY: range.minY,
                            maxY: range.maxY,
                            enclosingClip: enclosing
                        )
                    )
                } else {
                    let first = stripIndex(for: range.minY)
                    let last = stripIndex(for: range.maxY)
                    let entry = IndexedCommand(
                        index: index,
                        firstStrip: first,
                        minY: range.minY,
                        maxY: range.maxY,
                        enclosingClip: enclosing
                    )
                    if last - first + 1 > Self.maxStripsPerCommand {
                        tallCommands.append(entry)
                    } else {
                        for strip in first...last {
                            strips[strip].append(entry)
                        }
                    }
                }
            }
            if !balanced { break }
        }
        if !openClipStack.isEmpty { balanced = false }

        if balanced {
            self.clips = clips
            self.strips = strips
            self.tallCommands = tallCommands
            self.anchoredCommands = anchoredCommands
            isIndexed = true
        } else {
            self.clips = []
            self.strips = []
            self.tallCommands = []
            self.anchoredCommands = []
            isIndexed = false
        }
        retainedBackdropAreas = recording.retainedBackdropAreas
    }

    private static func verticalRange(of command: DrawCommand) -> (minY: CGFloat, maxY: CGFloat)? {
        switch command {
        case .fill(let rect, _, _), .stroke(let rect, _, _, _), .image(_, let rect, _),
            .tile(_, let rect, _, _), .gradient(_, let rect):
            guard !rect.isNull, !rect.minY.isNaN, !rect.maxY.isNaN else { return nil }
            return (rect.minY, rect.maxY)
        case .shadow(let shadow):
            let bounds: CGRect
            if shadow.inset {
                bounds = shadow.box
            } else {
                let margin = shadow.blur * 1.5
                bounds = shadow.silhouette.insetBy(dx: -margin, dy: -margin)
            }
            guard !bounds.isNull, !bounds.minY.isNaN, !bounds.maxY.isNaN else { return nil }
            return (bounds.minY, bounds.maxY)
        case .text(_, let font, _, let point, _):
            let outset = CTFontGetSize(font) * 2
            let minY = point.y - outset
            let maxY = point.y + outset
            guard !minY.isNaN, !maxY.isNaN else { return nil }
            return (minY, maxY)
        case .strokedText(_, let font, _, let point, _, let stroke):
            let outset = CTFontGetSize(font) * 2 + stroke.width
            let minY = point.y - outset
            let maxY = point.y + outset
            guard !minY.isNaN, !maxY.isNaN else { return nil }
            return (minY, maxY)
        case .group(let bounds, let effects, _):
            if effects.transformEffect != nil || effects.hasDescendantTransformEffect {
                return (-.infinity, .infinity)
            }
            guard !bounds.isNull, !bounds.minY.isNaN, !bounds.maxY.isNaN else { return nil }
            return (bounds.minY, bounds.maxY)
        case .clip, .clipOut, .restore:
            return nil
        }
    }

    private static func project(_ command: DrawCommand, in area: CGRect, by offset: CGPoint) -> DrawCommand? {
        guard command.intersectsVertically(area) else { return nil }
        // A horizontally scrolling text layer can span the whole document.
        // Cull its lines before shaping, preserving clips and restores.
        // Rotations, masks and spatial filters need their original source coordinates.
        if case .group(let bounds, let effects, let children) = command,
            !effects.needsRasterization, !effects.hasSpatialFilters
        {
            return .group(
                bounds: bounds.offsetBy(dx: offset.x, dy: offset.y),
                effects: effects,
                commands: children.compactMap { project($0, in: area, by: offset) }
            )
        }
        return offset == .zero ? command : command.offset(offset)
    }

    package func needsRasterization(at scroll: Double) -> Bool {
        let visible = viewport.offsetBy(dx: 0, dy: scroll).insetBy(dx: 0, dy: -1 / scale)
        return uncachedImages.contains(where: visible.intersects)
    }

    private func covers(scroll: Double) -> Bool {
        // Snapping each edge before translating only commutes with moving
        // it by whole backing pixels. Fractional positions need fresh paint.
        guard CGFloat(scroll).snapped(to: scale) == scroll, !needsRasterization(at: scroll) else {
            return false
        }
        let visible = viewport.offsetBy(dx: 0, dy: scroll)
        // A backdrop filter samples the current target. Repaint while its source is visible:
        // a recorded page and a fresh viewport may otherwise provide different input pixels even
        // when the filter box itself fits the viewport. Once it leaves the viewport, projection is
        // equivalent again and can resume without rebuilding the document recording.
        if retainedBackdropAreas.contains(where: { $0.intersects(visible) }) { return false }
        // Viewport paint culls descendants before rotating their surface.
        // At an edge it can therefore choose a different set of descendants.
        return !rotations.contains { visible.intersects($0) && !visible.contains($0) }
    }

    package func displayList(at scroll: Double) -> DisplayList? {
        guard covers(scroll: scroll) else { return nil }
        let shift = CGPoint(x: 0, y: -scroll)
        let visible = viewport.offsetBy(dx: 0, dy: scroll)
        guard isIndexed else {
            var list = DisplayList(size: viewport.size)
            for (index, command) in commands.enumerated() {
                let fixed = anchored.contains(index)
                if let item = Self.project(
                    command,
                    in: fixed ? viewport : visible,
                    by: fixed ? .zero : shift
                ) {
                    list.commands.append(item)
                }
            }
            return list
        }

        let stripCount = strips.count
        let firstStrip = max(0, min(stripCount - 1, Int(floor(visible.minY / stripHeight))))
        let lastStrip = max(0, min(stripCount - 1, Int(floor(visible.maxY / stripHeight))))

        var matching: [IndexedCommand] = []
        for strip in firstStrip...lastStrip {
            let bucket = strips[strip]
            if strip == firstStrip {
                for entry in bucket where entry.minY <= visible.maxY && entry.maxY >= visible.minY {
                    matching.append(entry)
                }
            } else {
                for entry in bucket
                where entry.firstStrip == strip && entry.minY <= visible.maxY && entry.maxY >= visible.minY {
                    matching.append(entry)
                }
            }
        }
        for entry in tallCommands where entry.minY <= visible.maxY && entry.maxY >= visible.minY {
            matching.append(entry)
        }
        if firstStrip != lastStrip || !tallCommands.isEmpty {
            matching.sort { $0.index < $1.index }
        }

        var list = DisplayList(size: viewport.size)
        list.commands.reserveCapacity(matching.count + anchoredCommands.count)
        var openClips: [Int] = []
        var toOpen: [Int] = []

        func reconcileClips(before index: Int, enclosing: Int) {
            while let top = openClips.last, clips[top].closeIndex < index {
                list.commands.append(.restore)
                openClips.removeLast()
            }
            let current = openClips.last ?? -1
            if current != enclosing {
                toOpen.removeAll(keepingCapacity: true)
                var cursor = enclosing
                while cursor != current, cursor >= 0 {
                    toOpen.append(cursor)
                    cursor = clips[cursor].parentClip
                }
                for clipID in toOpen.reversed() {
                    let clipCommand = commands[clips[clipID].openIndex]
                    list.commands.append(shift == .zero ? clipCommand : clipCommand.offset(shift))
                    openClips.append(clipID)
                }
            }
        }

        var s = 0
        var f = 0
        while s < matching.count || f < anchoredCommands.count {
            let useScrolling: Bool
            if s < matching.count && f < anchoredCommands.count {
                useScrolling = matching[s].index < anchoredCommands[f].index
            } else {
                useScrolling = s < matching.count
            }
            if useScrolling {
                let entry = matching[s]
                s += 1
                guard let item = Self.project(commands[entry.index], in: visible, by: shift) else {
                    continue
                }
                reconcileClips(before: entry.index, enclosing: entry.enclosingClip)
                list.commands.append(item)
            } else {
                let entry = anchoredCommands[f]
                f += 1
                reconcileClips(before: entry.index, enclosing: entry.enclosingClip)
                list.commands.append(entry.command)
            }
        }
        while !openClips.isEmpty {
            list.commands.append(.restore)
            openClips.removeLast()
        }
        return list
    }

    /// The paint traversal knows the exact position of fixed stacking contexts
    /// in paint order. Preserve the ranges in place, including nested clips.
    final class Recording {
        let canvas: CGRect
        let viewport: CGRect
        private let rasterArea: CGRect
        var anchored = IndexSet()
        var fixed = Set<ObjectIdentifier>()
        var supported = true
        var uncachedImages: [CGRect] = []
        var rotations: [CGRect] = []
        var inFixedLayer = false
        private var hasFixedContent = false
        private var hasFixedBlur = false
        private var hasUnsafeBackdropContext = false
        fileprivate private(set) var retainedBackdropAreas: [CGRect] = []

        init(size: CGSize, viewport: CGSize, scroll: Double) {
            canvas = CGRect(origin: .zero, size: size)
            self.viewport = CGRect(origin: .zero, size: viewport)
            // Prepare the adjacent screens for motion in either direction.
            // Distant vector graphics remain lazy even on very long pages.
            rasterArea = self.viewport.offsetBy(dx: 0, dy: scroll).insetBy(dx: 0, dy: -viewport.height)
        }

        /// Recording should only retain existing resources. Vector rasterization
        /// and expansion of patterned borders must stay viewport-limited.
        func accepts(_ box: Box, rect: CGRect) -> Bool {
            if box.style["background-attachment"].map({
                splitTopLevel($0, separator: ",").contains { BackgroundAttachment($0) == .fixed }
            }) == true
                || (box.embedsDocument && !rect.isEmpty)
            {
                supported = false
            }
            if rect.height > viewport.height, box.border.horizontal > 0 {
                for side in ["border-left-style", "border-right-style"] {
                    if let style = box.style[side]?.lowercased(), style == "dashed" || style == "dotted" {
                        supported = false
                    }
                }
            }
            return supported
        }

        func shouldDeferImage(in rect: CGRect) -> Bool {
            if inFixedLayer { return !rect.intersects(viewport) }
            if rect.intersects(rasterArea) { return false }
            if !rect.isEmpty { uncachedImages.append(rect) }
            return true
        }

        func recordRotation(from source: CGRect, to target: CGRect) {
            let region = source.union(target)
            if inFixedLayer {
                if viewport.intersects(region) && !viewport.contains(region) { supported = false }
            } else {
                rotations.append(region)
            }
        }

        /// Document-attached blurs require fresh paint when visible. A single fixed blur
        /// can stay in paint order as an anchored group. Each projected display list
        /// samples the scrolling commands behind it on the new viewport surface.
        func acceptsRetainedBackdrop(
            _ effects: GroupEffects,
            for box: Box,
            hasEffectAncestor: Bool
        ) -> Bool {
            guard !hasFixedContent, !hasUnsafeBackdropContext, !hasEffectAncestor,
                effects.opacity == 1, effects.opacityEffect == nil, effects.filters.isEmpty,
                effects.mask == nil, effects.clipShape == nil, effects.blendMode == .normal,
                effects.transform.isIdentity, effects.transformEffect == nil,
                !effects.preserves3D, !effects.hidesBackface,
                let backdrop = effects.backdrop, backdrop.filters.count == 1,
                case .blur(let radius) = backdrop.filters[0], radius > 0
            else { return false }
            if box.isViewportFixed {
                guard retainedBackdropAreas.isEmpty, !box.isTopLayer else { return false }
                hasFixedBlur = true
                return true
            }
            guard !inFixedLayer, !box.outOfFlow || box.positioning == .absolute else { return false }
            retainedBackdropAreas.append(backdrop.area)
            return true
        }

        /// A sibling with only constant opacity blends in paint order without moving
        /// the sampled pixels. An ancestor still changes the backdrop root and is
        /// tracked by the visit context even when a positioned child paints later.
        func recordBackdropContext(_ effects: GroupEffects?) {
            guard let effects, effects.backdrop == nil else { return }
            if effects.opacity < 1, effects.opacityEffect == nil, effects.filters.isEmpty,
                effects.blendMode == .normal, !effects.needsRasterization
            {
                return
            }
            hasUnsafeBackdropContext = true
            if hasFixedBlur || !retainedBackdropAreas.isEmpty { supported = false }
        }

        /// The commands at the end of the list move in front of the one at `start`.
        func moveCommands(from tail: Range<Int>, to start: Int) {
            guard !tail.isEmpty, start < tail.lowerBound, let last = anchored.last, last >= start else {
                return
            }
            var moved = IndexSet()
            for index in anchored.intersection(IndexSet(integersIn: start..<tail.upperBound)) {
                moved.insert(index < tail.lowerBound ? index + tail.count : index - tail.lowerBound + start)
            }
            anchored.remove(integersIn: start..<tail.upperBound)
            anchored.formUnion(moved)
        }

        func record(_ box: Box, commands: Range<Int>, isolated: Bool) {
            if box.isViewportFixed || box.isTopLayer {
                if !commands.isEmpty {
                    if !retainedBackdropAreas.isEmpty || (hasFixedBlur && hasFixedContent) {
                        supported = false
                    }
                    hasFixedContent = true
                    anchored.insert(integersIn: commands)
                }
                fixed.insert(ObjectIdentifier(box.node))
                fixed.formUnion(box.node.flatTreeDescendants.map(ObjectIdentifier.init))
            } else if isolated, let last = anchored.last, last >= commands.lowerBound {
                // The fixed and translated content share one effects surface.
                supported = false
            }
        }
    }
}
