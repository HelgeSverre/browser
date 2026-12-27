import Foundation
import Synchronization

/// What a function of the Unicode data gives for each code point, computed for 64 of them when one is first
/// asked for, and kept. Several threads can use a map.
final class JSCharacterMap: @unchecked Sendable {
    /// Stands for a code point whose answer is no single number.
    static let general = UInt32.max

    private typealias Block = UnsafeMutablePointer<UInt32>
    private static let blockCount = 0x11_0000 >> 6

    /// Memory of the system starts as zeros and takes no room before it is used.
    private let blocks: UnsafeMutablePointer<Atomic<UInt>> = {
        let memory = UnsafeMutableRawPointer(calloc(blockCount, MemoryLayout<UInt>.stride)!)
        return memory.assumingMemoryBound(to: Atomic<UInt>.self)
    }()
    private let compute: @Sendable (UInt32) -> UInt32

    /// The maps are constants of the process, so nothing gives their memory back.
    private init(_ compute: @escaping @Sendable (UInt32) -> UInt32) { self.compute = compute }

    @inline(__always)
    subscript(_ value: UInt32) -> UInt32 {
        if let block = Block(bitPattern: blocks[Int(value >> 6)].load(ordering: .acquiring)) {
            return block[Int(value & 63)]
        }
        return fill(value)
    }

    @inline(never)
    private func fill(_ value: UInt32) -> UInt32 {
        let block = Block.allocate(capacity: 64)
        for offset in 0..<UInt32(64) { block[Int(offset)] = compute(value & ~63 + offset) }
        let result = block[Int(value & 63)]
        let (stored, _) = blocks[Int(value >> 6)].compareExchange(
            expected: 0,
            desired: UInt(bitPattern: block),
            ordering: .releasing
        )
        // Another thread was faster.
        if !stored { block.deallocate() }
        return result
    }

    /// The only scalar of a mapping.
    private static func single(_ text: String) -> UInt32 {
        let scalars = text.unicodeScalars
        guard let first = scalars.first, scalars.count == 1 else { return general }
        return first.value
    }

    /// The lowercase form, except for characters with several scalars and the sigma, whose form depends on
    /// its place in a word.
    static let lowercase = JSCharacterMap { value in
        guard let scalar = Unicode.Scalar(value) else { return value }
        return value == 0x3A3 ? general : single(scalar.properties.lowercaseMapping)
    }

    static let uppercase = JSCharacterMap { value in
        guard let scalar = Unicode.Scalar(value) else { return value }
        return single(scalar.properties.uppercaseMapping)
    }

    /// The canonical decomposition of a character that starts a sequence: the character itself, or another
    /// one in the lower half and one mark that follows it in the upper half.
    static let decomposition = JSCharacterMap { value in
        guard let scalar = Unicode.Scalar(value) else { return value }
        guard scalar.properties.canonicalCombiningClass == .notReordered else { return general }
        let parts = Array(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
        if parts.count == 1 { return parts[0].value }
        guard parts.count == 2, parts[0].value <= 0xFFFF, parts[1].value <= 0xFFFF,
            parts[0].properties.canonicalCombiningClass == .notReordered,
            parts[1].properties.canonicalCombiningClass != .notReordered
        else { return general }
        return parts[1].value << 16 | parts[0].value
    }
}
