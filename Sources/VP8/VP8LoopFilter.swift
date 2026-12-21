/// RFC 6386 section 15 in-loop deblocking filter.
///
/// This runs after all macroblocks have been reconstructed. Its output stays
/// in `picture` because later interframes may reference the filtered pixels.
enum VP8LoopFilter {
    static func apply(
        to picture: VP8Picture,
        header: VP8FrameHeader,
        blocks: [VP8Macroblock],
        empty: [Bool]
    ) {
        guard header.filter.level != 0, blocks.count == header.columns * header.rows,
            empty.count == blocks.count
        else { return }
        let controls = Controls(header: header)
        filterPlane(
            picture.y,
            macroblockWidth: 16,
            macroblockHeight: 16,
            header: header,
            controls: controls,
            blocks: blocks,
            empty: empty
        )
        guard !header.filter.simple else { return }
        filterPlane(
            picture.u,
            macroblockWidth: 8,
            macroblockHeight: 8,
            header: header,
            controls: controls,
            blocks: blocks,
            empty: empty
        )
        filterPlane(
            picture.v,
            macroblockWidth: 8,
            macroblockHeight: 8,
            header: header,
            controls: controls,
            blocks: blocks,
            empty: empty
        )
    }

    private struct Controls {
        let simple: Bool
        let sharpness: Int
        let keyFrame: Bool
        let segmentation: VP8Segmentation
        let filter: VP8LoopFilterParameters

        init(header: VP8FrameHeader) {
            simple = header.filter.simple
            sharpness = header.filter.sharpness
            keyFrame = header.keyFrame
            segmentation = header.segmentation
            filter = header.filter
        }

        func level(for block: VP8Macroblock) -> Int {
            var level = filter.level
            if segmentation.enabled {
                let segment = min(max(block.segment, 0), 3)
                let adjustment = segmentation.filterLevels[segment]
                level = segmentation.absolute ? adjustment : level + adjustment
            }
            level = min(max(level, 0), 63)
            guard filter.deltasEnabled else { return level }
            let reference = min(max(block.reference.rawValue, 0), 3)
            level += filter.referenceDeltas[reference]
            switch block.mode {
            case .block:
                level += filter.modeDeltas[0]
            case .zero:
                level += filter.modeDeltas[1]
            case .new, .near, .nearest:
                level += filter.modeDeltas[2]
            case .split:
                level += filter.modeDeltas[3]
            default:
                break
            }
            return min(max(level, 0), 63)
        }
    }

    private struct Limits {
        let interior: Int
        let macroblockEdge: Int
        let subblockEdge: Int
        let highEdgeVariance: Int

        init(level: Int, controls: Controls) {
            var interior = level
            if controls.sharpness > 0 {
                interior >>= controls.sharpness > 4 ? 2 : 1
                interior = min(interior, 9 - controls.sharpness)
            }
            self.interior = max(interior, 1)
            macroblockEdge = (level + 2) * 2 + self.interior
            subblockEdge = level * 2 + self.interior
            if controls.keyFrame {
                highEdgeVariance = level >= 40 ? 2 : (level >= 15 ? 1 : 0)
            } else {
                highEdgeVariance = level >= 40 ? 3 : (level >= 20 ? 2 : (level >= 15 ? 1 : 0))
            }
        }
    }

