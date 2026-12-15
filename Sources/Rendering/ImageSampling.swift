import CoreGraphics
import Foundation

/// Deterministic sRGB premultiplied-alpha image reduction.
///
/// Downscaling first creates a bounded 2× box-filtered mip chain, then applies
/// bilinear filtering from the nearest retained level. This mirrors the common
/// linear-plus-mipmap sampling shape used by GPU rasterizers while avoiding a
/// full-resolution CPU upload for every destination pixel.
enum ImageSampling {
    private static let maximumPixels = 16_777_216

    static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
            pixelCount(width: width, height: height) != nil,
            image.width > 0, image.height > 0,
            pixelCount(width: image.width, height: image.height) != nil
        else {
            return nil
        }

        guard var current = decode(image) else { return nil }
        while current.width / 2 >= width, current.height / 2 >= height {
            guard let next = downsampleHalf(current) else { return nil }
            current = next
        }
        guard let resized = bilinear(current, width: width, height: height) else { return nil }
        return makeImage(resized)
    }

    private static func decode(_ image: CGImage) -> Bitmap? {
        let width = image.width
        let height = image.height
        guard let byteCount = byteCount(width: width, height: height) else { return nil }
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let success = bytes.withUnsafeMutableBytes { storage in
            guard
                let context = CGContext(
                    data: storage.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                )
            else {
                return false
            }
            // CGImage bitmap rows are retained in top-left order in this destination.
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return success ? Bitmap(width: width, height: height, bytes: bytes) : nil
    }

    private static func downsampleHalf(_ source: Bitmap) -> Bitmap? {
        let width = max(1, source.width / 2)
        let height = max(1, source.height / 2)
        guard let count = byteCount(width: width, height: height) else { return nil }
        var destination = [UInt8](repeating: 0, count: count)

        for y in 0..<height {
            let sourceY = y * 2
            for x in 0..<width {
                let sourceX = x * 2
                let destinationOffset = (y * width + x) * 4
                let samples = [
                    source.offset(x: sourceX, y: sourceY),
                    source.offset(x: min(sourceX + 1, source.width - 1), y: sourceY),
                    source.offset(x: sourceX, y: min(sourceY + 1, source.height - 1)),
                    source.offset(
                        x: min(sourceX + 1, source.width - 1), y: min(sourceY + 1, source.height - 1)),
                ]
                for channel in 0..<4 {
                    let total = samples.reduce(0) { $0 + Int(source.bytes[$1 + channel]) }
                    destination[destinationOffset + channel] = UInt8((total + 2) / 4)
                }
            }
        }
        return Bitmap(width: width, height: height, bytes: destination)
    }

    private static func bilinear(_ source: Bitmap, width: Int, height: Int) -> Bitmap? {
        guard let count = byteCount(width: width, height: height) else { return nil }
        if source.width == width, source.height == height { return source }
        var destination = [UInt8](repeating: 0, count: count)
        let scaleX = Double(source.width) / Double(width)
        let scaleY = Double(source.height) / Double(height)

        for y in 0..<height {
            let sourceY = (Double(y) + 0.5) * scaleY - 0.5
            let y0 = max(0, min(source.height - 1, Int(floor(sourceY))))
            let y1 = min(source.height - 1, y0 + 1)
            let fractionY = Float(max(0, min(1, sourceY - Double(y0))))
            for x in 0..<width {
                let sourceX = (Double(x) + 0.5) * scaleX - 0.5
                let x0 = max(0, min(source.width - 1, Int(floor(sourceX))))
                let x1 = min(source.width - 1, x0 + 1)
                let fractionX = Float(max(0, min(1, sourceX - Double(x0))))
                let topLeft = source.offset(x: x0, y: y0)
                let topRight = source.offset(x: x1, y: y0)
                let bottomLeft = source.offset(x: x0, y: y1)
                let bottomRight = source.offset(x: x1, y: y1)
                let destinationOffset = (y * width + x) * 4

                for channel in 0..<4 {
                    let top =
                        Float(source.bytes[topLeft + channel]) * (1 - fractionX)
                        + Float(source.bytes[topRight + channel]) * fractionX
                    let bottom =
                        Float(source.bytes[bottomLeft + channel]) * (1 - fractionX)
                        + Float(source.bytes[bottomRight + channel]) * fractionX
                    destination[destinationOffset + channel] = UInt8(
                        (top * (1 - fractionY) + bottom * fractionY).rounded())
                }
            }
        }
        return Bitmap(width: width, height: height, bytes: destination)
    }

    private static func makeImage(_ bitmap: Bitmap) -> CGImage? {
        let data = Data(bitmap.bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: bitmap.width,
            height: bitmap.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bitmap.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func pixelCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && count <= maximumPixels ? count : nil
    }

    private static func byteCount(width: Int, height: Int) -> Int? {
        guard let pixels = pixelCount(width: width, height: height) else { return nil }
        let (bytes, overflow) = pixels.multipliedReportingOverflow(by: 4)
        return overflow ? nil : bytes
    }

    private struct Bitmap {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        func offset(x: Int, y: Int) -> Int {
            (y * width + x) * 4
        }
    }
}
