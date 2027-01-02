import CoreAudio
import CoreMIDI

/// CoreMIDI timestamps use mach_absolute_time, which stops during sleep.
/// Sample both clocks at the boundary rather than caching an offset across wake.
struct MIDIHostClock {
    let instant = ContinuousClock.now
    let ticks = mach_absolute_time()

    func instant(for stamp: MIDITimeStamp) -> ContinuousClock.Instant {
        guard stamp != 0 else { return instant }
        let delta = stamp > ticks ? stamp - ticks : ticks - stamp
        let elapsed = Duration.nanoseconds(AudioConvertHostTimeToNanos(delta))
        return stamp > ticks ? instant + elapsed : instant - elapsed
    }

    func timestamp(for deadline: ContinuousClock.Instant) -> MIDITimeStamp {
        let interval = instant.duration(to: deadline).components
        let ns = Double(interval.seconds) * 1e9 + Double(interval.attoseconds) / 1e9
        let delta = AudioConvertNanosToHostTime(UInt64(abs(ns)))
        return ns < 0 ? ticks - min(ticks, delta) : ticks + delta
    }
}

enum MIDIUniversalPackets {
    /// The callback owns this variable-length list only until it returns.
    /// Copy the words, leaving decoding and all client work on the serial queue.
    static func copy(_ list: UnsafePointer<MIDIEventList>, receive: (UInt64, [UInt32]) -> Void) {
        var packet = UnsafeRawPointer(list).advanced(by: MemoryLayout<MIDIEventList>.offset(of: \.packet)!)
            .assumingMemoryBound(to: MIDIEventPacket.self)
        for _ in 0..<list.pointee.numPackets {
            let words = UnsafeRawPointer(packet).advanced(
                by: MemoryLayout<MIDIEventPacket>.offset(of: \.words)!
            )
            .assumingMemoryBound(to: UInt32.self)
            let count = Int(packet.pointee.wordCount)
            receive(packet.pointee.timeStamp, Array(UnsafeBufferPointer(start: words, count: count)))
            packet = UnsafePointer(MIDIEventPacketNext(packet))
        }
    }

    /// The UMP message type determines its word count even for unsupported types.
    private static let widths = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]

    static func decode(_ words: [UInt32]) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = 0
        while index < words.count {
            let first = words[index]
            let type = Int(first >> 28)
            index += widths[type]
            guard index <= words.count else { break }
            let status = UInt8(truncatingIfNeeded: first >> 16)
            switch type {
            case 1, 2:
                guard (type == 1 && status >= 0xF0) || (type == 2 && status < 0xF0) else { continue }
                switch MIDIByte(status) {
                case .realTime: bytes.append(status)
                case .message(let length):
                    bytes.append(status)
                    if length > 1 { bytes.append(UInt8((first >> 8) & 127)) }
                    if length > 2 { bytes.append(UInt8(first & 127)) }
                default: break
                }
            case 3:
                let part = status >> 4
                let count = Int(status & 15)
                guard part <= 3, count <= 6 else { continue }
                if part == 0 || part == 1 { bytes.append(0xF0) }
                let payload = UInt64(first & 0xFFFF) << 32 | UInt64(words[index - 1])
                for i in 0..<count { bytes.append(UInt8((payload >> (40 - 8 * i)) & 127)) }
                if part == 0 || part == 3 { bytes.append(0xF7) }
            default: break
            }
        }
        return bytes
    }

    /// Encode a validated send. Each callback gets a complete short message or a
    /// SysEx7 fragment. A cancellation after a start must also submit an end.
    static func encode(_ bytes: [UInt8], cancelled: () -> Bool, submit: ([UInt32]) -> Bool) {
        var pending: [UInt8] = []
        var length = 0
        var exclusive = false
        var started = false
        var words: [UInt32] = []

        func fragment(final: Bool) -> Bool {
            let part: UInt64 = started ? (final ? 3 : 2) : (final ? 0 : 1)
            var packet = UInt64(0x30) << 56 | part << 52 | UInt64(pending.count) << 48
            for (index, byte) in pending.enumerated() { packet |= UInt64(byte) << (40 - index * 8) }
            words.append(UInt32(packet >> 32))
            words.append(UInt32(truncatingIfNeeded: packet))
            pending.removeAll(keepingCapacity: true)
            // One MIDIEventPacket has inline storage for 64 words.
            if final || words.count == 64 {
                guard submit(words) else { return false }
                words.removeAll(keepingCapacity: true)
            }
            started = !final
            return true
        }

        var sentStart = false
        defer {
            if sentStart { _ = submit([0x3030_0000, 0]) }
        }
        for byte in bytes {
            if cancelled() { return }
            switch MIDIByte(byte) {
            case .startExclusive: exclusive = true
            case .endExclusive:
                guard fragment(final: true) else { return }
                sentStart = false
                exclusive = false
            case .realTime:
                if exclusive {
                    if !pending.isEmpty || !started {
                        guard fragment(final: false) else { return }
                    }
                    if !words.isEmpty {
                        guard submit(words) else { return }
                        words.removeAll(keepingCapacity: true)
                    }
                    sentStart = true
                }
                guard submit([0x1000_0000 | UInt32(byte) << 16]) else { return }
            case .data where exclusive:
                if pending.count == 6 {
                    guard fragment(final: false) else { return }
                    if words.isEmpty { sentStart = true }
                }
                pending.append(byte)
            case .message(let size):
                length = size
                pending.append(byte)
            case .data: pending.append(byte)
            case .reserved: return
            }
            if !exclusive, length > 0, pending.count == length {
                var word: UInt32 = pending[0] >= 0xF0 ? 0x1000_0000 : 0x2000_0000
                for (i, value) in pending.enumerated() { word |= UInt32(value) << (16 - i * 8) }
                guard submit([word]) else { return }
                pending.removeAll(keepingCapacity: true)
            }
        }
    }

    static func write(
        _ words: [UInt32],
        at timestamp: MIDITimeStamp,
        send: (UnsafePointer<MIDIEventList>) -> OSStatus
    ) -> Bool {
        var list = MIDIEventList()
        return withUnsafeMutablePointer(to: &list) { pointer in
            let packet = MIDIEventListInit(pointer, ._1_0)
            guard !words.isEmpty, words.count <= 64 else { return false }
            _ = MIDIEventListAdd(
                pointer,
                MemoryLayout<MIDIEventList>.size,
                packet,
                timestamp,
                words.count,
                words
            )
            return send(UnsafePointer(pointer)) == noErr
        }
    }
}
