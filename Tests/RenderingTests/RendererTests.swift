import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal
@testable import Rendering
import XCTest

final class RendererTests: XCTestCase {
  func testTiledImagesRetainPhaseAndPixelOrder() throws {
    let tile = try rgbaImage(width: 2, height: 2, pixels: [
      255,0,0,255, 0,255,0,255,
      0,0,255,255, 0,0,0,255
    ])
    let list = DisplayList(size: CGSize(width: 8, height: 8), commands: [
      .tile(tile, CGRect(x: 1, y: 1, width: 6, height: 6), size: CGSize(width: 2, height: 2))
    ])
    let image = try SoftwareRenderer.render(list)
    XCTAssertEqual(pixel(image, x: 1, y: 1), [255,0,0,255])
    XCTAssertEqual(pixel(image, x: 6, y: 5), [0,255,0,255])
    XCTAssertEqual(pixel(image, x: 5, y: 6), [0,0,255,255])
    try requireMetal()
    XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
  }

  func testRepeatingRadialAndLinearGradients() throws {
    let stops = [(0.0, color(1,0,0)), (1.0, color(1,0,0)), (1.0, color(0,0,1)), (2.0, color(0,0,1))]
    let radial = try XCTUnwrap(Gradient(origin: SIMD2(0.5,0.5), repeating: true, stops: stops))
    let linear = try XCTUnwrap(Gradient(origin: .zero, direction: SIMD2(1,0), repeating: false, stops: stops))
    let list = DisplayList(size: CGSize(width: 8, height: 6), commands: [
      .gradient(radial, CGRect(x: 0, y: 0, width: 8, height: 3)),
      .gradient(linear, CGRect(x: 0, y: 3, width: 8, height: 3))
    ])
    let image = try SoftwareRenderer.render(list)
    XCTAssertEqual(pixel(image, x: 2, y: 0), [255,0,0,255])
    XCTAssertEqual(pixel(image, x: 3, y: 0), [0,0,255,255])
    XCTAssertEqual(pixel(image, x: 2, y: 3), [0,0,255,255])
    try requireMetal()
    XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
  }

  func testSoftwareRendererUsesTopLeftCSSCoordinates() throws {
    let image = try SoftwareRenderer.render(
      DisplayList(
        size: CGSize(width: 4, height: 4),
        commands: [.fill(CGRect(x: 0, y: 0, width: 2, height: 2), color(1, 0, 0), radius: 0)]
      ))

    XCTAssertEqual(pixel(image, x: 0, y: 0), [255, 0, 0, 255])
    XCTAssertEqual(pixel(image, x: 0, y: 3), [0, 0, 0, 0])
  }

