import Foundation

extension Data {
    /// Wire-format offsets are relative to the first byte, even for a slice of a larger datagram.
    private func networkInteger<T: FixedWidthInteger>(at offset: Int) -> T? {
        guard offset >= 0, offset <= count - MemoryLayout<T>.size else { return nil }
        return withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    func rtcUInt16(at offset: Int) -> UInt16? { networkInteger(at: offset) }
    func rtcUInt32(at offset: Int) -> UInt32? { networkInteger(at: offset) }
    func rtcUInt64(at offset: Int) -> UInt64? { networkInteger(at: offset) }

    mutating func appendNetwork<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
