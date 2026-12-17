import CoreGraphics

/// Layout uses the natural dimensions even when decoding is limited to a smaller bitmap.
public struct DecodedImage {
    /// Maximum 2D texture width and height supported across Metal's Mac2 family.
    package static let maximumTextureDimension = 16_384

    /// ImageIO can describe a source larger than a texture. Check that the
    /// canonical RGBA backing and its smaller mip levels fit in an Int.
    package static func canRepresentRGBA(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= Int.max / 4 / height
    }

    public let bitmap: CGImage
    public let naturalSize: CGSize
    package let cropSource: CGImage?

    public init(_ bitmap: CGImage) {
        self.init(bitmap: bitmap, naturalSize: CGSize(width: bitmap.width, height: bitmap.height))
    }

    package init(bitmap: CGImage, naturalSize: CGSize, cropSource: CGImage? = nil) {
        self.bitmap = bitmap
        self.naturalSize = naturalSize
        self.cropSource = cropSource
    }
}
