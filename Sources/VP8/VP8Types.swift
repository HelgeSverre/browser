/// Shared picture and syntax values for RFC 6386. All motion components
/// use eighth-pixel units, including fractional chroma motion.
package enum VP8Error: Error {
    case truncated, malformed, missingReference, unsupported
}

struct VP8MotionVector: Equatable {
    var x: Int = 0
    var y: Int = 0
}

enum VP8Reference: Int {
    case intra, last, golden, alternate
}

enum VP8Mode: Int {
    case dc, vertical, horizontal, trueMotion, block, nearest, near, zero, new, split
}

enum VP8BlockMode: Int {
    case dc, trueMotion, vertical, horizontal, leftDown, rightDown, verticalRight, verticalLeft,
        horizontalDown, horizontalUp
}

struct VP8Macroblock {
    var segment = 0
    var skip = false
    var reference: VP8Reference = .intra
    var mode: VP8Mode = .dc
    var chromaMode: VP8Mode = .dc
    var blockModes: [VP8BlockMode] = []
    var motion = VP8MotionVector()
    var splitMotion: [VP8MotionVector] = []
    var hasY2: Bool { mode != .block && mode != .split }
}

struct VP8Segmentation {
    var enabled = false
    var updateMap = false
    var absolute = false
    var quantizers = [0, 0, 0, 0]
    var filterLevels = [0, 0, 0, 0]
    var probabilities = [255, 255, 255]
}

struct VP8LoopFilterParameters {
    var simple = false
    var level = 0
    var sharpness = 0
    var deltasEnabled = false
    var referenceDeltas = [0, 0, 0, 0]
    var modeDeltas = [0, 0, 0, 0]
}

struct VP8Quantization {
    var base = 0
    var yDC = 0
    var y2DC = 0
    var y2AC = 0
    var uvDC = 0
    var uvAC = 0
}

struct VP8FrameHeader {
    var keyFrame = false
    var version = 0
    var showFrame = true
    var width = 0
    var height = 0
    var horizontalScale = 0
    var verticalScale = 0
    var columns: Int { (width + 15) / 16 }
    var rows: Int { (height + 15) / 16 }
    var segmentation = VP8Segmentation()
    var filter = VP8LoopFilterParameters()
    var quantization = VP8Quantization()
    var refreshGolden = false
    var refreshAlternate = false
    var copyToGolden = 0
    var copyToAlternate = 0
    var signBiasGolden = false
    var signBiasAlternate = false
    var refreshEntropy = true
    var refreshLast = true
}

package final class VP8Plane {
    package let width: Int
    package let height: Int
    package internal(set) var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height)
    }
}

package final class VP8Picture {
    package let y: VP8Plane
    package let u: VP8Plane
    package let v: VP8Plane

    init(columns: Int, rows: Int) {
        y = VP8Plane(width: columns * 16, height: rows * 16)
        u = VP8Plane(width: columns * 8, height: rows * 8)
        v = VP8Plane(width: columns * 8, height: rows * 8)
    }
}
