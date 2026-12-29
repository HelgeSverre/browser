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

/// A live Web Audio context sends its planar graph result here after it has
/// mixed it to the selected speaker layout. The output owns the native render
/// callback, so graph rendering never waits for an audio-device cycle.
protocol DocumentWebAudioOutput: DocumentLiveAudioOutput {
    func enqueue(samples: [Float], sampleRate: Double, channelCount: Int)
    /// Finish after the audio already accepted by the device is rendered.
    /// Unlike `stop()`, this preserves a source's final short render quantum.
    func finish()
}

/// Plays decoded WebRTC PCM without passing frames through JavaScript.
final class RemoteAudioOutput: @unchecked Sendable, DocumentWebAudioOutput {
    private let queue = DispatchQueue(label: "Browser.WebRTC.RemoteAudio")
    private let state = NSLock()
    private let stateChanged: @Sendable () -> Void
    private var engine: AVAudioEngine?
    private var audio: RemoteAudioBuffer?
    private var outputFormat: AVAudioFormat?
    private var isMuted = false
    private var isPlaying = false
    private var isStopped = false
    private var finishesWhenDrained = false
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
        let samples = frame.samples.map { Float($0) / 32_768 }
        enqueue(samples: samples, sampleRate: Double(frame.sampleRate), channelCount: frame.channelCount)
    }

    func enqueue(samples: [Float], sampleRate: Double, channelCount: Int) {
        queue.async { [weak self] in
            self?.enqueueOnAudioQueue(samples: samples, sampleRate: sampleRate, channelCount: channelCount)
        }
    }

    func finish() {
        queue.async { [weak self] in
            guard let self else { return }
            state.withLock { finishesWhenDrained = true }
            finishWhenDrainedOnAudioQueue()
        }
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

    private func enqueueOnAudioQueue(samples: [Float], sampleRate: Double, channelCount: Int) {
        guard !state.withLock({ isStopped }) else { return }
        guard
            let format = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: AVAudioChannelCount(channelCount)
            )
        else { return }
        guard configure(for: format), let audio else { return }
        state.withLock { finishesWhenDrained = false }
        audio.enqueue(samples: samples, channelCount: channelCount)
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

    /// Runs off the render callback so checking the queue, changing playback
    /// state and stopping the engine cannot block a Core Audio I/O cycle.
    private func finishWhenDrainedOnAudioQueue() {
        guard state.withLock({ finishesWhenDrained && !isStopped }) else { return }
        guard let audio else { return }
        guard audio.isEmpty else {
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
                self?.finishWhenDrainedOnAudioQueue()
            }
            return
        }
        let changed = state.withLock { () -> Bool in
            guard finishesWhenDrained, isPlaying, !isStopped else { return false }
            finishesWhenDrained = false
            isPlaying = false
            return true
        }
        guard changed else { return }
        stateChanged()
        resetGraph()
    }
}

/// Bridges packet-sized interleaved PCM to variable-length planar render requests.
/// Only the producer allocates or releases queued frames. The render callback
/// never waits for it, and leaves any missing samples silent.
final class RemoteAudioBuffer: Sendable {
    private struct Frame: Sendable {
        var samples: [Float]
        let channelCount: Int

        var frameCount: Int { samples.count / channelCount }
    }

    private struct Queue {
        var frames: [Frame] = []
        var index = 0
        var offset = 0
    }
    private let queue = Mutex(Queue())

    func enqueue(samples: [Float], channelCount: Int) {
        guard channelCount > 0, samples.count >= channelCount else { return }
        let frame = Frame(samples: samples, channelCount: channelCount)
        queue.withLock { queue in
            if queue.index > 0 {
                queue.frames.removeFirst(queue.index)
                queue.index = 0
            }
            queue.frames.append(frame)
        }
    }

    func enqueue(_ frame: RTCPCMFrame) {
        enqueue(
            samples: frame.samples.map { Float($0) / 32_768 },
            channelCount: frame.channelCount
        )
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
                        output[written + index] =
                            frame.samples[(queue.offset + index) * frame.channelCount + channel]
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

    var isEmpty: Bool {
        queue.withLock {
            $0.index == $0.frames.count
        }
    }

}
