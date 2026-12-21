/// RFC 6386's arithmetic decoder for VP8 compressed partitions.
struct VP8BooleanDecoder {
    private let bytes: ArraySlice<UInt8>
    private var inputOffset: Int
    private var range = 255
    private var value: Int
    private var bitCount = 0

    init(_ bytes: ArraySlice<UInt8>) throws {
        self.bytes = bytes
        inputOffset = bytes.startIndex + 2
        value = (Int(bytes.first ?? 0) << 8) | Int(bytes.dropFirst().first ?? 0)
    }

    mutating func read(probability: Int = 128) throws -> Int {
        // A token partition with no coded blocks may be empty. Once a
        // symbol is needed the high byte must still belong to this partition.
        guard inputOffset <= bytes.endIndex + 1 else { throw VP8Error.truncated }
        guard (0...255).contains(probability) else { throw VP8Error.malformed }

        let split = 1 + (((range - 1) * probability) >> 8)
        let scaledSplit = split << 8
        let result: Int
        if value >= scaledSplit {
            result = 1
            range -= split
            value -= scaledSplit
        } else {
            result = 0
            range = split
        }

        while range < 128 {
            value <<= 1
            range <<= 1
            bitCount += 1
            if bitCount == 8 {
                bitCount = 0
                if inputOffset < bytes.endIndex {
                    value |= Int(bytes[inputOffset])
                }
                inputOffset += 1
            }
        }
        return result
    }

    mutating func literal(_ bits: Int) throws -> Int {
        guard bits >= 0 else { throw VP8Error.malformed }
        var result = 0
        for _ in 0..<bits {
            guard result <= (Int.max >> 1) else { throw VP8Error.malformed }
            result = (result << 1) | (try read())
        }
        return result
    }
}