    private static func filterPlane(
        _ plane: VP8Plane,
        macroblockWidth: Int,
        macroblockHeight: Int,
        header: VP8FrameHeader,
        controls: Controls,
        blocks: [VP8Macroblock],
        empty: [Bool]
    ) {
        let columns = header.columns
        let rows = header.rows
        for row in 0..<rows {
            for column in 0..<columns {
                let index = row * columns + column
                let block = blocks[index]
                let level = controls.level(for: block)
                guard level > 0 else { continue }
                let limits = Limits(level: level, controls: controls)
                let x = column * macroblockWidth
                let y = row * macroblockHeight

                // Every macroblock owns the edges above and to its left.
                if column > 0 {
                    vertical(
                        &plane.pixels,
                        stride: plane.width,
                        x: x,
                        y: y,
                        count: macroblockHeight,
                        limits: limits,
                        macroblockEdge: true,
                        simple: controls.simple
                    )
                }

                let filterInterior = !empty[index] || block.mode == .block || block.mode == .split
                if filterInterior {
                    for edge in stride(from: 4, to: macroblockWidth, by: 4) {
                        vertical(
                            &plane.pixels,
                            stride: plane.width,
                            x: x + edge,
                            y: y,
                            count: macroblockHeight,
                            limits: limits,
                            macroblockEdge: false,
                            simple: controls.simple
                        )
                    }
                }

                if row > 0 {
                    horizontal(
                        &plane.pixels,
                        stride: plane.width,
                        x: x,
                        y: y,
                        count: macroblockWidth,
                        limits: limits,
                        macroblockEdge: true,
                        simple: controls.simple
                    )
                }

                if filterInterior {
                    for edge in stride(from: 4, to: macroblockHeight, by: 4) {
                        horizontal(
                            &plane.pixels,
                            stride: plane.width,
                            x: x,
                            y: y + edge,
                            count: macroblockWidth,
                            limits: limits,
                            macroblockEdge: false,
                            simple: controls.simple
                        )
                    }
                }
            }
        }
    }

    private static func vertical(
        _ pixels: inout [UInt8],
        stride: Int,
        x: Int,
        y: Int,
        count: Int,
        limits: Limits,
        macroblockEdge: Bool,
        simple: Bool
    ) {
        guard x >= 4 else { return }
        for offset in 0..<count {
            segment(
                &pixels,
                p0: (y + offset) * stride + x - 1,
                step: 1,
                limits: limits,
                macroblockEdge: macroblockEdge,
                simple: simple
            )
        }
    }

    private static func horizontal(
        _ pixels: inout [UInt8],
        stride: Int,
        x: Int,
        y: Int,
        count: Int,
        limits: Limits,
        macroblockEdge: Bool,
        simple: Bool
    ) {
        guard y >= 4 else { return }
        for offset in 0..<count {
            segment(
                &pixels,
                p0: (y - 1) * stride + x + offset,
                step: stride,
                limits: limits,
                macroblockEdge: macroblockEdge,
                simple: simple
            )
        }
    }

    private static func segment(
        _ pixels: inout [UInt8],
        p0: Int,
        step: Int,
        limits: Limits,
        macroblockEdge: Bool,
        simple: Bool
    ) {
        let p3 = p0 - 3 * step
        let p2 = p0 - 2 * step
        let p1 = p0 - step
        let q0 = p0 + step
        let q1 = q0 + step
        let q2 = q1 + step
        let q3 = q2 + step
        guard p3 >= 0, q3 < pixels.count else { return }
        let edge = macroblockEdge ? limits.macroblockEdge : limits.subblockEdge

        if simple {
            guard simplePasses(pixels[p1], pixels[p0], pixels[q0], pixels[q1], edge: edge) else { return }
            commonAdjust(&pixels, p1: p1, p0: p0, q0: q0, q1: q1, outer: true)
            return
        }

        guard
            normalPasses(
                pixels[p3],
                pixels[p2],
                pixels[p1],
                pixels[p0],
                pixels[q0],
                pixels[q1],
                pixels[q2],
                pixels[q3],
                interior: limits.interior,
                edge: edge
            )
        else { return }

        let highVariance = hev(
            pixels[p1],
            pixels[p0],
            pixels[q0],
            pixels[q1],
            threshold: limits.highEdgeVariance
        )
        if macroblockEdge {
            macroblockAdjust(
                &pixels,
                p2: p2,
                p1: p1,
                p0: p0,
                q0: q0,
                q1: q1,
                q2: q2,
                highVariance: highVariance
            )
        } else {
            let adjustment = commonAdjust(&pixels, p1: p1, p0: p0, q0: q0, q1: q1, outer: highVariance)
            if !highVariance {
                let inner = (adjustment + 1) >> 1
                pixels[q1] = toPixel(signed(pixels[q1]) - inner)
                pixels[p1] = toPixel(signed(pixels[p1]) + inner)
            }
        }
    }

