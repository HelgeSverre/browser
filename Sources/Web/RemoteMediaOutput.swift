import AVFAudio
import Foundation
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
    private var player: AVAudioPlayerNode?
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
            player?.stop()
            engine?.stop()
            player = nil
            engine = nil
            outputFormat = nil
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
        queue.async { [weak self] in
            self?.player?.stop()
            self?.engine?.stop()
            self?.player = nil
            self?.engine = nil
            self?.outputFormat = nil
        }
    }

    private func enqueueOnAudioQueue(_ frame: RTCPCMFrame) {
        guard !state.withLock({ isStopped }) else { return }
        guard
            let format = AVAudioFormat(
                standardFormatWithSampleRate: Double(frame.sampleRate),
                channels: AVAudioChannelCount(frame.channelCount)
            )
        else { return }
        guard configure(for: format), let player, let buffer = makeBuffer(frame, format: format) else {
            return
        }
        player.scheduleBuffer(buffer)
        if !player.isPlaying { player.play() }
        let changed = state.withLock { () -> Bool in
            guard !isPlaying else { return false }
            isPlaying = true
            return true
        }
        if changed { stateChanged() }
    }

    private func configure(for format: AVAudioFormat) -> Bool {
        if let outputFormat,
            outputFormat.sampleRate == format.sampleRate,
            outputFormat.channelCount == format.channelCount
        {
            return true
        }
        player?.stop()
        engine?.stop()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try AudioOutputDevice.route(outputRoutingID, on: engine.outputNode)
            try engine.start()
        } catch { return false }
        self.engine = engine
        self.player = player
        outputFormat = format
        applyMute()
        return true
    }

    private func makeBuffer(_ frame: RTCPCMFrame, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frame.frameCount)
            ), let channels = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frame.frameCount)
        let scale = 1 / Float(Int16.max)
        for channel in 0..<frame.channelCount {
            for index in 0..<frame.frameCount {
                channels[channel][index] = Float(frame.samples[index * frame.channelCount + channel]) * scale
            }
        }
        return buffer
    }

    private func applyMute() { player?.volume = state.withLock { isMuted } ? 0 : 1 }
}
