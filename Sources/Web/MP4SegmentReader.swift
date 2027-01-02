import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation

/// Reads one clear, fragmented ISO base media file track. Source buffers append
/// arbitrary byte chunks, so incomplete boxes remain private until a whole
/// `moof` and its following `mdat` can be committed together.
final class MP4SegmentReader {
    enum MediaType: Equatable, Sendable {
        case h264
        case aac
    }

    enum ReaderError: Error, Equatable, Sendable {
        case malformedBox
        case unsupportedFeature
        case missingInitialization
        case unsupportedTrack
        case invalidSampleData
        case native(Int32)
    }

    fileprivate struct Track {
        let id: UInt32
        let type: MediaType
        let timescale: UInt32
        let format: CMFormatDescription
        let mediaStart: Int64
        var defaultDuration: UInt32?
        var defaultSize: UInt32?
    }

    fileprivate struct State {
        var track: Track?
        var buffered: ClosedRange<Double>?
    }

    private var pending = Data()
    private var state = State()

    var mediaType: MediaType? { state.track?.type }
    var timescale: Int32? { state.track.map { Int32(clamping: $0.timescale) } }
    var formatDescription: CMFormatDescription? { state.track?.format }
    var bufferedRange: ClosedRange<Double>? { state.buffered }

    /// The movie header duration is metadata, not an indication that samples
    /// are buffered. It is nil for live segmented presentations.
    private(set) var duration: Double?

    func discardPendingBytes() {
        pending.removeAll(keepingCapacity: false)
    }

    func reset() {
        discardPendingBytes()
        state = State()
        duration = nil
    }

    /// Appends bytes transactionally. A malformed complete box leaves both
    /// decoded state and the unconsumed tail untouched.
    func append(_ bytes: Data) throws -> [CMSampleBuffer] {
        var input = pending
        input.append(bytes)
        var working = state
        var workingDuration = duration
        var samples: [CMSampleBuffer] = []
        var offset = 0

        while let box = try Box.parse(in: input, at: offset) {
            if box.type == .moof {
                guard let following = try Box.parse(in: input, at: box.end), following.type == .mdat else {
                    break
                }
                let moof = input.subdata(in: box.range)
                let mdat = input.subdata(in: following.range)
                let produced = try Self.decodeFragment(
                    moof: moof,
                    mdat: mdat,
                    moofHeaderLength: box.headerLength,
                    mdatHeaderLength: following.headerLength,
                    state: &working
                )
                samples.append(contentsOf: produced)
                offset = following.end
                continue
            }
            let payload = input.subdata(in: box.payloadRange)
            switch box.type {
            case .moov:
                try Self.installInitialization(payload, state: &working, duration: &workingDuration)
            case .mdat:
                throw ReaderError.malformedBox
            default:
                break
            }
            offset = box.end
        }

        pending = Data(input[offset...])
        state = working
        duration = workingDuration
        return samples
    }
}

extension MP4SegmentReader {
    fileprivate enum FourCC: Equatable {
        case ftyp, moov, moof, mdat, trak, tkhd, mdia, mdhd, hdlr, minf, stbl, stsd, avcC, esds, mvex, trex
        case edts, elst, traf, tfhd, tfdt, trun
        case other(UInt32)

        init(_ raw: UInt32) {
            switch raw {
            case Self.code("ftyp"): self = .ftyp
            case Self.code("moov"): self = .moov
            case Self.code("moof"): self = .moof
            case Self.code("mdat"): self = .mdat
            case Self.code("trak"): self = .trak
            case Self.code("tkhd"): self = .tkhd
            case Self.code("mdia"): self = .mdia
            case Self.code("mdhd"): self = .mdhd
            case Self.code("hdlr"): self = .hdlr
            case Self.code("minf"): self = .minf
            case Self.code("stbl"): self = .stbl
            case Self.code("stsd"): self = .stsd
            case Self.code("avcC"): self = .avcC
            case Self.code("esds"): self = .esds
            case Self.code("mvex"): self = .mvex
            case Self.code("trex"): self = .trex
            case Self.code("edts"): self = .edts
            case Self.code("elst"): self = .elst
            case Self.code("traf"): self = .traf
            case Self.code("tfhd"): self = .tfhd
            case Self.code("tfdt"): self = .tfdt
            case Self.code("trun"): self = .trun
            default: self = .other(raw)
            }
        }

        static func code(_ text: String) -> UInt32 {
            text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
        }
    }

