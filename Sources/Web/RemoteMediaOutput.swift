import AVFAudio
import Foundation
import Synchronization
import WebRTC

protocol DocumentLiveAudioOutput: AnyObject {
    var muted: Bool { get set }
    var playing: Bool { get }
    func setOutputDevice(_ routingID: String?) throws
    func stop()
}

/// Plays decoded WebRTC PCM without passing frames through JavaScript.
final class RemoteAudioOutput: @unchecked Sendable, DocumentLiveAudioOutput {
    private let queue = DispatchQueue(label: "Browser.WebRTC.RemoteAudio")
    private let state = NSLock()
    private let stateChanged: @Sendable () -> Void
    private var engine: AVAudioEngine?
    private var audio: RemoteAudioBuffer?
    private var outputFormat: AVAudioFormat?
    private var isMuted = false
    private var isPlaying = false
    private var isStopped = false
    private var outputRoutingID: String?

    init(stateChanged: @escaping @Sendable () -> Void) { self.stateChanged = stateChanged }

    var muted: Bool {
        get { state.withLock { isMuted } }
        set {
            state.withLock { isMuted = newValue }
            queue.async { [weak self] in self?.applyMute() }
        }
    }

    var playing: Bool { state.withLock { isPlaying } }

    func setOutputDevice(_ routingID: String?) throws {
        try queue.sync {
            guard !state.withLock({ isStopped }) else { throw ScriptAudioOutputError.notReadable }
            if outputRoutingID == routingID { return }
            // AVAudioEngine binds a device on start. Recreate the graph before
            // accepting another frame so output is genuinely rerouted.
            resetGraph()
            outputRoutingID = routingID
        }
    }

    func enqueue(_ frame: RTCPCMFrame) {
        queue.async { [weak self] in self?.enqueueOnAudioQueue(frame) }
    }

    func stop() {
        let changed = state.withLock { () -> Bool in
            let changed = isPlaying
            isStopped = true
            isPlaying = false
            return changed
        }
        if changed { stateChanged() }
        queue.async { [weak self] in self?.resetGraph() }
    }

    private func resetGraph() {
        engine?.stop()
        engine = nil
        audio = nil
        outputFormat = nil
    }

    private func enqueueOnAudioQueue(_ frame: RTCPCMFrame) {
        guard !state.withLock({ isStopped }) else { return }
        guard
            let format = AVAudioFormat(
                standardFormatWithSampleRate: Double(frame.sampleRate),
                channels: AVAudioChannelCount(frame.channelCount)
            )
        else { return }
        guard configure(for: format), let audio else { return }
        audio.enqueue(frame)
        let changed = state.withLock { () -> Bool in
            guard !isPlaying, !isStopped else { return false }
            isPlaying = true
            return true
        }
        if changed { stateChanged() }
    }

    private func configure(for format: AVAudioFormat) -> Bool {
        if engine?.isRunning == true, let outputFormat,
            outputFormat.sampleRate == format.sampleRate,
            outputFormat.channelCount == format.channelCount
        {
            return true
        }
        resetGraph()
        let engine = AVAudioEngine()
        let audio = RemoteAudioBuffer()
        // Let Core Audio pull as its output cycles begin. Starting a player
        // synchronously can raise an exception if the device has no I/O cycle.
        let source = AVAudioSourceNode(format: format) { silent, _, count, buffers in
            let copied = audio.render(Int(count), into: UnsafeMutableAudioBufferListPointer(buffers))
            silent.pointee = ObjCBool(copied == 0)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do {
            try AudioOutputDevice.route(outputRoutingID, on: engine.outputNode)
            try engine.start()
        } catch { return false }
        self.engine = engine
        self.audio = audio
        outputFormat = format
        applyMute()
        return true
    }

    private func applyMute() { engine?.mainMixerNode.outputVolume = state.withLock { isMuted } ? 0 : 1 }
}

/// Bridges packet-sized interleaved PCM to variable-length planar render requests.
/// Only the producer allocates or releases queued frames. The render callback
/// never waits for it, and leaves any missing samples silent.
final class RemoteAudioBuffer: Sendable {
    private struct Queue {
        var frames: [RTCPCMFrame] = []
        var index = 0
        var offset = 0
    }
    private let queue = Mutex(Queue())

    func enqueue(_ frame: RTCPCMFrame) {
        guard frame.frameCount > 0 else { return }
        queue.withLock { queue in
            if queue.index > 0 {
                queue.frames.removeFirst(queue.index)
                queue.index = 0
            }
            queue.frames.append(frame)
        }
    }

    func render(_ count: Int, into buffers: UnsafeMutableAudioBufferListPointer) -> Int {
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            memset(data, 0, Int(buffer.mDataByteSize))
        }
        return queue.withLockIfAvailable { queue in
            var written = 0
            while written < count && queue.index < queue.frames.count {
                let frame = queue.frames[queue.index]
                let length = min(count - written, frame.frameCount - queue.offset)
                for channel in buffers.indices {
                    let buffer = buffers[channel]
                    guard channel < frame.channelCount, let data = buffer.mData,
                        Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride >= written + length
                    else { continue }
                    let output = data.assumingMemoryBound(to: Float.self)
                    for index in 0..<length {
                        let sample = frame.samples[(queue.offset + index) * frame.channelCount + channel]
                        output[written + index] = Float(sample) / 32_768
                    }
                }
                written += length
                queue.offset += length
                if queue.offset == frame.frameCount {
                    queue.index += 1
                    queue.offset = 0
                }
            }
            return written
        } ?? 0
    }

}
