/// RFC 6386's boolean arithmetic encoder for compressed VP8 partitions.
///
/// The encoder uses the same interval split and normalization rules as
/// `VP8BooleanDecoder`. A partition is finished once and then used as either
/// a frame-control or coefficient-token partition.
struct VP8BooleanEncoder {
    private var output: [UInt8] = []
    private var range: UInt32 = 255
    private var bottom: UInt32 = 0
    private var bitCount = 24

    init() {}

    /// Writes one bit whose probability of being zero is `probability / 256`.
    mutating func write(_ bit: Int, probability: Int = 128) {
        precondition((0...1).contains(bit))
        precondition((0...255).contains(probability))

        let split = 1 + (((range - 1) * UInt32(probability)) >> 8)
        if bit == 1 {
            bottom &+= split
            range -= split
        } else {
            range = split
        }

        while range < 128 {
            range &<<= 1
            if bottom & 0x8000_0000 != 0 { addOneToOutput() }
            bottom &<<= 1
            bitCount -= 1
            if bitCount == 0 {
                output.append(UInt8(truncatingIfNeeded: bottom >> 24))
                bottom &= 0x00FF_FFFF
                bitCount = 8
            }
        }
    }

    /// Writes an unsigned literal from its most significant bit to its least.
    mutating func literal(_ value: Int, bits: Int) {
        precondition(bits >= 0)
        precondition(bits == 0 || value >= 0 && value < (1 << bits))
        guard bits > 0 else { return }
        for shift in stride(from: bits - 1, through: 0, by: -1) {
            write((value >> shift) & 1)
        }
    }

    /// Flushes the partition. Calling this finishes the encoder value.
    mutating func finish() -> [UInt8] {
        let count = bitCount
        var value = bottom
        if value & (UInt32(1) << UInt32(32 - count)) != 0 { addOneToOutput() }
        value &<<= UInt32(count & 7)

        var wholeBytes = count >> 3
        while wholeBytes > 0 {
            wholeBytes -= 1
            value &<<= 8
        }
        for _ in 0..<4 {
            output.append(UInt8(truncatingIfNeeded: value >> 24))
            value &<<= 8
        }
        return output
    }

    private mutating func addOneToOutput() {
        // RFC 6386 §7 guarantees a carry cannot extend before the partition.
        precondition(!output.isEmpty)
        var index = output.endIndex - 1
        while output[index] == .max {
            output[index] = 0
            index -= 1
        }
        output[index] += 1
    }
}
