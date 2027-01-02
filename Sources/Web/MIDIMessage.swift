/// The same MIDI 1.0 byte classes apply to device streams and complete send batches.
enum MIDIByte {
    case data
    case message(length: Int)
    case startExclusive, endExclusive, realTime, reserved

    init(_ byte: UInt8) {
        switch byte {
        case 0...0x7F: self = .data
        case 0x80...0xBF, 0xE0...0xEF, 0xF2: self = .message(length: 3)
        case 0xC0...0xDF, 0xF1, 0xF3: self = .message(length: 2)
        case 0xF6: self = .message(length: 1)
        case 0xF0: self = .startExclusive
        case 0xF7: self = .endExclusive
        case 0xF8, 0xFA...0xFC, 0xFE, 0xFF: self = .realTime
        default: self = .reserved
        }
    }
}

/// Each input connection has its own framing state, even on a shared physical endpoint.
struct MIDIInputStream {
    private var pending: [UInt8] = []
    private var length: Int?

    mutating func receive(_ byte: UInt8, sysex: Bool) -> [UInt8]? {
        switch MIDIByte(byte) {
        case .realTime: return [byte]
        case .reserved where byte >= 0xF8: return nil
        case .data:
            guard !pending.isEmpty else { return nil }
            pending.append(byte)
        case .message(let size):
            pending = [byte]
            length = size
        case .startExclusive:
            // Clear running status even when this access must discard the payload.
            pending = sysex ? [byte] : []
            length = nil
        case .endExclusive where pending.first == 0xF0:
            pending.append(byte)
            length = pending.count
        case .reserved, .endExclusive:
            self = Self()
            return nil
        }
        guard pending.count == length else { return nil }
        let message = pending
        // Running status repeats a channel status until another non-real-time status arrives.
        pending = message[0] < 0xF0 ? [message[0]] : []
        return message
    }
}
