import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct CompareImages {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 3 else {
            fail(
                "usage: swiftc Sources/PixelTest/PixelDifference.swift agent/compare.swift -o /tmp/browser-compare && /tmp/browser-compare reference.png actual.png difference.png"
            )
        }

        let referenceURL = URL(fileURLWithPath: arguments[0])
        let actualURL = URL(fileURLWithPath: arguments[1])
        let differenceURL = URL(fileURLWithPath: arguments[2])

        guard let reference = loadImage(at: referenceURL) else {
            fail("cannot decode reference image: \(referenceURL.path)")
        }
        guard let actual = loadImage(at: actualURL) else {
            fail("cannot decode actual image: \(actualURL.path)")
        }

        do {
            let difference = try PixelDifference(reference, actual)
            try writePNG(difference.image, to: differenceURL)
            print("different_pixels=\(difference.count)")
            exit(difference.count == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
        } catch {
            fail("comparison failed: \(error)")
        }
    }

    private static func loadImage(at url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        }
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            throw CompareError.cannotCreateDestination(url)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CompareError.cannotWriteDestination(url)
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

enum CompareError: LocalizedError {
    case cannotCreateDestination(URL)
    case cannotWriteDestination(URL)

    var errorDescription: String? {
        switch self {
        case .cannotCreateDestination(let url):
            "cannot create PNG destination: \(url.path)"
        case .cannotWriteDestination(let url):
            "cannot write PNG destination: \(url.path)"
        }
    }
}
