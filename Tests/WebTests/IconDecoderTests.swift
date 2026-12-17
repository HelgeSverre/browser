import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import Web

@Suite struct IconDecoderTests {
    @Test func anEarlierIconCannotReplaceANewerSelection() async throws {
        let output = DocumentIcons.Updates()
        let earlier = output.beginSelection()
        let latest = output.beginSelection()
        let image = try #require(IconDecoder.decode(try png(1, red: 1), mediaType: nil, targetPixels: 16))
        latest(image)
        earlier(nil)
        output.finish()
        var received = output.stream.makeAsyncIterator()
        let current = await received.next()
        #expect(current.flatMap { $0 } === image)
    }

    @Test(arguments: [1, 2, 256])
    func rasterPreservesSmallImagesAndCapsLargerOnes(_ side: Int) throws {
        let data = try png(side, red: 1)
        let image = try #require(IconDecoder.decode(data, mediaType: nil, targetPixels: .max))
        #expect(image.width == min(128, side) && image.height == image.width)
        #expect(try pixel(image) == [255, 0, 0, 255])
    }

    @Test func iconDirectoryPrefersAnExactSizeThenTheNextLargerValidImage() throws {
        let small = try png(16, red: 1)
        let middle = try png(32, red: 0)
        let large = try png(64, red: 1)
        let data = ico([(16, small), (64, large), (32, middle)])
        for target in [24, 32] {
            let image = try #require(
                IconDecoder.decode(data, mediaType: "image/x-icon", targetPixels: target)
            )
            #expect(image.width == target)
            #expect(try pixel(image) == [0, 0, 255, 255])
        }
        let partial = ico([(32, Data(count: 32)), (16, small)])
        let fallback = try #require(IconDecoder.decode(partial, mediaType: nil, targetPixels: 32))
        #expect(fallback.width == 16)
        #expect(try pixel(fallback) == [255, 0, 0, 255])
    }

    @Test func standaloneVectorScalesWithoutPaintingExternalContent() throws {
        let data = Data(
            """
            <?xml version="1.0"?>
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8">
              <rect width="4" height="8" fill="red"/>
              <image href="https://example.org/image" width="8" height="8"/>
              <script>document.body.remove()</script>
            </svg>
            """.utf8
        )
        let image = try #require(
            IconDecoder.decode(data, mediaType: "image/svg+xml; charset=utf-8", targetPixels: 24)
        )
        #expect(image.width == 24 && image.height == 24)
        #expect(try pixel(image) == [255, 0, 0, 255])
        #expect(try pixel(image, x: 23) == [0, 0, 0, 0])

        let sized = Data(#"<svg width="4" height="4"><rect width="4" height="4" fill="blue"/></svg>"#.utf8)
        let scaled = try #require(IconDecoder.decode(sized, mediaType: nil, targetPixels: 16))
        #expect(try pixel(scaled, x: 15) == [0, 0, 255, 255])
    }

    @Test func rejectsInvalidOrOverBudgetInputs() throws {
        let valid = try png(2, red: 1)
        let oversized = valid + Data(count: IconDecoder.maximumBytes)
        let tooWide = try png(4097, height: 1, red: 1)
        let tooManyFrames = ico(Array(repeating: (2, valid), count: 65))
        for bytes in [Data(), Data([1, 2, 3]), oversized, tooWide, tooManyFrames] {
            #expect(IconDecoder.decode(bytes, mediaType: "image/png", targetPixels: 64) == nil)
        }
        for text in [
            "<html><body><svg/></body></html>", "<svg><rect/>", "<svg></svg><svg></svg>",
            "<svg xmlns='urn:other'><rect width='1' height='1'/></svg>",
            "<svg>" + String(repeating: "<g>", count: 50) + String(repeating: "</g>", count: 50) + "</svg>",
            "<svg>" + String(repeating: "<g/>", count: 2000) + "</svg>",
        ] {
            #expect(IconDecoder.decode(Data(text.utf8), mediaType: "image/svg+xml", targetPixels: 16) == nil)
        }
    }

    private func context(width: Int, height: Int) throws -> CGContext {
        try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
    }

    private func pixel(_ image: CGImage, x: Int = 0) throws -> [UInt8] {
        let sample = try context(width: 1, height: 1)
        sample.draw(image, in: CGRect(x: -x, y: 0, width: image.width, height: image.height))
        return Array(UnsafeRawBufferPointer(start: try #require(sample.data), count: 4))
    }

    private func png(_ width: Int, height: Int? = nil, red: CGFloat) throws -> Data {
        let bitmap = try context(width: width, height: height ?? width)
        bitmap.setFillColor(red: red, green: 0, blue: 1 - red, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, try #require(bitmap.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func ico(_ frames: [(Int, Data)]) -> Data {
        var data = Data([0, 0, 1, 0, UInt8(frames.count), 0])
        var offset = 6 + 16 * frames.count
        for (side, png) in frames {
            data.append(contentsOf: [UInt8(side), UInt8(side), 0, 0, 1, 0, 32, 0])
            for number in [png.count, offset] {
                withUnsafeBytes(of: UInt32(number).littleEndian) { data.append(contentsOf: $0) }
            }
            offset += png.count
        }
        for (_, png) in frames { data.append(png) }
        return data
    }
}
