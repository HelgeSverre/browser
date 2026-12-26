import AVFAudio
import Foundation

/// Audio decoded to one array of samples per channel.
struct DecodedAudio: Sendable {
    var channels: [[Float]]
    var sampleRate: Float
}

/// Why encoded audio could not become an `AudioBuffer`.
struct AudioDecodingError: Error, Sendable {
    var message: String
}

/// Decodes encoded audio such as WAV, AIFF, CAF, FLAC, MP3 and AAC with the system decoders.
enum AudioDecoder {
    private static let framesPerRead: AVAudioFrameCount = 65_536

    /// Decodes `bytes` and resamples the result to `sampleRate`. This blocks, so callers run it
    /// away from the document thread.
    static func decode(_ bytes: [UInt8], sampleRate: Float) throws -> DecodedAudio {
        guard !bytes.isEmpty else { throw AudioDecodingError(message: "The audio data is empty") }
        // The system decoders open files, and use the extension as a hint of the container.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension(for: bytes))
        defer { try? FileManager.default.removeItem(at: url) }
        let file: AVAudioFile
        do {
            try Data(bytes).write(to: url)
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioDecodingError(message: "The audio data could not be decoded")
        }

        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        guard (1...ScriptAudioBuffer.maximumChannelCount).contains(channelCount), file.length > 0,
            format.sampleRate > 0, format.sampleRate.isFinite
        else { throw AudioDecodingError(message: "The audio data has an unsupported layout") }
        let expected = (Double(file.length) * Double(sampleRate) / format.sampleRate).rounded(.up)
        guard expected < Double(Int.max / 2),
            (try? ScriptAudioBuffer.requireMemory(channelCount: channelCount, length: Int(expected))) != nil
        else { throw AudioDecodingError(message: "The decoded audio does not fit in memory") }

        var channels = [[Float]](repeating: [], count: channelCount)
        for index in channels.indices { channels[index].reserveCapacity(Int(expected)) }
        func append(_ buffer: AVAudioPCMBuffer) {
            guard let data = buffer.floatChannelData else { return }
            for index in 0..<channelCount {
                channels[index].append(
                    contentsOf: UnsafeBufferPointer(start: data[index], count: Int(buffer.frameLength))
                )
            }
        }

        do {
            if format.sampleRate == Double(sampleRate) {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerRead) else {
                    throw AudioDecodingError(message: "The audio data could not be decoded")
                }
                while file.framePosition < file.length {
                    try file.read(into: buffer, frameCount: framesPerRead)
                    guard buffer.frameLength > 0 else { break }
                    append(buffer)
                }
            } else {
                try resample(file, to: sampleRate, append: append)
            }
        } catch let error as AudioDecodingError {
            throw error
        } catch {
            throw AudioDecodingError(message: "The audio data could not be decoded")
        }
        guard channels[0].count > 0 else {
            throw AudioDecodingError(message: "The audio data contains no samples")
        }
        return DecodedAudio(channels: channels, sampleRate: sampleRate)
    }

    private static func resample(
        _ file: AVAudioFile,
        to sampleRate: Float,
        append: (AVAudioPCMBuffer) -> Void
    ) throws {
        let format = file.processingFormat
        guard
            let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate),
                channels: format.channelCount,
                interleaved: false
            ),
            let converter = AVAudioConverter(from: format, to: target),
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerRead),
            let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: framesPerRead)
        else { throw AudioDecodingError(message: "The audio data could not be resampled") }

        var readFailure: Error?
        while true {
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, inputStatus in
                guard file.framePosition < file.length else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: framesPerRead)
                } catch {
                    readFailure = error
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard input.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if let readFailure { throw readFailure }
            if status == .error { throw failure ?? AudioDecodingError(message: "Resampling failed") }
            append(output)
            if status == .endOfStream || output.frameLength == 0 { return }
        }
    }

    /// The conventional file extension for the container that `bytes` begin with.
    static func fileExtension(for bytes: [UInt8]) -> String {
        func starts(with text: String, at offset: Int = 0) -> Bool {
            let signature = Array(text.utf8)
            return bytes.count >= offset + signature.count
                && Array(bytes[offset..<offset + signature.count]) == signature
        }
        if starts(with: "RIFF"), starts(with: "WAVE", at: 8) { return "wav" }
        if starts(with: "FORM") { return starts(with: "AIFC", at: 8) ? "aifc" : "aiff" }
        if starts(with: "caff") { return "caf" }
        if starts(with: "fLaC") { return "flac" }
        if starts(with: "OggS") { return "ogg" }
        if starts(with: "ftyp", at: 4) { return "m4a" }
        if starts(with: "ID3") { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 { return "aac" }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 { return "mp3" }
        return "audio"
    }
}
