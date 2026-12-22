@preconcurrency import AVFoundation
import AppKit

/// A live look at a camera and a microphone's level while the user chooses devices in a prompt.
/// Nothing it captures leaves the popover.
@MainActor
final class CapturePreview {
    let view = NSView()
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "Browser.capturePreview")
    private let audio = AVCaptureAudioDataOutput()
    private var meter: Timer?

    init(camera: AVCaptureDevice?, microphone: AVCaptureDevice?, level: @escaping @MainActor (Double) -> Void)
    {
        for device in [camera, microphone].compactMap({ $0 }) {
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                continue
            }
            session.addInput(input)
        }
        if camera != nil {
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer = layer
            view.wantsLayer = true
        }
        if microphone != nil, session.canAddOutput(audio) {
            session.addOutput(audio)
            // Average power runs from about -60 dB in a quiet room to 0 dB at full scale.
            meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [audio] _ in
                let power = audio.connections.first?.audioChannels.map(\.averagePowerLevel).max() ?? -60
                let value = Double(max(0, min(1, (power + 60) / 60)))
                MainActor.assumeIsolated { level(value) }
            }
        }
        // Starting a session blocks until the device answers.
        queue.async { [session] in session.startRunning() }
    }

    func stop() {
        meter?.invalidate()
        meter = nil
        queue.async { [session] in session.stopRunning() }
    }
}