  func testSoftwareRendererHonorsNestedClipAndRestore() throws {
    let list = DisplayList(
      size: CGSize(width: 8, height: 8),
      commands: [
        .fill(CGRect(x: 0, y: 0, width: 8, height: 8), color(0, 0, 1), radius: 0),
        .clip(CGRect(x: 2, y: 2, width: 2, height: 2), radius: 0),
        .fill(CGRect(x: 0, y: 0, width: 8, height: 8), color(1, 0, 0), radius: 0),
        .restore,
        .fill(CGRect(x: 6, y: 6, width: 2, height: 2), color(0, 1, 0), radius: 0),
      ])
    let image = try SoftwareRenderer.render(list)

    XCTAssertEqual(pixel(image, x: 2, y: 2), [255, 0, 0, 255])
    XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 0, 255, 255])
    XCTAssertEqual(pixel(image, x: 7, y: 7), [0, 255, 0, 255])
  }

  func testSoftwareRendererScalesTheBackingStore() throws {
    let image = try SoftwareRenderer.render(
      DisplayList(
        size: CGSize(width: 3, height: 2),
        commands: [.fill(CGRect(x: 0, y: 0, width: 3, height: 2), color(1, 1, 1), radius: 0)]),
      scale: 2
    )

    XCTAssertEqual(image.width, 6)
    XCTAssertEqual(image.height, 4)
    XCTAssertEqual(pixel(image, x: 5, y: 3), [255, 255, 255, 255])
  }

  func testTextAndImageCommandsRenderNonTransparentPixels() throws {
    let source = try rgbaImage(width: 1, height: 1, pixels: [0, 255, 0, 255])
    let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
    let image = try SoftwareRenderer.render(
      DisplayList(
        size: CGSize(width: 50, height: 24),
        commands: [
          .image(source, CGRect(x: 0, y: 0, width: 4, height: 4)),
          .text("A", font, color(1, 0, 0), origin: CGPoint(x: 8, y: 14), spacing: 0),
        ]))

    XCTAssertEqual(pixel(image, x: 1, y: 1), [0, 255, 0, 255])
    XCTAssertGreaterThan(
      numberOfOpaquePixels(image, in: CGRect(x: 8, y: 0, width: 16, height: 20)), 0)
  }

  func testImageRowOrderIsPreservedInSoftwareAndMetal() throws {
    try requireMetal()
    let source = try rgbaImage(
      width: 2, height: 2,
      pixels: [
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 255, 255,
      ])
    let list = DisplayList(
      size: CGSize(width: 2, height: 2),
      commands: [
        .image(source, CGRect(x: 0, y: 0, width: 2, height: 2))
      ])
    let software = try SoftwareRenderer.render(list)
    let metal = try MetalRenderer().render(list)

    XCTAssertEqual(pixel(software, x: 0, y: 0), [255, 0, 0, 255])
    XCTAssertEqual(pixel(software, x: 1, y: 0), [0, 255, 0, 255])
    XCTAssertEqual(pixel(software, x: 0, y: 1), [0, 0, 255, 255])
    XCTAssertEqual(pixel(software, x: 1, y: 1), [255, 255, 255, 255])
    XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
  }

  func testMetalCompositorMatchesSoftwareForPixelAlignedFill() throws {
    try requireMetal()
    let list = DisplayList(
      size: CGSize(width: 8, height: 8),
      commands: [.fill(CGRect(x: 0, y: 0, width: 4, height: 4), color(1, 0, 0), radius: 0)])

    XCTAssertEqual(
      rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(try SoftwareRenderer.render(list)))
  }

  func testMetalCompositorHonorsClipStack() throws {
    try requireMetal()
    let list = DisplayList(
      size: CGSize(width: 8, height: 8),
      commands: [
        .clip(CGRect(x: 2, y: 2, width: 3, height: 3), radius: 0),
        .fill(CGRect(x: 0, y: 0, width: 8, height: 8), color(0, 1, 0), radius: 0),
        .restore,
      ])
    let image = try MetalRenderer().render(list)

    XCTAssertEqual(pixel(image, x: 2, y: 2), [0, 255, 0, 255])
    XCTAssertEqual(pixel(image, x: 1, y: 1), [0, 0, 0, 0])
  }

  func testMetalCompositorAppliesBackingScaleToGeometry() throws {
    try requireMetal()
    let list = DisplayList(
      size: CGSize(width: 3, height: 2),
      commands: [.fill(CGRect(x: 1, y: 0, width: 1, height: 1), color(0, 0, 1), radius: 0)])
    let image = try MetalRenderer().render(list, scale: 2)

    XCTAssertEqual(image.width, 6)
    XCTAssertEqual(image.height, 4)
    XCTAssertEqual(pixel(image, x: 2, y: 0), [0, 0, 255, 255])
    XCTAssertEqual(pixel(image, x: 1, y: 0), [0, 0, 0, 0])
  }

  func testMetalCompositorRendersAnInsideStroke() throws {
    try requireMetal()
    let list = DisplayList(
      size: CGSize(width: 8, height: 8),
      commands: [
        .stroke(CGRect(x: 1, y: 1, width: 6, height: 6), color(1, 0, 1), width: 2, radius: 0)
      ])
    let image = try MetalRenderer().render(list)

    XCTAssertEqual(pixel(image, x: 1, y: 1), [255, 0, 255, 255])
    XCTAssertEqual(pixel(image, x: 4, y: 4), [0, 0, 0, 0])
  }

  func testShadowOffsetUsesCSSDownwardYAxisInBothRenderers() throws {
    try requireMetal()
    let list = DisplayList(
      size: CGSize(width: 32, height: 32),
      commands: [
        .fill(CGRect(x: 0, y: 0, width: 32, height: 32), color(1, 1, 1), radius: 0),
        .shadow(
          CGRect(x: 10, y: 10, width: 8, height: 8), color(0, 0, 0, 0.8), radius: 0, blur: 1,
          offset: CGSize(width: 0, height: 5)),
      ])
    let software = try SoftwareRenderer.render(list)
    let metal = try MetalRenderer().render(list)

    XCTAssertEqual(pixel(software, x: 14, y: 5), [255, 255, 255, 255])
    XCTAssertLessThan(pixel(software, x: 14, y: 20)[0], 100)
    XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
  }

  func testInvalidScaleIsRejected() {
    XCTAssertThrowsError(
      try SoftwareRenderer.render(DisplayList(size: CGSize(width: 1, height: 1)), scale: 0))
    XCTAssertThrowsError(
      try SoftwareRenderer.render(DisplayList(size: CGSize(width: 1, height: 1)), scale: .infinity))
    XCTAssertThrowsError(
      try SoftwareRenderer.render(DisplayList(size: CGSize(width: 20_000, height: 20_000))))
    if MTLCreateSystemDefaultDevice() != nil {
      XCTAssertThrowsError(
        try MetalRenderer().render(DisplayList(size: CGSize(width: 20_000, height: 20_000))))
    }
  }

  func testAlignedReadbackByteCountDoesNotQuadruple() throws {
    let bytesPerRow = alignedBytesPerRow(for: 100)
    XCTAssertEqual(bytesPerRow, 512)
    XCTAssertEqual(try checkedByteCount(bytesPerRow: bytesPerRow, height: 10), 5_120)
    XCTAssertEqual(try checkedByteCount(width: 100, height: 10), 4_000)
  }

  private func requireMetal() throws {
    try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "This macOS host has no Metal device.")
  }

  private func color(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float = 1) -> Color {
    SIMD4(red, green, blue, alpha)
  }

  private func rgbaImage(width: Int, height: Int, pixels: [UInt8]) throws -> CGImage {
    let data = Data(pixels)
    guard let provider = CGDataProvider(data: data as CFData),
      let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(
          rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
      )
    else {
      throw RenderingError.imageCreationFailed
    }
    return image
  }

  private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
    let bytes = rgbaBytes(image)
    let offset = (y * image.width + x) * 4
    return Array(bytes[offset..<offset + 4])
  }

  private func rgbaBytes(_ image: CGImage) -> [UInt8] {
    let width = image.width
    let height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(
      data: &bytes,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return bytes
  }

  private func numberOfOpaquePixels(_ image: CGImage, in rect: CGRect) -> Int {
    let bytes = rgbaBytes(image)
    return (Int(rect.minY)..<Int(rect.maxY)).reduce(into: 0) { count, y in
      count += (Int(rect.minX)..<Int(rect.maxX)).reduce(into: 0) { rowCount, x in
        if bytes[(y * image.width + x) * 4 + 3] > 0 { rowCount += 1 }
      }
    }
  }
}
