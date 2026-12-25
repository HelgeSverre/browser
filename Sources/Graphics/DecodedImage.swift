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

    /// Set by the document loader only after checking the response and its redirects.
    package var originClean = false
    public let bitmap: CGImage
    public package(set) var naturalSize: CGSize
    package let cropSource: CGImage?
    /// Whether the source has a natural width or height. `naturalSize` holds default dimensions otherwise.
    package var hasIntrinsicDimensions = true
    /// Whether `naturalSize` has the proportions of the source.
    package var hasNaturalRatio = true
    /// Draws a vector source at a size in CSS pixels and a number of bitmap pixels for each of them.
    package var rasterize: ((CGSize, Double) -> CGImage?)?
    package var videoFrame: VideoFrameProvider?

    /// Vector sources can draw directly on the destination backing grid.
    package func bitmap(for size: CGSize, scale: Double) -> CGImage {
        guard let rasterize else { return bitmap }
        let target = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        if target.width == CGFloat(bitmap.width), target.height == CGFloat(bitmap.height) { return bitmap }
        return rasterize(size, scale) ?? bitmap
    }

    public init(_ bitmap: CGImage) {
        self.init(bitmap: bitmap, naturalSize: CGSize(width: bitmap.width, height: bitmap.height))
    }

    package init(bitmap: CGImage, naturalSize: CGSize, cropSource: CGImage? = nil) {
        self.bitmap = bitmap
        self.naturalSize = naturalSize
        self.cropSource = cropSource
    }
}