    private static func simplePasses(_ p1: UInt8, _ p0: UInt8, _ q0: UInt8, _ q1: UInt8, edge: Int) -> Bool {
        2 * abs(Int(p0) - Int(q0)) + abs(Int(p1) - Int(q1)) / 2 <= edge
    }

    private static func normalPasses(
        _ p3: UInt8,
        _ p2: UInt8,
        _ p1: UInt8,
        _ p0: UInt8,
        _ q0: UInt8,
        _ q1: UInt8,
        _ q2: UInt8,
        _ q3: UInt8,
        interior: Int,
        edge: Int
    ) -> Bool {
        simplePasses(p1, p0, q0, q1, edge: edge)
            && abs(Int(p3) - Int(p2)) <= interior
            && abs(Int(p2) - Int(p1)) <= interior
            && abs(Int(p1) - Int(p0)) <= interior
            && abs(Int(q3) - Int(q2)) <= interior
            && abs(Int(q2) - Int(q1)) <= interior
            && abs(Int(q1) - Int(q0)) <= interior
    }

    private static func hev(_ p1: UInt8, _ p0: UInt8, _ q0: UInt8, _ q1: UInt8, threshold: Int) -> Bool {
        abs(Int(p1) - Int(p0)) > threshold || abs(Int(q1) - Int(q0)) > threshold
    }

    @discardableResult
    private static func commonAdjust(
        _ pixels: inout [UInt8],
        p1: Int,
        p0: Int,
        q0: Int,
        q1: Int,
        outer: Bool
    ) -> Int {
        let p1Value = signed(pixels[p1])
        let p0Value = signed(pixels[p0])
        let q0Value = signed(pixels[q0])
        let q1Value = signed(pixels[q1])
        var adjustment = clamp((outer ? clamp(p1Value - q1Value) : 0) + 3 * (q0Value - p0Value))
        let balanced = clamp(adjustment + 3) >> 3
        adjustment = clamp(adjustment + 4) >> 3
        pixels[q0] = toPixel(q0Value - adjustment)
        pixels[p0] = toPixel(p0Value + balanced)
        return adjustment
    }

    private static func macroblockAdjust(
        _ pixels: inout [UInt8],
        p2: Int,
        p1: Int,
        p0: Int,
        q0: Int,
        q1: Int,
        q2: Int,
        highVariance: Bool
    ) {
        if highVariance {
            commonAdjust(&pixels, p1: p1, p0: p0, q0: q0, q1: q1, outer: true)
            return
        }
        let weight = clamp(
            clamp(signed(pixels[p1]) - signed(pixels[q1])) + 3 * (signed(pixels[q0]) - signed(pixels[p0]))
        )
        func apply(_ amount: Int, _ before: Int, _ after: Int) {
            pixels[after] = toPixel(signed(pixels[after]) - amount)
            pixels[before] = toPixel(signed(pixels[before]) + amount)
        }
        apply(clamp((27 * weight + 63) >> 7), p0, q0)
        apply(clamp((18 * weight + 63) >> 7), p1, q1)
        apply(clamp((9 * weight + 63) >> 7), p2, q2)
    }

    private static func clamp(_ value: Int) -> Int { min(max(value, -128), 127) }
    private static func signed(_ value: UInt8) -> Int { Int(value) - 128 }
    private static func toPixel(_ value: Int) -> UInt8 { UInt8(clamping: clamp(value) + 128) }
}
