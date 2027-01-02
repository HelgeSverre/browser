/// Visible video-range I420 samples. Keep per-pixel conversion alongside
/// the optimized codec, independent of the capture buffer's storage API.
package struct VP8VideoPlanes: Equatable {
    package let width: Int
    package let height: Int
    package let y: [UInt8]
    package let u: [UInt8]
    package let v: [UInt8]

    package static func nv12(
        width: Int,
        height: Int,
        fullRange: Bool,
        luma: UnsafeBufferPointer<UInt8>,
        lumaStride: Int,
        chroma: UnsafeBufferPointer<UInt8>,
        chromaStride: Int
    ) -> Self {
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        var y = [UInt8]()
        var u = [UInt8]()
        var v = [UInt8]()
        y.reserveCapacity(width * height)
        u.reserveCapacity(chromaWidth * chromaHeight)
        v.reserveCapacity(chromaWidth * chromaHeight)
        for row in 0..<height {
            for column in 0..<width {
                let sample = luma[row * lumaStride + column]
                y.append(fullRange ? videoRangeLuma(sample) : sample)
            }
        }
        for row in 0..<chromaHeight {
            for column in 0..<chromaWidth {
                let offset = row * chromaStride + column * 2
                let cb = chroma[offset]
                let cr = chroma[offset + 1]
                u.append(fullRange ? videoRangeChroma(cb) : cb)
                v.append(fullRange ? videoRangeChroma(cr) : cr)
            }
        }
        return VP8VideoPlanes(width: width, height: height, y: y, u: u, v: v)
    }

    /// Packed 4:2:2 has one chroma pair per two horizontal pixels. Average
    /// vertically for 4:2:0, repeating the final row when the height is odd.
    package static func packed422(
        width: Int,
        height: Int,
        lumaFirst: Bool,
        pixels: UnsafeBufferPointer<UInt8>,
        stride: Int
    ) -> Self {
        let lumaOffset = lumaFirst ? 0 : 1
        let chromaOffset = 1 - lumaOffset
        let chromaWidth = (width + 1) / 2
        var y = [UInt8]()
        var u = [UInt8]()
        var v = [UInt8]()
        y.reserveCapacity(width * height)
        u.reserveCapacity(chromaWidth * ((height + 1) / 2))
        v.reserveCapacity(chromaWidth * ((height + 1) / 2))
        for row in 0..<height {
            let start = row * stride
            for column in 0..<width {
                y.append(pixels[start + column * 2 + lumaOffset])
            }
            guard row.isMultiple(of: 2) else { continue }
            let next = row + 1 < height ? stride : 0
            for pair in 0..<chromaWidth {
                let cb = start + pair * 4 + chromaOffset
                let cr = cb + 2
                u.append(UInt8((Int(pixels[cb]) + Int(pixels[cb + next]) + 1) / 2))
                v.append(UInt8((Int(pixels[cr]) + Int(pixels[cr + next]) + 1) / 2))
            }
        }
        return VP8VideoPlanes(width: width, height: height, y: y, u: u, v: v)
    }

    package static func bgra(
        width: Int,
        height: Int,
        pixels: UnsafeBufferPointer<UInt8>,
        stride: Int
    ) -> Self {
        var y = [UInt8]()
        y.reserveCapacity(width * height)
        for row in 0..<height {
            for column in 0..<width {
                let offset = row * stride + column * 4
                y.append(
                    videoRangeLuma(red: pixels[offset + 2], green: pixels[offset + 1], blue: pixels[offset])
                )
            }
        }

        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        var u = [UInt8]()
        var v = [UInt8]()
        u.reserveCapacity(chromaWidth * chromaHeight)
        v.reserveCapacity(chromaWidth * chromaHeight)
        for chromaRow in 0..<chromaHeight {
            for chromaColumn in 0..<chromaWidth {
                let firstRow = chromaRow * 2
                let firstColumn = chromaColumn * 2
                var red = 0
                var green = 0
                var blue = 0
                var samples = 0
                for row in firstRow..<min(firstRow + 2, height) {
                    for column in firstColumn..<min(firstColumn + 2, width) {
                        let offset = row * stride + column * 4
                        blue += Int(pixels[offset])
                        green += Int(pixels[offset + 1])
                        red += Int(pixels[offset + 2])
                        samples += 1
                    }
                }
                let averageRed = (red + samples / 2) / samples
                let averageGreen = (green + samples / 2) / samples
                let averageBlue = (blue + samples / 2) / samples
                u.append(videoRangeCb(red: averageRed, green: averageGreen, blue: averageBlue))
                v.append(videoRangeCr(red: averageRed, green: averageGreen, blue: averageBlue))
            }
        }
        return VP8VideoPlanes(width: width, height: height, y: y, u: u, v: v)
    }

    private static func videoRangeLuma(_ sample: UInt8) -> UInt8 {
        UInt8((Int(sample) * 219 + 127) / 255 + 16)
    }

    private static func videoRangeChroma(_ sample: UInt8) -> UInt8 {
        UInt8((Int(sample) * 224 + 127) / 255 + 16)
    }

    private static func videoRangeLuma(red: UInt8, green: UInt8, blue: UInt8) -> UInt8 {
        videoRangeLuma(red: Int(red), green: Int(green), blue: Int(blue))
    }

    private static func videoRangeLuma(red: Int, green: Int, blue: Int) -> UInt8 {
        UInt8(clamping: ((66 * red + 129 * green + 25 * blue + 128) >> 8) + 16)
    }

    private static func videoRangeCb(red: Int, green: Int, blue: Int) -> UInt8 {
        UInt8(clamping: ((-38 * red - 74 * green + 112 * blue + 128) >> 8) + 128)
    }

    private static func videoRangeCr(red: Int, green: Int, blue: Int) -> UInt8 {
        UInt8(clamping: ((112 * red - 94 * green - 18 * blue + 128) >> 8) + 128)
    }
}