    fileprivate struct Box {
        let type: FourCC
        let range: Range<Int>
        let payloadRange: Range<Int>
        let headerLength: Int

        var end: Int { range.upperBound }

        static func parse(in data: Data, at offset: Int) throws -> Box? {
            guard offset >= 0, offset <= data.count else { throw ReaderError.malformedBox }
            guard data.count - offset >= 8 else { return nil }
            let size32 = try data.u32(at: offset)
            let type = FourCC(try data.u32(at: offset + 4))
            let headerLength: Int
            let total: UInt64
            if size32 == 1 {
                guard data.count - offset >= 16 else { return nil }
                headerLength = 16
                total = try data.u64(at: offset + 8)
            } else if size32 == 0 {
                throw ReaderError.unsupportedFeature
            } else {
                headerLength = 8
                total = UInt64(size32)
            }
            guard total >= UInt64(headerLength), total <= UInt64(Int.max) else {
                throw ReaderError.malformedBox
            }
            let end64 = UInt64(offset) + total
            guard end64 <= UInt64(Int.max) else { throw ReaderError.malformedBox }
            let end = Int(end64)
            guard end <= data.count else { return nil }
            return Box(
                type: type,
                range: offset..<end,
                payloadRange: (offset + headerLength)..<end,
                headerLength: headerLength
            )
        }
    }

    fileprivate static func children(of payload: Data) throws -> [(box: Box, payload: Data)] {
        var result: [(Box, Data)] = []
        var offset = 0
        while offset < payload.count {
            guard let box = try Box.parse(in: payload, at: offset) else { throw ReaderError.malformedBox }
            result.append((box, payload.subdata(in: box.payloadRange)))
            offset = box.end
        }
        return result
    }

    fileprivate static func child(_ type: FourCC, in payload: Data) throws -> Data? {
        try children(of: payload).first(where: { $0.box.type == type })?.payload
    }

    fileprivate static func installInitialization(_ moov: Data, state: inout State, duration: inout Double?)
        throws
    {
        var parsedTracks: [Track] = []
        var trex: [UInt32: (duration: UInt32, size: UInt32)] = [:]
        for entry in try children(of: moov) {
            switch entry.box.type {
            case .trak:
                if let track = try parseTrack(entry.payload) { parsedTracks.append(track) }
            case .mvex:
                for child in try children(of: entry.payload) where child.box.type == .trex {
                    guard child.payload.count >= 24 else { throw ReaderError.malformedBox }
                    let trackID = try child.payload.u32(at: 4)
                    trex[trackID] = (try child.payload.u32(at: 12), try child.payload.u32(at: 16))
                }
            default:
                break
            }
        }
        guard parsedTracks.count == 1, var track = parsedTracks.first else {
            throw ReaderError.unsupportedTrack
        }
        track.defaultDuration = trex[track.id]?.duration
        track.defaultSize = trex[track.id]?.size
        state.track = track
        duration = nil
    }

