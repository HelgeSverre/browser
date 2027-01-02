import CoreMIDI
import Testing

@testable import Web

struct MIDIUniversalPacketTests {
    @Test func shortAndFragmentedMessagesRoundTripWithInterleavedClock() {
        let bytes: [UInt8] = [
            0xC3, 2, 0xB2, 4, 5, 0xF2, 7, 8, 0xF0, 0x7D, 1, 2, 0xF8, 3, 4, 5, 6, 7, 8, 9, 0xF7,
        ]
        var packets: [[UInt32]] = []
        MIDIUniversalPackets.encode(bytes, cancelled: { false }) { words in
            MIDIUniversalPackets.write(words, at: 23) { list in
                MIDIUniversalPackets.copy(list) { stamp, data in
                    #expect(stamp == 23)
                    packets.append(data)
                }
                return 0
            }
        }
        #expect(
            packets.flatMap { $0 } == [
                0x20C3_0200, 0x20B2_0405, 0x10F2_0708, 0x3013_7D01, 0x0200_0000, 0x10F8_0000, 0x3026_0304,
                0x0506_0708, 0x3031_0900, 0,
            ]
        )
        #expect(packets.flatMap(MIDIUniversalPackets.decode) == bytes)
    }

    @Test func interruptedLongSysExTerminatesOnlyAfterAStartWasSent() {
        let bytes: [UInt8] = [0xF0, 0x7D] + Array(repeating: 5, count: 500) + [0xF7]
        var sent: [[UInt32]] = []
        MIDIUniversalPackets.encode(bytes, cancelled: { !sent.isEmpty }) {
            sent.append($0)
            return true
        }
        #expect(sent.count == 2)
        #expect(sent.last == [0x3030_0000, 0])
        sent = []
        MIDIUniversalPackets.encode(bytes, cancelled: { false }) {
            sent.append($0)
            return true
        }
        #expect(sent.flatMap(MIDIUniversalPackets.decode) == bytes)
    }
}
