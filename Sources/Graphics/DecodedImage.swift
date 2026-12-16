import CoreGraphics

/// Layout uses the natural dimensions even when decoding is limited to a smaller bitmap.
public struct DecodedImage {
    public let bitmap: CGImage
    public let naturalSize: CGSize

    public init(_ bitmap: CGImage) {
        self.init(bitmap: bitmap, naturalSize: CGSize(width: bitmap.width, height: bitmap.height))
    }

    package init(bitmap: CGImage, naturalSize: CGSize) {
        self.bitmap = bitmap
        self.naturalSize = naturalSize
    }
}