    /// ISO BMFF byte streams can map a single unit-rate edit to the movie
    /// origin. Its media time uses track ticks, regardless of the movie duration.
    private static func mediaStart(in trak: Data) throws -> Int64 {
        guard let edits = try child(.edts, in: trak), let list = try child(.elst, in: edits),
            try list.u32(at: 4) == 1
        else { return 0 }
        let start: Int64
        switch list[0] {
        case 0:
            guard try list.u32(at: 16) == 0x0001_0000 else { return 0 }
            start = Int64(Int32(bitPattern: try list.u32(at: 12)))
        case 1:
            guard try list.u32(at: 24) == 0x0001_0000 else { return 0 }
            start = Int64(bitPattern: try list.u64(at: 16))
        default: return 0
        }
        // An empty edit (-1) has no corresponding media start.
        return max(0, start)
    }

    fileprivate static func parseTrack(_ trak: Data) throws -> Track? {
        guard let tkhd = try child(.tkhd, in: trak), let mdia = try child(.mdia, in: trak),
            let mdhd = try child(.mdhd, in: mdia), let hdlr = try child(.hdlr, in: mdia),
            let minf = try child(.minf, in: mdia), let stbl = try child(.stbl, in: minf),
            let stsd = try child(.stsd, in: stbl)
        else { throw ReaderError.malformedBox }
        guard tkhd.count >= 20, mdhd.count >= 16, hdlr.count >= 12 else { throw ReaderError.malformedBox }
        let tkhdVersion = tkhd[0]
        let trackIDOffset = tkhdVersion == 1 ? 20 : 12
        guard tkhd.count >= trackIDOffset + 4 else { throw ReaderError.malformedBox }
        let trackID = try tkhd.u32(at: trackIDOffset)
        let mdhdVersion = mdhd[0]
        let timescaleOffset = mdhdVersion == 1 ? 20 : 12
        guard mdhd.count >= timescaleOffset + 4 else { throw ReaderError.malformedBox }
        let timescale = try mdhd.u32(at: timescaleOffset)
        // CMTimeScale is a signed 32-bit integer. Clamping would change the clock.
        guard timescale > 0, Int32(exactly: timescale) != nil else { throw ReaderError.malformedBox }
        let handler = FourCC(try hdlr.u32(at: 8))
        guard stsd.count >= 16, try stsd.u32(at: 4) == 1 else { throw ReaderError.unsupportedTrack }
        let entryLength = try stsd.u32(at: 8)
        guard entryLength >= 8, UInt64(entryLength) <= UInt64(stsd.count - 8) else {
            throw ReaderError.malformedBox
        }
        let entry = stsd.subdata(in: 8..<(8 + Int(entryLength)))
        let entryType = FourCC(try entry.u32(at: 4))
        switch (handler, entryType) {
        case (.other(let raw), .other(let sample))
        where raw == FourCC.code("vide") && sample == FourCC.code("avc1"):
            guard entry.count >= 86, let config = try child(.avcC, in: entry.subdata(in: 86..<entry.count))
            else {
                throw ReaderError.unsupportedTrack
            }
            return Track(
                id: trackID,
                type: .h264,
                timescale: timescale,
                format: try h264Format(config),
                mediaStart: try mediaStart(in: trak)
            )
        case (.other(let raw), .other(let sample))
        where raw == FourCC.code("soun") && sample == FourCC.code("mp4a"):
            guard entry.count >= 36, let esds = try child(.esds, in: entry.subdata(in: 36..<entry.count))
            else {
                throw ReaderError.unsupportedTrack
            }
            return Track(
                id: trackID,
                type: .aac,
                timescale: timescale,
                format: try aacFormat(esds),
                mediaStart: try mediaStart(in: trak)
            )
        default:
            return nil
        }
    }

