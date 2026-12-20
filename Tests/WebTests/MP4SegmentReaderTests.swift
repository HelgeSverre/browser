import CoreMedia
import Foundation
import Testing

@testable import Web

@Suite("Fragmented MP4 reader")
struct MP4SegmentReaderTests {
    @Test func acceptsAnInitializationAndFragmentAcrossArbitraryAppends() throws {
        let reader = MP4SegmentReader()
        let input = initialization() + fragment(sample: Data([0, 0, 0, 1, 9]))
        var samples: [CMSampleBuffer] = []
        for byte in input {
            samples.append(contentsOf: try reader.append(Data([byte])))
        }
        #expect(reader.mediaType == .h264)
        #expect(reader.timescale == 1_000)
        #expect(reader.formatDescription != nil)
        #expect(samples.count == 1)
        #expect(CMSampleBufferGetPresentationTimeStamp(samples[0]) == CMTime(value: 0, timescale: 1_000))
        #expect(CMSampleBufferGetDuration(samples[0]) == CMTime(value: 500, timescale: 1_000))
        #expect(reader.bufferedRange == 0...0.5)
    }

    @Test func malformedCompleteFragmentDoesNotCommitBufferedSamples() throws {
        let reader = MP4SegmentReader()
        _ = try reader.append(initialization())
        let knownFormat = reader.formatDescription
        let broken = fragment(sample: Data([0, 0, 0, 1]), declaredSize: 5)
        #expect(throws: MP4SegmentReader.ReaderError.self) { try reader.append(broken) }
        #expect(reader.formatDescription === knownFormat)
        #expect(reader.bufferedRange == nil)
    }

    private func initialization() -> Data {
        let avcC = Data([
            // SPS and PPS from an ffmpeg `testsrc2` H.264 initialization
            // segment. The inline data is a stable neutral input, independent
            // of either target site.
            1, 100, 0, 10, 255, 225, 0, 24,
            103, 100, 0, 10, 172, 217, 68, 123, 1, 16, 0, 0, 3, 0,
            16, 0, 0, 3, 0, 64, 241, 34, 89, 96,
            1, 0, 6, 104, 235, 227, 203, 34, 192,
        ])
        let visualEntry = box("avc1", Data(repeating: 0, count: 78) + box("avcC", avcC))
        let stsd = fullBox(0, 0, u32(1) + visualEntry)
        let stbl = box("stbl", box("stsd", stsd))
        let minf = box("minf", stbl)
        let mdhd = fullBox(0, 0, u32(0) + u32(0) + u32(1_000))
        let hdlr = fullBox(0, 0, u32(0) + fourCC("vide"))
        let mdia = box("mdia", box("mdhd", mdhd) + box("hdlr", hdlr) + minf)
        let tkhd = fullBox(0, 7, u32(0) + u32(0) + u32(1) + u32(0))
        let trak = box("trak", box("tkhd", tkhd) + mdia)
        let trex = fullBox(0, 0, u32(1) + u32(1) + u32(500) + u32(5) + u32(0))
        return box("ftyp", fourCC("iso6") + u32(0) + fourCC("iso6"))
            + box("moov", trak + box("mvex", box("trex", trex)))
    }

    private func fragment(sample: Data, declaredSize: UInt32? = nil) -> Data {
        let size = declaredSize ?? UInt32(sample.count)
        let tfhd = fullBox(0, 0x020018, u32(1) + u32(500) + u32(size))
        let tfdt = fullBox(0, 0, u32(0))
        func trun(_ offset: Int32) -> Data {
            fullBox(0, 0x000701, u32(1) + u32(UInt32(bitPattern: offset)) + u32(500) + u32(size) + u32(0))
        }
        let initial = box("moof", box("traf", box("tfhd", tfhd) + box("tfdt", tfdt) + box("trun", trun(0))))
        let moof = box(
            "moof",
            box("traf", box("tfhd", tfhd) + box("tfdt", tfdt) + box("trun", trun(Int32(initial.count + 8))))
        )
        return moof + box("mdat", sample)
    }

    private func fullBox(_ version: UInt8, _ flags: UInt32, _ payload: Data) -> Data {
        Data([version, UInt8((flags >> 16) & 255), UInt8((flags >> 8) & 255), UInt8(flags & 255)]) + payload
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        u32(UInt32(payload.count + 8)) + fourCC(type) + payload
    }

    private func fourCC(_ text: String) -> Data { Data(text.utf8) }

    private func u32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
