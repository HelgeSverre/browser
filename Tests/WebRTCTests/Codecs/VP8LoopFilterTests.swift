import Testing

@testable import WebRTC

@Suite("VP8 loop filter")
struct VP8LoopFilterTests {
    @Test func simpleLumaFilterChangesOnlyEligibleInterMacroblockPixels() {
        var header = VP8FrameHeader()
        header.width = 32
        header.height = 16
        header.filter.simple = true
        header.filter.level = 20
        let picture = flatPicture(header, left: 100, right: 104)

        VP8LoopFilter.apply(
            to: picture,
            header: header,
            blocks: [.init(), .init()],
            empty: [true, true]
        )

        #expect(picture.y.pixels[8 * picture.y.width + 15] == 101)
        #expect(picture.y.pixels[8 * picture.y.width + 16] == 103)
        #expect(picture.y.pixels[8 * picture.y.width + 14] == 100)
        #expect(picture.y.pixels[8 * picture.y.width + 17] == 104)
    }

    @Test func normalMacroblockFilterUsesWiderTapsForFlatEdges() {
        var header = VP8FrameHeader()
        header.width = 32
        header.height = 16
        header.filter.level = 20
        let picture = flatPicture(header, left: 100, right: 104)

        VP8LoopFilter.apply(
            to: picture,
            header: header,
            blocks: [.init(), .init()],
            empty: [true, true]
        )

        let row = 8 * picture.y.width
        #expect(picture.y.pixels[row + 13] == 101)
        #expect(picture.y.pixels[row + 14] == 101)
        #expect(picture.y.pixels[row + 15] == 102)
        #expect(picture.y.pixels[row + 16] == 102)
        #expect(picture.y.pixels[row + 17] == 103)
        #expect(picture.y.pixels[row + 18] == 103)
    }

    @Test func zeroLevelAndSimpleChromaLeavePixelsUntouched() {
        var header = VP8FrameHeader()
        header.width = 32
        header.height = 16
        header.filter.simple = true
        header.filter.level = 20
        let picture = flatPicture(header, left: 100, right: 104)
        let chroma = picture.u.pixels
        VP8LoopFilter.apply(
            to: picture,
            header: header,
            blocks: [.init(), .init()],
            empty: [true, true]
        )
        #expect(picture.u.pixels == chroma)

        header.filter.simple = false
        header.filter.level = 0
        let y = picture.y.pixels
        VP8LoopFilter.apply(
            to: picture,
            header: header,
            blocks: [.init(), .init()],
            empty: [true, true]
        )
        #expect(picture.y.pixels == y)
    }

    @Test func skipsCoefficientFreeInteriorsUnlessTheirModeRequiresFiltering() {
        var header = VP8FrameHeader()
        header.width = 16
        header.height = 16
        header.filter.level = 20

        let skipped = interiorEdgePicture(header)
        VP8LoopFilter.apply(to: skipped, header: header, blocks: [.init()], empty: [true])
        #expect(skipped.y.pixels[8 * skipped.y.width + 3] == 100)
        #expect(skipped.y.pixels[8 * skipped.y.width + 4] == 104)

        let bPred = interiorEdgePicture(header)
        var block = VP8Macroblock()
        block.mode = .block
        VP8LoopFilter.apply(to: bPred, header: header, blocks: [block], empty: [true])
        #expect(bPred.y.pixels[8 * bPred.y.width + 3] == 101)
        #expect(bPred.y.pixels[8 * bPred.y.width + 4] == 102)
    }

    @Test func appliesSegmentOverrideAndReferenceDeltaToTheOwningMacroblock() {
        var header = VP8FrameHeader()
        header.width = 32
        header.height = 16
        header.filter.level = 1
        header.segmentation.enabled = true
        header.segmentation.absolute = true
        header.segmentation.filterLevels[1] = 20
        header.filter.deltasEnabled = true
        header.filter.referenceDeltas[VP8Reference.intra.rawValue] = 1
        let picture = flatPicture(header, left: 100, right: 104)
        var right = VP8Macroblock()
        right.segment = 1

        VP8LoopFilter.apply(
            to: picture,
            header: header,
            blocks: [.init(), right],
            empty: [true, true]
        )

        let row = 8 * picture.y.width
        #expect(picture.y.pixels[row + 15] != 100)
        #expect(picture.y.pixels[row + 16] != 104)
    }

    private func flatPicture(_ header: VP8FrameHeader, left: UInt8, right: UInt8) -> VP8Picture {
        let picture = VP8Picture(columns: header.columns, rows: header.rows)
        for row in 0..<picture.y.height {
            for column in 0..<picture.y.width {
                picture.y.pixels[row * picture.y.width + column] = column < 16 ? left : right
            }
        }
        for plane in [picture.u, picture.v] {
            for row in 0..<plane.height {
                for column in 0..<plane.width {
                    plane.pixels[row * plane.width + column] = column < 8 ? left : right
                }
            }
        }
        return picture
    }

    private func interiorEdgePicture(_ header: VP8FrameHeader) -> VP8Picture {
        let picture = VP8Picture(columns: header.columns, rows: header.rows)
        for row in 0..<picture.y.height {
            for column in 0..<picture.y.width {
                picture.y.pixels[row * picture.y.width + column] = column < 4 ? 100 : 104
            }
        }
        return picture
    }
}