    fileprivate static func h264Format(_ config: Data) throws -> CMFormatDescription {
        guard config.count >= 7, config[0] == 1 else { throw ReaderError.malformedBox }
        let nalLength = Int(config[4] & 3) + 1
        var offset = 5
        let spsCount = Int(config[offset] & 31)
        offset += 1
        var parameterSets: [Data] = []
        for _ in 0..<spsCount {
            guard offset + 2 <= config.count else { throw ReaderError.malformedBox }
            let length = Int(try config.u16(at: offset))
            offset += 2
            guard length > 0, offset + length <= config.count else { throw ReaderError.malformedBox }
            parameterSets.append(config.subdata(in: offset..<(offset + length)))
            offset += length
        }
        guard offset < config.count else { throw ReaderError.malformedBox }
        let ppsCount = Int(config[offset])
        offset += 1
        for _ in 0..<ppsCount {
            guard offset + 2 <= config.count else { throw ReaderError.malformedBox }
            let length = Int(try config.u16(at: offset))
            offset += 2
            guard length > 0, offset + length <= config.count else { throw ReaderError.malformedBox }
            parameterSets.append(config.subdata(in: offset..<(offset + length)))
            offset += length
        }
        guard parameterSets.count >= 2 else { throw ReaderError.malformedBox }
        var description: CMFormatDescription?
        let status = parameterSets.withUnsafeBufferPointer { sets in
            withUnsafeH264Sets(sets) { pointers, sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: sets.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(nalLength),
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description else { throw ReaderError.native(status) }
        return description
    }

    fileprivate static func aacFormat(_ esds: Data) throws -> CMFormatDescription {
        guard let config = decoderSpecificInfo(in: esds), config.count >= 2 else {
            throw ReaderError.malformedBox
        }
        let value = (UInt16(config[0]) << 8) | UInt16(config[1])
        let objectType = (value >> 11) & 31
        let frequencyIndex = Int((value >> 7) & 15)
        let channels = Int((value >> 3) & 15)
        let rates = [
            96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000,
            7_350,
        ]
        guard objectType == 2, frequencyIndex < rates.count, channels > 0 else {
            throw ReaderError.unsupportedTrack
        }
        var stream = AudioStreamBasicDescription(
            mSampleRate: Float64(rates[frequencyIndex]),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = config.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(
                allocator: nil,
                asbd: &stream,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: config.count,
                magicCookie: bytes.baseAddress,
                extensions: nil,
                formatDescriptionOut: &description
            )
        }
        guard status == noErr, let description else { throw ReaderError.native(status) }
        return description
    }

    fileprivate static func decoderSpecificInfo(in data: Data) -> Data? {
        guard data.count >= 4, let es = try? descriptor(in: data, at: 4), es.tag == 3 else { return nil }
        // ES_Descriptor begins with ES_ID and flags. Optional fields precede
        // the nested DecoderConfigDescriptor, so account for each explicitly.
        var offset = es.payload.lowerBound
        guard offset + 3 <= es.payload.upperBound else { return nil }
        offset += 2
        let flags = data[offset]
        offset += 1
        if flags & 0x80 != 0 { offset += 2 }
        if flags & 0x40 != 0 {
            guard offset < es.payload.upperBound else { return nil }
            let length = Int(data[offset])
            offset += 1 + length
        }
        if flags & 0x20 != 0 { offset += 2 }
        guard offset <= es.payload.upperBound, let decoder = try? descriptor(in: data, at: offset),
            decoder.tag == 4,
            decoder.payload.count >= 13
        else { return nil }
        // DecoderConfigDescriptor starts with object type, stream type and
        // buffer/bitrate fields. Its nested DecoderSpecificInfo follows.
        let config = decoder.payload.lowerBound + 13
        guard config <= decoder.payload.upperBound, let specific = try? descriptor(in: data, at: config),
            specific.tag == 5
        else { return nil }
        return data.subdata(in: specific.payload)
    }

    fileprivate static func descriptor(in data: Data, at start: Int) throws -> (
        tag: UInt8, payload: Range<Int>
    ) {
        guard start < data.count else { throw ReaderError.malformedBox }
        let tag = data[start]
        var offset = start + 1
        var length = 0
        var finished = false
        for _ in 0..<4 {
            guard offset < data.count, length <= Int.max >> 7 else { throw ReaderError.malformedBox }
            let byte = data[offset]
            offset += 1
            length = (length << 7) | Int(byte & 127)
            if byte & 128 == 0 {
                finished = true
                break
            }
        }
        guard finished, length <= data.count - offset else { throw ReaderError.malformedBox }
        return (tag, offset..<(offset + length))
    }

    fileprivate static func decodeFragment(
        moof: Data,
        mdat: Data,
        moofHeaderLength: Int,
        mdatHeaderLength: Int,
        state: inout State
    ) throws -> [CMSampleBuffer] {
        guard let track = state.track else { throw ReaderError.missingInitialization }
        guard moofHeaderLength <= moof.count, mdatHeaderLength <= mdat.count else {
            throw ReaderError.malformedBox
        }
        let payloadStart = moof.count + mdatHeaderLength
        let combined = moof + mdat
        var output: [CMSampleBuffer] = []
        for moofChild in try children(of: moof.subdata(in: moofHeaderLength..<moof.count))
        where moofChild.box.type == .traf {
            output.append(
                contentsOf: try decodeTraf(
                    moofChild.payload,
                    combined: combined,
                    payloadStart: payloadStart,
                    track: track,
                    state: &state
                )
            )
        }
        guard !output.isEmpty else { throw ReaderError.unsupportedTrack }
        return output
    }

    fileprivate static func decodeTraf(
        _ traf: Data,
        combined: Data,
        payloadStart: Int,
        track: Track,
        state: inout State
    ) throws -> [CMSampleBuffer] {
        guard let tfhd = try child(.tfhd, in: traf), tfhd.count >= 8 else { throw ReaderError.malformedBox }
        let flags = try tfhd.u24(at: 1)
        guard flags & 1 == 0 else { throw ReaderError.unsupportedFeature }  // base-data-offset
        let trackID = try tfhd.u32(at: 4)
        guard trackID == track.id else { return [] }
        var offset = 8
        if flags & 2 != 0 { offset += 4 }
        var defaultDuration = track.defaultDuration
        var defaultSize = track.defaultSize
        if flags & 8 != 0 {
            guard offset + 4 <= tfhd.count else { throw ReaderError.malformedBox }
            defaultDuration = try tfhd.u32(at: offset)
            offset += 4
        }
        if flags & 16 != 0 {
            guard offset + 4 <= tfhd.count else { throw ReaderError.malformedBox }
            defaultSize = try tfhd.u32(at: offset)
            offset += 4
        }
        let defaultFlags: UInt32? = flags & 32 != 0 ? try tfhd.u32(at: offset) : nil
        let decodeTime: UInt64
        if let tfdt = try child(.tfdt, in: traf) {
            guard tfdt.count >= 8 else { throw ReaderError.malformedBox }
            decodeTime = tfdt[0] == 1 ? try tfdt.u64(at: 4) : UInt64(try tfdt.u32(at: 4))
        } else {
            decodeTime = 0
        }
        var decodeCursor = decodeTime
        var dataCursor = payloadStart
        var samples: [CMSampleBuffer] = []
        for entry in try children(of: traf) where entry.box.type == .trun {
            let parsed = try parseTrun(
                entry.payload,
                payloadBytes: combined.count - payloadStart,
                defaultDuration: defaultDuration,
                defaultSize: defaultSize,
                defaultFlags: defaultFlags
            )
            if let dataOffset = parsed.dataOffset {
                let position = Int64(dataOffset)
                guard position >= 0, position <= Int64(Int.max) else { throw ReaderError.invalidSampleData }
                dataCursor = Int(position)
            }
            for sample in parsed.samples {
                guard sample.size > 0, dataCursor >= payloadStart,
                    dataCursor <= combined.count - Int(sample.size)
                else { throw ReaderError.invalidSampleData }
                let bytes = combined.subdata(in: dataCursor..<(dataCursor + Int(sample.size)))
                let composition = try addSigned(decodeCursor, sample.compositionOffset)
                // Both endpoints must fit the signed Core Media timeline.
                guard max(decodeCursor, composition) <= UInt64(Int64.max) - UInt64(sample.duration)
                else { throw ReaderError.invalidSampleData }
                // Shift both clocks equally. Reordered frames can have negative
                // decode times even when the first presentation is at zero.
                let presentation = Int64(composition) - track.mediaStart
                samples.append(
                    try makeSample(
                        bytes: bytes,
                        track: track,
                        decode: Int64(decodeCursor) - track.mediaStart,
                        presentation: presentation,
                        duration: sample.duration,
                        nonSync: sample.flags.map { $0 & 0x0001_0000 != 0 } ?? false
                    )
                )
                let start = Double(presentation) / Double(track.timescale)
                let end = Double(presentation + Int64(sample.duration)) / Double(track.timescale)
                state.buffered = merge(state.buffered, start...end)
                decodeCursor += UInt64(sample.duration)
                dataCursor += Int(sample.size)
            }
        }
        return samples
    }

    fileprivate struct FragmentSample {
        let duration: UInt32
        let size: UInt32
        let flags: UInt32?
        let compositionOffset: Int64
    }

    fileprivate static func parseTrun(
        _ data: Data,
        payloadBytes: Int,
        defaultDuration: UInt32?,
        defaultSize: UInt32?,
        defaultFlags: UInt32?
    ) throws -> (dataOffset: Int32?, samples: [FragmentSample]) {
        guard data.count >= 8 else { throw ReaderError.malformedBox }
        let version = data[0]
        let flags = try data.u24(at: 1)
        let count = Int(try data.u32(at: 4))
        var offset = 8
        let dataOffset: Int32?
        if flags & 1 != 0 {
            guard offset + 4 <= data.count else { throw ReaderError.malformedBox }
            dataOffset = Int32(bitPattern: try data.u32(at: offset))
            offset += 4
        } else {
            dataOffset = nil
        }
        let firstFlags: UInt32?
        if flags & 4 != 0 {
            guard offset + 4 <= data.count else { throw ReaderError.malformedBox }
            firstFlags = try data.u32(at: offset)
            offset += 4
        } else {
            firstFlags = nil
        }
        // Each entry consumes at least one byte of mdat and exactly one
        // word per flagged sample field in trun. Check before allocation.
        let bytesPerEntry = (flags & 0xf00).nonzeroBitCount * 4
        guard count <= payloadBytes, bytesPerEntry == 0 || count <= (data.count - offset) / bytesPerEntry
        else { throw ReaderError.invalidSampleData }
        var samples: [FragmentSample] = []
        samples.reserveCapacity(count)
        for index in 0..<count {
            let duration = try field(flags & 0x100 != 0, data, &offset) ?? defaultDuration
            let size = try field(flags & 0x200 != 0, data, &offset) ?? defaultSize
            let sampleFlags =
                try field(flags & 0x400 != 0, data, &offset) ?? (index == 0 ? firstFlags : nil)
                ?? defaultFlags
            let composition: Int64
            if flags & 0x800 != 0 {
                guard offset + 4 <= data.count else { throw ReaderError.malformedBox }
                let raw = try data.u32(at: offset)
                offset += 4
                composition = version == 1 ? Int64(Int32(bitPattern: raw)) : Int64(raw)
            } else {
                composition = 0
            }
            guard let duration, let size else { throw ReaderError.malformedBox }
            samples.append(
                FragmentSample(
                    duration: duration,
                    size: size,
                    flags: sampleFlags,
                    compositionOffset: composition
                )
            )
        }
        guard offset == data.count else { throw ReaderError.malformedBox }
        return (dataOffset, samples)
    }

    fileprivate static func field(_ present: Bool, _ data: Data, _ offset: inout Int) throws -> UInt32? {
        guard present else { return nil }
        guard offset + 4 <= data.count else { throw ReaderError.malformedBox }
        defer { offset += 4 }
        return try data.u32(at: offset)
    }

    fileprivate static func makeSample(
        bytes: Data,
        track: Track,
        decode: Int64,
        presentation: Int64,
        duration: UInt32,
        nonSync: Bool
    ) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else { throw ReaderError.native(status) }
        status = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        guard status == kCMBlockBufferNoErr else { throw ReaderError.native(status) }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: Int64(duration), timescale: Int32(clamping: track.timescale)),
            presentationTimeStamp: CMTime(
                value: presentation,
                timescale: Int32(clamping: track.timescale)
            ),
            decodeTimeStamp: CMTime(
                value: decode,
                timescale: Int32(clamping: track.timescale)
            )
        )
        var size = bytes.count
        var buffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: block,
            formatDescription: track.format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &buffer
        )
        guard status == noErr, let buffer else { throw ReaderError.native(status) }
        if track.type == .h264, nonSync,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true)
                as? [NSMutableDictionary],
            let attachment = attachments.first
        {
            attachment[kCMSampleAttachmentKey_NotSync] = true
        }
        return buffer
    }

    fileprivate static func merge(_ current: ClosedRange<Double>?, _ next: ClosedRange<Double>)
        -> ClosedRange<Double>
    {
        guard let current else { return next }
        return min(current.lowerBound, next.lowerBound)...max(current.upperBound, next.upperBound)
    }

    fileprivate static func addSigned(_ unsigned: UInt64, _ signed: Int64) throws -> UInt64 {
        if signed >= 0 {
            let (result, overflow) = unsigned.addingReportingOverflow(UInt64(signed))
            guard !overflow else { throw ReaderError.invalidSampleData }
            return result
        }
        let value = UInt64(-(signed + 1)) + 1
        guard unsigned >= value else { throw ReaderError.invalidSampleData }
        return unsigned - value
    }

    fileprivate static func withUnsafeH264Sets<Result>(
        _ sets: UnsafeBufferPointer<Data>,
        body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> Result
    ) -> Result {
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        func recurse(_ index: Int) -> Result {
            guard index < sets.count else {
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        body(pointerBuffer.baseAddress!, sizeBuffer.baseAddress!)
                    }
                }
            }
            return sets[index].withUnsafeBytes { raw in
                pointers.append(raw.bindMemory(to: UInt8.self).baseAddress!)
                sizes.append(raw.count)
                defer {
                    _ = pointers.popLast()
                    _ = sizes.popLast()
                }
                return recurse(index + 1)
            }
        }
        return recurse(0)
    }
}

extension Data {
    fileprivate func u16(at offset: Int) throws -> UInt16 {
        guard offset >= 0, count - offset >= 2 else { throw MP4SegmentReader.ReaderError.malformedBox }
        return (UInt16(self[offset]) << 8) | UInt16(self[offset + 1])
    }

    fileprivate func u24(at offset: Int) throws -> UInt32 {
        guard offset >= 0, count - offset >= 3 else { throw MP4SegmentReader.ReaderError.malformedBox }
        return (UInt32(self[offset]) << 16) | (UInt32(self[offset + 1]) << 8) | UInt32(self[offset + 2])
    }

    fileprivate func u32(at offset: Int) throws -> UInt32 {
        guard offset >= 0, count - offset >= 4 else { throw MP4SegmentReader.ReaderError.malformedBox }
        return (UInt32(self[offset]) << 24) | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8) | UInt32(self[offset + 3])
    }

    fileprivate func u64(at offset: Int) throws -> UInt64 {
        guard offset >= 0, count - offset >= 8 else { throw MP4SegmentReader.ReaderError.malformedBox }
        var result: UInt64 = 0
        for index in offset..<(offset + 8) { result = (result << 8) | UInt64(self[index]) }
        return result
    }
}
